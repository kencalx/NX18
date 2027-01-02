// ZeroFG 1.4 (ReallyZero, Apache-2.0) Metal 4.1 color-only x2 and x4 Multi C.O.M.B.O. frame generation.
// Included inside dm/gfx/nvn/nvn_framegen.inc; compiles offline via dm/gfx/msl/zerofg.metal (host_msl_lib "zerofg").
// Works without 3D depth or engine motion vectors (supports 2D/sprite/non-upscaler games and 30 -> 120 Hz x4).

typedef struct {
    int32_t a[4];
    int32_t b[4];
    int32_t c[4];
    float p[4];
} zfg_push_t;

typedef struct {
    uint32_t w, h, nx, ny;
    int32_t flow0, flow1;
} zfg_level_t;

enum {
    ZFG_PATCH = 8,
    ZFG_STRIDE = 4,
    ZFG_FLOW_MAX_W = 400,
    ZFG_CAM_SHIFTS = 25 * 25,
    ZFG_HDR_BYTES = 64,
    ZFG_MAX_LEVELS = 16,
    ZFG_PUSH_CAP = 16384,   // 256 x 64-byte aligned Push slots per FG_OUT_RING
};

static inline uint32_t zfg_groups_u(uint32_t n, uint32_t g) { return (n + g - 1u) / g; }

static int g_zfg_init_state;   // 0 uninit, 1 ok, 2 failed
static id<MTLComputePipelineState> g_zfg_ps_down, g_zfg_ps_down_b, g_zfg_ps_cam;
static id<MTLComputePipelineState> g_zfg_ps_patch[2], g_zfg_ps_dense[2], g_zfg_ps_fine[2];
static id<MTLComputePipelineState> g_zfg_ps_cut, g_zfg_ps_fill, g_zfg_ps_vote, g_zfg_ps_ends;
static id<MTLComputePipelineState> g_zfg_ps_final, g_zfg_ps_final_all3, g_zfg_ps_clist, g_zfg_ps_clean;
static id<MTLComputePipelineState> g_zfg_ps_clist_wide, g_zfg_ps_clean_wide;
static id<MTL4ArgumentTable> g_zfg_at;
static id<MTLSamplerState> g_zfg_samp;

static uint32_t g_zfg_W, g_zfg_H, g_zfg_nlevels, g_zfg_finest, g_zfg_flow_vectors, g_zfg_max_patches;
static MTLPixelFormat g_zfg_src_pf;
static uint32_t g_zfg_alloc_pics;
static zfg_level_t g_zfg_levels[ZFG_MAX_LEVELS];

static id<MTLBuffer> g_zfg_flow_buf, g_zfg_patch_buf, g_zfg_clean_buf, g_zfg_cut_stat, g_zfg_rule_buf, g_zfg_dummy_buf;
static id<MTLBuffer> g_zfg_push[FG_OUT_RING];
static id<MTLTexture> g_zfg_pyr_a[ZFG_MAX_LEVELS], g_zfg_pyr_b[ZFG_MAX_LEVELS];
static id<MTLTexture> g_zfg_flow_img[2], g_zfg_fill_img[2], g_zfg_middle_img[3];
static id<MTLTexture> g_zfg_prev_col, g_zfg_prev_col_lin;
static id<MTLTexture> g_zfg_out[3], g_zfg_out_view[3];

static uint32_t g_zfg_pyramid_a, g_zfg_hud_pair;
static int g_zfg_have_last, g_zfg_repaired_last, g_zfg_pyr_valid, g_zfg_prev_valid, g_zfg_rules_dirty;
static uint64_t g_zfg_prev_ticket;
static _Atomic uint64_t g_fg_zfg_runs, g_fg_zfg_4x_runs;

// Multi-frame x4 (30 -> 120 Hz) cached generated-slot state (under g_pq_mu)
static int g_fg_multi_next, g_fg_multi_total;
static int g_fg_multi_partial, g_fg_multi_scale_in;
static NSUInteger g_fg_multi_r[4];
static int g_fg_multi_crop[4];
static id<MTLTexture> g_fg_multi_src;

static void fg_clear_multi_pending_locked(void) {
    g_fg_multi_next = 0;
    g_fg_multi_total = 0;
    g_fg_multi_src = nil;
}

static inline uint32_t zfg_tile_flag_bytes(uint32_t w, uint32_t h) {
    return zfg_groups_u(w, 16u) * zfg_groups_u(h, 16u) * 4u;
}
static inline uint32_t zfg_tile_words(uint32_t w, uint32_t h) {
    uint32_t t = zfg_groups_u(w, 16u) * zfg_groups_u(h, 16u);
    return 4u * (zfg_groups_u(t, 4u) + t);
}
static inline uint32_t zfg_picture_bytes(uint32_t w, uint32_t h) {
    return (ZFG_HDR_BYTES + zfg_tile_words(w, h) * 4u + 255u) & ~255u;
}
static inline int32_t zfg_hud_blend_word(uint32_t w, uint32_t h) {
    return (int32_t)(zfg_groups_u(w, 4u) | (zfg_groups_u(h, 4u) << 12) | (1u << 24));
}

static id<MTLComputePipelineState> fg_zfg_make_pso(id<MTL4Compiler> comp, id<MTLLibrary> lib, NSString *name,
                                                   int has_dir, int32_t dir_val,
                                                   int has_opts, int32_t opts_val,
                                                   const float *times, int n_times, NSError **err) {
    MTLFunctionConstantValues *fcv = nil;
    if (has_dir || has_opts || n_times > 0) {
        fcv = [MTLFunctionConstantValues new];
        if (has_dir) [fcv setConstantValue:&dir_val type:MTLDataTypeInt atIndex:0];
        if (has_opts) [fcv setConstantValue:&opts_val type:MTLDataTypeInt atIndex:1];
        for (int i = 0; i < n_times; i++) {
            [fcv setConstantValue:&times[i] type:MTLDataTypeFloat atIndex:(NSUInteger)(3 + i)];
        }
    }
    return host_msl_cps_simd(comp, lib, name, fcv, err);
}

static int fg_zfg_init(void) {
    if (g_zfg_init_state) return g_zfg_init_state == 1;
    if (!g_dev) return 0;
    NSError *e = nil;
    id<MTLLibrary> lib = host_msl_lib(g_dev, "zerofg", &e);
    id<MTL4Compiler> comp = lib ? mtl_comp4() : nil;
    if (!lib || !comp) {
        g_zfg_init_state = 2;
        MLOG("[RED] frame generation (ZeroFG): cannot load zerofg host shader library: %s", e ? e.localizedDescription.UTF8String : "no error");
        return 0;
    }
    const int32_t fin_opts = 1 | 2 | 64 | 1024 | 2048 | 4096 | 8192;
    const float t_all3[3] = {0.25f, 0.50f, 0.75f};
    g_zfg_ps_down      = fg_zfg_make_pso(comp, lib, @"zfg_down",         0, 0, 1, 4,        NULL, 0, &e);
    g_zfg_ps_down_b    = fg_zfg_make_pso(comp, lib, @"zfg_down",         0, 0, 1, 6,        NULL, 0, &e);
    g_zfg_ps_cam       = fg_zfg_make_pso(comp, lib, @"zfg_cam_r",        0, 0, 0, 0,        NULL, 0, &e);
    g_zfg_ps_patch[0]  = fg_zfg_make_pso(comp, lib, @"zfg_patch_r",      1, 0, 0, 0,        NULL, 0, &e);
    g_zfg_ps_patch[1]  = fg_zfg_make_pso(comp, lib, @"zfg_patch_r",      1, 1, 0, 0,        NULL, 0, &e);
    g_zfg_ps_dense[0]  = fg_zfg_make_pso(comp, lib, @"zfg_dense_r",      1, 0, 1, 1,        NULL, 0, &e);
    g_zfg_ps_dense[1]  = fg_zfg_make_pso(comp, lib, @"zfg_dense_r",      1, 1, 1, 1,        NULL, 0, &e);
    g_zfg_ps_fine[0]   = fg_zfg_make_pso(comp, lib, @"zfg_fine_apple32", 1, 0, 0, 0,        NULL, 0, &e);
    g_zfg_ps_fine[1]   = fg_zfg_make_pso(comp, lib, @"zfg_fine_apple32", 1, 1, 0, 0,        NULL, 0, &e);
    g_zfg_ps_cut       = fg_zfg_make_pso(comp, lib, @"zfg_cut",          0, 0, 0, 0,        NULL, 0, &e);
    g_zfg_ps_fill      = fg_zfg_make_pso(comp, lib, @"zfg_fill",         0, 0, 0, 0,        NULL, 0, &e);
    g_zfg_ps_vote      = fg_zfg_make_pso(comp, lib, @"zfg_vote",         0, 0, 0, 0,        NULL, 0, &e);
    g_zfg_ps_ends      = fg_zfg_make_pso(comp, lib, @"zfg_ends",         0, 0, 0, 0,        NULL, 0, &e);
    g_zfg_ps_final     = fg_zfg_make_pso(comp, lib, @"zfg_final_r",      0, 0, 1, fin_opts, NULL, 0, &e);
    g_zfg_ps_final_all3= fg_zfg_make_pso(comp, lib, @"zfg_final_all_r",  1, 3, 1, fin_opts, t_all3, 3, &e);
    g_zfg_ps_clist     = fg_zfg_make_pso(comp, lib, @"zfg_clist_r",      0, 0, 1, 0,        NULL, 0, &e);
    g_zfg_ps_clean     = fg_zfg_make_pso(comp, lib, @"zfg_clean_r",      0, 0, 1, 1,        NULL, 0, &e);
    g_zfg_ps_clist_wide= fg_zfg_make_pso(comp, lib, @"zfg_clist_r",      0, 0, 1, 4,        NULL, 0, &e);
    g_zfg_ps_clean_wide= fg_zfg_make_pso(comp, lib, @"zfg_clean_r",      0, 0, 1, 1 | 4,    NULL, 0, &e);

    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxBufferBindCount = 5;
    ad.maxTextureBindCount = 12;
    ad.maxSamplerStateBindCount = 6;
    ad.initializeBindings = YES;
    ad.label = @"fg_zfg_at";
    g_zfg_at = [g_dev newArgumentTableWithDescriptor:ad error:&e];

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.normalizedCoordinates = YES;
    sd.supportArgumentBuffers = YES;
    g_zfg_samp = [g_dev newSamplerStateWithDescriptor:sd];

    if (!g_zfg_ps_down || !g_zfg_ps_down_b || !g_zfg_ps_cam ||
        !g_zfg_ps_patch[0] || !g_zfg_ps_patch[1] || !g_zfg_ps_dense[0] || !g_zfg_ps_dense[1] ||
        !g_zfg_ps_fine[0] || !g_zfg_ps_fine[1] || !g_zfg_ps_cut || !g_zfg_ps_fill ||
        !g_zfg_ps_vote || !g_zfg_ps_ends || !g_zfg_ps_final || !g_zfg_ps_final_all3 ||
        !g_zfg_ps_clist || !g_zfg_ps_clean || !g_zfg_at || !g_zfg_samp) {
        goto fail;
    }
    if (g_zfg_ps_clean.maxTotalThreadsPerThreadgroup < 256 ||
        g_zfg_ps_fine[0].threadExecutionWidth != 32 || g_zfg_ps_fine[1].threadExecutionWidth != 32) {
        goto fail;
    }
    {
        id<MTLComputePipelineState> req64[] = {
            g_zfg_ps_down, g_zfg_ps_down_b, g_zfg_ps_cam,
            g_zfg_ps_patch[0], g_zfg_ps_patch[1], g_zfg_ps_dense[0], g_zfg_ps_dense[1],
            g_zfg_ps_fine[0], g_zfg_ps_fine[1], g_zfg_ps_cut, g_zfg_ps_fill,
            g_zfg_ps_vote, g_zfg_ps_ends, g_zfg_ps_final, g_zfg_ps_final_all3,
            g_zfg_ps_clist
        };
        for (size_t i = 0; i < sizeof(req64) / sizeof(req64[0]); i++) {
            if (req64[i].maxTotalThreadsPerThreadgroup < 64) goto fail;
        }
    }
    if (!g_zfg_ps_clist_wide || !g_zfg_ps_clean_wide ||
        g_zfg_ps_clist_wide.maxTotalThreadsPerThreadgroup < 64 ||
        g_zfg_ps_clean_wide.maxTotalThreadsPerThreadgroup < 256) {
        g_zfg_ps_clist_wide = nil;
        g_zfg_ps_clean_wide = nil;
    }
    g_zfg_init_state = 1;
    MLOG("frame generation (ZeroFG 1.4): Metal 4.1 Apple-32 SIMD pipelines initialized (x2 + x4 Multi C.O.M.B.O.)");
    return 1;
fail:
    g_zfg_init_state = 2;
    MLOG("[RED] frame generation (ZeroFG): pipeline init failed: %s", e ? e.localizedDescription.UTF8String : "PSO missing or threadgroup/SIMD constraints violated");
    return 0;
}

static void fg_zfg_release_working(int64_t *bytes_out) {
    int64_t b = 0;
    id<MTLBuffer> bufs[6] = {g_zfg_flow_buf, g_zfg_patch_buf, g_zfg_clean_buf, g_zfg_cut_stat, g_zfg_rule_buf, g_zfg_dummy_buf};
    for (int i = 0; i < 6; i++) if (bufs[i]) { b += (int64_t)bufs[i].allocatedSize; res_remove(bufs[i]); }
    g_zfg_flow_buf = g_zfg_patch_buf = g_zfg_clean_buf = g_zfg_cut_stat = g_zfg_rule_buf = g_zfg_dummy_buf = nil;
    for (int i = 0; i < FG_OUT_RING; i++) {
        if (g_zfg_push[i]) { b += (int64_t)g_zfg_push[i].allocatedSize; res_remove(g_zfg_push[i]); g_zfg_push[i] = nil; }
    }
    for (int l = 0; l < ZFG_MAX_LEVELS; l++) {
        if (g_zfg_pyr_a[l]) { b += (int64_t)g_zfg_pyr_a[l].allocatedSize; res_remove(g_zfg_pyr_a[l]); g_zfg_pyr_a[l] = nil; }
        if (g_zfg_pyr_b[l]) { b += (int64_t)g_zfg_pyr_b[l].allocatedSize; res_remove(g_zfg_pyr_b[l]); g_zfg_pyr_b[l] = nil; }
    }
    for (int i = 0; i < 2; i++) {
        if (g_zfg_flow_img[i]) { b += (int64_t)g_zfg_flow_img[i].allocatedSize; res_remove(g_zfg_flow_img[i]); g_zfg_flow_img[i] = nil; }
        if (g_zfg_fill_img[i]) { b += (int64_t)g_zfg_fill_img[i].allocatedSize; res_remove(g_zfg_fill_img[i]); g_zfg_fill_img[i] = nil; }
    }
    for (int k = 0; k < 3; k++) {
        if (g_zfg_middle_img[k]) { b += (int64_t)g_zfg_middle_img[k].allocatedSize; res_remove(g_zfg_middle_img[k]); g_zfg_middle_img[k] = nil; }
        if (g_zfg_out_view[k] && g_zfg_out_view[k] != g_zfg_out[k]) res_remove(g_zfg_out_view[k]);
        g_zfg_out_view[k] = nil;
        if (g_zfg_out[k]) { b += (int64_t)g_zfg_out[k].allocatedSize; res_remove(g_zfg_out[k]); g_zfg_out[k] = nil; }
    }
    if (g_zfg_prev_col_lin && g_zfg_prev_col_lin != g_zfg_prev_col) res_remove(g_zfg_prev_col_lin);
    g_zfg_prev_col_lin = nil;
    if (g_zfg_prev_col) { b += (int64_t)g_zfg_prev_col.allocatedSize; res_remove(g_zfg_prev_col); g_zfg_prev_col = nil; }
    g_zfg_W = g_zfg_H = g_zfg_nlevels = g_zfg_finest = g_zfg_flow_vectors = g_zfg_max_patches = g_zfg_alloc_pics = 0;
    g_zfg_src_pf = MTLPixelFormatInvalid;
    g_zfg_pyramid_a = g_zfg_hud_pair = 0;
    g_zfg_have_last = g_zfg_repaired_last = g_zfg_pyr_valid = g_zfg_prev_valid = 0;
    g_zfg_rules_dirty = 1;
    g_zfg_prev_ticket = 0;
    if (bytes_out) *bytes_out += b;
}

static int fg_zfg_link_held(void) {
    return g_zfg_flow_buf != nil || g_zfg_prev_col != nil || g_zfg_out[0] != nil || g_zfg_push[0] != nil;
}

static int fg_zfg_ensure_res(NSUInteger w, NSUInteger h, MTLPixelFormat src_pf, uint32_t pictures, int ai) {
    if (w < 64 || h < 64 || pictures < 1 || pictures > 3) return 0;
    if ((w > 4080 || h > 4080) && (!g_zfg_ps_clist_wide || !g_zfg_ps_clean_wide)) return 0;
    MTLPixelFormat lin_pf = pf_srgb_linear(src_pf);
    int out_is_srgb = lin_pf != MTLPixelFormatInvalid;
    MTLPixelFormat rw_pf = out_is_srgb ? lin_pf : src_pf;
    int is_hdr = (present_src_hdr_kind(src_pf) > 0) || (src_pf == MTLPixelFormatRGBA16Float);
    MTLPixelFormat mid_pf = is_hdr ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGB10A2Unorm;

    int shrink_pics = (g_zfg_alloc_pics > pictures && !fg_gen_in_flight(0));
    if (g_zfg_W != (uint32_t)w || g_zfg_H != (uint32_t)h || g_zfg_src_pf != src_pf || g_zfg_alloc_pics < pictures || shrink_pics) {
        // Wait for any in-flight early/pres CB before reallocating working resources on resize/mode switch
        if (fg_gen_in_flight(100000000ull)) return 0;
        fg_zfg_release_working(NULL);
        g_zfg_W = (uint32_t)w;
        g_zfg_H = (uint32_t)h;
        g_zfg_src_pf = src_pf;
        g_zfg_alloc_pics = pictures;

        // PlanLevels (exact mirror of ZeroFG 1.4 df_context.cc)
        g_zfg_nlevels = 1;
        g_zfg_levels[0] = (zfg_level_t){(uint32_t)w, (uint32_t)h, 1, 1, 0, 0};
        while (MIN(g_zfg_levels[g_zfg_nlevels - 1].w, g_zfg_levels[g_zfg_nlevels - 1].h) > (2u * ZFG_PATCH + 8u) &&
               g_zfg_nlevels < ZFG_MAX_LEVELS) {
            uint32_t pw = g_zfg_levels[g_zfg_nlevels - 1].w;
            uint32_t ph = g_zfg_levels[g_zfg_nlevels - 1].h;
            g_zfg_levels[g_zfg_nlevels] = (zfg_level_t){(pw + 1u) / 2u, (ph + 1u) / 2u, 1, 1, 0, 0};
            g_zfg_nlevels++;
        }
        uint32_t finest = 1;
        while (finest < 3 && (g_zfg_W >> finest) > ZFG_FLOW_MAX_W) finest++;
        if (finest >= g_zfg_nlevels) finest = g_zfg_nlevels - 1u;
        g_zfg_finest = finest;

        int32_t flow = 0;
        uint32_t max_p = 1;
        for (uint32_t i = 1; i < g_zfg_nlevels; i++) {
            zfg_level_t *L = &g_zfg_levels[i];
            L->nx = L->w >= ZFG_PATCH ? (L->w - ZFG_PATCH + ZFG_STRIDE - 1u) / ZFG_STRIDE + 1u : 1u;
            L->ny = L->h >= ZFG_PATCH ? (L->h - ZFG_PATCH + ZFG_STRIDE - 1u) / ZFG_STRIDE + 1u : 1u;
            if (i >= finest) {
                L->flow0 = flow;
                L->flow1 = flow + (int32_t)(L->w * L->h);
                flow += (int32_t)(2u * L->w * L->h);
                if (L->nx * L->ny > max_p) max_p = L->nx * L->ny;
            }
        }
        g_zfg_flow_vectors = (uint32_t)flow;
        g_zfg_max_patches = max_p;

        const zfg_level_t F = g_zfg_levels[g_zfg_finest];
        g_zfg_flow_buf = [g_dev newBufferWithLength:(NSUInteger)(g_zfg_flow_vectors + F.w * F.h) * 8ul options:MTLResourceStorageModePrivate];
        g_zfg_patch_buf = [g_dev newBufferWithLength:(NSUInteger)g_zfg_max_patches * 32ul options:MTLResourceStorageModePrivate];
        g_zfg_clean_buf = [g_dev newBufferWithLength:(NSUInteger)zfg_picture_bytes(g_zfg_W, g_zfg_H) * 3ul options:MTLResourceStorageModeShared];
        g_zfg_cut_stat = [g_dev newBufferWithLength:(NSUInteger)FG_OUT_RING * 16ul options:MTLResourceStorageModeShared];
        g_zfg_rule_buf = [g_dev newBufferWithLength:(NSUInteger)F.w * F.h * 4ul options:MTLResourceStorageModePrivate];
        g_zfg_dummy_buf = [g_dev newBufferWithLength:256 options:MTLResourceStorageModePrivate];
        if (!g_zfg_flow_buf || !g_zfg_patch_buf || !g_zfg_clean_buf || !g_zfg_cut_stat || !g_zfg_rule_buf || !g_zfg_dummy_buf) {
            fg_zfg_release_working(NULL);
            return 0;
        }
        memset(g_zfg_cut_stat.contents, 0, (size_t)FG_OUT_RING * 16u);
        g_zfg_flow_buf.label = @"zfg flow"; res_add(g_zfg_flow_buf);
        g_zfg_patch_buf.label = @"zfg patch"; res_add(g_zfg_patch_buf);
        g_zfg_clean_buf.label = @"zfg clean"; res_add(g_zfg_clean_buf);
        g_zfg_cut_stat.label = @"zfg cut stat"; res_add(g_zfg_cut_stat);
        g_zfg_rule_buf.label = @"zfg rules"; res_add(g_zfg_rule_buf);
        g_zfg_dummy_buf.label = @"zfg dummy"; res_add(g_zfg_dummy_buf);

        MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        for (uint32_t l = 0; l < g_zfg_nlevels; l++) {
            uint32_t lw = (l == 0) ? 1u : g_zfg_levels[l].w;
            uint32_t lh = (l == 0) ? 1u : g_zfg_levels[l].h;
            g_zfg_pyr_a[l] = fg_me_tex(nil, MTLPixelFormatR16Float, lw, lh, rw, @"zfg pyr a");
            g_zfg_pyr_b[l] = fg_me_tex(nil, MTLPixelFormatR16Float, lw, lh, rw, @"zfg pyr b");
            if (!g_zfg_pyr_a[l] || !g_zfg_pyr_b[l]) { fg_zfg_release_working(NULL); return 0; }
        }
        for (int i = 0; i < 2; i++) {
            g_zfg_flow_img[i] = fg_me_tex(nil, MTLPixelFormatRGBA16Float, F.w, F.h, rw, @"zfg flow img");
            g_zfg_fill_img[i] = fg_me_tex(nil, MTLPixelFormatRGBA16Float, F.w, F.h, rw, @"zfg fill img");
            if (!g_zfg_flow_img[i] || !g_zfg_fill_img[i]) { fg_zfg_release_working(NULL); return 0; }
        }
        for (uint32_t k = 0; k < pictures; k++) {
            g_zfg_middle_img[k] = fg_me_tex(nil, mid_pf, w, h, rw, @"zfg middle");
            g_zfg_out[k] = fg_me_tex(nil, rw_pf, w, h, rw | (out_is_srgb ? MTLTextureUsagePixelFormatView : 0), @"zfg out");
            if (!g_zfg_middle_img[k] || !g_zfg_out[k]) { fg_zfg_release_working(NULL); return 0; }
            if (out_is_srgb) {
                g_zfg_out_view[k] = [g_zfg_out[k] newTextureViewWithPixelFormat:src_pf];
                if (!g_zfg_out_view[k]) { fg_zfg_release_working(NULL); return 0; }
                res_add(g_zfg_out_view[k]);
            } else {
                g_zfg_out_view[k] = g_zfg_out[k];
            }
        }
        g_zfg_prev_col = fg_me_tex(nil, src_pf, w, h, MTLTextureUsageShaderRead | (out_is_srgb ? MTLTextureUsagePixelFormatView : 0), @"zfg prev col");
        if (!g_zfg_prev_col) { fg_zfg_release_working(NULL); return 0; }
        if (out_is_srgb) {
            g_zfg_prev_col_lin = [g_zfg_prev_col newTextureViewWithPixelFormat:lin_pf];
            if (!g_zfg_prev_col_lin) { fg_zfg_release_working(NULL); return 0; }
            res_add(g_zfg_prev_col_lin);
        } else {
            g_zfg_prev_col_lin = g_zfg_prev_col;
        }
        g_zfg_rules_dirty = 1;
        g_zfg_prev_valid = 0;
        g_zfg_pyr_valid = 0;
    }
    if (!g_zfg_push[ai]) {
        g_zfg_push[ai] = [g_dev newBufferWithLength:ZFG_PUSH_CAP options:MTLResourceStorageModeShared];
        if (!g_zfg_push[ai]) return 0;
        g_zfg_push[ai].label = @"zfg push";
        res_add(g_zfg_push[ai]);
    }
    return 1;
}

static inline uint64_t fg_zfg_push_write(int ai, uint32_t *off, const zfg_push_t *p) {
    uint32_t cur = *off;
    if (cur + 64u > ZFG_PUSH_CAP) {
        static int once;
        if (!once++) MLOG("[RED] frame generation (ZeroFG): push buffer overflow (%u > %u)", cur + 64u, (unsigned)ZFG_PUSH_CAP);
        return g_zfg_push[ai].gpuAddress;
    }
    memcpy((uint8_t *)g_zfg_push[ai].contents + cur, p, sizeof(*p));
    *off = cur + 64u;
    return g_zfg_push[ai].gpuAddress + cur;
}

static inline MTLResourceID fg_zfg_bank_rid(uint32_t bank, uint32_t l) {
    return (bank == 0 ? g_zfg_pyr_a[l] : g_zfg_pyr_b[l]).gpuResourceID;
}

static void fg_zfg_encode_m4(id<MTL4ComputeCommandEncoder> ce, MTLResourceID realA_rid, MTLResourceID realB_rid,
                             uint32_t pictures, int consecutive, int ai) {
    int reuse = consecutive && g_zfg_pyr_valid;
    if (reuse) g_zfg_pyramid_a = 1u - g_zfg_pyramid_a;
    else g_zfg_pyramid_a = 0;
    uint32_t bankA = g_zfg_pyramid_a, bankB = 1u - g_zfg_pyramid_a;
    g_zfg_repaired_last = g_zfg_repaired_last && g_zfg_have_last;

    uint32_t pic_bytes = zfg_picture_bytes(g_zfg_W, g_zfg_H);
    uint32_t clr_bytes = ZFG_HDR_BYTES + zfg_tile_flag_bytes(g_zfg_W, g_zfg_H);
    for (uint32_t k = 0; k < pictures; k++) {
        [ce fillBuffer:g_zfg_clean_buf range:NSMakeRange((NSUInteger)k * pic_bytes, clr_bytes) value:0];
    }
    if (g_zfg_rules_dirty) {
        [ce fillBuffer:g_zfg_rule_buf range:NSMakeRange(0, g_zfg_rule_buf.length) value:0];
        g_zfg_rules_dirty = 0;
    }
    [ce barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

    id<MTL4ArgumentTable> at = g_zfg_at;
    [ce setArgumentTable:at];
    MTLResourceID srid = g_zfg_samp.gpuResourceID;
    for (NSUInteger si = 0; si < 6; si++) [at setSamplerState:srid atIndex:si];

    uint32_t poff = 0;
    uint64_t dummy_gpu = g_zfg_dummy_buf.gpuAddress;
    uint64_t flow_gpu  = g_zfg_flow_buf.gpuAddress;
    uint64_t patch_gpu = g_zfg_patch_buf.gpuAddress;
    uint64_t clean_gpu = g_zfg_clean_buf.gpuAddress;
    uint64_t rule_gpu  = g_zfg_rule_buf.gpuAddress;

    // Stage 0: Luma Pyramid Down (B-only on consecutive pairs)
    [ce setComputePipelineState:(reuse ? g_zfg_ps_down_b : g_zfg_ps_down)];
    [at setAddress:dummy_gpu atIndex:0];
    [at setAddress:dummy_gpu atIndex:2];
    [at setTexture:realB_rid atIndex:2];
    [at setTexture:realA_rid atIndex:3];
    for (uint32_t l = 1; l < g_zfg_nlevels; l++) {
        const zfg_level_t c = g_zfg_levels[l], f = g_zfg_levels[l - 1];
        zfg_push_t q = {{(int32_t)c.w, (int32_t)c.h, 0, 0}, {(int32_t)f.w, (int32_t)f.h, 0, 0}, {(l == 1) ? 2 : 1, 0, 0, 0}, {0, 0, 0, 0}};
        [at setAddress:fg_zfg_push_write(ai, &poff, &q) atIndex:1];
        [at setTexture:fg_zfg_bank_rid(bankB, l - 1) atIndex:0];
        [at setTexture:fg_zfg_bank_rid(bankA, l - 1) atIndex:1];
        [at setTexture:fg_zfg_bank_rid(bankA, l) atIndex:4];
        [at setTexture:fg_zfg_bank_rid(bankB, l) atIndex:5];
        [ce dispatchThreadgroups:MTLSizeMake(zfg_groups_u(c.w, 8u), zfg_groups_u(c.h, 8u), 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    }

    const uint32_t top = g_zfg_nlevels - 1u;

    // Stage 1: Global Camera Pan Search (zfg_cam_r)
    {
        zfg_push_t cam = {{(int32_t)g_zfg_levels[top].w, (int32_t)g_zfg_levels[top].h, 0, (int32_t)(1u << top)}, {0,0,0,0}, {0,0,0,0}, {0,0,0,0}};
        [ce setComputePipelineState:g_zfg_ps_cam];
        [at setAddress:fg_zfg_push_write(ai, &poff, &cam) atIndex:0];
        [at setAddress:clean_gpu atIndex:1];
        [at setTexture:fg_zfg_bank_rid(bankA, top) atIndex:0];
        [at setTexture:fg_zfg_bank_rid(bankB, top) atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(ZFG_CAM_SHIFTS, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    }

    // Stage 2: Coarse-to-Fine Motion R.A.N.G.E. 2.0 (PatchR + DenseR)
    for (int l = (int)top; l >= (int)g_zfg_finest; --l) {
        const zfg_level_t L = g_zfg_levels[l];
        zfg_push_t patch = {{0}};
        patch.a[0] = (int32_t)L.w; patch.a[1] = (int32_t)L.h; patch.a[3] = (int32_t)(1u << l);
        patch.b[0] = (int32_t)L.nx; patch.b[1] = (int32_t)L.ny;
        patch.b[2] = (l < (int)top) ? g_zfg_levels[l + 1].flow0 : -1;
        patch.b[3] = ZFG_PATCH;
        patch.c[0] = ZFG_STRIDE; patch.c[1] = 4; patch.c[2] = 1;
        patch.p[2] = (float)L.w / (float)g_zfg_levels[g_zfg_finest].w;
        patch.p[3] = 0.8f;
        if (l <= (int)g_zfg_finest + 3) {
            patch.p[0] = 1.0f;
            patch.p[1] = g_zfg_have_last ? 1.0f : 0.0f;
        }
        if (l > (int)g_zfg_finest + 2) patch.c[3] = (int32_t)g_zfg_levels[top].w;

        [at setAddress:flow_gpu atIndex:0];
        [at setAddress:fg_zfg_push_write(ai, &poff, &patch) atIndex:1];
        [at setAddress:patch_gpu atIndex:2];
        [at setAddress:clean_gpu atIndex:3];
        [at setTexture:fg_zfg_bank_rid(bankB, (uint32_t)l) atIndex:0];
        [at setTexture:fg_zfg_bank_rid(bankA, (uint32_t)l) atIndex:1];
        [at setTexture:g_zfg_flow_img[1].gpuResourceID atIndex:2];
        MTLSize pgrid = MTLSizeMake((L.nx * L.ny + 7u) / 8u, 1, 1);
        [ce setComputePipelineState:g_zfg_ps_patch[0]];
        [ce dispatchThreadgroups:pgrid threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [ce setComputePipelineState:g_zfg_ps_patch[1]];
        [ce dispatchThreadgroups:pgrid threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

        zfg_push_t dense = {{0}};
        dense.a[0] = (int32_t)L.w; dense.a[1] = (int32_t)L.h;
        dense.b[0] = (int32_t)L.nx; dense.b[1] = (int32_t)L.ny;
        dense.b[2] = L.flow0; dense.b[3] = ZFG_PATCH;
        dense.c[0] = ZFG_STRIDE; dense.c[1] = (l == (int)g_zfg_finest) ? 1 : 0; dense.c[2] = 1;
        [at setAddress:fg_zfg_push_write(ai, &poff, &dense) atIndex:0];
        [at setAddress:patch_gpu atIndex:1];
        [at setAddress:flow_gpu atIndex:2];
        [at setTexture:fg_zfg_bank_rid(bankB, (uint32_t)l) atIndex:0];
        [at setTexture:fg_zfg_bank_rid(bankA, (uint32_t)l) atIndex:1];
        [at setTexture:g_zfg_flow_img[1].gpuResourceID atIndex:2];
        [at setTexture:g_zfg_flow_img[0].gpuResourceID atIndex:3];
        MTLSize dgrid = MTLSizeMake(zfg_groups_u(L.w, 8u), zfg_groups_u(L.h, 8u), 1);
        [ce setComputePipelineState:g_zfg_ps_dense[0]];
        [ce dispatchThreadgroups:dgrid threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce setComputePipelineState:g_zfg_ps_dense[1]];
        [ce dispatchThreadgroups:dgrid threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    }

    const zfg_level_t F = g_zfg_levels[g_zfg_finest];

    // Stage 3: Fine L.E.N.S. Apple-32 SIMD
    if (g_zfg_finest > 1) {
        const zfg_level_t half_l = g_zfg_levels[g_zfg_finest - 1u];
        zfg_push_t fine = {{0}};
        fine.a[0] = (int32_t)half_l.w; fine.a[1] = (int32_t)half_l.h;
        fine.b[0] = (int32_t)F.nx; fine.b[1] = (int32_t)F.ny;
        fine.b[2] = (int32_t)zfg_groups_u(F.w, 4u); fine.b[3] = (int32_t)zfg_groups_u(F.h, 4u);
        fine.c[2] = g_zfg_repaired_last ? 1 : 0;
        uint32_t waves = zfg_groups_u(F.w, 16u) * zfg_groups_u(F.h, 8u);
        [at setAddress:fg_zfg_push_write(ai, &poff, &fine) atIndex:0];
        [at setAddress:patch_gpu atIndex:1];
        [at setTexture:g_zfg_fill_img[1].gpuResourceID atIndex:0];
        [at setTexture:fg_zfg_bank_rid(bankB, g_zfg_finest - 1u) atIndex:1];
        [at setTexture:fg_zfg_bank_rid(bankA, g_zfg_finest - 1u) atIndex:2];
        [at setTexture:g_zfg_flow_img[0].gpuResourceID atIndex:3];
        [at setTexture:g_zfg_flow_img[1].gpuResourceID atIndex:4];
        [ce setComputePipelineState:g_zfg_ps_fine[0]];
        [ce dispatchThreadgroups:MTLSizeMake(waves, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [ce setComputePipelineState:g_zfg_ps_fine[1]];
        [ce dispatchThreadgroups:MTLSizeMake(waves, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    }

    uint32_t cut_lv = g_zfg_nlevels - 1u;
    for (uint32_t k = 1; k < g_zfg_nlevels; k++) {
        if (g_zfg_levels[k].w <= 128u) { cut_lv = k; break; }
    }
    uint32_t rx = zfg_groups_u(F.w, 8u), ry = zfg_groups_u(F.h, 8u);

    // Stage 4: Scene C.U.T. pass 1 + Flow M.E.D.I.C. Fill
    {
        zfg_push_t cut = {{(int32_t)g_zfg_levels[cut_lv].w, (int32_t)g_zfg_levels[cut_lv].h, 0, 0}, {0, (int32_t)F.w, 0, 0}, {0,0,0,0}, {0,0,0,0}};
        [ce setComputePipelineState:g_zfg_ps_cut];
        [at setAddress:fg_zfg_push_write(ai, &poff, &cut) atIndex:0];
        [at setAddress:clean_gpu atIndex:1];
        [at setTexture:fg_zfg_bank_rid(bankB, cut_lv) atIndex:0];
        [at setTexture:fg_zfg_bank_rid(bankA, cut_lv) atIndex:1];
        [at setTexture:g_zfg_flow_img[0].gpuResourceID atIndex:2];
        [at setTexture:g_zfg_flow_img[1].gpuResourceID atIndex:3];
        [ce dispatchThreadgroups:MTLSizeMake(zfg_groups_u(g_zfg_levels[cut_lv].w, 8u), zfg_groups_u(g_zfg_levels[cut_lv].h, 8u), 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

        zfg_push_t rep = {{(int32_t)F.w, (int32_t)F.h, (int32_t)(1u << g_zfg_finest), 0}, {0,0,0,0},
                          {(int32_t)g_zfg_pyramid_a, 0, g_zfg_repaired_last ? 1 : 0, zfg_hud_blend_word(g_zfg_W, g_zfg_H)}, {0,0,0,0}};
        [ce setComputePipelineState:g_zfg_ps_fill];
        [at setAddress:fg_zfg_push_write(ai, &poff, &rep) atIndex:0];
        [at setTexture:g_zfg_flow_img[0].gpuResourceID atIndex:0];
        [at setTexture:g_zfg_flow_img[1].gpuResourceID atIndex:1];
        [at setTexture:g_zfg_fill_img[1].gpuResourceID atIndex:2];
        [at setTexture:g_zfg_fill_img[0].gpuResourceID atIndex:3];
        [ce dispatchThreadgroups:MTLSizeMake(rx, ry, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    }

    // Stage 5: Scene C.U.T. finalize + HUD S.H.I.E.L.D. 2.0 Vote
    {
        zfg_push_t cut = {{(int32_t)g_zfg_levels[cut_lv].w, (int32_t)g_zfg_levels[cut_lv].h, 1, 0}, {0, (int32_t)F.w, 0, 0}, {0,0,0,0}, {0,0,0,0}};
        [ce setComputePipelineState:g_zfg_ps_cut];
        [at setAddress:fg_zfg_push_write(ai, &poff, &cut) atIndex:0];
        [at setAddress:clean_gpu atIndex:1];
        [at setTexture:fg_zfg_bank_rid(bankB, cut_lv) atIndex:0];
        [at setTexture:fg_zfg_bank_rid(bankA, cut_lv) atIndex:1];
        [at setTexture:g_zfg_flow_img[0].gpuResourceID atIndex:2];
        [at setTexture:g_zfg_flow_img[1].gpuResourceID atIndex:3];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

        zfg_push_t rep = {{(int32_t)F.w, (int32_t)F.h, (int32_t)(1u << g_zfg_finest), 0}, {0,0,0,0},
                          {(int32_t)g_zfg_pyramid_a, 0, g_zfg_repaired_last ? 1 : 0, zfg_hud_blend_word(g_zfg_W, g_zfg_H)}, {0,0,0,0}};
        [ce setComputePipelineState:g_zfg_ps_vote];
        [at setAddress:fg_zfg_push_write(ai, &poff, &rep) atIndex:0];
        [at setAddress:rule_gpu atIndex:1];
        [at setTexture:g_zfg_pyr_a[1].gpuResourceID atIndex:0];
        [at setTexture:g_zfg_pyr_b[1].gpuResourceID atIndex:1];
        [at setTexture:g_zfg_fill_img[0].gpuResourceID atIndex:2];
        [at setTexture:g_zfg_fill_img[1].gpuResourceID atIndex:3];
        [at setTexture:g_zfg_flow_img[0].gpuResourceID atIndex:4];
        [at setTexture:g_zfg_flow_img[1].gpuResourceID atIndex:5];
        [ce dispatchThreadgroups:MTLSizeMake(rx, ry, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    }

    // Stage 6: Edge S.E.A.M. (zfg_ends)
    {
        zfg_push_t rep = {{(int32_t)F.w, (int32_t)F.h, (int32_t)(1u << g_zfg_finest), 0}, {(int32_t)g_zfg_flow_vectors, 0, 0, 0}, {0,0,0,0}, {0,0,0,0}};
        [ce setComputePipelineState:g_zfg_ps_ends];
        [at setAddress:fg_zfg_push_write(ai, &poff, &rep) atIndex:0];
        [at setAddress:flow_gpu atIndex:1];
        [at setTexture:g_zfg_flow_img[0].gpuResourceID atIndex:0];
        [at setTexture:g_zfg_flow_img[1].gpuResourceID atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(rx, ry, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    }

    // Stage 7: Final Synthesis (x2 single or x4 Multi C.O.M.B.O.)
    ++g_zfg_hud_pair;
    {
        zfg_push_t fin = {{0}};
        fin.a[0] = (int32_t)g_zfg_W; fin.a[1] = (int32_t)g_zfg_H;
        fin.a[2] = (pictures > 1) ? (int32_t)(pic_bytes / 4u) : 1;
        fin.a[3] = (int32_t)(1u << g_zfg_finest);
        fin.b[0] = (int32_t)F.w; fin.b[1] = (int32_t)F.h;
        fin.b[2] = (int32_t)g_zfg_flow_vectors; fin.b[3] = F.flow1;
        fin.c[0] = (int32_t)g_zfg_pyramid_a | (1 << 1);
        fin.c[1] = 20;
        fin.c[2] = (int32_t)((g_zfg_hud_pair << 1) | 1u);
        fin.c[3] = zfg_hud_blend_word(g_zfg_W, g_zfg_H);
        fin.p[0] = 0.0f; fin.p[1] = 35.0f; fin.p[2] = 1.5f * (float)g_zfg_W / 640.0f; fin.p[3] = 1.0f;
        if (pictures == 3) {
            fin.p[3] = 0.25f;
            fin.p[0] = 0.50f;
            float t2 = 0.75f;
            memcpy(&fin.c[1], &t2, sizeof(float));
            [ce setComputePipelineState:g_zfg_ps_final_all3];
            [at setAddress:fg_zfg_push_write(ai, &poff, &fin) atIndex:0];
            [at setAddress:clean_gpu atIndex:1];
            [at setAddress:flow_gpu atIndex:2];
            [at setTexture:realA_rid atIndex:0];
            [at setTexture:realB_rid atIndex:1];
            [at setTexture:g_zfg_flow_img[0].gpuResourceID atIndex:2];
            [at setTexture:g_zfg_flow_img[1].gpuResourceID atIndex:3];
            [at setTexture:g_zfg_pyr_a[1].gpuResourceID atIndex:4];
            [at setTexture:g_zfg_pyr_b[1].gpuResourceID atIndex:5];
            [at setTexture:g_zfg_middle_img[0].gpuResourceID atIndex:6];
            [at setTexture:g_zfg_middle_img[1].gpuResourceID atIndex:7];
            [at setTexture:g_zfg_middle_img[2].gpuResourceID atIndex:8];
            [at setTexture:g_zfg_out[0].gpuResourceID atIndex:9];
            [at setTexture:g_zfg_out[1].gpuResourceID atIndex:10];
            [at setTexture:g_zfg_out[2].gpuResourceID atIndex:11];
        } else {
            [ce setComputePipelineState:g_zfg_ps_final];
            [at setAddress:fg_zfg_push_write(ai, &poff, &fin) atIndex:0];
            [at setAddress:clean_gpu atIndex:1];
            [at setAddress:flow_gpu atIndex:2];
            [at setTexture:realA_rid atIndex:0];
            [at setTexture:realB_rid atIndex:1];
            [at setTexture:g_zfg_out[0].gpuResourceID atIndex:2];
            [at setTexture:g_zfg_flow_img[0].gpuResourceID atIndex:3];
            [at setTexture:g_zfg_flow_img[1].gpuResourceID atIndex:4];
            [at setTexture:g_zfg_pyr_a[1].gpuResourceID atIndex:5];
            [at setTexture:g_zfg_pyr_b[1].gpuResourceID atIndex:6];
            [at setTexture:g_zfg_middle_img[0].gpuResourceID atIndex:7];
        }
        [ce dispatchThreadgroups:MTLSizeMake(zfg_groups_u(g_zfg_W, 8u), zfg_groups_u(g_zfg_H, 8u), 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    }

    // Stage 8: Clean S.C.O.U.T. 2.0 Tile List + Indirect Disocclusion Cleanup
    {
        int use_wide = (g_zfg_W > 4080u || g_zfg_H > 4080u);
        zfg_push_t tiles = {{(int32_t)g_zfg_W, (int32_t)g_zfg_H, (int32_t)(pic_bytes / 4u), 0}, {0,0,0,0}, {0,0,0,0}, {0.30f, 0, 0, 0}};
        [ce setComputePipelineState:(use_wide ? g_zfg_ps_clist_wide : g_zfg_ps_clist)];
        [at setAddress:fg_zfg_push_write(ai, &poff, &tiles) atIndex:0];
        [at setAddress:clean_gpu atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(zfg_groups_u(zfg_groups_u(g_zfg_W, 16u), 8u), zfg_groups_u(zfg_groups_u(g_zfg_H, 16u), 8u), pictures)
           threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

        zfg_push_t clean = {{(int32_t)g_zfg_W, (int32_t)g_zfg_H, 1, 0},
                            {(int32_t)(1u << g_zfg_finest), 500, (int32_t)F.w, (int32_t)F.h},
                            {zfg_hud_blend_word(g_zfg_W, g_zfg_H), 0, 0, 0}, {0.30f, 0.70f, 0, 0}};
        [ce setComputePipelineState:(use_wide ? g_zfg_ps_clean_wide : g_zfg_ps_clean)];
        for (uint32_t k = 0; k < pictures; k++) {
            float ph = (pictures == 1u) ? 0.5f : (float)(k + 1u) / (float)(pictures + 1u);
            clean.b[1] = (int32_t)lroundf(1000.0f * ph);
            [at setAddress:fg_zfg_push_write(ai, &poff, &clean) atIndex:0];
            [at setAddress:(clean_gpu + (uint64_t)k * pic_bytes) atIndex:1];
            [at setTexture:g_zfg_middle_img[k].gpuResourceID atIndex:0];
            [at setTexture:g_zfg_flow_img[0].gpuResourceID atIndex:1];
            [at setTexture:realA_rid atIndex:2];
            [at setTexture:realB_rid atIndex:3];
            [at setTexture:g_zfg_out[k].gpuResourceID atIndex:4];
            [ce dispatchThreadgroupsWithIndirectBuffer:(clean_gpu + (uint64_t)k * pic_bytes)
                                 threadsPerThreadgroup:MTLSizeMake(8, 8, 4)];
        }
    }

    g_zfg_have_last = 1;
    g_zfg_repaired_last = 1;
    g_zfg_pyr_valid = 1;
}

// Present a pre-generated x4 Multi C.O.M.B.O. slot (slot = 1 for t=0.50, slot = 2 for t=0.75) on ticks T+1 and T+2 with zero FG compute.
static void fg_present_zfg_cached_slot(int slot, id<MTLTexture> win_src, int partial, int scale_in,
                                       const NSUInteger r[4], const int crop[4],
                                       id<CAMetalDrawable> dr, double target_ts) {
    if (!dr || !dr.texture || slot < 0 || slot >= 3) return;
    pthread_mutex_lock(&g_fg_res_mu);
    id<MTLTexture> out_tex = g_zfg_out_view[slot];
    id<MTLTexture> out_raw = g_zfg_out[slot];
    if (!out_tex || !win_src || gpu_gone()) {
        pthread_mutex_unlock(&g_fg_res_mu);
        return;
    }
    int ai = (int)(g_fg_n++ % FG_OUT_RING);
    uint64_t seq = g_fg_n;
    if (!g_fg_pres_alloc[ai]) {
        g_fg_pres_alloc[ai] = [g_dev newCommandAllocator];
        g_fg_pres_cb[ai] = [g_dev newCommandBuffer];
    }
    if (!g_fg_uv[ai]) {
        g_fg_uv[ai] = [g_dev newBufferWithLength:sizeof(float) * PRESENT_UV_FLOATS options:MTLResourceStorageModeShared];
        if (g_fg_uv[ai]) { res_add(g_fg_uv[ai]); res_commit(); }
    }
    if (!g_fg_pres_alloc[ai] || !g_fg_pres_cb[ai] || !g_fg_uv[ai]) {
        pthread_mutex_unlock(&g_fg_res_mu);
        return;
    }
    pthread_mutex_lock(&g_pq_mu);
    while (g_fg_done[ai] < g_fg_fence[ai] && !gpu_gone()) pthread_cond_wait(&g_pq_cv, &g_pq_mu);
    pthread_mutex_unlock(&g_pq_mu);
    if (gpu_gone()) { gpu_gone_skip(); pthread_mutex_unlock(&g_fg_res_mu); return; }

    [g_fg_pres_alloc[ai] reset];
    id<MTL4CommandBuffer> pres_cb = g_fg_pres_cb[ai];
    [pres_cb beginCommandBufferWithAllocator:g_fg_pres_alloc[ai]];
    id<MTLTexture> ah_gain = nil;
    uint64_t ah_seq = 0;
    g_present_reuse_gain = 1;
    int fg_pfx_crop[4] = {0, 0, (int)out_tex.width, (int)out_tex.height};
    const int *fg_pres_crop = (scale_in) ? fg_pfx_crop : crop;
    int kind = (partial || scale_in)
        ? fg_present_direct_crop_m4_ex(pres_cb, win_src, out_tex, dr.texture, r, g_fg_uv[ai], &ah_gain)
        : present_encode_m4_ex(pres_cb, out_tex, dr.texture, fg_pres_crop, g_fg_uv[ai], &g_fx_present, &g_aa_present, &ah_gain, &ah_seq, nil, nil, NULL);
    int fg_pfx_ran = t_postfx_ran_last;
    g_present_reuse_gain = 0;
    [pres_cb endCommandBuffer];
    if (!kind || gpu_gone()) {
        if (ah_seq) autohdr_neural_note_done(ah_seq);
        if (gpu_gone()) gpu_gone_skip();
        pthread_mutex_unlock(&g_fg_res_mu);
        return;
    }
    MTL4CommitOptions *pres_op = [MTL4CommitOptions new];
    id<MTLTexture> keep_tex = out_tex, keep_raw = out_raw, keep_gain = ah_gain;
    id<MTLBuffer> keep_uv = g_fg_uv[ai];
    [pres_op addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
        fb_in("zerofg cached slot");
        (void)keep_tex; (void)keep_raw; (void)keep_gain; (void)keep_uv;
        if (ah_seq) autohdr_neural_note_done(ah_seq);
        gpu_busy_note(f.GPUStartTime, f.GPUEndTime);
        if (f.error) { MLOG("[RED] frame generation (ZeroFG): cached slot command buffer error: %s", f.error.description.UTF8String); gpu_lost_check(f.error, "zerofg cached"); }
        pthread_mutex_lock(&g_pq_mu);
        if (seq > g_fg_done[ai]) g_fg_done[ai] = seq;
        g_pq_inflight--;
        fg_paced(target_ts, f.GPUEndTime, 1);
        pthread_cond_broadcast(&g_pq_cv);
        pthread_mutex_unlock(&g_pq_mu);
        fb_out();
    }];
    pthread_mutex_lock(&g_pq_mu);
    g_pq_inflight++;
    if (kind & PRESENT_AA) { g_fg_aa_ai = ai; g_fg_aa_seq = seq; }
    if ((kind & ~PRESENT_AA) == PRESENT_METALFX) { g_fg_fx_ai = ai; g_fg_fx_seq = seq; }
    if (fg_pfx_ran) { g_fg_pfx_ai = ai; g_fg_pfx_seq = seq; }
    pthread_mutex_unlock(&g_pq_mu);
    if (gpu_gone()) {
        if (ah_seq) autohdr_neural_note_done(ah_seq);
        gpu_gone_skip();
        pthread_mutex_lock(&g_pq_mu); g_pq_inflight--; pthread_cond_broadcast(&g_pq_cv); pthread_mutex_unlock(&g_pq_mu);
        pthread_mutex_unlock(&g_fg_res_mu);
        return;
    }
    id<MTL4CommandBuffer> bufs[] = {pres_cb};
    [g_q4 waitForDrawable:dr];
    [g_q4 commit:bufs count:1 options:pres_op];
    g_fg_fence[ai] = seq;
    [g_q4 signalDrawable:dr];
    [dr addPresentedHandler:^(id<MTLDrawable> d) { fg_shown(d.presentedTime, 1); }];
    [dr present];
    pthread_mutex_unlock(&g_fg_res_mu);
}

// Color-only ZeroFG 1.4 entry point dispatched by fg_present_gen_ when DM_FRAMEGEN_MODE=zerofg or zerofg4x.
static int fg_present_gen_zfg_(const pq_item *it, uint64_t ticket, id<CAMetalDrawable> dr, double target_ts) {
    id<MTLTexture> src = (__bridge id<MTLTexture>)it->src;
    int power = fg_power_why();
    int link_rate = g_link_mode == 2 ? 120 : 60;
    int fps_tgt = mtl_fps_target();
    int is_4x = fg_zfg_4x_on() && g_link_mode == 2 && fps_tgt == 30;
    int fg_period = (int)lround(it->period * (double)link_rate);
    uint32_t pictures = is_4x ? 3u : 1u;

    fg_in in = {
        .enabled = power != FG_OFF,
        .supported = g_dev != nil,
        .movie = dm_movie_playing(),
        .menu = atomic_load(&g_fg_hold) || dm_front_menu_now(),
        .period = fg_period,
        .link_mode = (g_dm_present_link == 1 || g_dm_present_link == 2) ? g_link_mode : 0,
        .rescue = atomic_load(&g_rescue_mode) != 0,
        .thermal = power == FG_THERMAL,
        .battery = power == FG_BATTERY,
        .fps30 = fps_tgt == 30,
        .snap = it->snap_v != 0,
        .upscale = 1,
        .depth = 1,
        .motion = 1,
        .fps60 = (!is_4x && !fg_120_overbudget_now() && fps_tgt == 60 && nvn_game_present_itv() <= 1 && front_screen_capable_fps() >= 120),
        .mult4x = is_4x,
    };
    uint64_t prev = atomic_exchange(&g_fg_prev_ticket, ticket);
    in.history = prev && ticket == prev + 1 && g_zfg_prev_valid;
    pthread_mutex_lock(&g_shotq_mu); in.shot = g_nshotq > 0 || g_grab_cb != nil; pthread_mutex_unlock(&g_shotq_mu);

    NSUInteger r[4] = {0};
    NSUInteger fg_w = 0, fg_h = 0;
    const fg_tex_tag_t *src_t = NULL;
    int scale_in = 0;
    if (src) {
        src_t = fg_tex_tag_get(g_fg_src_tag, &g_fg_src_tag_next, src);
        in.crop_full = fg_crop_rect(src_t->w, src_t->h, it->crop, r);
        fg_w = r[2]; fg_h = r[3];
        if (fg_max_1080_on() && (fg_w > 1920 || fg_h > 1080)) {
            double sx = 1920.0 / (double)fg_w, sy = 1080.0 / (double)fg_h;
            double s = sx < sy ? sx : sy;
            fg_w = ((NSUInteger)lround((double)fg_w * s) + 1u) & ~(NSUInteger)1u;
            fg_h = ((NSUInteger)lround((double)fg_h * s) + 1u) & ~(NSUInteger)1u;
            if (fg_w > 1920) fg_w = 1920;
            if (fg_h > 1080) fg_h = 1080;
        }
        scale_in = (fg_w != r[2] || fg_h != r[3]);
        NSUInteger k[9] = {src_t->pf, fg_w, fg_h, 0, 0, fg_w, fg_h, (NSUInteger)pictures, 99};
        in.key_changed = g_fg_last_key[0] && memcmp(k, g_fg_last_key, sizeof k) != 0;
        memcpy(g_fg_last_key, k, sizeof k);
        in.ready = fg_zfg_init() && !((fg_w > 4080 || fg_h > 4080) && (!g_zfg_ps_clist_wide || !g_zfg_ps_clean_wide));
        in.failed = (g_zfg_init_state == 2);
    }

    fg_out o = fg_decide(&g_fg_gate, &in);
    fg_now_note(o.why);
    fg_status();

    if (!o.gen) {
        // Seed g_zfg_prev_col on FG_NO_HISTORY / FG_KEY so the very next frame generates immediately
        if ((o.why == FG_NO_HISTORY || o.why == FG_KEY) && src && src_t && in.crop_full && fg_zfg_init()) {
            uint32_t src_w = src_t->w, src_h = src_t->h;
            MTLPixelFormat src_pf = src_t->pf;
            int partial = r[0] || r[1] || r[2] != src_w || r[3] != src_h;
            int ai = (int)(g_fg_n++ % FG_OUT_RING);
            uint64_t seq = g_fg_n;
            uint64_t fg_tseq0 = t_res_add_seq;
            if (!g_fg_alloc[ai]) {
                g_fg_alloc[ai] = [g_dev newCommandAllocator];
                g_fg_cb[ai] = [g_dev newCommandBuffer];
            }
            if (!g_fg_uv[ai]) {
                g_fg_uv[ai] = [g_dev newBufferWithLength:sizeof(float) * PRESENT_UV_FLOATS options:MTLResourceStorageModeShared];
                if (g_fg_uv[ai]) res_add(g_fg_uv[ai]);
            }
            if (scale_in && !g_fg_ds_uv[ai]) {
                g_fg_ds_uv[ai] = [g_dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
                if (g_fg_ds_uv[ai]) res_add(g_fg_ds_uv[ai]);
            }
            id<MTLRenderPipelineState> ds_pso = scale_in ? fg_ds_pso_for(src_pf) : nil;
            if (g_fg_alloc[ai] && g_fg_cb[ai] && (!scale_in || (ds_pso && g_fg_ds_uv[ai])) &&
                fg_zfg_ensure_res(fg_w, fg_h, src_pf, pictures, ai)) {
                uint64_t fg_tseq1 = t_res_add_seq;
                if (fg_tseq1 > fg_tseq0 && fg_tseq1 > g_fg_res_need) g_fg_res_need = fg_tseq1;
                if (g_fg_res_need && atomic_load_explicit(&g_res_done, memory_order_acquire) < g_fg_res_need)
                    res_commit_to(g_fg_res_need, LOCK_SITE);
                if (atomic_load_explicit(&g_res_done, memory_order_acquire) < res_seq_now())
                    res_commit_for(src, LOCK_SITE);
                pthread_mutex_lock(&g_pq_mu);
                while ((g_fg_early_done[ai] < g_fg_early_fence[ai] || g_fg_done[ai] < g_fg_fence[ai]) && !gpu_gone())
                    pthread_cond_wait(&g_pq_cv, &g_pq_mu);
                pthread_mutex_unlock(&g_pq_mu);
                if (!gpu_gone()) {
                    [g_fg_alloc[ai] reset];
                    id<MTL4CommandBuffer> ecb = g_fg_cb[ai];
                    [ecb beginCommandBufferWithAllocator:g_fg_alloc[ai]];
                    if (scale_in) {
                        float *duv = (float *)g_fg_ds_uv[ai].contents;
                        duv[0] = (float)r[0] / (float)src_w; duv[1] = (float)r[1] / (float)src_h;
                        duv[2] = (float)r[2] / (float)src_w; duv[3] = (float)r[3] / (float)src_h;
                        duv[4] = ((float)r[0] + 0.5f) / (float)src_w; duv[5] = ((float)r[1] + 0.5f) / (float)src_h;
                        duv[6] = ((float)r[0] + (float)r[2] - 0.5f) / (float)src_w; duv[7] = ((float)r[1] + (float)r[3] - 0.5f) / (float)src_h;
                        if (!g_fg_ds_rp) {
                            g_fg_ds_rp = [MTL4RenderPassDescriptor new];
                            g_fg_ds_ca0 = g_fg_ds_rp.colorAttachments[0];
                            g_fg_ds_ca0.loadAction = MTLLoadActionDontCare;
                            g_fg_ds_ca0.storeAction = MTLStoreActionStore;
                        }
                        if (!g_fg_in || g_fg_in_tag.w != fg_w || g_fg_in_tag.h != fg_h || g_fg_in_tag.pf != src_pf || !(g_fg_in_tag.usage & MTLTextureUsageRenderTarget)) {
                            if (g_fg_in) defer_obj_release(g_fg_in);
                            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src_pf width:fg_w height:fg_h mipmapped:NO];
                            d.storageMode = MTLStorageModePrivate;
                            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
                            g_fg_in = [g_dev newTextureWithDescriptor:d];
                            if (g_fg_in) { g_fg_in.label = @"zfg ds in"; res_add(g_fg_in); res_commit(); g_fg_in_tag = (fg_owned_tag_t){.w=(uint32_t)fg_w,.h=(uint32_t)fg_h,.pf=src_pf,.raw_pf=src_pf,.usage=g_fg_in.usage,.rid=g_fg_in.gpuResourceID}; }
                        }
                        if (!g_fg_in) {
                            [ecb endCommandBuffer];
                            return 0;
                        }
                        {
                            g_fg_ds_ca0.texture = g_fg_in;
                            id<MTL4RenderCommandEncoder> dre = [ecb renderCommandEncoderWithDescriptor:g_fg_ds_rp];
                            g_fg_ds_ca0.texture = nil;
                            if (dre) {
                                [dre barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageFragment visibilityOptions:resource_vis()];
                                [dre setViewport:(MTLViewport){0.0, 0.0, (double)fg_w, (double)fg_h, 0.0, 1.0}];
                                [dre setRenderPipelineState:ds_pso];
                                [dre setArgumentTable:g_fg_ds_at atStages:MTLRenderStageFragment];
                                [g_fg_ds_at setTexture:(MTLResourceID){src_t->rid} atIndex:0];
                                [g_fg_ds_at setSamplerState:g_fg_ds_samp.gpuResourceID atIndex:0];
                                [g_fg_ds_at setAddress:g_fg_ds_uv[ai].gpuAddress atIndex:0];
                                [dre drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                                [dre barrierAfterStages:MTLStageFragment beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
                                [dre endEncoding];
                            }
                            id<MTL4ComputeCommandEncoder> ce = [ecb computeCommandEncoder];
                            [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:resource_vis()];
                            [ce copyFromTexture:g_fg_in toTexture:g_zfg_prev_col];
                            [ce barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
                            [ce endEncoding];
                        }
                    } else {
                        id<MTL4ComputeCommandEncoder> ce = [ecb computeCommandEncoder];
                        [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:resource_vis()];
                        if (partial) {
                            [ce copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(r[0], r[1], 0)
                                     sourceSize:MTLSizeMake(r[2], r[3], 1)
                                      toTexture:g_zfg_prev_col destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                        } else {
                            [ce copyFromTexture:src toTexture:g_zfg_prev_col];
                        }
                        [ce barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
                        [ce endEncoding];
                    }
                    [ecb endCommandBuffer];
                    MTL4CommitOptions *op = [MTL4CommitOptions new];
                    id<MTLTexture> keep_s = src, keep_p = g_zfg_prev_col, keep_in = scale_in ? g_fg_in : nil;
                    id<MTLBuffer> keep_duv = scale_in ? g_fg_ds_uv[ai] : nil;
                    [op addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
                        fb_in("zerofg seed");
                        (void)keep_s; (void)keep_p; (void)keep_in; (void)keep_duv;
                        gpu_busy_note(f.GPUStartTime, f.GPUEndTime);
                        pthread_mutex_lock(&g_pq_mu);
                        if (seq > g_fg_early_done[ai]) g_fg_early_done[ai] = seq;
                        g_pq_inflight--;
                        pthread_cond_broadcast(&g_pq_cv);
                        pthread_mutex_unlock(&g_pq_mu);
                        fb_out();
                    }];
                    pthread_mutex_lock(&g_pq_mu); g_pq_inflight++; pthread_mutex_unlock(&g_pq_mu);
                    if (!gpu_gone()) {
                        id<MTL4CommandBuffer> bufs[] = {ecb};
                        [g_q4 commit:bufs count:1 options:op];
                        g_fg_early_fence[ai] = seq;
                        g_zfg_prev_valid = 1;
                        g_zfg_prev_ticket = ticket;
                        g_zfg_pyr_valid = 0;
                        g_zfg_have_last = 0;
                        g_zfg_repaired_last = 0;
                        g_zfg_rules_dirty = 1;
                    } else {
                        gpu_gone_skip();
                        pthread_mutex_lock(&g_pq_mu); g_pq_inflight--; pthread_cond_broadcast(&g_pq_cv); pthread_mutex_unlock(&g_pq_mu);
                    }
                }
            }
        }
        return 0;
    }

    int ai = (int)(g_fg_n++ % FG_OUT_RING);
    uint64_t seq = g_fg_n;
    uint64_t fg_tseq0 = t_res_add_seq;
    if (!g_fg_alloc[ai]) {
        g_fg_alloc[ai] = [g_dev newCommandAllocator]; g_fg_cb[ai] = [g_dev newCommandBuffer];
    }
    if (!g_fg_uv[ai]) {
        g_fg_uv[ai] = [g_dev newBufferWithLength:sizeof(float) * PRESENT_UV_FLOATS options:MTLResourceStorageModeShared];
        if (g_fg_uv[ai]) res_add(g_fg_uv[ai]);
    }
    if (!g_fg_pres_alloc[ai]) {
        g_fg_pres_alloc[ai] = [g_dev newCommandAllocator]; g_fg_pres_cb[ai] = [g_dev newCommandBuffer];
    }
    if (scale_in && !g_fg_ds_uv[ai]) {
        g_fg_ds_uv[ai] = [g_dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        if (g_fg_ds_uv[ai]) res_add(g_fg_ds_uv[ai]);
    }

    uint32_t src_w = src_t->w, src_h = src_t->h;
    MTLPixelFormat src_pf = src_t->pf;
    MTLPixelFormat lin_pf = pf_srgb_linear(src_pf);
    int out_is_srgb = lin_pf != MTLPixelFormatInvalid;
    int partial = r[0] || r[1] || r[2] != src_w || r[3] != src_h;
    int srgb_copy_in = out_is_srgb && !(src.usage & MTLTextureUsagePixelFormatView);
    int need_fg_in = partial || scale_in || srgb_copy_in;
    id<MTLRenderPipelineState> ds_pso = scale_in ? fg_ds_pso_for(src_pf) : nil;
    if (need_fg_in) {
        MTLTextureUsage in_use = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView | (scale_in ? MTLTextureUsageRenderTarget : 0);
        if (!g_fg_in || g_fg_in_tag.w != fg_w || g_fg_in_tag.h != fg_h || g_fg_in_tag.pf != src_pf || (g_fg_in_tag.usage & in_use) != in_use) {
            if (g_fg_in) defer_obj_release(g_fg_in);
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src_pf width:fg_w height:fg_h mipmapped:NO];
            d.storageMode = MTLStorageModePrivate; d.usage = in_use;
            g_fg_in = [g_dev newTextureWithDescriptor:d];
            if (g_fg_in) {
                g_fg_in.label = @"zfg crop in"; res_add(g_fg_in);
                g_fg_in_tag = (fg_owned_tag_t){.w=(uint32_t)fg_w,.h=(uint32_t)fg_h,.pf=src_pf,.raw_pf=src_pf,.usage=g_fg_in.usage,.rid=g_fg_in.gpuResourceID};
            }
        }
    }
    CAMetalLayer *layer = (__bridge CAMetalLayer *)front_metal_layer();
    if (!fg_zfg_ensure_res(fg_w, fg_h, src_pf, pictures, ai) || !g_fg_alloc[ai] || !g_fg_cb[ai] ||
        !g_fg_pres_alloc[ai] || !g_fg_pres_cb[ai] || !g_fg_uv[ai] || (need_fg_in && !g_fg_in) ||
        (scale_in && (!ds_pso || !g_fg_ds_uv[ai])) || !layer) {
        fg_undo(&g_fg_gate);
        return 0;
    }

    if (g_present_layer_resident != layer) { [g_q4 addResidencySet:layer.residencySet]; g_present_layer_resident = layer; }
    uint64_t fg_tseq1 = t_res_add_seq;
    if (fg_tseq1 > fg_tseq0 && fg_tseq1 > g_fg_res_need) g_fg_res_need = fg_tseq1;
    if (g_fg_res_need && atomic_load_explicit(&g_res_done, memory_order_acquire) < g_fg_res_need)
        res_commit_to(g_fg_res_need, LOCK_SITE);
    if (atomic_load_explicit(&g_res_done, memory_order_acquire) < res_seq_now())
        res_commit_for(src, LOCK_SITE);

    pthread_mutex_lock(&g_pq_mu);
    while ((g_fg_early_done[ai] < g_fg_early_fence[ai] || g_fg_done[ai] < g_fg_fence[ai]) && !gpu_gone())
        pthread_cond_wait(&g_pq_cv, &g_pq_mu);
    pthread_mutex_unlock(&g_pq_mu);
    if (gpu_gone()) { gpu_gone_skip(); fg_undo(&g_fg_gate); return 0; }

    id<MTLTexture> col = need_fg_in ? g_fg_in : src;
    id<MTLTexture> col_lin_hold = nil;
    MTLResourceID realB_rid = col.gpuResourceID;
    if (out_is_srgb) {
        realB_rid = fg_tvp_cached_view(ai, col, lin_pf);
        if (!realB_rid._impl) {
            col_lin_hold = [col newTextureViewWithPixelFormat:lin_pf];
            if (col_lin_hold) { res_add(col_lin_hold); res_commit(); realB_rid = col_lin_hold.gpuResourceID; }
            else { realB_rid = present_raw_src(col).gpuResourceID; }
        }
    }
    MTLResourceID realA_rid = g_zfg_prev_col_lin.gpuResourceID;
    int consecutive = (!o.reset_history && ticket == g_zfg_prev_ticket + 1 && g_zfg_pyr_valid);
    if (o.reset_history) { g_zfg_rules_dirty = 1; g_zfg_have_last = 0; g_zfg_repaired_last = 0; }

    [g_fg_alloc[ai] reset];
    [g_fg_pres_alloc[ai] reset];
    id<MTL4CommandBuffer> early_cb = g_fg_cb[ai];
    [early_cb beginCommandBufferWithAllocator:g_fg_alloc[ai]];

    if (scale_in) {
        float *duv = (float *)g_fg_ds_uv[ai].contents;
        duv[0] = (float)r[0] / (float)src_w; duv[1] = (float)r[1] / (float)src_h;
        duv[2] = (float)r[2] / (float)src_w; duv[3] = (float)r[3] / (float)src_h;
        duv[4] = ((float)r[0] + 0.5f) / (float)src_w; duv[5] = ((float)r[1] + 0.5f) / (float)src_h;
        duv[6] = ((float)r[0] + (float)r[2] - 0.5f) / (float)src_w; duv[7] = ((float)r[1] + (float)r[3] - 0.5f) / (float)src_h;
        if (!g_fg_ds_rp) {
            g_fg_ds_rp = [MTL4RenderPassDescriptor new];
            g_fg_ds_ca0 = g_fg_ds_rp.colorAttachments[0];
            g_fg_ds_ca0.loadAction = MTLLoadActionDontCare;
            g_fg_ds_ca0.storeAction = MTLStoreActionStore;
        }
        g_fg_ds_ca0.texture = col;
        id<MTL4RenderCommandEncoder> dre = [early_cb renderCommandEncoderWithDescriptor:g_fg_ds_rp];
        g_fg_ds_ca0.texture = nil;
        if (dre) {
            [dre barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageFragment visibilityOptions:resource_vis()];
            [dre setViewport:(MTLViewport){0.0, 0.0, (double)fg_w, (double)fg_h, 0.0, 1.0}];
            [dre setRenderPipelineState:ds_pso];
            [dre setArgumentTable:g_fg_ds_at atStages:MTLRenderStageFragment];
            [g_fg_ds_at setTexture:(MTLResourceID){src_t->rid} atIndex:0];
            [g_fg_ds_at setSamplerState:g_fg_ds_samp.gpuResourceID atIndex:0];
            [g_fg_ds_at setAddress:g_fg_ds_uv[ai].gpuAddress atIndex:0];
            [dre drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [dre barrierAfterStages:MTLStageFragment beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
            [dre endEncoding];
        }
    }

    id<MTL4ComputeCommandEncoder> ce = [early_cb computeCommandEncoder];
    [ce barrierAfterQueueStages:MTLStageAll beforeStages:(MTLStageBlit | MTLStageDispatch) visibilityOptions:resource_vis()];
    if ((partial || srgb_copy_in) && !scale_in) {
        [ce copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(r[0], r[1], 0)
                 sourceSize:MTLSizeMake(r[2], r[3], 1)
                  toTexture:col destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [ce barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    }
    fg_zfg_encode_m4(ce, realA_rid, realB_rid, pictures, consecutive, ai);
    // Copy current col -> g_zfg_prev_col for the next pair, and c_cut (offset 56) -> per-slot g_zfg_cut_stat
    [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    [ce copyFromTexture:col toTexture:g_zfg_prev_col];
    [ce copyFromBuffer:g_zfg_clean_buf sourceOffset:56 toBuffer:g_zfg_cut_stat destinationOffset:(NSUInteger)ai * 16ul size:4];
    [ce barrierAfterStages:(MTLStageBlit | MTLStageDispatch) beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
    [ce endEncoding];
    [early_cb endCommandBuffer];

    MTL4CommitOptions *early_op = [MTL4CommitOptions new];
    id<MTLTexture> keep_src = src, keep_col = col, keep_col_lin = col_lin_hold, keep_prev = g_zfg_prev_col, keep_prev_lin = g_zfg_prev_col_lin;
    id<MTLTexture> keep_o0 = g_zfg_out[0], keep_o1 = pictures > 1 ? g_zfg_out[1] : nil, keep_o2 = pictures > 2 ? g_zfg_out[2] : nil;
    id<MTLTexture> keep_m0 = g_zfg_middle_img[0], keep_m1 = pictures > 1 ? g_zfg_middle_img[1] : nil, keep_m2 = pictures > 2 ? g_zfg_middle_img[2] : nil;
    id<MTLTexture> keep_f0 = g_zfg_flow_img[0], keep_f1 = g_zfg_flow_img[1], keep_fl0 = g_zfg_fill_img[0], keep_fl1 = g_zfg_fill_img[1];
    id<MTLBuffer> keep_fb = g_zfg_flow_buf, keep_pb = g_zfg_patch_buf, keep_cb = g_zfg_clean_buf, keep_cut = g_zfg_cut_stat, keep_rb = g_zfg_rule_buf, keep_db = g_zfg_dummy_buf, keep_push = g_zfg_push[ai];
    id<MTLBuffer> keep_duv = scale_in ? g_fg_ds_uv[ai] : nil;
    [early_op addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
        fb_in("zerofg early");
        (void)keep_src; (void)keep_col; (void)keep_prev; (void)keep_prev_lin;
        (void)keep_o0; (void)keep_o1; (void)keep_o2; (void)keep_m0; (void)keep_m1; (void)keep_m2;
        (void)keep_f0; (void)keep_f1; (void)keep_fl0; (void)keep_fl1;
        (void)keep_fb; (void)keep_pb; (void)keep_cb; (void)keep_rb; (void)keep_db; (void)keep_push; (void)keep_duv;
        if (keep_col_lin) { res_remove(keep_col_lin); res_commit_async(nil); }
        if (keep_cut) {
            int32_t c_cut = *(const int32_t *)((const uint8_t *)keep_cut.contents + (size_t)ai * 16u);
            if (c_cut != 0) atomic_fetch_add_explicit(&g_fg_me_cuts, 1, memory_order_relaxed);
        }
        gpu_busy_note(f.GPUStartTime, f.GPUEndTime);
        if (f.error) { MLOG("[RED] frame generation (ZeroFG): early command buffer error: %s", f.error.description.UTF8String); gpu_lost_check(f.error, "zerofg early"); }
        double ems = (f.GPUEndTime - f.GPUStartTime) * 1e3;
        pthread_mutex_lock(&g_pq_mu);
        if (seq > g_fg_early_done[ai]) g_fg_early_done[ai] = seq;
        if (ems > 0 && ems < 1000) { g_fg_early_ms[ai] = ems; g_fg_early_ms_seq[ai] = seq; }
        g_pq_inflight--;
        pthread_cond_broadcast(&g_pq_cv);
        pthread_mutex_unlock(&g_pq_mu);
        fb_out();
    }];
    pthread_mutex_lock(&g_pq_mu); g_pq_inflight++; pthread_mutex_unlock(&g_pq_mu);
    if (gpu_gone()) {
        gpu_gone_skip();
        pthread_mutex_lock(&g_pq_mu); g_pq_inflight--; pthread_cond_broadcast(&g_pq_cv); pthread_mutex_unlock(&g_pq_mu);
        fg_undo(&g_fg_gate);
        return 0;
    }
    id<MTL4CommandBuffer> ebufs[] = {early_cb};
    [g_q4 commit:ebufs count:1 options:early_op];
    atomic_fetch_add_explicit(&g_fg_early_cb_commits, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_fg_zfg_runs, 1, memory_order_relaxed);
    if (pictures == 3u) atomic_fetch_add_explicit(&g_fg_zfg_4x_runs, 1, memory_order_relaxed);
    g_fg_early_fence[ai] = seq;
    g_zfg_prev_valid = 1;
    g_zfg_prev_ticket = ticket;

    if (!dr || !dr.texture || gpu_gone()) {
        if (gpu_gone()) gpu_gone_skip();
        fg_undo(&g_fg_gate);
        return 0;
    }

    id<MTL4CommandBuffer> pres_cb = g_fg_pres_cb[ai];
    [pres_cb beginCommandBufferWithAllocator:g_fg_pres_alloc[ai]];
    id<MTLTexture> pres_tex = g_zfg_out_view[0];
    id<MTLTexture> ah_gain = nil;
    uint64_t ah_seq = 0;
    g_present_reuse_gain = 1;
    int fg_pfx_crop[4] = {0, 0, (int)pres_tex.width, (int)pres_tex.height};
    const int *fg_pres_crop = scale_in ? fg_pfx_crop : it->crop;
    int kind = (partial || scale_in)
        ? fg_present_direct_crop_m4_ex(pres_cb, src, pres_tex, dr.texture, r, g_fg_uv[ai], &ah_gain)
        : present_encode_m4_ex(pres_cb, pres_tex, dr.texture, fg_pres_crop, g_fg_uv[ai], &g_fx_present, &g_aa_present, &ah_gain, &ah_seq, nil, nil, NULL);
    int fg_pfx_ran = t_postfx_ran_last;
    g_present_reuse_gain = 0;
    [pres_cb endCommandBuffer];
    if (!kind || gpu_gone()) {
        if (ah_seq) autohdr_neural_note_done(ah_seq);
        if (gpu_gone()) gpu_gone_skip();
        fg_undo(&g_fg_gate);
        return 0;
    }
    MTL4CommitOptions *pres_op = [MTL4CommitOptions new];
    id<MTLTexture> keep_ptex = pres_tex, keep_praw = g_zfg_out[0], keep_gain = ah_gain;
    id<MTLBuffer> keep_uv = g_fg_uv[ai];
    int track_120_budget = (g_link_mode == 2);
    [pres_op addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
        fb_in("zerofg present");
        (void)keep_ptex; (void)keep_praw; (void)keep_gain; (void)keep_uv;
        if (ah_seq) autohdr_neural_note_done(ah_seq);
        gpu_busy_note(f.GPUStartTime, f.GPUEndTime);
        if (f.error) { MLOG("[RED] frame generation (ZeroFG): present command buffer error: %s", f.error.description.UTF8String); gpu_lost_check(f.error, "zerofg present"); }
        pthread_mutex_lock(&g_pq_mu);
        if (seq > g_fg_done[ai]) g_fg_done[ai] = seq;
        g_pq_inflight--;
        double pms = (f.GPUEndTime - f.GPUStartTime) * 1e3;
        double ems = (g_fg_early_ms_seq[ai] == seq) ? g_fg_early_ms[ai] : 0.0;
        double ms = (pms > 0 && pms < 1000) ? (pms + ems) : ems;
        if (ms > 0 && ms < 1000) {
            g_fg_gpu[g_fg_gpu_n++ % 600] = ms;
            if (track_120_budget) fg_120_budget_note_locked(ms, now_ns());
        }
        fg_paced(target_ts, f.GPUEndTime, 1);
        pthread_cond_broadcast(&g_pq_cv);
        pthread_mutex_unlock(&g_pq_mu);
        fb_out();
    }];
    pthread_mutex_lock(&g_pq_mu);
    g_pq_inflight++;
    if (kind & PRESENT_AA) { g_fg_aa_ai = ai; g_fg_aa_seq = seq; }
    if ((kind & ~PRESENT_AA) == PRESENT_METALFX) { g_fg_fx_ai = ai; g_fg_fx_seq = seq; }
    if (fg_pfx_ran) { g_fg_pfx_ai = ai; g_fg_pfx_seq = seq; }
    if (pictures == 3u) {
        g_fg_multi_next = 1;
        g_fg_multi_total = 3;
        g_fg_multi_partial = partial;
        g_fg_multi_scale_in = scale_in;
        memcpy(g_fg_multi_r, r, sizeof g_fg_multi_r);
        memcpy(g_fg_multi_crop, it->crop, sizeof g_fg_multi_crop);
        g_fg_multi_src = src;
    } else {
        fg_clear_multi_pending_locked();
    }
    pthread_mutex_unlock(&g_pq_mu);
    if (gpu_gone()) {
        if (ah_seq) autohdr_neural_note_done(ah_seq);
        gpu_gone_skip();
        pthread_mutex_lock(&g_pq_mu); fg_clear_multi_pending_locked(); g_pq_inflight--; pthread_cond_broadcast(&g_pq_cv); pthread_mutex_unlock(&g_pq_mu);
        fg_undo(&g_fg_gate);
        return 0;
    }
    id<MTL4CommandBuffer> pbufs[] = {pres_cb};
    [g_q4 waitForDrawable:dr];
    [g_q4 commit:pbufs count:1 options:pres_op];
    g_fg_fence[ai] = seq;
    [g_q4 signalDrawable:dr];
    [dr addPresentedHandler:^(id<MTLDrawable> d) { fg_shown(d.presentedTime, 1); }];
    [dr present];
    static int zsaid;
    if (!zsaid++) MLOG("frame generation (ZeroFG 1.4): first %s generated frame shown (%lux%lu, frame %llu)",
                       pictures == 3u ? "x4 Multi C.O.M.B.O." : "x2", (unsigned long)fg_w, (unsigned long)fg_h, (unsigned long long)it->frame);
    return 1;
}
