// Wave 39 Track 2: Metal 4 Render-Target/Clear Format-View Caching (vc_put_ok + pfv_cached_view)
// and Non-Thrashing 2-Way img_fit + Dedicated tex_float_fit.
// Build & run (macOS 26+/27+, MTL_DEBUG_LAYER=1):
//   clang -O2 -g -Wall -Wextra -fobjc-arc -o t_w39_metal4_rt_clear_and_fit_views t_w39_metal4_rt_clear_and_fit_views.m -framework Metal -framework Foundation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <math.h>
#include <os/lock.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks = 0, g_fails = 0;
#define CHECK(cond, ...) do { \
    g_checks++; \
    if (!(cond)) { \
        g_fails++; \
        fprintf(stderr, "FAIL (line %d): ", __LINE__); \
        fprintf(stderr, __VA_ARGS__); \
        fputc('\n', stderr); \
    } \
} while (0)

// =============================================================================
// Mirror of nvn_mtl.m deferred release queue (defer_obj_unref / fence drain)
// =============================================================================
typedef struct {
    CFTypeRef obj;
    uint64_t fence;
} defer_ent_t;

static defer_ent_t *g_defer = NULL;
static size_t g_defer_n = 0, g_defer_cap = 0;
static uint64_t g_cur_fence = 1;
static uint64_t g_defer_enqueues = 0;
static uint64_t g_defer_drained = 0;

static void defer_obj_unref(id obj) {
    if (!obj) return;
    if (g_defer_n == g_defer_cap) {
        g_defer_cap = g_defer_cap ? g_defer_cap * 2 : 64;
        g_defer = (defer_ent_t *)realloc(g_defer, g_defer_cap * sizeof *g_defer);
        if (!g_defer) abort();
    }
    g_defer[g_defer_n].obj = CFBridgingRetain(obj);
    g_defer[g_defer_n].fence = g_cur_fence;
    g_defer_n++;
    g_defer_enqueues++;
}

static void defer_drain(uint64_t done_fence) {
    size_t keep = 0;
    for (size_t i = 0; i < g_defer_n; i++) {
        if (g_defer[i].fence <= done_fence) {
            CFRelease(g_defer[i].obj);
            g_defer_drained++;
        } else {
            g_defer[keep++] = g_defer[i];
        }
    }
    g_defer_n = keep;
}

// =============================================================================
// Mirror of nvn_mtl.m g_vc + vc_put_ok + pfv_cached_view
// =============================================================================
static NSUInteger mtl_view_slices(id<MTLTexture> t) {
    switch (t.textureType) {
        case MTLTextureType1DArray:
        case MTLTextureType2DArray:
        case MTLTextureType2DMultisampleArray:
            return t.arrayLength;
        case MTLTextureTypeCube:
            return 6;
        case MTLTextureTypeCubeArray:
            return t.arrayLength * 6;
        default:
            return 1;
    }
}

static int mtl_swz_is_ident(MTLTextureSwizzleChannels sw) {
    return sw.red == MTLTextureSwizzleRed &&
           sw.green == MTLTextureSwizzleGreen &&
           sw.blue == MTLTextureSwizzleBlue &&
           sw.alpha == MTLTextureSwizzleAlpha;
}

static int mtl_view_range_ok(id<MTLTexture> b, NSRange lv, NSRange sl) {
    if (!b) return 0;
    NSUInteger ns = mtl_view_slices(b);
    return lv.length && sl.length &&
           lv.location < b.mipmapLevelCount && lv.length <= b.mipmapLevelCount - lv.location &&
           sl.location < ns && sl.length <= ns - sl.location;
}

static id<MTLTexture> mtl_view(id<MTLTexture> b, MTLPixelFormat pf, MTLTextureType tt, NSRange lv, NSRange sl) {
    return mtl_view_range_ok(b, lv, sl) ? [b newTextureViewWithPixelFormat:pf textureType:tt levels:lv slices:sl] : nil;
}

static id<MTLTexture> mtl_view_sw(id<MTLTexture> b, MTLPixelFormat pf, MTLTextureType tt, NSRange lv, NSRange sl, MTLTextureSwizzleChannels sw) {
    return mtl_view_range_ok(b, lv, sl) ? [b newTextureViewWithPixelFormat:pf textureType:tt levels:lv slices:sl swizzle:sw] : nil;
}

typedef struct { uint64_t serial; const void *pool; } tex_stub_t;
typedef struct { uint32_t pf, l0, nl, s0, ns; uint8_t tt, sw[4], pad[3]; } vc_key;

enum { VC_WAYS = 8, VC_WAYS_MAX = 64, VC_SLOTS = 64 };
typedef struct {
    uint64_t ser;
    const void *pool;
    int live;
    unsigned n, cap, next;
    vc_key *k;
    void **view;
    vc_key k0[VC_WAYS];
    void *v0[VC_WAYS];
} vc_set;

static os_unfair_lock g_rmu = OS_UNFAIR_LOCK_INIT;
static vc_set *g_vc_sets[VC_SLOTS];
static uint64_t g_live_sers[VC_SLOTS];
static int g_nlive_sers = 0;
static uint64_t g_vc_hit = 0, g_vc_new = 0, g_vc_evicted = 0;
static uint64_t g_pfv_allocs = 0;

static void vc_mark_live(uint64_t ser) {
    for (int i = 0; i < g_nlive_sers; i++) if (g_live_sers[i] == ser) return;
    if (g_nlive_sers < VC_SLOTS) g_live_sers[g_nlive_sers++] = ser;
}

static void vc_unmark_live(uint64_t ser) {
    for (int i = 0; i < g_nlive_sers; i++) {
        if (g_live_sers[i] == ser) {
            g_live_sers[i] = g_live_sers[--g_nlive_sers];
            return;
        }
    }
}

static int vc_is_live(uint64_t ser) {
    for (int i = 0; i < g_nlive_sers; i++) if (g_live_sers[i] == ser) return 1;
    return 0;
}

static vc_set *vc_find(uint64_t ser) {
    for (int i = 0; i < VC_SLOTS; i++) if (g_vc_sets[i] && g_vc_sets[i]->ser == ser) return g_vc_sets[i];
    return NULL;
}

static void vc_set_free(vc_set *s) {
    if (!s) return;
    for (unsigned i = 0; i < s->n; i++) {
        if (s->view[i]) {
            defer_obj_unref((__bridge id)s->view[i]);
            CFRelease(s->view[i]);
        }
    }
    if (s->k != s->k0) free(s->k);
    if (s->view != s->v0) free(s->view);
    free(s);
}

static void vc_drop(uint64_t ser) {
    os_unfair_lock_lock(&g_rmu);
    for (int i = 0; i < VC_SLOTS; i++) {
        if (g_vc_sets[i] && g_vc_sets[i]->ser == ser) {
            vc_set *s = g_vc_sets[i];
            g_vc_sets[i] = NULL;
            vc_set_free(s);
            break;
        }
    }
    os_unfair_lock_unlock(&g_rmu);
}

static void vc_reset_all(void) {
    os_unfair_lock_lock(&g_rmu);
    for (int i = 0; i < VC_SLOTS; i++) {
        if (g_vc_sets[i]) { vc_set_free(g_vc_sets[i]); g_vc_sets[i] = NULL; }
    }
    g_nlive_sers = 0;
    g_vc_hit = g_vc_new = g_vc_evicted = 0;
    g_pfv_allocs = 0;
    os_unfair_lock_unlock(&g_rmu);
}

static id<MTLTexture> vc_get(uint64_t ser, const vc_key *k, id<MTLTexture> base) {
    vc_set *s = vc_find(ser);
    if (!s) return nil;
    for (unsigned i = 0; i < s->n; i++) {
        if (s->view[i] && !memcmp(&s->k[i], k, sizeof *k)) {
            id<MTLTexture> v = (__bridge id<MTLTexture>)s->view[i];
            if (v.parentTexture == base) { g_vc_hit++; return v; }
            defer_obj_unref(v);
            CFRelease(s->view[i]);
            s->view[i] = NULL;
            return nil;
        }
    }
    return nil;
}

static vc_set *vc_set_for(uint64_t ser, const void *pool) {
    if (!vc_is_live(ser)) return NULL;
    vc_set *s = vc_find(ser);
    if (!s) {
        int slot = -1;
        for (int i = 0; i < VC_SLOTS; i++) if (!g_vc_sets[i]) { slot = i; break; }
        if (slot < 0) return NULL;
        s = (vc_set *)calloc(1, sizeof *s);
        if (!s) return NULL;
        s->ser = ser;
        s->pool = pool;
        s->live = 1;
        s->k = s->k0;
        s->view = s->v0;
        s->cap = VC_WAYS;
        s->n = 0;
        g_vc_sets[slot] = s;
    }
    return s;
}

static int vc_put_ok(uint64_t ser, const void *pool, const vc_key *k, id<MTLTexture> v) {
    vc_set *s = vc_set_for(ser, pool);
    if (!s) return 0;
    unsigned i = s->n;
    for (unsigned j = 0; j < s->n; j++) if (!s->view[j]) { i = j; break; }
    if (i == s->n && s->n < s->cap) s->n++;
    else if (i == s->n && s->cap < VC_WAYS_MAX) {
        unsigned nc = s->cap * 2 < VC_WAYS_MAX ? s->cap * 2 : VC_WAYS_MAX;
        vc_key *nk = (vc_key *)malloc(nc * sizeof *nk);
        void **nv = (void **)malloc(nc * sizeof *nv);
        if (nk && nv) {
            memcpy(nk, s->k, s->n * sizeof *nk);
            memcpy(nv, s->view, s->n * sizeof *nv);
            if (s->k != s->k0) free(s->k);
            if (s->view != s->v0) free(s->view);
            s->k = nk; s->view = nv; s->cap = nc; s->n++;
        } else {
            free(nk); free(nv);
            i = s->next++ % s->n;
        }
    } else if (i == s->n) {
        i = s->next++ % s->n;
    }
    if (s->view[i]) { defer_obj_unref((__bridge id)s->view[i]); CFRelease(s->view[i]); g_vc_evicted++; }
    s->k[i] = *k;
    s->view[i] = (void *)CFBridgingRetain(v);
    g_vc_new++;
    return 1;
}

static id<MTLTexture> pfv_cached_view(const tex_stub_t *tex, id<MTLTexture> base, MTLPixelFormat pf) {
    if (!base) return nil;
    id<MTLTexture> root = base;
    NSUInteger rl = 0, rs = 0;
    while (root.parentTexture) {
        rl += root.parentRelativeLevel;
        rs += root.parentRelativeSlice;
        root = root.parentTexture;
    }
    NSUInteger nl = base.mipmapLevelCount;
    NSUInteger ns = mtl_view_slices(base);
    MTLTextureType tt = base.textureType;
    MTLTextureSwizzleChannels bsw = base.swizzle;
    vc_key k;
    memset(&k, 0, sizeof k);
    k.pf = (uint32_t)pf;
    k.tt = (uint8_t)tt;
    k.l0 = (uint32_t)rl;
    k.nl = (uint32_t)nl;
    k.s0 = (uint32_t)rs;
    k.ns = (uint32_t)ns;
    k.sw[0] = (uint8_t)bsw.red;
    k.sw[1] = (uint8_t)bsw.green;
    k.sw[2] = (uint8_t)bsw.blue;
    k.sw[3] = (uint8_t)bsw.alpha;
    if (tex && tex->serial) {
        os_unfair_lock_lock(&g_rmu);
        id<MTLTexture> hit = vc_get(tex->serial, &k, root);
        os_unfair_lock_unlock(&g_rmu);
        if (hit) return hit;
    }
    g_pfv_allocs++;
    id<MTLTexture> vw = (root == base && mtl_swz_is_ident(bsw))
        ? [root newTextureViewWithPixelFormat:pf]
        : mtl_view_sw(root, pf, tt, NSMakeRange(rl, nl), NSMakeRange(rs, ns), bsw);
    if (!vw) return nil;
    int cached = 0;
    if (tex && tex->serial) {
        os_unfair_lock_lock(&g_rmu);
        id<MTLTexture> race = vc_get(tex->serial, &k, root);
        if (race) { os_unfair_lock_unlock(&g_rmu); return race; }
        cached = vc_put_ok(tex->serial, tex->pool, &k, vw);
        os_unfair_lock_unlock(&g_rmu);
    }
    if (!cached) defer_obj_unref(vw);
    return vw;
}

// =============================================================================
// Mirror of nvn_mtl.m treg_t 2-way img_fit + dedicated tex_float_fit
// =============================================================================
typedef struct {
    void *im, *im_of;
    uint64_t im_rid;
    void *im2, *im2_of;
    uint64_t im2_rid;
    uint16_t im_pf, im2_pf;
    uint8_t im_tt, im2_tt;
    void *ffit, *ffit_of;
    uint64_t ffit_rid;
    uint16_t ffit_pf;
    uint8_t ffit_tt;
} treg_fit_t;

enum { FIT_NTREG = 32 };
static treg_fit_t g_treg[FIT_NTREG];
static uint64_t g_alt_gen = 1;
static uint64_t g_fit_allocs = 0, g_fit_evicts = 0;

static void treg_drop_im(treg_fit_t *r) {
    if (r->im) { defer_obj_unref((__bridge id)r->im); CFRelease(r->im); r->im = r->im_of = NULL; r->im_rid = 0; r->im_pf = 0; r->im_tt = 0; g_alt_gen++; }
    if (r->im2) { defer_obj_unref((__bridge id)r->im2); CFRelease(r->im2); r->im2 = r->im2_of = NULL; r->im2_rid = 0; r->im2_pf = 0; r->im2_tt = 0; g_alt_gen++; }
    if (r->ffit) { defer_obj_unref((__bridge id)r->ffit); CFRelease(r->ffit); r->ffit = r->ffit_of = NULL; r->ffit_rid = 0; r->ffit_pf = 0; r->ffit_tt = 0; g_alt_gen++; }
}

static id<MTLTexture> test_img_fit(int tid, id<MTLTexture> t, MTLPixelFormat pf, MTLTextureType want, uint64_t *rid) {
    if (pf == MTLPixelFormatInvalid || tid <= 0 || tid >= FIT_NTREG) return nil;
    id<MTLTexture> base = t;
    NSUInteger l0 = 0, s0 = 0;
    while (base.parentTexture) {
        l0 += base.parentRelativeLevel;
        s0 += base.parentRelativeSlice;
        base = base.parentTexture;
    }
    NSUInteger ns = mtl_view_slices(t);
    treg_fit_t *r = &g_treg[tid];
    if (r->im && r->im_of == (__bridge void *)t && r->im_pf == (uint16_t)pf && r->im_tt == (uint8_t)want) {
        *rid = r->im_rid;
        return (__bridge id<MTLTexture>)r->im;
    }
    if (r->im2 && r->im2_of == (__bridge void *)t && r->im2_pf == (uint16_t)pf && r->im2_tt == (uint8_t)want) {
        *rid = r->im2_rid;
        return (__bridge id<MTLTexture>)r->im2;
    }
    g_fit_allocs++;
    id<MTLTexture> v = mtl_view(base, pf, want, NSMakeRange(l0, t.mipmapLevelCount), NSMakeRange(s0, ns));
    if (!v) return nil;
    if (r->im) {
        if (r->im2) {
            defer_obj_unref((__bridge id)r->im2);
            CFRelease(r->im2);
            g_alt_gen++;
            g_fit_evicts++;
        }
        r->im2 = r->im;
        r->im2_of = r->im_of;
        r->im2_rid = r->im_rid;
        r->im2_pf = r->im_pf;
        r->im2_tt = r->im_tt;
    }
    r->im = (void *)CFBridgingRetain(v);
    r->im_of = (__bridge void *)t;
    r->im_rid = v.gpuResourceID._impl;
    r->im_pf = (uint16_t)pf;
    r->im_tt = (uint8_t)want;
    *rid = r->im_rid;
    return v;
}

static MTLPixelFormat float_view_format(MTLPixelFormat pf) {
    if (pf == MTLPixelFormatR32Uint || pf == MTLPixelFormatR32Sint) return MTLPixelFormatR32Float;
    if (pf == MTLPixelFormatRG32Uint || pf == MTLPixelFormatRG32Sint) return MTLPixelFormatRG32Float;
    if (pf == MTLPixelFormatRGBA32Uint || pf == MTLPixelFormatRGBA32Sint) return MTLPixelFormatRGBA32Float;
    return pf;
}

static id<MTLTexture> test_tex_float_fit(int tid, id<MTLTexture> t, uint64_t *rid) {
    MTLPixelFormat pf = float_view_format(t.pixelFormat);
    MTLTextureType tt = t.textureType;
    if (pf == t.pixelFormat || tid <= 0 || tid >= FIT_NTREG || tt == MTLTextureTypeTextureBuffer) return nil;
    id<MTLTexture> base = t;
    NSUInteger l0 = 0, s0 = 0;
    while (base.parentTexture) {
        l0 += base.parentRelativeLevel;
        s0 += base.parentRelativeSlice;
        base = base.parentTexture;
    }
    if (!(base.usage & MTLTextureUsagePixelFormatView)) return nil;
    treg_fit_t *r = &g_treg[tid];
    if (r->ffit && r->ffit_of == (__bridge void *)t && r->ffit_pf == (uint16_t)pf && r->ffit_tt == (uint8_t)tt) {
        *rid = r->ffit_rid;
        return (__bridge id<MTLTexture>)r->ffit;
    }
    NSUInteger ns = mtl_view_slices(t);
    g_fit_allocs++;
    id<MTLTexture> v = mtl_view_sw(base, pf, tt, NSMakeRange(l0, t.mipmapLevelCount), NSMakeRange(s0, ns), t.swizzle);
    if (!v) return nil;
    if (r->ffit) {
        defer_obj_unref((__bridge id)r->ffit);
        CFRelease(r->ffit);
        r->ffit = r->ffit_of = NULL;
        r->ffit_rid = 0;
        r->ffit_pf = 0;
        r->ffit_tt = 0;
        g_alt_gen++;
        g_fit_evicts++;
    }
    r->ffit = (void *)CFBridgingRetain(v);
    r->ffit_of = (__bridge void *)t;
    r->ffit_rid = v.gpuResourceID._impl;
    r->ffit_pf = (uint16_t)pf;
    r->ffit_tt = (uint8_t)tt;
    *rid = r->ffit_rid;
    return v;
}

// =============================================================================
// Metal 4 helpers & shaders
// =============================================================================
static int commit_and_wait(id<MTL4CommandQueue> q4, id<MTL4CommandBuffer> cb) {
    [cb endCommandBuffer];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block int ok = 1;
    MTL4CommitOptions *opt = [MTL4CommitOptions new];
    [opt addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
        if (f.error) {
            fprintf(stderr, "FAIL: GPU commit error: %s\n", f.error.description.UTF8String);
            ok = 0;
        }
        dispatch_semaphore_signal(sem);
    }];
    id<MTL4CommandBuffer> cbs[] = {cb};
    [q4 commit:cbs count:1 options:opt];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    return ok;
}

static id<MTLComputePipelineState> make_cps(id<MTL4Compiler> comp, id<MTLLibrary> lib, NSString *name) {
    MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
    fd.library = lib;
    fd.name = name;
    MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
    cpd.computeFunctionDescriptor = fd;
    NSError *err = nil;
    id<MTLComputePipelineState> ps = [comp newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&err];
    if (!ps) fprintf(stderr, "FAIL: compute pipeline %s: %s\n", name.UTF8String, err ? err.localizedDescription.UTF8String : "nil");
    return ps;
}

static id<MTLRenderPipelineState> make_rps(id<MTL4Compiler> comp, id<MTLLibrary> lib,
                                           NSString *vs, NSString *fs, MTLPixelFormat pf) {
    MTL4LibraryFunctionDescriptor *vfd = [MTL4LibraryFunctionDescriptor new];
    vfd.library = lib;
    vfd.name = vs;
    MTL4LibraryFunctionDescriptor *ffd = [MTL4LibraryFunctionDescriptor new];
    ffd.library = lib;
    ffd.name = fs;
    MTL4RenderPipelineDescriptor *rpd = [MTL4RenderPipelineDescriptor new];
    rpd.vertexFunctionDescriptor = vfd;
    rpd.fragmentFunctionDescriptor = ffd;
    rpd.colorAttachments[0].pixelFormat = pf;
    NSError *err = nil;
    id<MTLRenderPipelineState> ps = [comp newRenderPipelineStateWithDescriptor:rpd compilerTaskOptions:nil error:&err];
    if (!ps) fprintf(stderr, "FAIL: render pipeline %s/%s: %s\n", vs.UTF8String, fs.UTF8String, err ? err.localizedDescription.UTF8String : "nil");
    return ps;
}

static NSString *const kTestMSL =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "vertex float4 tri_vs(uint id [[vertex_id]]) {\n"
     "    return float4(id == 1 ? 3.0f : -1.0f, id == 2 ? 3.0f : -1.0f, 0.0f, 1.0f);\n"
     "}\n"
     "fragment float4 solid_lin_fs() {\n"
     "    return float4(0.21404114f, 0.21404114f, 0.21404114f, 1.0f);\n"
     "}\n"
     "kernel void read_arr_float(texture2d_array<float> t [[texture(0)]],\n"
     "                           device float4 *out_px [[buffer(0)]]) {\n"
     "    out_px[0] = t.read(uint2(0, 0), 0, 0);\n"
     "}\n"
     "kernel void cs_read_float_bits(texture2d<float> t [[texture(0)]],\n"
     "                               device uint *out_w [[buffer(0)]],\n"
     "                               uint id [[thread_position_in_grid]]) {\n"
     "    if (id >= 8u) return;\n"
     "    out_w[id] = as_type<uint>(t.read(uint2(id, 0), 0).x);\n"
     "}\n"
     "kernel void cs_read_uint_bits(texture2d<uint, access::read> t [[texture(0)]],\n"
     "                              device uint *out_w [[buffer(0)]],\n"
     "                              uint id [[thread_position_in_grid]]) {\n"
     "    if (id >= 8u) return;\n"
     "    out_w[id] = t.read(uint2(id, 0), 0).x;\n"
     "}\n"
     "fragment uint fs_read_float_bits(float4 p [[position]],\n"
     "                                 texture2d<float> t [[texture(0)]]) {\n"
     "    return as_type<uint>(t.read(uint2(p.xy), 0).x);\n"
     "}\n";

// =============================================================================
// Test 1: Metal 4 clear_tex + attach_kind pfv_cached_view lifecycle & cache hit ratio
// =============================================================================
static void test_pfv_cached_view_lifecycle(id<MTLDevice> dev, id<MTL4Compiler> comp, id<MTLLibrary> lib,
                                           id<MTL4CommandQueue> q4, id<MTLResidencySet> res,
                                           id<MTL4CommandAllocator> alloc, id<MTL4CommandBuffer> cb) {
    vc_reset_all();
    g_cur_fence = 100;
    g_defer_enqueues = g_defer_drained = 0;

    id<MTLRenderPipelineState> psSrgb = make_rps(comp, lib, @"tri_vs", @"solid_lin_fs", MTLPixelFormatRGBA8Unorm_sRGB);
    CHECK(psSrgb != nil, "Test 1: RGBA8Unorm_sRGB render pipeline created");
    if (!psSrgb) return;

    enum { W = 8, H = 8 };
    MTLTextureDescriptor *rgbaTd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                      width:W height:H mipmapped:NO];
    rgbaTd.storageMode = MTLStorageModeShared;
    rgbaTd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;

    MTLTextureDescriptor *r32fTd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                      width:W height:H mipmapped:NO];
    r32fTd.storageMode = MTLStorageModeShared;
    r32fTd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;

    id<MTLTexture> rgbaUncached = [dev newTextureWithDescriptor:rgbaTd];
    id<MTLTexture> r32fUncached = [dev newTextureWithDescriptor:r32fTd];
    id<MTLTexture> rgbaCached   = [dev newTextureWithDescriptor:rgbaTd];
    id<MTLTexture> r32fCached   = [dev newTextureWithDescriptor:r32fTd];
    CHECK(rgbaUncached && r32fUncached && rgbaCached && r32fCached, "Test 1: base textures allocated");
    if (!rgbaUncached || !r32fUncached || !rgbaCached || !r32fCached) return;

    [res addAllocation:rgbaUncached];
    [res addAllocation:r32fUncached];
    [res addAllocation:rgbaCached];
    [res addAllocation:r32fCached];
    [res commit];

    // 1a: Uncached fallback (untracked/finalized serial: vc_set_for returns NULL)
    // Proves __weak view stays alive across @autoreleasepool exit until Metal 4 GPU commit + fence drain,
    // preventing the Metal 4 ARC UAF in clear_tex, and releases cleanly after fence drain.
    tex_stub_t untracked = {.serial = 900001ull, .pool = NULL};
    __weak id<MTLTexture> wClearView = nil;
    __weak id<MTLTexture> wAttachView = nil;
    uint64_t defBefore = g_defer_enqueues;

    [alloc reset];
    [cb beginCommandBufferWithAllocator:alloc];
    @autoreleasepool {
        // clear_tex path: R32Float -> R32Uint format view clear
        id<MTLTexture> cv = pfv_cached_view(&untracked, r32fUncached, MTLPixelFormatR32Uint);
        wClearView = cv;
        CHECK(cv != nil && cv.pixelFormat == MTLPixelFormatR32Uint && cv.parentTexture == r32fUncached,
              "Test 1a: uncached clear_tex view created from root");
        if (cv) {
            MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
            rp.colorAttachments[0].texture = cv;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake((double)0x12345678u, 0.0, 0.0, 0.0);
            id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re endEncoding];
        }
        // attach_kind path: RGBA8Unorm -> RGBA8Unorm_sRGB render pass
        id<MTLTexture> av = pfv_cached_view(&untracked, rgbaUncached, MTLPixelFormatRGBA8Unorm_sRGB);
        wAttachView = av;
        CHECK(av != nil && av.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB && av.parentTexture == rgbaUncached,
              "Test 1a: uncached attach_kind view created from root");
        if (av) {
            MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
            rp.colorAttachments[0].texture = av;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
            id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re setViewport:(MTLViewport){0, 0, W, H, 0, 1}];
            [re setRenderPipelineState:psSrgb];
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [re endEncoding];
        }
    }
    // Outside @autoreleasepool, BEFORE commit: defer_obj_unref MUST keep both views alive!
    CHECK(wClearView != nil && wAttachView != nil && g_defer_enqueues == defBefore + 2,
          "Test 1a: uncached fallback kept both __weak views alive past @autoreleasepool for Metal 4 CB (clear=%d attach=%d def=%llu)",
          wClearView != nil, wAttachView != nil, (unsigned long long)(g_defer_enqueues - defBefore));

    CHECK(commit_and_wait(q4, cb), "Test 1a: Metal 4 commit with deferred uncached views succeeded under validation");

    uint32_t gotR32[W * H];
    memset(gotR32, 0, sizeof gotR32);
    [r32fUncached getBytes:gotR32 bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    int badR32 = 0;
    for (int i = 0; i < W * H; i++) if (gotR32[i] != 0x12345678u) badR32++;
    CHECK(badR32 == 0, "Test 1a: R32Uint format-view clear wrote exact 0x12345678 across all pixels (%d bad, got[0]=%#x)", badR32, gotR32[0]);

    uint8_t gotRgba[W * H * 4];
    memset(gotRgba, 0, sizeof gotRgba);
    [rgbaUncached getBytes:gotRgba bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    CHECK(gotRgba[0] >= 127 && gotRgba[0] <= 128 && gotRgba[1] >= 127 && gotRgba[1] <= 128 &&
          gotRgba[2] >= 127 && gotRgba[2] <= 128 && gotRgba[3] == 255,
          "Test 1a: RGBA8Unorm_sRGB render pass encoded linear 0.214 to sRGB ~128 (got %u,%u,%u,%u)",
          gotRgba[0], gotRgba[1], gotRgba[2], gotRgba[3]);

    // Before fence drain, views still held; after fence drain, both __weak refs become nil
    @autoreleasepool {
        defer_drain(g_cur_fence - 1);
    }
    CHECK(wClearView != nil && wAttachView != nil, "Test 1a: views remain alive before fence completion");
    @autoreleasepool {
        defer_drain(g_cur_fence);
    }
    CHECK(wClearView == nil && wAttachView == nil && g_defer_drained == 2,
          "Test 1a: uncached views released cleanly after fence drain (drained=%llu)",
          (unsigned long long)g_defer_drained);

    // 1b: Cached path across 500 repeated passes (1 alloc, 499 hits, 0 per-pass defer_obj_unref churn)
    g_cur_fence++;
    tex_stub_t liveRgba = {.serial = 900010ull, .pool = (const void *)0x1000};
    tex_stub_t liveR32f = {.serial = 900011ull, .pool = (const void *)0x1000};
    vc_mark_live(liveRgba.serial);
    vc_mark_live(liveR32f.serial);

    uint64_t vcHit0 = g_vc_hit, vcNew0 = g_vc_new, alloc0 = g_pfv_allocs, def0 = g_defer_enqueues;
    void *firstRgbaPtr = NULL, *firstR32Ptr = NULL;
    __weak id<MTLTexture> wCachedRgba = nil, wCachedR32 = nil;
    enum { NPASS = 500 };

    [alloc reset];
    [cb beginCommandBufferWithAllocator:alloc];
    for (int i = 0; i < NPASS; i++) {
        @autoreleasepool {
            id<MTLTexture> av = pfv_cached_view(&liveRgba, rgbaCached, MTLPixelFormatRGBA8Unorm_sRGB);
            id<MTLTexture> cv = pfv_cached_view(&liveR32f, r32fCached, MTLPixelFormatR32Uint);
            if (i == 0) {
                firstRgbaPtr = (__bridge void *)av;
                firstR32Ptr  = (__bridge void *)cv;
                wCachedRgba  = av;
                wCachedR32   = cv;
            } else {
                if ((__bridge void *)av != firstRgbaPtr || (__bridge void *)cv != firstR32Ptr) {
                    CHECK(0, "Test 1b: cached view pointer changed at pass %d", i);
                    break;
                }
            }
            // Encode real GPU clear + render pass on first, middle, and final iterations
            if (i == 0 || i == 250 || i == NPASS - 1) {
                uint32_t clrVal = 0x20000000u + (uint32_t)i;
                MTL4RenderPassDescriptor *crp = [MTL4RenderPassDescriptor new];
                crp.colorAttachments[0].texture = cv;
                crp.colorAttachments[0].loadAction = MTLLoadActionClear;
                crp.colorAttachments[0].storeAction = MTLStoreActionStore;
                crp.colorAttachments[0].clearColor = MTLClearColorMake((double)clrVal, 0.0, 0.0, 0.0);
                id<MTL4RenderCommandEncoder> cre = [cb renderCommandEncoderWithDescriptor:crp];
                [cre endEncoding];

                MTL4RenderPassDescriptor *arp = [MTL4RenderPassDescriptor new];
                arp.colorAttachments[0].texture = av;
                arp.colorAttachments[0].loadAction = MTLLoadActionClear;
                arp.colorAttachments[0].storeAction = MTLStoreActionStore;
                arp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
                id<MTL4RenderCommandEncoder> are = [cb renderCommandEncoderWithDescriptor:arp];
                [are setViewport:(MTLViewport){0, 0, W, H, 0, 1}];
                [are setRenderPipelineState:psSrgb];
                [are drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [are endEncoding];
            }
        }
    }
    CHECK(g_pfv_allocs - alloc0 == 2,
          "Test 1b: 500 passes x 2 formats allocated exactly 2 views total (got %llu)",
          (unsigned long long)(g_pfv_allocs - alloc0));
    CHECK(g_vc_new - vcNew0 == 2 && g_vc_hit - vcHit0 == (uint64_t)(2 * (NPASS - 1)) && g_vc_evicted == 0,
          "Test 1b: g_vc recorded 2 new + 998 hits + 0 evictions across 500 repeated passes (new=%llu hit=%llu ev=%llu)",
          (unsigned long long)(g_vc_new - vcNew0), (unsigned long long)(g_vc_hit - vcHit0), (unsigned long long)g_vc_evicted);
    CHECK(g_defer_enqueues == def0,
          "Test 1b: cached path produced 0 per-pass defer_obj_unref churn (got %llu)",
          (unsigned long long)(g_defer_enqueues - def0));

    CHECK(commit_and_wait(q4, cb), "Test 1b: Metal 4 commit with cached format views succeeded");

    [r32fCached getBytes:gotR32 bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    uint32_t expectLast = 0x20000000u + (uint32_t)(NPASS - 1);
    CHECK(gotR32[0] == expectLast && gotR32[W * H - 1] == expectLast,
          "Test 1b: cached R32Uint clear readback exact %#x (got %#x)", expectLast, gotR32[0]);

    [rgbaCached getBytes:gotRgba bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    CHECK(gotRgba[0] >= 127 && gotRgba[0] <= 128 && gotRgba[3] == 255,
          "Test 1b: cached RGBA8Unorm_sRGB pass readback exact sRGB ~128 (got %u,%u,%u,%u)",
          gotRgba[0], gotRgba[1], gotRgba[2], gotRgba[3]);

    // Drop live serials from g_vc -> defers release behind fence, then releases cleanly after drain
    g_cur_fence++;
    @autoreleasepool {
        vc_drop(liveRgba.serial);
        vc_drop(liveR32f.serial);
        vc_unmark_live(liveRgba.serial);
        vc_unmark_live(liveR32f.serial);
    }
    CHECK(wCachedRgba != nil && wCachedR32 != nil,
          "Test 1b: dropped g_vc views stay alive until GPU fence drain");
    @autoreleasepool {
        defer_drain(g_cur_fence);
    }
    CHECK(wCachedRgba == nil && wCachedR32 == nil,
          "Test 1b: dropped g_vc views released cleanly after GPU fence drain");

    printf("Test 1 (pfv_cached_view lifecycle & 500-pass cache): allocs=2/1000, hits=998, defer_churn=0\n");
}

// =============================================================================
// Test 2: Root-composed format views over parent views (parentTexture != nil)
// =============================================================================
static void test_root_composed_parent_views(id<MTLDevice> dev, id<MTL4Compiler> comp, id<MTLLibrary> lib,
                                            id<MTL4CommandQueue> q4, id<MTLResidencySet> res,
                                            id<MTL4CommandAllocator> alloc, id<MTL4CommandBuffer> cb) {
    vc_reset_all();
    g_cur_fence = 200;

    id<MTLRenderPipelineState> psSrgb = make_rps(comp, lib, @"tri_vs", @"solid_lin_fs", MTLPixelFormatRGBA8Unorm_sRGB);
    id<MTLComputePipelineState> csArr = make_cps(comp, lib, @"read_arr_float");
    CHECK(psSrgb && csArr, "Test 2: render & compute pipelines created");
    if (!psSrgb || !csArr) return;

    enum { W = 16, LEVELS = 3, LAYERS = 4 };
    MTLTextureDescriptor *rd = [MTLTextureDescriptor new];
    rd.textureType = MTLTextureType2DArray;
    rd.pixelFormat = MTLPixelFormatRGBA8Unorm;
    rd.width = W;
    rd.height = W;
    rd.mipmapLevelCount = LEVELS;
    rd.arrayLength = LAYERS;
    rd.storageMode = MTLStorageModeShared;
    rd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;

    id<MTLTexture> root = [dev newTextureWithDescriptor:rd];
    id<MTLBuffer> sampleOut = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    CHECK(root && sampleOut, "Test 2: root 2D array & readback buffer allocated");
    if (!root || !sampleOut) return;

    // Fill every (level, slice) with distinct sentinel bytes
    for (NSUInteger lv = 0; lv < LEVELS; lv++) {
        NSUInteger sz = W >> lv;
        uint8_t *px = (uint8_t *)malloc(sz * sz * 4);
        if (!px) abort();
        for (NSUInteger sl = 0; sl < LAYERS; sl++) {
            for (NSUInteger i = 0; i < sz * sz; i++) {
                px[4 * i + 0] = (uint8_t)(10 + lv * 20);
                px[4 * i + 1] = (uint8_t)(20 + sl * 30);
                px[4 * i + 2] = 33;
                px[4 * i + 3] = 255;
            }
            [root replaceRegion:MTLRegionMake2D(0, 0, sz, sz)
                    mipmapLevel:lv
                          slice:sl
                      withBytes:px
                    bytesPerRow:sz * 4
                  bytesPerImage:sz * sz * 4];
        }
        free(px);
    }

    // Add ONLY root and sampleOut to residency set (NOT parentView or nestedView)
    [res addAllocation:root];
    [res addAllocation:sampleOut];
    [res commit];

    // 1-level parent view: root levels [1..2], slices [2..3]
    id<MTLTexture> parentView = [root newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                        textureType:MTLTextureType2DArray
                                                             levels:NSMakeRange(1, 2)
                                                             slices:NSMakeRange(2, 2)];
    // 2-level nested view: parentView level 1 (root level 2), slice 1 (root slice 3)
    id<MTLTexture> nestedView = [parentView newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                              textureType:MTLTextureType2DArray
                                                                   levels:NSMakeRange(1, 1)
                                                                   slices:NSMakeRange(1, 1)];
    CHECK(parentView && nestedView && parentView.parentTexture == root && nestedView.parentTexture == parentView,
          "Test 2: parentView and 2-level nestedView created");
    if (!parentView || !nestedView) return;

    tex_stub_t rootTex = {.serial = 900100ull, .pool = (const void *)0x2000};
    vc_mark_live(rootTex.serial);

    id<MTLTexture> vwSrgb = pfv_cached_view(&rootTex, parentView, MTLPixelFormatRGBA8Unorm_sRGB);
    id<MTLTexture> vwUint = pfv_cached_view(&rootTex, nestedView, MTLPixelFormatR32Uint);
    CHECK(vwSrgb != nil && vwSrgb.parentTexture == root &&
          vwSrgb.parentRelativeLevel == 1 && vwSrgb.mipmapLevelCount == 2 &&
          vwSrgb.parentRelativeSlice == 2 && vwSrgb.arrayLength == 2 &&
          vwSrgb.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB,
          "Test 2: 1-level parentView composed directly onto resident root (parent==root:%d rl=%lu nl=%lu rs=%lu ns=%lu)",
          vwSrgb.parentTexture == root, (unsigned long)vwSrgb.parentRelativeLevel,
          (unsigned long)vwSrgb.mipmapLevelCount, (unsigned long)vwSrgb.parentRelativeSlice,
          (unsigned long)vwSrgb.arrayLength);
    CHECK(vwUint != nil && vwUint.parentTexture == root &&
          vwUint.parentRelativeLevel == 2 && vwUint.mipmapLevelCount == 1 &&
          vwUint.parentRelativeSlice == 3 && vwUint.arrayLength == 1 &&
          vwUint.pixelFormat == MTLPixelFormatR32Uint,
          "Test 2: 2-level nestedView composed directly onto resident root (parent==root:%d rl=%lu nl=%lu rs=%lu ns=%lu)",
          vwUint.parentTexture == root, (unsigned long)vwUint.parentRelativeLevel,
          (unsigned long)vwUint.mipmapLevelCount, (unsigned long)vwUint.parentRelativeSlice,
          (unsigned long)vwUint.arrayLength);

    // Repeat lookups must hit g_vc with 0 new allocations
    uint64_t hitBefore = g_vc_hit, allocBefore = g_pfv_allocs;
    id<MTLTexture> vwSrgb2 = pfv_cached_view(&rootTex, parentView, MTLPixelFormatRGBA8Unorm_sRGB);
    id<MTLTexture> vwUint2 = pfv_cached_view(&rootTex, nestedView, MTLPixelFormatR32Uint);
    CHECK(vwSrgb2 == vwSrgb && vwUint2 == vwUint && g_vc_hit == hitBefore + 2 && g_pfv_allocs == allocBefore,
          "Test 2: repeated root-composed pfv_cached_view calls hit g_vc with 0 extra allocs");

    NSError *err = nil;
    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxTextureBindCount = 1;
    atd.maxBufferBindCount = 1;
    atd.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];
    CHECK(at != nil, "Test 2: compute argument table created");
    if (!at || !vwSrgb || !vwUint) return;

    // Live Metal 4 render + clear + compute sample pass targeting the root-composed views
    [alloc reset];
    [cb beginCommandBufferWithAllocator:alloc];

    // 1. Render sRGB linear 0.214 into vwSrgb(level=0, slice=0) -> root(level=1, slice=2)
    MTL4RenderPassDescriptor *rp1 = [MTL4RenderPassDescriptor new];
    rp1.colorAttachments[0].texture = vwSrgb;
    rp1.colorAttachments[0].level = 0;
    rp1.colorAttachments[0].slice = 0;
    rp1.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp1.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp1.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
    id<MTL4RenderCommandEncoder> re1 = [cb renderCommandEncoderWithDescriptor:rp1];
    [re1 setViewport:(MTLViewport){0, 0, (double)(W >> 1), (double)(W >> 1), 0, 1}];
    [re1 setRenderPipelineState:psSrgb];
    [re1 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [re1 barrierAfterStages:MTLStageFragment beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
    [re1 endEncoding];

    // 2. Clear vwUint(level=0, slice=0) -> root(level=2, slice=3) to 0xA1B2C3D4u
    MTL4RenderPassDescriptor *rp2 = [MTL4RenderPassDescriptor new];
    rp2.colorAttachments[0].texture = vwUint;
    rp2.colorAttachments[0].level = 0;
    rp2.colorAttachments[0].slice = 0;
    rp2.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp2.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp2.colorAttachments[0].clearColor = MTLClearColorMake((double)0xA1B2C3D4u, 0.0, 0.0, 0.0);
    id<MTL4RenderCommandEncoder> re2 = [cb renderCommandEncoderWithDescriptor:rp2];
    [re2 barrierAfterStages:MTLStageFragment beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
    [re2 endEncoding];

    // 3. Read vwSrgb(level=0, slice=0) in compute shader to verify Metal 4 residency & shader validation
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    [ce setArgumentTable:at];
    [at setTexture:vwSrgb.gpuResourceID atIndex:0];
    [at setAddress:sampleOut.gpuAddress atIndex:0];
    [ce setComputePipelineState:csArr];
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [ce endEncoding];

    CHECK(commit_and_wait(q4, cb), "Test 2: Metal 4 render/clear/compute on root-composed views passed residency & validation");

    // Verify GPU compute read decoded sRGB ~128 back to linear ~0.214
    const float *sp = (const float *)sampleOut.contents;
    CHECK(fabsf(sp[0] - 0.21404f) < 0.01f && fabsf(sp[1] - 0.21404f) < 0.01f &&
          fabsf(sp[2] - 0.21404f) < 0.01f && fabsf(sp[3] - 1.0f) < 0.01f,
          "Test 2: GPU compute read of root-composed sRGB view returned linear ~0.214 (got %.4f,%.4f,%.4f,%.4f)",
          sp[0], sp[1], sp[2], sp[3]);

    // Verify root(level=1, slice=2) has sRGB-encoded ~128
    uint8_t px12[(W >> 1) * (W >> 1) * 4];
    [root getBytes:px12 bytesPerRow:(W >> 1) * 4 bytesPerImage:sizeof px12
        fromRegion:MTLRegionMake2D(0, 0, W >> 1, W >> 1) mipmapLevel:1 slice:2];
    CHECK(px12[0] >= 127 && px12[0] <= 128 && px12[1] >= 127 && px12[1] <= 128 &&
          px12[2] >= 127 && px12[2] <= 128 && px12[3] == 255,
          "Test 2: root(lv=1,sl=2) received sRGB-encoded render output (got %u,%u,%u,%u)",
          px12[0], px12[1], px12[2], px12[3]);

    // Verify root(level=2, slice=3) has exact R32Uint clear 0xA1B2C3D4u
    uint32_t px23[(W >> 2) * (W >> 2)];
    [root getBytes:px23 bytesPerRow:(W >> 2) * 4 bytesPerImage:sizeof px23
        fromRegion:MTLRegionMake2D(0, 0, W >> 2, W >> 2) mipmapLevel:2 slice:3];
    int bad23 = 0;
    for (size_t i = 0; i < (W >> 2) * (W >> 2); i++) if (px23[i] != 0xA1B2C3D4u) bad23++;
    CHECK(bad23 == 0, "Test 2: root(lv=2,sl=3) received exact R32Uint clear 0xA1B2C3D4 (%d bad, got[0]=%#x)", bad23, px23[0]);

    // Verify untouched neighbor slices still hold their original sentinel values
    uint8_t px00[W * W * 4];
    [root getBytes:px00 bytesPerRow:W * 4 bytesPerImage:sizeof px00
        fromRegion:MTLRegionMake2D(0, 0, W, W) mipmapLevel:0 slice:0];
    uint8_t px13[(W >> 1) * (W >> 1) * 4];
    [root getBytes:px13 bytesPerRow:(W >> 1) * 4 bytesPerImage:sizeof px13
        fromRegion:MTLRegionMake2D(0, 0, W >> 1, W >> 1) mipmapLevel:1 slice:3];
    uint8_t px22[(W >> 2) * (W >> 2) * 4];
    [root getBytes:px22 bytesPerRow:(W >> 2) * 4 bytesPerImage:sizeof px22
        fromRegion:MTLRegionMake2D(0, 0, W >> 2, W >> 2) mipmapLevel:2 slice:2];
    CHECK(px00[0] == 10 && px00[1] == 20 && px00[2] == 33 &&
          px13[0] == 30 && px13[1] == 110 && px13[2] == 33 &&
          px22[0] == 50 && px22[1] == 80 && px22[2] == 33,
          "Test 2: untouched root mip/slice neighbors preserved exact sentinel bytes");

    vc_drop(rootTex.serial);
    vc_unmark_live(rootTex.serial);
    @autoreleasepool { defer_drain(g_cur_fence); }
    printf("Test 2 (root-composed parent/nested views): parent==root verified on GPU + exact readback\n");
}

// =============================================================================
// Test 3: 2-way img_fit (R32Uint <-> R32Float) + dedicated tex_float_fit across 1,000 frames
// =============================================================================
static void test_fit_nonthrash_and_bit_exact(id<MTLDevice> dev, id<MTL4Compiler> comp, id<MTLLibrary> lib,
                                             id<MTL4CommandQueue> q4, id<MTLResidencySet> res,
                                             id<MTL4CommandAllocator> alloc, id<MTL4CommandBuffer> cb) {
    static const uint32_t kBitWords[8] = {
        0u, 1u, 5u, 0x7fffffu, 0x80000000u, 0x7f800001u, 0x7fc00123u, 0xffffffffu
    };

    memset(g_treg, 0, sizeof g_treg);
    g_alt_gen = 1;
    g_fit_allocs = 0;
    g_fit_evicts = 0;
    g_cur_fence = 300;

    id<MTLComputePipelineState> csFloat = make_cps(comp, lib, @"cs_read_float_bits");
    id<MTLComputePipelineState> csUint  = make_cps(comp, lib, @"cs_read_uint_bits");
    id<MTLRenderPipelineState>  rpsBits = make_rps(comp, lib, @"tri_vs", @"fs_read_float_bits", MTLPixelFormatR32Uint);
    CHECK(csFloat && csUint && rpsBits, "Test 3: bit-exact compute & fragment pipelines created");
    if (!csFloat || !csUint || !rpsBits) return;

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint
                                                                                  width:8 height:1 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];

    MTLTextureDescriptor *rtTd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint
                                                                                    width:8 height:1 mipmapped:NO];
    rtTd.storageMode = MTLStorageModePrivate;
    rtTd.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> rt = [dev newTextureWithDescriptor:rtTd];

    id<MTLBuffer> outImgF = [dev newBufferWithLength:32 options:MTLResourceStorageModeShared];
    id<MTLBuffer> outImgU = [dev newBufferWithLength:32 options:MTLResourceStorageModeShared];
    id<MTLBuffer> outFfCs = [dev newBufferWithLength:32 options:MTLResourceStorageModeShared];
    id<MTLBuffer> outFfFs = [dev newBufferWithLength:32 options:MTLResourceStorageModeShared];
    CHECK(tex && rt && outImgF && outImgU && outFfCs && outFfFs, "Test 3: textures and buffers allocated");
    if (!tex || !rt || !outImgF || !outImgU || !outFfCs || !outFfFs) return;

    [tex replaceRegion:MTLRegionMake2D(0, 0, 8, 1) mipmapLevel:0 withBytes:kBitWords bytesPerRow:32];
    memset(outImgF.contents, 0xaa, 32);
    memset(outImgU.contents, 0xaa, 32);
    memset(outFfCs.contents, 0xaa, 32);
    memset(outFfFs.contents, 0xaa, 32);

    [res addAllocation:tex];
    [res addAllocation:rt];
    [res addAllocation:outImgF];
    [res addAllocation:outImgU];
    [res addAllocation:outFfCs];
    [res addAllocation:outFfFs];
    [res commit];

    const int tid = 7;
    __weak id<MTLTexture> wIm = nil, wIm2 = nil, wFfit = nil;
    uint64_t genBeforeDrop = 0;

    @autoreleasepool {
        uint64_t ridU = 0, ridF = 0, ridFF = 0;

        // Frame 1 (warmup): populates im2 (R32Uint), im (R32Float), and dedicated ffit (R32Float)
        id<MTLTexture> imU = test_img_fit(tid, tex, MTLPixelFormatR32Uint, MTLTextureType2D, &ridU);
        id<MTLTexture> imF = test_img_fit(tid, tex, MTLPixelFormatR32Float, MTLTextureType2D, &ridF);
        id<MTLTexture> ffV = test_tex_float_fit(tid, tex, &ridFF);

        CHECK(imU && imF && ffV, "Test 3: frame 1 created imU, imF, and ffit views");
        CHECK(imU != imF && imF != ffV && imU.parentTexture == tex && imF.parentTexture == tex && ffV.parentTexture == tex,
              "Test 3: img_fit 2-way slots and dedicated tex_float_fit slot are distinct views of root");
        CHECK(g_fit_allocs == 3 && g_fit_evicts == 0 && g_alt_gen == 1,
              "Test 3: frame 1 produced 3 allocs, 0 evictions, 0 g_alt_gen bumps (allocs=%llu evicts=%llu gen=%llu)",
              (unsigned long long)g_fit_allocs, (unsigned long long)g_fit_evicts, (unsigned long long)g_alt_gen);

        // Frames 2..1000: alternate img_fit (R32Uint <-> R32Float) + tex_float_fit (R32Float)
        uint64_t allocsAfterF1 = g_fit_allocs;
        uint64_t genAfterF1 = g_alt_gen;
        int mismatch = 0;
        for (int f = 2; f <= 1000; f++) {
            uint64_t r1 = 0, r2 = 0, r3 = 0;
            id<MTLTexture> v1 = test_img_fit(tid, tex, MTLPixelFormatR32Uint, MTLTextureType2D, &r1);
            id<MTLTexture> v2 = test_img_fit(tid, tex, MTLPixelFormatR32Float, MTLTextureType2D, &r2);
            id<MTLTexture> v3 = test_tex_float_fit(tid, tex, &r3);
            if (v1 != imU || r1 != ridU || v2 != imF || r2 != ridF || v3 != ffV || r3 != ridFF) {
                mismatch++;
                break;
            }
        }
        CHECK(mismatch == 0, "Test 3: 1,000-frame alternation returned identical cached views & resource IDs");
        CHECK(g_fit_allocs == allocsAfterF1 && g_fit_evicts == 0 && g_alt_gen == genAfterF1,
              "Test 3: 1,000 frames produced 0 extra allocs, 0 evictions, 0 g_alt_gen bumps (extra_allocs=%llu evicts=%llu gen_delta=%llu)",
              (unsigned long long)(g_fit_allocs - allocsAfterF1),
              (unsigned long long)g_fit_evicts,
              (unsigned long long)(g_alt_gen - genAfterF1));

        // Real Metal 4 GPU compute & fragment readbacks using imF, imU, and ffV
        NSError *err = nil;
        MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
        atd.maxTextureBindCount = 1;
        atd.maxBufferBindCount = 1;
        atd.initializeBindings = YES;
        id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];
        CHECK(at != nil, "Test 3: argument table created");
        if (!at || !imU || !imF || !ffV) return;

        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];

        // Pass A: compute read of img_fit R32Float view (as_type<uint>)
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:(MTLResourceID){ridF} atIndex:0];
        [at setAddress:outImgF.gpuAddress atIndex:0];
        [ce setComputePipelineState:csFloat];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)];
        [ce endEncoding];

        // Pass B: compute read of img_fit R32Uint view
        ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:(MTLResourceID){ridU} atIndex:0];
        [at setAddress:outImgU.gpuAddress atIndex:0];
        [ce setComputePipelineState:csUint];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)];
        [ce endEncoding];

        // Pass C: compute read of tex_float_fit R32Float view (as_type<uint>)
        ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:(MTLResourceID){ridFF} atIndex:0];
        [at setAddress:outFfCs.gpuAddress atIndex:0];
        [ce setComputePipelineState:csFloat];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)];
        [ce endEncoding];

        // Pass D: fragment read of tex_float_fit R32Float view -> R32Uint RT -> copy to outFfFs
        MTL4RenderPassDescriptor *rpd = [MTL4RenderPassDescriptor new];
        rpd.colorAttachments[0].texture = rt;
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rpd];
        [re setViewport:(MTLViewport){0, 0, 8, 1, 0, 1}];
        [re setArgumentTable:at atStages:MTLRenderStageFragment];
        [at setTexture:(MTLResourceID){ridFF} atIndex:0];
        [re setRenderPipelineState:rpsBits];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re barrierAfterStages:MTLStageFragment beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
        [re endEncoding];

        id<MTL4ComputeCommandEncoder> be = [cb computeCommandEncoder];
        [be barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        [be copyFromTexture:rt sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(8, 1, 1)
                   toBuffer:outFfFs destinationOffset:0 destinationBytesPerRow:32 destinationBytesPerImage:32];
        [be endEncoding];

        CHECK(commit_and_wait(q4, cb), "Test 3: Metal 4 compute & fragment bit-exact passes succeeded");

        const uint32_t *wImgF = (const uint32_t *)outImgF.contents;
        const uint32_t *wImgU = (const uint32_t *)outImgU.contents;
        const uint32_t *wFfCs = (const uint32_t *)outFfCs.contents;
        const uint32_t *wFfFs = (const uint32_t *)outFfFs.contents;
        int bitDiff = 0;
        for (int i = 0; i < 8; i++) {
            if (wImgF[i] != kBitWords[i] || wImgU[i] != kBitWords[i] ||
                wFfCs[i] != kBitWords[i] || wFfFs[i] != kBitWords[i]) {
                fprintf(stderr, "FAIL: lane %d expected %08x got imgF=%08x imgU=%08x ffCs=%08x ffFs=%08x\n",
                        i, kBitWords[i], wImgF[i], wImgU[i], wFfCs[i], wFfFs[i]);
                bitDiff++;
            }
        }
        CHECK(bitDiff == 0, "Test 3: all 8 NaN/denorm/sign words matched bit-for-bit across img_fit & tex_float_fit compute+fragment (%d diff)", bitDiff);

        // Verify 3rd distinct img_fit format (R32Sint) evicts im2 only (leaves ffit untouched)
        uint64_t ridS = 0, genBeforeEv = g_alt_gen;
        id<MTLTexture> imS = test_img_fit(tid, tex, MTLPixelFormatR32Sint, MTLTextureType2D, &ridS);
        CHECK(imS != nil && ridS == imS.gpuResourceID._impl && g_fit_evicts == 1 && g_alt_gen == genBeforeEv + 1 &&
              g_treg[tid].ffit == (__bridge void *)ffV,
              "Test 3: 3rd img_fit format evicted im2 only and left dedicated ffit intact");

        // Verify treg_drop_im defers release of im, im2, and ffit behind GPU fence and releases after drain
        genBeforeDrop = g_alt_gen;
        g_cur_fence++;
        wIm   = (__bridge id<MTLTexture>)g_treg[tid].im;
        wIm2  = (__bridge id<MTLTexture>)g_treg[tid].im2;
        wFfit = (__bridge id<MTLTexture>)g_treg[tid].ffit;
        imU = imF = ffV = imS = nil;
        treg_drop_im(&g_treg[tid]);
    }
    CHECK(g_alt_gen == genBeforeDrop + 3 && wIm != nil && wIm2 != nil && wFfit != nil,
          "Test 3: treg_drop_im bumped g_alt_gen +3 and kept all 3 views alive until fence drain");
    @autoreleasepool {
        defer_drain(g_cur_fence);
    }
    CHECK(wIm == nil && wIm2 == nil && wFfit == nil,
          "Test 3: all 3 dropped treg views (im, im2, ffit) released cleanly after fence drain");

    // Verify tex_float_fit root-walks nested parent views (parentTexture != nil)
    MTLTextureDescriptor *arrTd = [MTLTextureDescriptor new];
    arrTd.textureType = MTLTextureType2DArray;
    arrTd.pixelFormat = MTLPixelFormatR32Uint;
    arrTd.width = 8; arrTd.height = 8; arrTd.mipmapLevelCount = 3; arrTd.arrayLength = 4;
    arrTd.storageMode = MTLStorageModeShared;
    arrTd.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    id<MTLTexture> arrRoot = [dev newTextureWithDescriptor:arrTd];
    id<MTLTexture> arrParent = [arrRoot newTextureViewWithPixelFormat:MTLPixelFormatR32Uint
                                                          textureType:MTLTextureType2DArray
                                                               levels:NSMakeRange(1, 2)
                                                               slices:NSMakeRange(1, 2)];
    id<MTLTexture> arrNested = [arrParent newTextureViewWithPixelFormat:MTLPixelFormatR32Uint
                                                            textureType:MTLTextureType2DArray
                                                                 levels:NSMakeRange(1, 1)
                                                                 slices:NSMakeRange(1, 1)];
    uint64_t ridNested = 0;
    id<MTLTexture> ffNested = test_tex_float_fit(8, arrNested, &ridNested);
    CHECK(ffNested != nil && ridNested == ffNested.gpuResourceID._impl && ffNested.parentTexture == arrRoot &&
          ffNested.parentRelativeLevel == 2 && ffNested.mipmapLevelCount == 1 &&
          ffNested.parentRelativeSlice == 2 && ffNested.arrayLength == 1 &&
          ffNested.pixelFormat == MTLPixelFormatR32Float,
          "Test 3: tex_float_fit walked 2-level nested parent view cleanly to arrRoot (rl=%lu rs=%lu)",
          (unsigned long)ffNested.parentRelativeLevel, (unsigned long)ffNested.parentRelativeSlice);
    treg_drop_im(&g_treg[8]);
    @autoreleasepool { defer_drain(g_cur_fence); }

    printf("Test 3 (2-way img_fit + dedicated tex_float_fit x 1,000 frames): 0 extra allocs, 0 evicts, 0 g_alt_gen bumps, bit-exact GPU parity\n");
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            printf("t_w39_metal4_rt_clear_and_fit_views: no Metal device, skipping GPU tests\n");
            return 0;
        }
        BOOL metal4 = [dev supportsFamily:MTLGPUFamilyMetal4];
        printf("device %s (Metal4=%d)\n", dev.name.UTF8String, (int)metal4);
        if (!metal4) {
            printf("t_w39_metal4_rt_clear_and_fit_views: no Metal 4 support on %s, skipping GPU tests\n", dev.name.UTF8String);
            return 0;
        }

        NSError *err = nil;
        id<MTL4Compiler> comp = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
        MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
        ld.source = kTestMSL;
        id<MTLLibrary> lib = comp ? [comp newLibraryWithDescriptor:ld error:&err] : nil;
        MTL4CommandQueueDescriptor *qd = [MTL4CommandQueueDescriptor new];
        qd.label = @"w39-rt-clear-fit-q4";
        id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueueWithDescriptor:qd error:&err];
        MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
        rd.initialCapacity = 64;
        rd.label = @"w39-rt-clear-fit-res";
        id<MTLResidencySet> res = [dev newResidencySetWithDescriptor:rd error:&err];
        id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
        id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
        CHECK(comp && lib && q4 && res && alloc && cb,
              "Metal 4 compiler/library/queue/residency/allocator/cb created: %s",
              err ? err.localizedDescription.UTF8String : "ok");
        if (comp && lib && q4 && res && alloc && cb) {
            [res requestResidency];
            [q4 addResidencySet:res];
            test_pfv_cached_view_lifecycle(dev, comp, lib, q4, res, alloc, cb);
            test_root_composed_parent_views(dev, comp, lib, q4, res, alloc, cb);
            test_fit_nonthrash_and_bit_exact(dev, comp, lib, q4, res, alloc, cb);
        }

        defer_drain(UINT64_MAX);
        free(g_defer);
        g_defer = NULL;
        printf("t_w39_metal4_rt_clear_and_fit_views: %d checks, %d failed\n", g_checks, g_fails);
        return g_fails != 0;
    }
}
