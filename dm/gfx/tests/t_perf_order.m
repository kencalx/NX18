// Default performance paths: real replay and Metal pixels, plus a gated CPU
// completion owner. No game shaders/files or frame timing is used as an oracle.
#import <Foundation/Foundation.h>
#include <pthread.h>
#include <time.h>
#include <errno.h>

// Redirect only this translation unit, and only while the CPU budget cases run.
static int test_budget_active;
static struct {
    uint64_t now, event_elapsed, event_ms, event_fence;
    uint64_t event_total_ms, event_advanced;   // the whole event wait a case asks for (its slices add up to it) and how much of event_elapsed the slices so far took
    int event_calls, event_success, cond_calls;
    int64_t cond_remaining, cond_first;   // the last and the first condition wait's deadline, from the virtual now
} test_budget;
static uint64_t test_clock_gettime_nsec_np(clockid_t clock) {
    return test_budget_active ? test_budget.now : clock_gettime_nsec_np(clock);
}
static int test_clock_gettime(clockid_t clock, struct timespec *t) {
    if (!test_budget_active) return clock_gettime(clock, t);
    uint64_t ns = test_budget.now + (clock == CLOCK_REALTIME ? 1000000000000ull : 0);
    *t = (struct timespec){.tv_sec = ns / 1000000000ull, .tv_nsec = ns % 1000000000ull};
    return 0;
}
static int test_pthread_cond_timedwait(pthread_cond_t *cond, pthread_mutex_t *mutex, const struct timespec *deadline) {
    if (!test_budget_active) return pthread_cond_timedwait(cond, mutex, deadline);
    test_budget.cond_calls++;
    test_budget.cond_remaining = (int64_t)deadline->tv_sec * 1000000000ll + deadline->tv_nsec
        - (int64_t)(test_budget.now + 1000000000000ull);
    if (test_budget.cond_calls == 1) test_budget.cond_first = test_budget.cond_remaining;
    return ETIMEDOUT;
}
@interface WaitBudgetEvent : NSObject
@property (nonatomic, assign) uint64_t signaledValue;
- (BOOL)waitUntilSignaledValue:(uint64_t)value timeoutMS:(uint64_t)milliseconds;
@end
@implementation WaitBudgetEvent
- (BOOL)waitUntilSignaledValue:(uint64_t)value timeoutMS:(uint64_t)milliseconds {
    // mtl_wait_at's fast wake waits in slices of the 10 s mark (wait_fence_say after the first): event_ms is the sum of the slices, and the whole wait takes event_elapsed of the
    // virtual clock however it is sliced (each slice before the last its own length, the last what is left)
    test_budget.event_calls++;
    test_budget.event_fence = value;
    test_budget.event_ms += milliseconds;
    uint64_t adv = test_budget.event_ms >= test_budget.event_total_ms ? test_budget.event_elapsed - test_budget.event_advanced : milliseconds * 1000000ull;
    test_budget.event_advanced += adv; test_budget.now += adv;
    if (test_budget.event_success) self.signaledValue = value;
    return test_budget.event_success;
}
@end
#define clock_gettime_nsec_np test_clock_gettime_nsec_np
#define clock_gettime test_clock_gettime
#define pthread_cond_timedwait test_pthread_cond_timedwait
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#undef nvn_game_fps
#undef pthread_cond_timedwait
#undef clock_gettime
#undef clock_gettime_nsec_np
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(s,c) do { int ok=!!(c); checks++; failed+=!ok; printf("%s: %s\n",s,ok?"PASS":"FAIL"); } while(0)
typedef struct { uint8_t p[65536]; size_t n; } chain;
static void emit(chain *c, unsigned op, const void *a, size_t n) {
    size_t sz=(8+n+7)&~7ull; if(c->n+sz>sizeof c->p) abort();
    op_hdr h={op,(uint32_t)sz}; memcpy(c->p+c->n,&h,8);
    if(n) memcpy(c->p+c->n+8,a,n); c->n+=sz;
}
static tex_t texture(int target, int format, int layers) {
    static uint64_t serial=800000;
    serial++;
    tex_t t={.magic=MAGIC('T','E','X',0),.serial=serial,.off=(int64_t)serial<<20};
    t.d=(nvn_texdesc){.target=target,.format=format,.width=8,.height=8,.depth=layers,.levels=1,.samples=1};
    nvn_tex_layout(&t.d,&t.L); return t;
}
static void rt(chain *c, const tex_t *t, int layer, const tex_t *ds) {
    p_set_rt r={.n=1,.depth=ds}; r.color[0]=t;
    if(layer>=0) { r.has_cview[0]=1; r.cview[0]=(view_t){.set_layers=1,.min_layer=layer,.nlayers=1}; }
    emit(c,OP_SET_RT,&r,sizeof r);
}
#define bind tpo_bind
static void bind(chain *c, const prog_t *p, int stages) {
    p_bind_program b={p,stages}; emit(c,OP_BIND_PROGRAM,&b,sizeof b);
}
static void triangle(chain *c) {
    p_draw d={.prim=NVN_DRAW_PRIMITIVE_TRIANGLES,.count=3,.instances=1}; emit(c,OP_DRAW,&d,sizeof d);
}
static void reset(void) {
    state_reset(); memset(&R,0,sizeof R); g_csh_n=0;
}
static uint64_t execute(chain *c) {
    emit(c,OP_END,NULL,0); reset(); mtl_sub_begin(); mtl_exec(c->p);
    uint64_t f=mtl_sub_commit(); CHECK("submission completes",mtl_wait(f,2000000000ull));
    mtl_drain(); CHECK("no GPU error",!mtl_last_commit_error()); return f;
}
static NvProg *make_program(id<MTLLibrary> lib, prog_t *pg, const char *fragment) {
    static uint64_t serial=900000; pg->serial=++serial;
    NvProg *p=[NvProg new]; p->sh[0]=[NvShader new]; p->sh[1]=[NvShader new];
    p->sh[0]->fn=t4_fn(lib, @"v"); p->sh[0]->stage=0;
    p->sh[1]->fn=t4_fn(lib, @(fragment)); p->sh[1]->stage=1;
    p->sh[1]->rf.color_known=1; p->sh[1]->rf.color_mask=1;
    serial_put(pg->serial,p); return p;
}
static void slices(id<MTLLibrary> lib) {
    tex_t t=texture(NVN_TEXTURE_TARGET_2D_ARRAY,NVN_FORMAT_RGBA8,6);
    prog_t pg={0}; NvProg *p=make_program(lib,&pg,"red");
    chain c={0}; bind(&c,&pg,3);
    // Between some layers the compact uniform and vertex buffer binds the recorder writes (OP_BIND_UBO_SMALL, OP_BIND_VBUF1; Mario Kart World binds them between its per-layer
    // draws): plain state, which must not end the look-ahead (sm_scan) any more than OP_BIND_UBO or OP_BIND_VBUF do
    for(int sl=0;sl<6;sl++) { rt(&c,&t,sl,NULL); triangle(&c);
        if(sl&1) { p_bind_ubo_small u={1,9,0,0}; emit(&c,OP_BIND_UBO_SMALL,&u,sizeof u); p_bind_vbuf1 v={15,0,0}; emit(&c,OP_BIND_VBUF1,&v,sizeof v); } }
    // Warm the demanded amplified pipeline before checking the actual merge.
    execute(&c);
    for(int i=0;i<g_sm_amp_n;i++) {
        for(int k=0;k<2000;k++) { os_unfair_lock_lock(&g_sm_amp_lock); int done=g_sm_amp[i].done; os_unfair_lock_unlock(&g_sm_amp_lock); if(done) break; usleep(1000); }
    }
    c.n-=8; uint64_t before=g_sm_ncont; execute(&c);
    CHECK("six independent slices take five continuations",!sm_on() || g_sm_ncont-before==5);
    id<MTLTexture> mt=tex_mtl(&t);
    id<MTLBuffer> out=[g_dev newBufferWithLength:6*256 options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e=t4_copy(cb);
    for(int sl=0;sl<6;sl++) t4_use(cb, mt), t4_use(cb, out), [e copyFromTexture:mt sourceSlice:sl sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(8,8,1) toBuffer:out destinationOffset:sl*256 destinationBytesPerRow:32 destinationBytesPerImage:256];
    t4_end(cb, e); t4_wait(cb);
    int bad=0; const uint8_t *bytes=out.contents;
    for(int i=0;i<6*64;i++) bad+=memcmp(bytes+4*i,(uint8_t[]){255,0,0,255},4)!=0;
    CHECK("every pixel of all six layers is red",!bad);

    reset(); R.has_rt=1; R.rt.n=1; R.rt.color[0]=&t;
    R.rt.has_cview[0]=1; R.rt.cview[0]=(view_t){.set_layers=1,.nlayers=1};
    mtl_reg_tex(501,&t,NULL); S.tex[1][0]=501;
    p->sh[1]->rf.nb=1; p->sh[1]->rf.b[0]=(nvn_rbind){.kind=NVN_RB_TEX,.reg=0};
    chain next={0}; rt(&next,&t,1,NULL); triangle(&next); emit(&next,OP_END,NULL,0); g_exec_next=next.p;
    sm_plan(p); CHECK("first draw sampling attachment cannot start slice merge",!g_sm_plan.on);
    int kinds[]={NVN_RB_TEXU,NVN_RB_TEXD,NVN_RB_TEXA};
    for(unsigned i=0;i<sizeof kinds/sizeof *kinds;i++) {
        p->sh[1]->rf.b[0].kind=kinds[i];
        CHECK("unknown/bindless attachment reads split merged pass",draw_samples_rt(p));
    }
    p->sh[1]->rf.nb=0; p->sh[1]->rf.bindless=1;
    CHECK("bindless reflection splits merged pass",draw_samples_rt(p));
    p->sh[1]->rf.bindless=0; p->sh[1]->rf.dyn=1;
    CHECK("dynamic reflection splits merged pass",draw_samples_rt(p));
    g_exec_next=NULL; g_sm_plan.on=0;
}
// A draw into six layers of one level, a colour target per layer (fsp_plan): split into one draw per layer with one output each, every layer gets its own output.
// Target i is layer 5 - i, so the layer each output goes to is the attachment's, not the output's number. A fragment that may discard keeps its targets and gives the same pixels
static int faces_read(const tex_t *t) {   // layers holding anything but their output
    id<MTLTexture> mt=tex_mtl(t);
    id<MTLBuffer> out=[g_dev newBufferWithLength:6*256 options:MTLResourceStorageModeShared];
    if(!out) return 0x3f;   // no buffer: every layer counts as wrong
    T4 *cb=t4_begin(); id<MTL4ComputeCommandEncoder> e=t4_copy(cb); t4_use(cb,mt); t4_use(cb,out);
    for(int sl=0;sl<6;sl++) [e copyFromTexture:mt sourceSlice:sl sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(8,8,1) toBuffer:out destinationOffset:sl*256 destinationBytesPerRow:32 destinationBytesPerImage:256];
    t4_end(cb,e); t4_wait(cb);
    int bad=0; const uint8_t *bytes=out.contents;
    for(int sl=0;sl<6;sl++) { int k=5-sl; uint8_t want[4]={(uint8_t)(51*k),(uint8_t)(255-51*k),255,255};
        for(int i=0;i<64;i++) if(memcmp(bytes+sl*256+4*i,want,4)) { bad|=1<<sl; break; } }
    return bad;
}
static void faces(id<MTLLibrary> lib) {
    tex_t t=texture(NVN_TEXTURE_TARGET_2D_ARRAY,NVN_FORMAT_RGBA8,6);
    prog_t pg={0}; NvProg *p=make_program(lib,&pg,"six");
    p->sh[0]->fn=fn4_note(p->sh[0]->fn,lib,@"v",nil); p->sh[1]->fn=fn4_note(p->sh[1]->fn,lib,@"six",nil); p->sh[1]->rf.color_mask=0x3f;
    chain c={0}; bind(&c,&pg,3);
    p_set_rt r={.n=6}; for(int i=0;i<6;i++) { r.color[i]=&t; r.has_cview[i]=1; r.cview[i]=(view_t){.set_layers=1,.min_layer=5-i,.nlayers=1}; }
    emit(&c,OP_SET_RT,&r,sizeof r); triangle(&c);
    execute(&c);   // asks for the six pipelines, built in the background: this draw keeps its targets
    for(int i=0;i<g_sm_amp_n;i++) for(int k=0;k<2000;k++) { os_unfair_lock_lock(&g_sm_amp_lock); int done=g_sm_amp[i].done; os_unfair_lock_unlock(&g_sm_amp_lock); if(done) break; usleep(1000); }
    CHECK("six outputs land in their six layers before the split",!faces_read(&t));
    const char *sw=getenv("DM_NVN_FACE_SPLIT"); int on=!(sw && !strcmp(sw,"0"));   // 0: the same pixels with every draw kept whole
    c.n-=8; uint64_t before=g_fsp_npass; execute(&c);
    CHECK("a draw into six layers of one level is split",g_fsp_npass-before==(uint64_t)on);
    CHECK("each layer holds its own output after the split",!faces_read(&t));
    p->sh[1]->rf.may_discard=1; c.n-=8; before=g_fsp_npass; execute(&c);
    CHECK("a fragment that may discard keeps its targets",g_fsp_npass==before);
    CHECK("and gives the same layers",!faces_read(&t));
}

// Face-split draws of one level size into other textures or layers join the first one's pass (fsm_plan, DM_NVN_FACE_MERGE), passing over draws into another level: X level 0,
// X level 1, then the halves of Y (layers 0-5 and 6-11) at levels 0 and 1, the order Mario Kart World's three cube chains come in. Two passes of three attachments instead of six,
// and every layer of both levels holds its own output (the textures are cleared to zero first, so a draw that went nowhere shows)
static tex_t texture_lv(int target, int format, int layers, int levels) { tex_t t=texture(target,format,layers); t.d.levels=levels; nvn_tex_layout(&t.d,&t.L); return t; }
static int layers_read(const tex_t *t, int level, int base, const uint8_t *solid) {
    id<MTLTexture> mt=tex_mtl(t); NSUInteger w=MAX(8u>>level,1u); NSUInteger img=w*w*4;
    id<MTLBuffer> out=[g_dev newBufferWithLength:img*6 options:MTLResourceStorageModeShared]; if(!out) return 0x3f;
    T4 *cb=t4_begin(); id<MTL4ComputeCommandEncoder> e=t4_copy(cb); t4_use(cb,mt); t4_use(cb,out);
    for(int s=0;s<6;s++) [e copyFromTexture:mt sourceSlice:(NSUInteger)(base+s) sourceLevel:(NSUInteger)level sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(w,w,1) toBuffer:out destinationOffset:(NSUInteger)s*img destinationBytesPerRow:w*4 destinationBytesPerImage:img];
    t4_end(cb,e); t4_wait(cb);
    int bad=0; const uint8_t *bytes=out.contents;
    for(int s=0;s<6;s++) { int k=5-s; uint8_t want[4]={(uint8_t)(51*k),(uint8_t)(255-51*k),255,255};
        for(NSUInteger i=0;i<w*w;i++) if(memcmp(bytes+(NSUInteger)s*img+4*i,solid ? solid : want,4)) { bad|=1<<s; break; } }
    return bad;
}
static void layers_zero(const tex_t *t, int levels, int layers) {
    id<MTLTexture> mt=tex_mtl(t); T4 *cb=t4_begin();
    for(int l=0;l<levels;l++) for(int s=0;s<layers;s++) { MTLRenderPassDescriptor *d=[MTLRenderPassDescriptor renderPassDescriptor];
        d.colorAttachments[0].texture=mt; d.colorAttachments[0].level=(NSUInteger)l; d.colorAttachments[0].slice=(NSUInteger)s;
        d.colorAttachments[0].loadAction=MTLLoadActionClear; d.colorAttachments[0].clearColor=MTLClearColorMake(0,0,0,0); d.colorAttachments[0].storeAction=MTLStoreActionStore;
        t4_end(cb,t4_pass(cb,d)); }
    t4_wait(cb);
}
static void faces_target(chain *c, const tex_t *t, int level, int base) {
    p_set_rt r={.n=6}; for(int i=0;i<6;i++) { r.color[i]=t; r.has_cview[i]=1; r.cview[i]=(view_t){.set_levels=1,.set_layers=1,.base_level=(uint8_t)level,.nlevels=1,.min_layer=(uint16_t)(base+5-i),.nlayers=1}; }
    emit(c,OP_SET_RT,&r,sizeof r);
}
// Slice merge over several colour targets and 3D depth planes (DM_NVN_SLICE_MRT), and level-grouped cube / array mip chains (DM_NVN_LEVEL_GROUP): upstream 0adf5bbc6 (PR #3374)
static void wait_sm_amp(void) {
    for(int i=0;i<g_sm_amp_n;i++) for(int k=0;k<2000;k++) {
        os_unfair_lock_lock(&g_sm_amp_lock); int done=g_sm_amp[i].done; os_unfair_lock_unlock(&g_sm_amp_lock);
        if(done) break;
        usleep(1000);
    }
}
static int check_solid(const tex_t *t, int level, int lo, int hi, const uint8_t want[4], int planes) {   // planes: the layers are a 3D texture's depth planes
    id<MTLTexture> mt=tex_mtl(t); NSUInteger w=MAX(t->d.width>>level,1u), h=MAX(t->d.height>>level,1u), img=w*h*4;
    int n=hi-lo+1; id<MTLBuffer> out=[g_dev newBufferWithLength:(NSUInteger)n*img options:MTLResourceStorageModeShared]; if(!out) return 1;
    T4 *cb=t4_begin(); id<MTL4ComputeCommandEncoder> e=t4_copy(cb); t4_use(cb,mt); t4_use(cb,out);
    for(int s=0;s<n;s++) [e copyFromTexture:mt sourceSlice:planes ? 0 : (NSUInteger)(lo+s) sourceLevel:(NSUInteger)level sourceOrigin:MTLOriginMake(0,0,planes ? (NSUInteger)(lo+s) : 0) sourceSize:MTLSizeMake(w,h,1)
                                 toBuffer:out destinationOffset:(NSUInteger)s*img destinationBytesPerRow:w*4 destinationBytesPerImage:img];
    t4_end(cb,e); t4_wait(cb);
    const uint8_t *bytes=out.contents;
    for(NSUInteger i=0;i<(NSUInteger)n*w*h;i++) if(memcmp(bytes+4*i,want,4)) return 1;
    return 0;
}
static void zero_3d(const tex_t *t, int depth) {
    id<MTLTexture> mt=tex_mtl(t); T4 *cb=t4_begin();
    for(int z=0;z<depth;z++) { MTLRenderPassDescriptor *d=[MTLRenderPassDescriptor renderPassDescriptor];
        d.colorAttachments[0].texture=mt; d.colorAttachments[0].depthPlane=(NSUInteger)z;
        d.colorAttachments[0].loadAction=MTLLoadActionClear; d.colorAttachments[0].clearColor=MTLClearColorMake(0,0,0,0); d.colorAttachments[0].storeAction=MTLStoreActionStore;
        t4_end(cb,t4_pass(cb,d)); }
    t4_wait(cb);
}
static int mrt_on(void) { const char *e=getenv("DM_NVN_SLICE_MRT"); return sm_on() && !(e && !strcmp(e,"0")); }
static int lg_on(void) { const char *e=getenv("DM_NVN_LEVEL_GROUP"); return sm_on() && !(e && !strcmp(e,"0")); }
static void slices_mrt(id<MTLLibrary> lib) {
    const uint8_t red[4]={255,0,0,255}, green[4]={0,255,0,255}, zero[4]={0,0,0,0};
    prog_t pg={0}; NvProg *p=make_program(lib,&pg,"two"); p->sh[1]->rf.color_mask=3;
    // Two 2D-array targets across six layers
    tex_t a=texture(NVN_TEXTURE_TARGET_2D_ARRAY,NVN_FORMAT_RGBA8,6), b=texture(NVN_TEXTURE_TARGET_2D_ARRAY,NVN_FORMAT_RGBA8,6);
    chain c={0}; bind(&c,&pg,3);
    for(int sl=0;sl<6;sl++) {
        p_set_rt r={.n=2}; r.color[0]=&a; r.color[1]=&b;
        for(int k=0;k<2;k++) { r.has_cview[k]=1; r.cview[k]=(view_t){.set_layers=1,.min_layer=(uint16_t)sl,.nlayers=1}; }
        emit(&c,OP_SET_RT,&r,sizeof r); triangle(&c);
    }
    execute(&c); wait_sm_amp();
    layers_zero(&a,1,6); layers_zero(&b,1,6);
    int want=mrt_on();
    c.n-=8; uint64_t before=g_sm_ncont, m0=g_sm_nmrt; execute(&c);
    CHECK("two 2D-array targets merge across six layers",g_sm_ncont-before==(uint64_t)(want?5:0) && g_sm_nmrt-m0==(uint64_t)want);
    CHECK("both 2D-array targets hold their own colour in all six layers",!check_solid(&a,0,0,5,red,0) && !check_solid(&b,0,0,5,green,0));

    // Two 3D targets across depth planes 2..5 (a first plane above 0: the depth plane offset and the array length)
    tex_t d0=texture(NVN_TEXTURE_TARGET_3D,NVN_FORMAT_RGBA8,6), d1=texture(NVN_TEXTURE_TARGET_3D,NVN_FORMAT_RGBA8,6);
    chain c3={0}; bind(&c3,&pg,3);
    for(int z=2;z<6;z++) {
        p_set_rt r={.n=2}; r.color[0]=&d0; r.color[1]=&d1;
        for(int k=0;k<2;k++) { r.has_cview[k]=1; r.cview[k]=(view_t){.set_layers=1,.set_target=1,.min_layer=(uint16_t)z,.nlayers=1,.target=NVN_TEXTURE_TARGET_3D}; }
        emit(&c3,OP_SET_RT,&r,sizeof r); triangle(&c3);
    }
    execute(&c3); wait_sm_amp();
    zero_3d(&d0,6); zero_3d(&d1,6);
    c3.n-=8; before=g_sm_ncont; execute(&c3);
    CHECK("two 3D targets merge across depth planes 2..5",g_sm_ncont-before==(uint64_t)(want?3:0));
    CHECK("3D planes 2..5 hold their colours and planes 0..1 stay untouched",
        !check_solid(&d0,0,2,5,red,1) && !check_solid(&d1,0,2,5,green,1) && !check_solid(&d0,0,0,1,zero,1) && !check_solid(&d1,0,0,1,zero,1));

    // Regression: unmerged draw (g_sm_pass=0, caching non-amplified cur_ps with g_pso_dirty=0) immediately followed by a slice-merged 3D pass
    // (g_sm_pass=1) using the SAME program and formats without rebinding (Xenoblade S2 pass 243 -> pass 244). Without cur_sm_pass in draw_(),
    // the slice-merged pass reused the maxVertexAmplificationCount=1 pipeline and every draw for planes 1..5 landed in plane 1, leaving planes 2..5 zero.
    zero_3d(&d0,6); zero_3d(&d1,6);
    {
        chain c_tr={0}; bind(&c_tr,&pg,3);
        // Slice 0 with a barrier after it so slice 0 runs unmerged (g_sm_pass=0), caching cur_ps (non-amplified) with g_pso_dirty=0
        p_set_rt r0={.n=2}; r0.color[0]=&d0; r0.color[1]=&d1;
        for(int k=0;k<2;k++) { r0.has_cview[k]=1; r0.cview[k]=(view_t){.set_layers=1,.set_target=1,.min_layer=0,.nlayers=1,.target=NVN_TEXTURE_TARGET_3D}; }
        emit(&c_tr,OP_SET_RT,&r0,sizeof r0); triangle(&c_tr);
        int32_t bar_bits=1; emit(&c_tr,OP_BARRIER,&bar_bits,sizeof bar_bits);
        // Slices 1..5 immediately after with NO program rebind (g_pso_dirty==0): must fetch the amplified pipeline (g_sm_pass=1)
        for(int z=1;z<6;z++) {
            p_set_rt r={.n=2}; r.color[0]=&d0; r.color[1]=&d1;
            for(int k=0;k<2;k++) { r.has_cview[k]=1; r.cview[k]=(view_t){.set_layers=1,.set_target=1,.min_layer=(uint16_t)z,.nlayers=1,.target=NVN_TEXTURE_TARGET_3D}; }
            emit(&c_tr,OP_SET_RT,&r,sizeof r); triangle(&c_tr);
        }
        before=g_sm_ncont; execute(&c_tr);
        CHECK("unmerged slice 0 -> slice-merged 3D planes 1..5 merges",g_sm_ncont-before==(uint64_t)(want?4:0));
        CHECK("unmerged slice 0 -> slice-merged 3D planes 1..5 writes all planes 0..5",
            !check_solid(&d0,0,0,5,red,1) && !check_solid(&d1,0,0,5,green,1));
    }

    // Targets that share storage do not merge
    void *mem=NULL; if(posix_memalign(&mem,getpagesize(),getpagesize())) abort();
    tex_t alias0=a, alias1=b; alias0.mem=mem; alias1.mem=(uint8_t *)mem+64; alias0.L.size=256; alias1.L.size=256;
    p_set_rt ra={.n=2}; ra.color[0]=&alias0; ra.color[1]=&alias1;
    ra.has_cview[0]=ra.has_cview[1]=1;
    ra.cview[0]=ra.cview[1]=(view_t){.set_layers=1,.min_layer=0,.nlayers=1};
    p_set_rt rb=ra; rb.cview[0].min_layer=rb.cview[1].min_layer=1;
    int sl=-1;
    CHECK("storage-aliasing targets refuse slice merge",!sm_rt_slice(&ra,&rb,&sl));
    free(mem);

    // Level sizes, not texture sizes: 16x16 level 1 matches 8x8 level 0; 16x16 level 0 does not
    tex_t big=texture(NVN_TEXTURE_TARGET_2D_ARRAY,NVN_FORMAT_RGBA8,6);
    big.d.width=16; big.d.height=16; big.d.levels=2; nvn_tex_layout(&big.d,&big.L);
    reset(); R.has_rt=1; R.rt.n=2; R.rt.color[0]=&big; R.rt.color[1]=&b;
    R.rt.has_cview[0]=R.rt.has_cview[1]=1;
    R.rt.cview[0]=(view_t){.set_levels=1,.set_layers=1,.base_level=0,.nlevels=1,.min_layer=0,.nlayers=1};
    R.rt.cview[1]=(view_t){.set_levels=1,.set_layers=1,.base_level=0,.nlevels=1,.min_layer=0,.nlayers=1};
    chain nxt={0}; p_set_rt r1=R.rt; r1.cview[0].min_layer=r1.cview[1].min_layer=1; emit(&nxt,OP_SET_RT,&r1,sizeof r1); triangle(&nxt); emit(&nxt,OP_END,NULL,0);
    g_exec_next=nxt.p; sm_plan(p);
    CHECK("mismatched level sizes refuse slice merge",!g_sm_plan.on);
    R.rt.cview[0].base_level=1; r1.cview[0].base_level=1;
    nxt.n=0; emit(&nxt,OP_SET_RT,&r1,sizeof r1); triangle(&nxt); emit(&nxt,OP_END,NULL,0);
    g_exec_next=nxt.p; sm_plan(p);
    CHECK("matching level sizes (16x16 level 1 and 8x8 level 0) plan slice merge",!want || g_sm_plan.on);
    g_exec_next=NULL; g_sm_plan.on=0;
}
static void emit_lv_seg(chain *c, const tex_t *t, int lv, int sl) {
    float sz=(float)(8>>lv);
    p_viewports vp={.first=0,.n=1,.v={{0,0,sz,sz}}}; emit(c,OP_VIEWPORTS,&vp,sizeof vp);
    p_set_rt r={.n=1}; r.color[0]=t; r.has_cview[0]=1;
    r.cview[0]=(view_t){.set_levels=1,.set_layers=1,.base_level=(uint8_t)lv,.nlevels=1,.min_layer=(uint16_t)sl,.nlayers=1};
    emit(c,OP_SET_RT,&r,sizeof r); triangle(c);
}
static void level_group(id<MTLLibrary> lib) {
    const uint8_t red[4]={255,0,0,255};
    tex_t t=texture_lv(NVN_TEXTURE_TARGET_2D_ARRAY,NVN_FORMAT_RGBA8,6,3);
    prog_t pg={0}; make_program(lib,&pg,"red");
    // Face by face, levels in the order 0, 2, 1: the last original segment is level 1 (not the highest), so the state after the run must be level 1's
    const int lorder[3]={0,2,1};
    chain c={0}; bind(&c,&pg,3);
    for(int sl=0;sl<6;sl++) for(int i=0;i<3;i++) emit_lv_seg(&c,&t,lorder[i],sl);
    execute(&c); wait_sm_amp();
    layers_zero(&t,3,6);
    int want=lg_on();
    c.n-=8; uint64_t r0=g_rg_runs, c0=g_sm_ncont; execute(&c);
    CHECK("face-by-face run of 3 levels regroups once and merges every level",g_rg_runs-r0==(uint64_t)want && g_sm_ncont-c0==(uint64_t)(want?15:0));
    CHECK("every pixel of all 3 levels and 6 layers is red",!check_solid(&t,0,0,5,red,0) && !check_solid(&t,1,0,5,red,0) && !check_solid(&t,2,0,5,red,0));
    CHECK("after the run, viewport and target are the last original segment's (level 1, layer 5)",
        S.vp[0][2]==4.0f && S.vp[0][3]==4.0f && R.rt.has_cview[0] && R.rt.cview[0].base_level==1 && R.rt.cview[0].min_layer==5);

    // The same op writing other slots in other segments (a uniform buffer in slot 0 or 1) does not regroup
    chain bad_slot={0}; bind(&bad_slot,&pg,3);
    for(int sl=0;sl<6;sl++) for(int lv=0;lv<3;lv++) {
        p_bind_buf u={.stage=1,.index=(lv&1),.addr=0,.size=0};
        emit(&bad_slot,OP_BIND_UBO,&u,sizeof u);
        emit_lv_seg(&bad_slot,&t,lv,sl);
    }
    r0=g_rg_runs; execute(&bad_slot);
    CHECK("uniform buffers bound to other slots across segments refuse level grouping",g_rg_runs==r0);

    // A bound texture sharing the target's storage refuses; one apart from it does not
    tex_t targ=texture_lv(NVN_TEXTURE_TARGET_2D_ARRAY,NVN_FORMAT_RGBA8,6,3);
    size_t pg_sz=(size_t)getpagesize(), msz=(targ.L.size+pg_sz-1)&~(pg_sz-1); if(msz<pg_sz) msz=pg_sz;
    void *m0=NULL, *m1=NULL;
    if(posix_memalign(&m0,pg_sz,msz) || posix_memalign(&m1,pg_sz,msz)) abort();
    memset(m0,0,msz); memset(m1,0,msz); mtl_pool_add(m0,msz); mtl_pool_add(m1,msz);
    targ.mem=m0;
    tex_t alias=texture(NVN_TEXTURE_TARGET_2D,NVN_FORMAT_RGBA8,1); alias.mem=(uint8_t *)m0+128; alias.L.size=256;
    tex_t disjoint=texture(NVN_TEXTURE_TARGET_2D,NVN_FORMAT_RGBA8,1); disjoint.mem=m1; disjoint.L.size=256;
    mtl_reg_tex(505,&alias,NULL); mtl_reg_tex(506,&disjoint,NULL);
    for(int use_alias=0;use_alias<2;use_alias++) {
        chain bt={0}; bind(&bt,&pg,3);
        p_bind_handles h={.stage=1,.first=0,.n=1,.h={use_alias?505u:506u}};
        for(int sl=0;sl<6;sl++) for(int lv=0;lv<3;lv++) {
            emit(&bt,OP_BIND_TEX,&h,sizeof h);
            emit_lv_seg(&bt,&targ,lv,sl);
        }
        execute(&bt); wait_sm_amp();   // the first run builds the pipeline (this target's level sizes)
        bt.n-=8; r0=g_rg_runs; execute(&bt);
        CHECK(use_alias?"a bound texture sharing the target's storage refuses level grouping":"a bound texture apart from the target allows level grouping",
            g_rg_runs-r0==(uint64_t)(!use_alias && want));
    }
    mtl_pool_del(m0); mtl_pool_del(m1); free(m0); free(m1);

    // 3D texture levels do not enter level grouping
    tex_t t3=texture_lv(NVN_TEXTURE_TARGET_3D,NVN_FORMAT_RGBA8,6,2);
    chain c3={0}; bind(&c3,&pg,3);
    for(int z=0;z<4;z++) for(int lv=0;lv<2;lv++) {
        p_set_rt r={.n=1}; r.color[0]=&t3; r.has_cview[0]=1;
        r.cview[0]=(view_t){.set_levels=1,.set_layers=1,.set_target=1,.base_level=(uint8_t)lv,.nlevels=1,.min_layer=(uint16_t)(z>>lv),.nlayers=1,.target=NVN_TEXTURE_TARGET_3D};
        emit(&c3,OP_SET_RT,&r,sizeof r); triangle(&c3);
    }
    r0=g_rg_runs; execute(&c3);
    CHECK("3D texture targets refuse level grouping",g_rg_runs==r0);
}
// Leading-target continuation (DM_NVN_RT_SUBSET, upstream dc9c2374b; adapted from upstream's t_rt_unbind leading_subset, which NX 18 does not have): two targets, then the
// first alone with the same (no) depth, then both again go on in one pass; a draw that writes or reads past the game's targets, or a smaller trailing target, ends it
static void leading_subset(id<MTLLibrary> lib) {
    const uint8_t red[4]={255,0,0,255}, green[4]={0,255,0,255};
    prog_t red_pg={0}, green_pg={0}, two_pg={0}, read_pg={0};
    make_program(lib,&red_pg,"red"); make_program(lib,&green_pg,"green");
    NvProg *two=make_program(lib,&two_pg,"two"); two->sh[1]->rf.color_mask=3;
    NvProg *rd=make_program(lib,&read_pg,"read_tex"); NvShader *fs=rd->sh[1];
    fs->fn=fn4_note(fs->fn,lib,@"read_tex",nil); fs->arg_len=[fs->fn newArgumentEncoderWithBufferIndex:0].encodedLength;
    fs->rf.nb=1; fs->rf.b[0]=(nvn_rbind){.kind=NVN_RB_TEX,.reg=0,.aid=0,.dtt=MTLTextureType2D};
    tex_t c0=texture(NVN_TEXTURE_TARGET_2D,NVN_FORMAT_RGBA8,1), c1=texture(NVN_TEXTURE_TARGET_2D,NVN_FORMAT_RGBA8,1), small=texture(NVN_TEXTURE_TARGET_2D,NVN_FORMAT_RGBA8,1);
    small.d.width=4; small.d.height=4; nvn_tex_layout(&small.d,&small.L);
    mtl_reg_tex(610,&c1,NULL);
    p_set_rt full={.n=2,.color={&c0,&c1}}, sub={.n=1,.color={&c0}}, shrunk={.n=2,.color={&c0,&small}};
    const char *e=getenv("DM_NVN_RT_SUBSET"); int cont=rtc_on() && !(e && !strcmp(e,"0"));
    #define RUN2(c) do { execute(&(c)); (c).n-=8; } while(0)   // the first run builds the pipelines
    {   // 1. both targets (red, green), the first alone (green), both again (red into c0 only): one pass, c1 keeps its green
        chain c={0};
        emit(&c,OP_SET_RT,&full,sizeof full); bind(&c,&two_pg,3); triangle(&c);
        emit(&c,OP_SET_RT,&sub,sizeof sub); bind(&c,&green_pg,3); triangle(&c);
        emit(&c,OP_SET_RT,&full,sizeof full); bind(&c,&red_pg,3); triangle(&c);
        RUN2(c); uint64_t before=g_stat_pass, n0=g_rt_sub_n; execute(&c);
        CHECK("leading targets and then all of them again go on in one pass",g_stat_pass-before==(cont?1u:3u) && g_rt_sub_n-n0==(uint64_t)cont);
        CHECK("the leading-target draw and the last draw leave c0 red",!check_solid(&c0,0,0,0,red,0));
        CHECK("the trailing target keeps the first draw's green",!check_solid(&c1,0,0,0,green,0));
    }
    {   // 2. a draw on the leading target whose fragment writes past it (two outputs) ends the pass, so c1 keeps its clear (red)
        chain c={0};
        emit(&c,OP_SET_RT,&full,sizeof full); bind(&c,&green_pg,3);
        p_clear_color clr={.index=1,.rgba={1,0,0,1},.mask=15}; emit(&c,OP_CLEAR_COLOR,&clr,sizeof clr); triangle(&c);
        emit(&c,OP_SET_RT,&sub,sizeof sub); bind(&c,&two_pg,3); triangle(&c);
        RUN2(c); uint64_t before=g_stat_pass; execute(&c);
        CHECK("a draw writing past the game's targets ends the pass",g_stat_pass-before==2u);
        CHECK("that draw still writes c0",!check_solid(&c0,0,0,0,red,0));
        CHECK("and does not write the trailing target",!check_solid(&c1,0,0,0,red,0));
    }
    {   // 3. a draw on the leading target that reads the trailing one ends the pass and reads what the pass stored
        p_bind_handles th={.stage=1,.first=0,.n=1,.h={610}};
        chain c={0};
        emit(&c,OP_SET_RT,&full,sizeof full); bind(&c,&two_pg,3); triangle(&c);   // c0 red, c1 green
        emit(&c,OP_SET_RT,&sub,sizeof sub); bind(&c,&read_pg,3); emit(&c,OP_BIND_TEX,&th,sizeof th); triangle(&c);
        RUN2(c); uint64_t before=g_stat_pass; execute(&c);
        CHECK("a draw reading a trailing target ends the pass",g_stat_pass-before==2u);
        CHECK("and reads the trailing target's stored pixels",!check_solid(&c0,0,0,0,green,0));
    }
    {   // 4. a trailing target smaller than the leading one: the pass's bounds are not the leading target's, so no continuation (c0 is not clipped to 4x4)
        chain c={0};
        p_clear_color clr0={.index=0,.rgba={0,0,0,1},.mask=15};
        emit(&c,OP_SET_RT,&sub,sizeof sub); emit(&c,OP_CLEAR_COLOR,&clr0,sizeof clr0);
        emit(&c,OP_SET_RT,&shrunk,sizeof shrunk); bind(&c,&two_pg,3); triangle(&c);
        emit(&c,OP_SET_RT,&sub,sizeof sub); bind(&c,&green_pg,3); triangle(&c);
        RUN2(c); uint64_t before=g_stat_pass; execute(&c);
        CHECK("a smaller trailing target refuses the leading-target continuation",g_stat_pass-before==2u);
        CHECK("the draw on the full-size leading target covers all 8x8 pixels",!check_solid(&c0,0,0,0,green,0));
    }
    {   // 5. a clear during the leading-target continuation, then all targets again: the clear lands on c0, c1 keeps its green
        chain c={0};
        p_clear_color clr0={.index=0,.rgba={0,1,0,1},.mask=15};
        emit(&c,OP_SET_RT,&full,sizeof full); bind(&c,&two_pg,3); triangle(&c);   // c0 red, c1 green
        emit(&c,OP_SET_RT,&sub,sizeof sub); emit(&c,OP_CLEAR_COLOR,&clr0,sizeof clr0);
        emit(&c,OP_SET_RT,&full,sizeof full);
        RUN2(c); execute(&c);
        CHECK("a clear during the continuation lands on c0",!check_solid(&c0,0,0,0,green,0));
        CHECK("and leaves the trailing target as it was",!check_solid(&c1,0,0,0,green,0));
    }
    #undef RUN2
}
static void merges(id<MTLLibrary> lib) {
    tex_t x=texture_lv(NVN_TEXTURE_TARGET_2D_ARRAY,NVN_FORMAT_RGBA8,6,2), y=texture_lv(NVN_TEXTURE_TARGET_2D_ARRAY,NVN_FORMAT_RGBA8,12,2);
    prog_t pg={0}; NvProg *p=make_program(lib,&pg,"six");
    p->sh[0]->fn=fn4_note(p->sh[0]->fn,lib,@"v",nil); p->sh[1]->fn=fn4_note(p->sh[1]->fn,lib,@"six",nil); p->sh[1]->rf.color_mask=0x3f;
    chain c={0}; bind(&c,&pg,3);
    const struct { const tex_t *t; int level, base; } order[6]={{&x,0,0},{&x,1,0},{&y,0,0},{&y,1,0},{&y,0,6},{&y,1,6}};
    for(int i=0;i<6;i++) { faces_target(&c,order[i].t,order[i].level,order[i].base); triangle(&c); }
    execute(&c);   // the pipelines, if this program's are not built yet
    for(int i=0;i<g_sm_amp_n;i++) for(int k=0;k<2000;k++) { os_unfair_lock_lock(&g_sm_amp_lock); int done=g_sm_amp[i].done; os_unfair_lock_unlock(&g_sm_amp_lock); if(done) break; usleep(1000); }
    const char *fs=getenv("DM_NVN_FACE_SPLIT"), *fm=getenv("DM_NVN_FACE_MERGE"); int split=!(fs && !strcmp(fs,"0")), on=split && !(fm && !strcmp(fm,"0"));
    layers_zero(&x,2,6); layers_zero(&y,2,12);
    c.n-=8; uint64_t p0=g_fsp_npass, m0=g_fsm_npass, d0=g_fsm_moved; execute(&c);
    CHECK("face-split draws of one level size into other textures and layers join the first one's pass",g_fsm_npass-m0==(uint64_t)(on?2:0) && g_fsm_moved-d0==(uint64_t)(on?4:0));
    CHECK("six face-split draws in two passes, passing over the other level's",g_fsp_npass-p0==(uint64_t)(split?(on?2:6):0));
    CHECK("every layer of both levels holds its own output",!layers_read(&x,0,0,NULL) && !layers_read(&x,1,0,NULL) && !layers_read(&y,0,0,NULL) && !layers_read(&y,0,6,NULL) && !layers_read(&y,1,0,NULL) && !layers_read(&y,1,6,NULL));
    CHECK("no moved draw is left for a later submission",g_fsm_ntaken==0);
}

static void merge_read_order(id<MTLLibrary> lib) {
    tex_t x=texture(NVN_TEXTURE_TARGET_2D,NVN_FORMAT_RGBA8,1);
    tex_t a=texture(NVN_TEXTURE_TARGET_2D_ARRAY,NVN_FORMAT_RGBA8,6);
    tex_t c=texture(NVN_TEXTURE_TARGET_2D_ARRAY,NVN_FORMAT_RGBA8,6);
    prog_t sample={0}, writer={0};
    NvProg *p=make_program(lib,&sample,"six_read");
    make_program(lib,&writer,"red");
    NvShader *fs=p->sh[1];
    p->sh[0]->fn=fn4_note(p->sh[0]->fn,lib,@"v",nil);
    fs->fn=fn4_note(fs->fn,lib,@"six_read",nil);
    fs->arg_len=[fs->fn newArgumentEncoderWithBufferIndex:0].encodedLength;
    fs->rf.color_mask=0x3f; fs->rf.nb=1;
    fs->rf.b[0]=(nvn_rbind){.kind=NVN_RB_TEX,.reg=0,.aid=0,.dtt=MTLTextureType2D};

    NVNtexturePool pools[2];
    CHECK("two descriptor pools initialize",h_nvnTexturePoolInitialize(&pools[0],NULL,0,256) && h_nvnTexturePoolInitialize(&pools[1],NULL,0,256));
    tex_t decoy=texture(NVN_TEXTURE_TARGET_2D,NVN_FORMAT_RGBA8,1);
    for(int i=0;i<2;i++) {
        p_set_pool pool={.pool=(dpool_t *)&pools[i]};
        mtl_reg_tex(nvn_dpool_base(pool.pool,1)+3,&x,NULL);
        if(i) mtl_reg_tex(3,&decoy,NULL);
        chain list={0}; emit(&list,OP_SET_TEX_POOL,&pool,sizeof pool);
        p_bind_handles h={.stage=1,.n=1,.h={(uint64_t)(nvn_dpool_base(pool.pool,1)+3)}};   // NX 18's records hold the bound pool's host IDs (format 1), not upstream's pool-relative handles
        emit(&list,OP_BIND_TEX,&h,sizeof h);
        bind(&list,&sample,3); faces_target(&list,&a,0,0); triangle(&list);
        bind(&list,&writer,3); rt(&list,&x,-1,NULL); triangle(&list);
        bind(&list,&sample,3); faces_target(&list,&c,0,0); triangle(&list);
        execute(&list);
        for(int j=0;j<g_sm_amp_n;j++) for(int k=0;k<2000;k++) {
            os_unfair_lock_lock(&g_sm_amp_lock); int done=g_sm_amp[j].done; os_unfair_lock_unlock(&g_sm_amp_lock);
            if(done) break;
            usleep(1000);
        }
        layers_zero(&x,1,1);
        list.n-=8;
        uint64_t before=g_fsm_moved;
        execute(&list);
        CHECK("a repeated read after a write cannot move into the first draw's pass",g_fsm_moved==before);
        const uint8_t black[]={0,0,0,0}, red[]={255,0,0,255};
        CHECK("the first draw reads before the write",!layers_read(&a,0,0,black));
        CHECK("the last draw reads after the write",!layers_read(&c,0,0,red));
    }
}

static void hoists(id<MTLLibrary> lib) {
    prog_t pg={0}, cp={.serial=910000}; make_program(lib,&pg,"red");
    NvProg *cs=[NvProg new]; cs->sh[5]=[NvShader new]; cs->sh[5]->stage=5;
    cs->sh[5]->rf.tg[0]=cs->sh[5]->rf.tg[1]=cs->sh[5]->rf.tg[2]=1;
    cs->sh[5]->fn=t4_fn(lib, @"compute_one");
    cs->sh[5]->arg_len=[cs->sh[5]->fn newArgumentEncoderWithBufferIndex:0].encodedLength;
    cs->sh[5]->rf.nb=1; cs->sh[5]->rf.b[0]=(nvn_rbind){.kind=NVN_RB_SBUFP,.rw=1,.reg=0,.aid=0};
    serial_put(cp.serial,cs);
    void *mem=NULL; if(posix_memalign(&mem,getpagesize(),getpagesize())) abort(); memset(mem,0,getpagesize()); mtl_pool_add(mem,getpagesize());
    tex_t t=texture(NVN_TEXTURE_TARGET_2D,NVN_FORMAT_RGBA8,1);
    for(int mode=0;mode<4;mode++) {
        chain c={0}; rt(&c,&t,-1,NULL);
        if(mode==3) { p_clear_color cc={.index=0,.mask=0xf,.rgba={0,0,1,1}}; emit(&c,OP_CLEAR_COLOR,&cc,sizeof cc); }
        bind(&c,&pg,3); bind(&c,&cp,32);
        p_bind_buf b={.stage=5,.index=0,.addr=(uint64_t)mem,.size=4}; emit(&c,OP_BIND_SSBO,&b,sizeof b);

        triangle(&c);
        if(mode==1) { uint32_t bits=~0u; emit(&c,OP_BARRIER,&bits,sizeof bits); }
        if(mode==2) { uint64_t rc[2]={NVN_COUNTER_TYPE_TIMESTAMP,(uint64_t)mem+256}; emit(&c,OP_REPORT_COUNTER,rc,sizeof rc); uint64_t rz=NVN_COUNTER_TYPE_TIMESTAMP; emit(&c,OP_RESET_COUNTER,&rz,sizeof rz); }
        p_dispatch d={.x=1,.y=1,.z=1}; emit(&c,OP_DISPATCH,&d,sizeof d); triangle(&c);
        *(uint32_t *)mem=0;
        uint64_t before=g_csh_moved, passes0=g_stat_pass; execute(&c);
        CHECK(mode==0?"independent dispatch hoisted once":mode==1?"independent dispatch hoisted across OP_BARRIER":mode==2?"independent dispatch hoisted across counter report/reset":"independent dispatch hoisted with pending color clear",g_csh_moved-before==cshoist_on());
        if(mode==3 && cshoist_on()) CHECK("pending color clear does not open a spurious clear-only pass",g_stat_pass-passes0==1);
        CHECK("compute writes expected shared memory",*(uint32_t *)mem==73);
    }
    {   // A counter report writing to the same address a dispatch writes prevents hoisting that dispatch
        chain c={0}; rt(&c,&t,-1,NULL); bind(&c,&pg,3); bind(&c,&cp,32);
        p_bind_buf b={.stage=5,.index=0,.addr=(uint64_t)mem,.size=4}; emit(&c,OP_BIND_SSBO,&b,sizeof b);
        triangle(&c);
        uint64_t rc[2]={NVN_COUNTER_TYPE_TIMESTAMP,(uint64_t)mem}; emit(&c,OP_REPORT_COUNTER,rc,sizeof rc);
        p_dispatch d={.x=1,.y=1,.z=1}; emit(&c,OP_DISPATCH,&d,sizeof d); triangle(&c);
        uint64_t before=g_csh_moved; execute(&c);
        CHECK("counter report overlapping dispatch write prevents hoist",g_csh_moved==before);
    }
    {   // Rasterized transform feedback draws write capture buffers: a compute dispatch reading a later capture across an ordering barrier must not hoist ahead of it (upstream 07046fe0f).
        prog_t tfpg={0}, copy_cp={.serial=910001}; NvProg *tfpr=make_program(lib,&tfpg,"red");
        tfpr->sh[0]->tf_fn=t4_fn(lib,@"v_tf"); tfpr->sh[0]->tf_stride[0]=4;
        NvProg *ccs=[NvProg new]; ccs->sh[5]=[NvShader new]; ccs->sh[5]->stage=5;
        ccs->sh[5]->rf.tg[0]=ccs->sh[5]->rf.tg[1]=ccs->sh[5]->rf.tg[2]=1;
        ccs->sh[5]->fn=t4_fn(lib,@"compute_copy");
        ccs->sh[5]->arg_len=[ccs->sh[5]->fn newArgumentEncoderWithBufferIndex:0].encodedLength;
        ccs->sh[5]->rf.nb=2;
        ccs->sh[5]->rf.b[0]=(nvn_rbind){.kind=NVN_RB_SBUFP,.reg=0,.aid=0};
        ccs->sh[5]->rf.b[1]=(nvn_rbind){.kind=NVN_RB_SBUFP,.rw=1,.reg=1,.aid=1};
        serial_put(copy_cp.serial,ccs);
        uint32_t *tf_cap=(uint32_t *)((uint8_t *)mem+512), *tf_out=(uint32_t *)((uint8_t *)mem+640);
        memset(tf_cap,0,64); *tf_out=0;
        chain c={0}; rt(&c,&t,-1,NULL); bind(&c,&tfpg,3); bind(&c,&copy_cp,32);
        p_bind_buf s0={.stage=5,.index=0,.addr=(uint64_t)(tf_cap+3),.size=4}, s1={.stage=5,.index=1,.addr=(uint64_t)tf_out,.size=4};
        emit(&c,OP_BIND_SSBO,&s0,sizeof s0); emit(&c,OP_BIND_SSBO,&s1,sizeof s1);
        p_tf_bind tb={.index=0,.addr=(uint64_t)tf_cap,.size=64}; emit(&c,OP_TF_BIND,&tb,sizeof tb);
        p_tf_state begin={.what=0}, end={.what=1}; emit(&c,OP_TF_STATE,&begin,sizeof begin);
        triangle(&c); triangle(&c);
        uint32_t bits=NVN_BARRIER_ORDER_PRIMITIVES_BIT|NVN_BARRIER_INVALIDATE_SHADER_BIT; emit(&c,OP_BARRIER,&bits,sizeof bits);
        p_dispatch d={.x=1,.y=1,.z=1}; emit(&c,OP_DISPATCH,&d,sizeof d);
        emit(&c,OP_TF_STATE,&end,sizeof end);
        uint64_t before=g_csh_moved; execute(&c);
        CHECK("rasterized transform feedback prevents compute hoist",g_csh_moved==before);
        CHECK("compute dispatch reads second transform feedback capture",*tf_out==73);
    }
    // Drive the production scanner with stencil writes and a stencil-only read.
    tex_t ds=texture(NVN_TEXTURE_TARGET_2D,NVN_FORMAT_DEPTH32F_STENCIL8,1);
    view_t view={.set_dsmode=1,.dsmode=NVN_TEXTURE_DEPTH_STENCIL_MODE_STENCIL}; mtl_reg_tex(502,&ds,&view);
    cs->sh[5]->rf.nb=2; cs->sh[5]->rf.b[1]=(nvn_rbind){.kind=NVN_RB_TEX,.reg=0,.aid=1};
    reset(); R.has_rt=1; R.rt.n=1; R.rt.color[0]=&t; R.rt.depth=&ds;
    S.cprog=&cp; S.tex[5][0]=502; S.ssbo[5][0]=(typeof(S.ssbo[5][0])){.addr=(uint64_t)mem,.size=4};
    S.ds.dw=0; S.ds.st=1; S.ds.zpass_f=NVN_STENCIL_OP_REPLACE; S.st_wmask[0]=255;
    chain next={0}; p_dispatch d={.x=1,.y=1,.z=1}; emit(&next,OP_DISPATCH,&d,sizeof d); emit(&next,OP_END,NULL,0);
    p_draw dw={.prim=NVN_DRAW_PRIMITIVE_TRIANGLES,.count=3};
    uint64_t before=g_csh_moved, h0=g_args_hgen[0], h1=g_args_hgen[1]; mtl_sub_begin(); g_exec_next=next.p; cs_hoist_try(prog_get(&pg),&dw,NULL); mtl_sub_commit(); mtl_drain();
    CHECK("stencil read stays after stencil-writing draw",g_csh_moved==before);
    CHECK("non-hoisting scan preserves graphics argument generations (no AW_RESTORE flush)",g_args_hgen[0]==h0 && g_args_hgen[1]==h1);
    S.ds.dw=0; S.ds.st=0; R.clear_d=1; before=g_csh_moved; mtl_sub_begin(); g_exec_next=next.p; cs_hoist_try(prog_get(&pg),&dw,NULL); mtl_sub_commit(); mtl_drain();
    CHECK("depth/stencil read stays after pending depth clear",g_csh_moved==before);
    R.clear_d=0;
    g_exec_next=NULL;
    reset(); csh_rng ranges[CSH_RN]; int nr=0;
    p_draw_idx indirect={.prim=NVN_DRAW_PRIMITIVE_TRIANGLES,.ibuf=(uint64_t)mem,.ind=(uint64_t)mem+512};
    CHECK("unknown indirect index range prevents hoist",!csh_draw_reads(prog_get(&pg),NULL,&indirect,ranges,&nr));
    S.tf_on=1; nr=0;
    CHECK("active transform feedback prevents hoist",!csh_draw_reads(prog_get(&pg),&dw,NULL,ranges,&nr));
    S.tf_on=0;
    tex_t linear=t; linear.mem=mem; linear.d.flags=NVN_TEXTURE_FLAGS_LINEAR; linear.d.target=NVN_TEXTURE_TARGET_2D; linear.L.size=256;
    mtl_reg_tex(503,&linear,NULL); S.tex[1][0]=503;
    NvProg *drawpr=prog_get(&pg); drawpr->sh[1]->rf.nb=1; drawpr->sh[1]->rf.b[0]=(nvn_rbind){.kind=NVN_RB_TEX,.reg=0};
    nr=0; int known=csh_draw_reads(drawpr,&dw,NULL,ranges,&nr);
    csh_rng write={(uint64_t)mem+128,(uint64_t)mem+132};
    CHECK("sampled linear storage conflicts with compute write",!known || csh_hit(ranges,nr,&write,1));
    drawpr->sh[1]->rf.b[0].kind=NVN_RB_TEXU; nr=0;
    CHECK("unresolved draw texture storage prevents hoist",!csh_draw_reads(drawpr,&dw,NULL,ranges,&nr));
    R.has_rt=1; R.rt.n=1; R.rt.color[0]=&linear;
    cs->sh[5]->rf.nb=1; cs->sh[5]->rf.b[0]=(nvn_rbind){.kind=NVN_RB_UBOP,.reg=0};
    S.ubo[5][0]=(p_bind_buf){.addr=(uint64_t)mem,.size=4}; nr=0; int depth=0;
    CHECK("compute uniform read cannot precede aliased attachment write",!csh_cs(cs->sh[5],&d,ranges,&nr,&depth));
    cs->sh[5]->rf.b[0].kind=NVN_RB_SBUFP;
    S.ssbo[5][0]=S.ubo[5][0]; nr=0;
    CHECK("compute storage access cannot precede aliased attachment write",!csh_cs(cs->sh[5],&d,ranges,&nr,&depth));
    tex_t overlapping=linear; overlapping.serial++; overlapping.mem=(uint8_t *)mem+64; overlapping.L.size=128;
    mtl_reg_tex(504,&overlapping,NULL); S.tex[5][0]=504;
    cs->sh[5]->rf.b[0].kind=NVN_RB_TEX; nr=0;
    CHECK("offset compute texture read cannot precede overlapping target",!csh_cs(cs->sh[5],&d,ranges,&nr,&depth));
    S.tex[1][0]=504; drawpr->sh[1]->rf.b[0].kind=NVN_RB_TEX;
    CHECK("offset sampled storage splits merged pass",draw_samples_rt(drawpr));
    mtl_pool_del(mem); free(mem);
}
static void wait_budgets(void) {
    id<MTLSharedEvent> saved_event = g_ev;
    uint64_t saved_done = g_done, saved_fence = g_fence;
    post_rec saved_post = g_postr[1];
    uint64_t saved_n[WS_N], saved_blk[WS_N], saved_ns[WS_N];
    for (int i = 0; i < WS_N; i++) { saved_n[i] = g_ws_n[i]; saved_blk[i] = g_ws_blk[i]; saved_ns[i] = g_ws_ns[i]; }
    unsigned char saved_fend[sizeof g_fend]; memcpy(saved_fend, g_fend, sizeof g_fend);
    uint64_t saved_wake_n = g_ws_wake_n, saved_wake_ns = g_ws_wake_ns, saved_fb_ns = g_ws_fb_ns;
    int fast = fast_wake();
    g_ev = (id<MTLSharedEvent>)[WaitBudgetEvent new]; g_done = 0; g_fence = 1;
    test_budget_active = 1;
    const uint64_t hour = 3600000000000ull;
    const struct {
        const char *name;
        uint64_t timeout, elapsed, event_ms, remaining;
        int fallback;
    } cases[] = {
        {"20 ms exhausted", 20000000, 20000000, 20, 0, 0},
        {"20.5 ms retains 500 us", 20500000, 20000000, 20, 500000, 1},
        {"early event failure retains full budget", 20000000, 0, 20, 20000000, 1},
        {"event overshoots deadline", 20000000, 21000000, 20, 0, 0},
        {"zero timeout", 0, 0, 0, 0, 0},
        {"sub-ms timeout", 999999, 0, 0, 0, 0},
        {"one ms exhausted", 1000000, 1000000, 1, 0, 0},
        {"infinite sentinel keeps one hour per stage", UINT64_MAX, hour, 3600000, hour, 1},
        {"finite hour plus 20 ms retains 20 ms", hour + 20000000, hour, 3600000, 20000000, 1},
        {"finite two hours keeps fallback hour clamp", 2 * hour + 20000000, hour, 3600000, hour, 1},
    };
    int sites[] = {WS_SYNC, WS_SYNC_NEWEST, WS_ACQ};
    for (unsigned si = 0; si < sizeof sites / sizeof *sites; si++) {
        for (unsigned i = 0; i < sizeof cases / sizeof *cases; i++) {
            const typeof(*cases) *c = &cases[i];
            ((WaitBudgetEvent *)g_ev).signaledValue = 0;
            test_budget = (typeof(test_budget)){.now = 1999750000, .event_elapsed = c->elapsed, .event_total_ms = c->event_ms};
            printf("budget: %s, site=%d, fast=%d, ledger=%d\n", c->name, sites[si], fast, ws_on());
            CHECK("incomplete fence returns false", !mtl_wait_at(1, c->timeout, sites[si]));
            int slices = c->event_ms ? (int)((c->event_ms + 9999) / 10000) : 1;   // the fast wake's 10 s slices
            CHECK("event receives truncated and clamped milliseconds, in 10 s slices", test_budget.event_calls == (fast ? slices : 0)
                && (!fast || (test_budget.event_ms == c->event_ms && test_budget.event_fence == 1)));
            CHECK("only the virtual event advances time", test_budget.now == 1999750000 + (fast ? c->elapsed : 0));
            int fallback = fast ? c->fallback : 1;
            uint64_t remaining = fast ? c->remaining : (c->timeout > hour ? hour : c->timeout);
            // A wait whose limit is past the 10 s mark reports a hang there, once (mtl_wait_at's wait_fence_say, "[RED] the host has waited 10 s"): the fast wake after its first
            // 10 s slice; otherwise the feedback wait first waits to the mark, then on to its deadline
            int fast_said = fast && c->event_ms > 10000;
            int hang_mark = fallback && !fast_said && c->timeout > 10000000000ull;
            CHECK("feedback wait count", test_budget.cond_calls == fallback + hang_mark);
            CHECK("a wait past the mark reports a hang at 10 s first", !hang_mark || test_budget.cond_first == 10000000000ll);
            CHECK("feedback absolute deadline has only remaining budget", !fallback
                || test_budget.cond_remaining == (int64_t)remaining);
        }
    }
    test_budget = (typeof(test_budget)){.now = 1999750000}; g_done = 1;
    CHECK("completed fence returns immediately", mtl_wait_at(1, 20000000, WS_ACQ));
    CHECK("completed fence skips both waits", !test_budget.event_calls && !test_budget.cond_calls
        && test_budget.now == 1999750000);
    g_done = 0;
    CHECK("public zero-time poll returns false", !mtl_wait(1, 0));
    CHECK("public zero-time poll skips event and has zero deadline", !test_budget.event_calls
        && test_budget.cond_calls == 1 && test_budget.cond_remaining == 0);
    if (fast) {
        volatile uint32_t event = 0;
        g_postr[1] = (post_rec){.fence = 1, .n = 1, .ops = calloc(1, sizeof(post_op))};
        g_postr[1].ops[0] = (post_op){.kind = 1, .val = &event, .v = 47};
        ((WaitBudgetEvent *)g_ev).signaledValue = 0;
        test_budget = (typeof(test_budget)){.now = 1999750000, .event_elapsed = 7000000, .event_success = 1};
        CHECK("signaled event succeeds through real post_early", mtl_wait_at(1, 20000000, WS_ACQ));
        CHECK("CPU event is visible before successful return", event == 47 && g_done == 1
            && g_postr[1].claimed && !g_postr[1].ops);
        CHECK("successful early wait skips feedback wait", test_budget.event_calls == 1 && !test_budget.cond_calls);
    }
    test_budget_active = 0; memset(&test_budget, 0, sizeof test_budget);
    g_ev = saved_event; g_done = saved_done; g_fence = saved_fence; g_postr[1] = saved_post;
    for (int i = 0; i < WS_N; i++) { g_ws_n[i] = saved_n[i]; g_ws_blk[i] = saved_blk[i]; g_ws_ns[i] = saved_ns[i]; }
    memcpy(g_fend, saved_fend, sizeof g_fend);
    g_ws_wake_n = saved_wake_n; g_ws_wake_ns = saved_wake_ns; g_ws_fb_ns = saved_fb_ns;
}
static dispatch_semaphore_t waiter_started, waiter_done;
static void *early_waiter(void *arg) {
    dispatch_semaphore_signal(waiter_started); post_early((uintptr_t)arg); dispatch_semaphore_signal(waiter_done); return NULL;
}
static void posts(void) {
    // Pause the real completion owner between claim and its first event write.
    uint64_t f=g_fence+1; post_rec *r=&g_postr[f%POST_RING]; volatile uint32_t event=0;
    r->ops=calloc(1,sizeof *r->ops); r->ops[0]=(post_op){.kind=1,.val=&event,.v=47}; r->n=1; r->fence=f; r->claimed=0;
    CHECK("completion owner claimed",post_claim(r,f));
    waiter_started=dispatch_semaphore_create(0); waiter_done=dispatch_semaphore_create(0);
    pthread_t th; pthread_create(&th,NULL,early_waiter,(void *)(uintptr_t)f);
    dispatch_semaphore_wait(waiter_started,DISPATCH_TIME_FOREVER);
    int returned=dispatch_semaphore_wait(waiter_done,dispatch_time(DISPATCH_TIME_NOW,50000000))==0;
    CHECK("competing waiter waits for CPU effects",!returned);
    CHECK("fence remains incomplete while owner is paused",g_done<f);
    post_run(r,0,0); if(!returned) dispatch_semaphore_wait(waiter_done,DISPATCH_TIME_FOREVER); pthread_join(th,NULL);
    CHECK("event visible before successful wait",event==47 && g_done>=f);
    // A late callback must not touch the new generation of its old ring slot.
    r->fence=f+POST_RING; r->claimed=0; r->n=1;
    r->ops=calloc(1,sizeof *r->ops); r->ops[0]=(post_op){.kind=1,.val=&event,.mode=1,.v=3};
    int stale=post_claim(r,f);
    CHECK("old fence cannot claim recycled slot",!stale);
    if(stale) post_run(r,0,0);
    post_complete(f,0,0);
    CHECK("old callback leaves future event untouched",event==47);
    free(r->ops); r->ops=NULL; r->n=0; r->claimed=1;

    post_rec *a=&g_postr[(f+1)%POST_RING], *b=&g_postr[(f+2)%POST_RING];
    *a=(post_rec){.fence=f+1,.n=1,.ops=calloc(1,sizeof(post_op))};
    *b=(post_rec){.fence=f+2,.n=1,.ops=calloc(1,sizeof(post_op))};
    a->ops[0]=(post_op){.kind=1,.val=&event,.v=10};
    b->ops[0]=(post_op){.kind=1,.val=&event,.mode=1,.v=5};
    post_complete(f+2,0,0);
    CHECK("later completion applies earlier events in order",event==15 && g_done==f+2);
    post_complete(f+1,0,0); post_complete(f+2,0,0);
    CHECK("callbacks never repeat an event",event==15);
}
int main(int argc, char **argv) { @autoreleasepool {
    if(argc==2 && !strcmp(argv[1],"--cpu")) {
        alarm(10); setbuf(stdout,NULL); wait_budgets(); posts();
        printf("CPU completion: %d checks, %d failed\n",checks,failed); return failed!=0;
    }
    alarm(30); setbuf(stdout,NULL); mtl_init();
    NSError *error=nil;
    id<MTLLibrary> lib=t4_lib(@"#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex float4 v(uint i [[vertex_id]]) { float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)}; return float4(p[i],0,1); }\n"
        "fragment float4 red() { return float4(1,0,0,1); }\n"
        "fragment float4 green() { return float4(0,1,0,1); }\n"
        "struct RA { texture2d<float,access::read> source [[id(0)]]; };\n"
        "fragment float4 read_tex(float4 p [[position]], constant RA &a [[buffer(0)]]) { return a.source.read(uint2(p.xy)); }\n"
        "struct Two { float4 c0 [[color(0)]]; float4 c1 [[color(1)]]; };\n"
        "fragment Two two() { return {float4(1,0,0,1),float4(0,1,0,1)}; }\n"
        "struct Six { float4 c0 [[color(0)]]; float4 c1 [[color(1)]]; float4 c2 [[color(2)]]; float4 c3 [[color(3)]]; float4 c4 [[color(4)]]; float4 c5 [[color(5)]]; };\n"
        "fragment Six six() { Six o; o.c0=float4(0,1,1,1); o.c1=float4(0.2,0.8,1,1); o.c2=float4(0.4,0.6,1,1); o.c3=float4(0.6,0.4,1,1); o.c4=float4(0.8,0.2,1,1); o.c5=float4(1,0,1,1); return o; }\n"
        "struct ReadArgs { texture2d<float> t [[id(0)]]; };\n"
        "fragment Six six_read(constant ReadArgs &a [[buffer(0)]]) { float4 c=a.t.read(uint2(0)); return {c,c,c,c,c,c}; }\n"
        "struct Args { device uint *p [[id(0)]]; };\n"
        "kernel void compute_one(constant Args &a [[buffer(0)]]) { *a.p=73; }\n"
        "struct TfCap { uint4 offset, args; device const uint *order; uint first, count, base_instance, pad; ulong reserved; };\n"
        "vertex void v_tf(uint i [[vertex_id]], constant TfCap &c [[buffer(14)]], device uint *dst [[buffer(8)]]) { uint l=i-c.first; if(l<c.args.x) dst[c.offset.x/4+l]=73; }\n"
        "struct CopyArgs { device const uint *src [[id(0)]]; device uint *dst [[id(1)]]; };\n"
        "kernel void compute_copy(constant CopyArgs &a [[buffer(0)]]) { *a.dst=*a.src; }\n", nil, &error);
    if(!lib) { fprintf(stderr,"%s\n",error.localizedDescription.UTF8String); return 2; }
    slices(lib); slices_mrt(lib); level_group(lib); leading_subset(lib); faces(lib); merges(lib); merge_read_order(lib); hoists(lib); posts();
    printf("performance ordering: %d checks, %d failed\n",checks,failed); return failed!=0;
} }
