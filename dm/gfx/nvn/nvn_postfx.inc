// ReShade FX post-processing pass in the Metal 4 present pipeline (DM_POST_FX / DM_POST_FX_LIB).
// Built-in presets (crt, vibrance, deband, cinema) come from dm/gfx/fx/*.fx compiled offline via
// crosire/reshade (reshadefx) -> SPIR-V -> spirv-cross -> dm/gfx/msl/postfx.metal -> host_msl_gen.h
// (zero runtime MSL source compilation). Optional DM_POST_FX_LIB=/path/to/effect.metallib loads a
// precompiled binary .metallib built by dm/gfx/tools/reshade_fx.py.
// Included by nvn_mtl.m right above present_encode_m4_ex.

typedef struct {
    float crop_rect[4];   // xy = offset, zw = size in UV
    float crop_edge[4];   // xy = min texel center UV, zw = max texel center UV
    float metrics[4];     // xy = 1/src_size, zw = filter target size in px (source crop size when MetalFX is off)
    float params[4];      // x = strength (default 1.0), y = frame_count, zw = 0
} postfx_uniforms_t;

typedef struct {
    id<MTLTexture> tex;
    id<MTLBuffer> ub;
} postfx_off_t;

static inline void postfx_off_free(postfx_off_t *off) {
    if (!off) return;
    if (off->tex) { res_remove(off->tex); off->tex = nil; }
    if (off->ub)  { res_remove(off->ub);  off->ub = nil; }
}

enum { POSTFX_SLOTS = 12, POSTFX_PSO_CACHE = 24, POSTFX_RETIRE_CAP = 8 };
enum { PFX_WHY_OK = 0, PFX_WHY_FORMAT = 1, PFX_WHY_FAILED = 2 };

typedef struct {
    MTLPixelFormat fmt;
    int mode;
    int failed;
    id<MTLRenderPipelineState> pso;
} postfx_pso_slot_t;

typedef struct {
    id<MTLTexture> tex;
    uint64_t ticket;
    int alloc_i;
    int ran;
} postfx_retired_t;

static _Atomic int g_postfx_mode = -1;
static _Atomic int g_postfx_req = -1;
static _Atomic int g_postfx_why = PFX_WHY_OK;
static os_unfair_lock g_postfx_pso_lk = OS_UNFAIR_LOCK_INIT;
static postfx_pso_slot_t g_postfx_psos[POSTFX_PSO_CACHE];
static int g_postfx_pso_n;
static id<MTLLibrary> g_postfx_custom_lib;
static char g_postfx_custom_path[1024];
static int g_postfx_custom_tried;

// Live present state (present / display-link thread)
static id<MTLTexture> g_postfx_tex;
static MTLPixelFormat g_postfx_tex_pf;
static NSUInteger g_postfx_tex_w, g_postfx_tex_h;
static postfx_retired_t g_postfx_retired[POSTFX_RETIRE_CAP];
static int g_postfx_retired_n;
static id<MTLBuffer> g_postfx_ub[POSTFX_SLOTS];
static id<MTL4ArgumentTable> g_postfx_at;
static MTL4RenderPassDescriptor *g_postfx_rp;
static _Atomic uint64_t g_postfx_frame_seq;
static _Atomic uint64_t g_postfx_live_slot;
static uint64_t g_postfx_last_ticket, g_postfx_idle;
static int g_postfx_last_alloc, g_postfx_ran;
static int g_postfx_ran_this_present;
static __thread int t_postfx_ran_last;

static int present_ticket_done(int alloc_i, uint64_t ticket);
static int fg_pfx_busy(void);
static int rep_pfx_busy(void);

int mtl_present_postfx_why(void) {
    return atomic_load_explicit(&g_postfx_why, memory_order_relaxed);
}

static inline void postfx_why_set(int live, int why) {
    if (live) atomic_store_explicit(&g_postfx_why, why, memory_order_relaxed);
}

static int postfx_retire_drain(void) {
    if (g_postfx_retired_n <= 0) return 0;
    int fg_busy = fg_pfx_busy(), rep_busy = rep_pfx_busy();
    int keep = 0, dropped = 0;
    for (int i = 0; i < g_postfx_retired_n; i++) {
        postfx_retired_t *e = &g_postfx_retired[i];
        int done = (!e->ran || present_ticket_done(e->alloc_i, e->ticket)) && !fg_busy && !rep_busy;
        if (done) {
            if (e->tex) { res_remove(e->tex); e->tex = nil; dropped = 1; }
        } else {
            g_postfx_retired[keep++] = *e;
        }
    }
    for (int i = keep; i < g_postfx_retired_n; i++) g_postfx_retired[i] = (postfx_retired_t){0};
    g_postfx_retired_n = keep;
    if (dropped) res_commit();
    return dropped;
}

void mtl_present_postfx_set(const char *mode) {
    int v = postfx_parse(mode);
    if (v < 0) {
        MLOG("[RED] present visual filter: %s from the in-game menu is not off, crt, vibrance, deband, cinema or custom; ignored",
             mode ? mode : "(none)");
        return;
    }
    up_post(&g_postfx_req, v);
}

static int postfx_mode(int live) {
    int want = -1, v = up_now(&g_postfx_mode, &g_postfx_req, live, &want);
    if (v >= 0) return v;
    int was = atomic_load_explicit(&g_postfx_mode, memory_order_relaxed);
    if ((v = want) < 0) {
        char e[64];
        int set = front_env_copy("DM_POST_FX", e, sizeof e) && *e;
        v = set ? postfx_parse(e) : POSTFX_OFF;
        if (v < 0) {
            MLOG("[RED] DM_POST_FX=%s: expected off, crt, vibrance, deband, cinema or custom; keeping off", e);
            v = POSTFX_OFF;
        }
        if (!set) {
            char libp[1024];
            if (front_env_copy("DM_POST_FX_LIB", libp, sizeof libp) && libp[0]) v = POSTFX_CUSTOM;
        }
    }
    static const char *const names[] = {"off", "crt", "vibrance", "deband", "cinema", "custom"};
    if (v != was) MLOG("present visual filter (%s): %s", want >= 0 ? "in-game menu" : "DM_POST_FX", names[v >= 0 && v <= POSTFX_CUSTOM ? v : 0]);
    up_set(&g_postfx_mode, v);
    return v;
}

static id<MTLRenderPipelineState> postfx_pipeline_for(int mode, MTLPixelFormat fmt) {
    if (mode <= POSTFX_OFF || mode > POSTFX_CUSTOM) return nil;
    char cur_libp[1024] = "";
    int custom_changed = 0;
    if (mode == POSTFX_CUSTOM) {
        if (!front_env_copy("DM_POST_FX_LIB", cur_libp, sizeof cur_libp)) cur_libp[0] = '\0';
        os_unfair_lock_lock(&g_postfx_pso_lk);
        custom_changed = !g_postfx_custom_tried || strcmp(cur_libp, g_postfx_custom_path) != 0;
        if (custom_changed) {
            g_postfx_custom_tried = 1;
            strlcpy(g_postfx_custom_path, cur_libp, sizeof g_postfx_custom_path);
            g_postfx_custom_lib = nil;
            int keep = 0;
            for (int i = 0; i < g_postfx_pso_n; i++) {
                if (g_postfx_psos[i].mode != POSTFX_CUSTOM) g_postfx_psos[keep++] = g_postfx_psos[i];
            }
            for (int i = keep; i < g_postfx_pso_n; i++) g_postfx_psos[i] = (postfx_pso_slot_t){0};
            g_postfx_pso_n = keep;
            if (cur_libp[0]) {
                struct stat st;
                if (stat(cur_libp, &st) != 0 || !S_ISREG(st.st_mode)) {
                    MLOG("[RED] present visual filter: DM_POST_FX_LIB=%s is not a readable regular file", cur_libp);
                } else {
                    NSError *le = nil;
                    NSURL *u = [NSURL fileURLWithPath:@(cur_libp)];
                    g_postfx_custom_lib = [g_dev newLibraryWithURL:u error:&le];
                    if (!g_postfx_custom_lib) {
                        MLOG("[RED] present visual filter: failed to load DM_POST_FX_LIB=%s (%s)",
                             cur_libp, le ? le.localizedDescription.UTF8String : "no error given");
                    } else {
                        MLOG("present visual filter: loaded custom ReShade FX metallib %s", cur_libp);
                    }
                }
            }
        }
        os_unfair_lock_unlock(&g_postfx_pso_lk);
    }

    os_unfair_lock_lock(&g_postfx_pso_lk);
    for (int i = 0; i < g_postfx_pso_n; i++) {
        if (g_postfx_psos[i].fmt == fmt && g_postfx_psos[i].mode == mode) {
            id<MTLRenderPipelineState> hit = g_postfx_psos[i].failed ? nil : g_postfx_psos[i].pso;
            os_unfair_lock_unlock(&g_postfx_pso_lk);
            return hit;
        }
    }
    id<MTLLibrary> custom_lib = (mode == POSTFX_CUSTOM) ? g_postfx_custom_lib : nil;
    os_unfair_lock_unlock(&g_postfx_pso_lk);

    NSError *e = nil;
    id<MTLLibrary> lib = nil;
    NSString *fs_name = nil;
    if (mode == POSTFX_CUSTOM) {
        lib = custom_lib;
        fs_name = @"fs_postfx_custom";
    } else {
        lib = host_lib("postfx", &e);
        static NSString *const k_fns[] = {nil, @"fs_postfx_crt", @"fs_postfx_vibrance", @"fs_postfx_deband", @"fs_postfx_cinema"};
        fs_name = k_fns[mode];
    }
    id<MTLRenderPipelineState> pso = (lib && fs_name) ? host_rps(lib, @"vs_postfx", fs_name, 1, &fmt, nil, 1, &e) : nil;
    if (!pso && lib && fs_name) {
        MLOG("[RED] present visual filter: failed to create pipeline %s (%s)",
             fs_name.UTF8String, e ? e.localizedDescription.UTF8String : "no error given");
    }
    os_unfair_lock_lock(&g_postfx_pso_lk);
    for (int i = 0; i < g_postfx_pso_n; i++) {
        if (g_postfx_psos[i].fmt == fmt && g_postfx_psos[i].mode == mode) {
            id<MTLRenderPipelineState> hit = g_postfx_psos[i].failed ? nil : g_postfx_psos[i].pso;
            os_unfair_lock_unlock(&g_postfx_pso_lk);
            return hit;
        }
    }
    if (g_postfx_pso_n < POSTFX_PSO_CACHE) {
        g_postfx_psos[g_postfx_pso_n++] = (postfx_pso_slot_t){ .fmt = fmt, .mode = mode, .failed = (pso == nil), .pso = pso };
    }
    os_unfair_lock_unlock(&g_postfx_pso_lk);
    return pso;
}

static id<MTLTexture> postfx_encode(id<MTL4CommandBuffer> cb, id<MTLTexture> src, const NSUInteger r[4], MTLPixelFormat out_pf, int mode, int live, postfx_off_t *out_off) {
    if (out_off) { out_off->tex = nil; out_off->ub = nil; }
    if (!cb || !src || mode <= POSTFX_OFF || r[2] == 0 || r[3] == 0) return nil;
    if (!live && !out_off) return nil;   // refuse untracked offscreen allocations so callers cannot leak dst/ub
    id<MTLRenderPipelineState> pso = postfx_pipeline_for(mode, out_pf);
    if (!pso || !g_blit_samp) return nil;

    NSUInteger out_w = r[2], out_h = r[3];
    id<MTLTexture> dst = nil;
    id<MTLBuffer> ub = nil;
    id<MTL4ArgumentTable> at = nil;
    MTL4RenderPassDescriptor *rp = nil;

    if (live) {
        postfx_retire_drain();
        if (!g_postfx_tex || g_postfx_tex_w != out_w || g_postfx_tex_h != out_h || g_postfx_tex_pf != out_pf) {
            if (g_postfx_tex) {
                if (!g_postfx_ran && !fg_pfx_busy() && !rep_pfx_busy()) {
                    res_remove(g_postfx_tex);
                    g_postfx_tex = nil;
                } else {
                    if (g_postfx_retired_n >= POSTFX_RETIRE_CAP) {
                        postfx_retire_drain();
                        if (g_postfx_retired_n >= POSTFX_RETIRE_CAP) return nil;
                    }
                    g_postfx_retired[g_postfx_retired_n++] = (postfx_retired_t){
                        .tex = g_postfx_tex,
                        .ticket = g_postfx_last_ticket,
                        .alloc_i = g_postfx_last_alloc,
                        .ran = g_postfx_ran
                    };
                    g_postfx_tex = nil;
                }
                g_postfx_tex_w = g_postfx_tex_h = 0;
                g_postfx_tex_pf = MTLPixelFormatInvalid;
                g_postfx_ran = 0;
                g_present_bvalid &= ~1u;
            }
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:out_pf width:out_w height:out_h mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModePrivate;
            g_postfx_tex = [g_dev newTextureWithDescriptor:td];
            if (!g_postfx_tex) return nil;
            g_postfx_tex.label = @"present visual filter (ReShade FX)";
            g_postfx_tex_w = out_w; g_postfx_tex_h = out_h; g_postfx_tex_pf = out_pf;
            res_add(g_postfx_tex); res_commit();
        }
        int ubs_ready = 1;
        for (int i = 0; i < POSTFX_SLOTS; i++) {
            if (!g_postfx_ub[i]) { ubs_ready = 0; break; }
        }
        if (!ubs_ready) {
            int added = 0;
            for (int i = 0; i < POSTFX_SLOTS; i++) {
                if (g_postfx_ub[i]) continue;
                g_postfx_ub[i] = [g_dev newBufferWithLength:sizeof(postfx_uniforms_t) options:MTLResourceStorageModeShared];
                if (!g_postfx_ub[i]) {
                    for (int j = 0; j < POSTFX_SLOTS; j++) {
                        if (g_postfx_ub[j]) { res_remove(g_postfx_ub[j]); g_postfx_ub[j] = nil; }
                    }
                    res_commit();
                    return nil;
                }
                res_add(g_postfx_ub[i]);
                added = 1;
            }
            if (added) res_commit();
        }
        if (!g_postfx_at) {
            MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
            ad.maxTextureBindCount = 1; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 1; ad.initializeBindings = YES;
            NSError *ae = nil;
            g_postfx_at = [g_dev newArgumentTableWithDescriptor:ad error:&ae];
            if (!g_postfx_at) return nil;
        }
        if (!g_postfx_rp) {
            g_postfx_rp = [MTL4RenderPassDescriptor new];
            g_postfx_rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            g_postfx_rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        }
        uint64_t slot = atomic_fetch_add_explicit(&g_postfx_live_slot, 1, memory_order_relaxed);
        dst = g_postfx_tex;
        ub = g_postfx_ub[slot % POSTFX_SLOTS];
        at = g_postfx_at;
        rp = g_postfx_rp;
    } else {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:out_pf width:out_w height:out_h mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        dst = [g_dev newTextureWithDescriptor:td];
        ub = [g_dev newBufferWithLength:sizeof(postfx_uniforms_t) options:MTLResourceStorageModeShared];
        MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
        ad.maxTextureBindCount = 1; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 1; ad.initializeBindings = YES;
        NSError *ae = nil;
        at = [g_dev newArgumentTableWithDescriptor:ad error:&ae];
        rp = [MTL4RenderPassDescriptor new];
        if (!dst || !ub || !at || !rp) return nil;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    }

    float sw = (float)src.width, sh = (float)src.height;
    float cx = (float)r[0], cy = (float)r[1], cw = (float)r[2], ch = (float)r[3];
    uint64_t fseq = atomic_fetch_add_explicit(&g_postfx_frame_seq, 1, memory_order_relaxed);
    postfx_uniforms_t *u = (postfx_uniforms_t *)ub.contents;
    u->crop_rect[0] = cx / sw; u->crop_rect[1] = cy / sh;
    u->crop_rect[2] = cw / sw; u->crop_rect[3] = ch / sh;
    u->crop_edge[0] = (cx + 0.5f) / sw; u->crop_edge[1] = (cy + 0.5f) / sh;
    u->crop_edge[2] = (cx + cw - 0.5f) / sw; u->crop_edge[3] = (cy + ch - 0.5f) / sh;
    u->metrics[0] = 1.0f / sw; u->metrics[1] = 1.0f / sh;
    u->metrics[2] = (float)out_w; u->metrics[3] = (float)out_h;
    u->params[0] = 1.0f;
    u->params[1] = (float)(fseq & 0xFFFFu);
    u->params[2] = 0.0f; u->params[3] = 0.0f;

    rp.colorAttachments[0].texture = dst;
    id<MTL4RenderCommandEncoder> pen = [cb renderCommandEncoderWithDescriptor:rp];
    rp.colorAttachments[0].texture = nil;
    if (!pen) return nil;
    [pen barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageFragment visibilityOptions:present_src_vis(src)];
    [pen setViewport:(MTLViewport){0, 0, (double)out_w, (double)out_h, 0, 1}];
    [pen setRenderPipelineState:pso];
    [at setTexture:src.gpuResourceID atIndex:0];
    [at setSamplerState:g_blit_samp.gpuResourceID atIndex:0];
    [at setAddress:ub.gpuAddress atIndex:0];
    [pen setArgumentTable:at atStages:MTLRenderStageFragment];
    [pen drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [pen endEncoding];
    if (live) {
        g_postfx_ran_this_present = 1;
        t_postfx_ran_last = 1;
    } else {
        res_add(dst); res_add(ub); res_commit();
        out_off->tex = dst;
        out_off->ub = ub;
    }
    return dst;
}

static int postfx_idle_step(uint64_t ticket, int alloc_i, uint64_t wait, int req) {
    postfx_retire_drain();
    if (g_postfx_ran_this_present) {
        g_postfx_last_ticket = ticket;
        g_postfx_last_alloc = alloc_i;
        g_postfx_ran = 1;
        g_postfx_idle = 0;
        g_postfx_ran_this_present = 0;
        return 0;
    }
    g_postfx_idle++;
    int pfx_gen = g_postfx_tex && (fg_pfx_busy() || rep_pfx_busy());
    int busy = (g_postfx_ran && !present_ticket_done(g_postfx_last_alloc, g_postfx_last_ticket)) || pfx_gen;
    if (req && g_postfx_tex && g_postfx_idle >= 1 && busy) {
        return 1;
    }
    if (g_postfx_tex && g_postfx_idle >= wait && !busy) {
        uint64_t z = g_postfx_tex.allocatedSize;
        res_remove(g_postfx_tex);
        g_postfx_tex = nil;
        g_postfx_tex_w = g_postfx_tex_h = 0;
        g_postfx_tex_pf = MTLPixelFormatInvalid;
        g_present_bvalid &= ~1u;
        res_commit();
        g_postfx_ran = 0;
        atomic_fetch_add(&g_present_fx_freed, 1);
        atomic_fetch_add(&g_present_fx_freed_bytes, z);
        MLOG("present visual filter: off for %llu presents, ReShade FX target released (%.1f MB)%s",
             (unsigned long long)g_postfx_idle, z / 1048576.0, req ? ", for a memory trim" : "");
    }
    return 0;
}
