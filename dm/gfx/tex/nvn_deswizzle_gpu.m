#import "nvn_deswizzle_gpu.h"
#import "../nvn/host_msl.h"

static id<MTLComputePipelineState> g_nvn_deswz_pipeline, g_nvn_deswz_layers, g_nvn_deswz_sparse;
static id<MTLComputePipelineState> g_nvn_deswz_direct[5], g_nvn_deswz_direct_3d[5];

// Per-encoder/table buffer-address cache for deduplicating redundant [table setAddress:... atIndex:0/1] calls
// across consecutive dispatches on the same upload encoder. Invalidated whenever !bound, *bound == NVN_DESWZ_BOUND_NONE,
// or enc/table pointer changes.
static __thread const void *t_deswz_enc, *t_deswz_table;
static __thread uint64_t t_deswz_a0, t_deswz_a1;
static __thread uint8_t t_deswz_v0, t_deswz_v1;

static inline void deswz_bind_begin(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                                    int bstate, id<MTLComputePipelineState> ps) {
    const void *ep = (__bridge const void *)enc, *tp = (__bridge const void *)table;
    if (!bound) {
        [enc setArgumentTable:table];
        [enc setComputePipelineState:ps];
        t_deswz_enc = NULL; t_deswz_table = NULL; t_deswz_v0 = t_deswz_v1 = 0;
        return;
    }
    if (*bound == NVN_DESWZ_BOUND_NONE || t_deswz_enc != ep || t_deswz_table != tp) {
        t_deswz_enc = ep; t_deswz_table = tp; t_deswz_v0 = t_deswz_v1 = 0;
    }
    if (*bound != bstate) {
        [enc setComputePipelineState:ps];
        *bound = bstate;
    }
}
static inline void deswz_set_addr0(id<MTL4ArgumentTable> table, int *bound, uint64_t addr) {
    if (!bound || !t_deswz_v0 || t_deswz_a0 != addr) {
        [table setAddress:addr atIndex:0];
        if (bound) { t_deswz_a0 = addr; t_deswz_v0 = 1; }
    }
}
static inline void deswz_set_addr1(id<MTL4ArgumentTable> table, int *bound, uint64_t addr) {
    if (!bound || !t_deswz_v1 || t_deswz_a1 != addr) {
        [table setAddress:addr atIndex:1];
        if (bound) { t_deswz_a1 = addr; t_deswz_v1 = 1; }
    }
}

// The kernels deswz and deswz_direct[_1|_2|_8|_16|_3d_*]: dm/gfx/msl/deswz.metal

static inline int deswz_direct_bpp_idx(uint32_t bpb) {
    switch (bpb) {
        case 1: return 0;
        case 2: return 1;
        case 4: return 2;
        case 8: return 3;
        case 16: return 4;
        default: return -1;
    }
}

static inline MTLPixelFormat deswz_direct_view_pf(uint32_t bpb) {
    switch (bpb) {
        case 1: return MTLPixelFormatR8Uint;
        case 2: return MTLPixelFormatR16Uint;
        case 4: return MTLPixelFormatR32Uint;
        case 8: return MTLPixelFormatRG32Uint;
        case 16: return MTLPixelFormatRGBA32Uint;
        default: return MTLPixelFormatInvalid;
    }
}

// Uncompressed ordinary color formats whose bits can be written through an integer view (R8/R16/R32/RG32/RGBA32Uint).
// Excludes depth/stencil, packed 16-bit (RGB565/RGBA4/BGR5A1 — distinct Metal view class), 3-component, and block-compressed formats.
static int deswz_direct_fmt_ok(int fmt, uint32_t *out_bpb) {
    if (fmt < 0x01 || fmt > 0x9C) return 0;
    if ((fmt >= 0x31 && fmt <= 0x36) || (fmt >= 0x19 && fmt <= 0x24) || (fmt >= 0x5D && fmt <= 0x62) ||
        (fmt >= 0x39 && fmt <= 0x3C) || (fmt >= 0x95 && fmt <= 0x98) ||
        fmt == 0x69 || fmt == 0x6A || fmt == 0x6C) return 0;
    int bw = 0, bh = 0;
    int bpb = nvn_fmt_bpb(fmt, &bw, &bh);
    if (bw != 1 || bh != 1 || deswz_direct_bpp_idx((uint32_t)bpb) < 0) return 0;
    if (out_bpb) *out_bpb = (uint32_t)bpb;
    return 1;
}

int nvn_deswz_gpu_init(id<MTLDevice> dev, id<MTL4Compiler> comp) {
    if (g_nvn_deswz_pipeline) return 0;
    if (!dev || !comp) return -1;
    NSError *error = nil;
    id<MTLLibrary> library = host_msl_lib(dev, "deswz", &error);   // compiled when the host is built (dm/gfx/msl/deswz.metal)
    if (!library) return -1;
    g_nvn_deswz_pipeline = host_msl_cps_simd(comp, library, @"deswz", nil, &error);   // 1D (32,1,1) kernel through the Metal 4 compiler
    NSError *le = nil;
    g_nvn_deswz_layers = host_msl_cps_simd(comp, library, @"deswz_layers", nil, &le);
    NSError *se = nil;
    g_nvn_deswz_sparse = host_msl_cps_simd(comp, library, @"deswz_sparse_tiles", nil, &se);
    static NSString *const kDirectNames[5] = {
        @"deswz_direct_1", @"deswz_direct_2", @"deswz_direct", @"deswz_direct_8", @"deswz_direct_16"
    };
    static NSString *const kDirect3DNames[5] = {
        @"deswz_direct_3d_1", @"deswz_direct_3d_2", @"deswz_direct_3d_4", @"deswz_direct_3d_8", @"deswz_direct_3d_16"
    };
    for (int i = 0; i < 5; i++) {
        NSError *de = nil;
        g_nvn_deswz_direct[i] = host_msl_cps(comp, library, kDirectNames[i], nil, &de);       // 2D/2D-array (8,4,1), optional
        de = nil;
        g_nvn_deswz_direct_3d[i] = host_msl_cps(comp, library, kDirect3DNames[i], nil, &de);  // 3D (8,4,1), optional
    }
    return g_nvn_deswz_pipeline ? 0 : -1;
}

int nvn_deswz_gpu_direct_supported(const nvn_texdesc *d) {
    if (!d || (d->flags & 0x78) || d->samples > 1 || !d->width || !d->height) return 0;
    uint32_t bpb = 0;
    if (!deswz_direct_fmt_ok(d->format, &bpb)) return 0;
    int idx = deswz_direct_bpp_idx(bpb);
    if (idx < 0) return 0;
    // Policy 1: Small RGBA16F arrays where per-face staging/copy overhead dominates over retained compression.
    int small_rgba16f = d->format == 0x29 && (d->target == 4 || d->target == 9) &&
                        d->width <= 64 && d->height <= 64 && d->depth >= 32;
    // Policy 2: Non-compressible image-usage textures (NVN_TEXTURE_FLAGS_IMAGE = 0x4) that already carry
    // MTLTextureUsageShaderWrite across all uncompressed 1/2/4/8/16-byte block-linear 2D/2D-array/3D formats.
    // COMPRESSIBLE (0x08), LINEAR (0x10), SPARSE (0x20), LINEAR_RENDER_TARGET (0x40) are excluded above via (d->flags & 0x78).
    int target_ok = d->target == 0 || d->target == 1 || d->target == 2 || d->target == 3 ||
                    d->target == 4 || d->target == 7 || d->target == 8 || d->target == 9;
    int gen_img = (d->flags & 0x4) && target_ok && (d->target != 2 || d->depth > 0);
    // Policy 3: Small read-only uncompressed 1/2/4/8/16-Bpp 2D/2D-array/3D assets (w * h <= 65536) where
    // skipping staging + blit beats keeping lossless compression on small textures.
    int small_asset_target = d->target == 1 || d->target == 2 || d->target == 4;
    int small_asset = small_asset_target && (d->target != 2 || d->depth > 0) &&
                      ((uint64_t)d->width * (uint64_t)d->height <= 65536ull);
    if (!small_rgba16f && !gen_img && !small_asset) return 0;
    id<MTLComputePipelineState> ps = (d->target == 2) ? g_nvn_deswz_direct_3d[idx] : g_nvn_deswz_direct[idx];
    return ps != nil;
}
int nvn_deswz_gpu_layers_supported(void) { return g_nvn_deswz_layers != nil; }
int nvn_deswz_gpu_sparse_supported(void) { return g_nvn_deswz_sparse != nil; }
static inline uint32_t deswz_gpu_mip(uint32_t s, unsigned l) { if (l >= 32) return 1; s >>= l; return s ? s : 1; }

// Single-walk level geometry for GPU deswizzle dispatch: uses one nvn_tex_level_info() walk
// instead of separate nvn_tex_layout + nvn_tex_level_offset + nvn_tex_level_tiles + nvn_tex_level_gobs calls.
static int deswz_gpu_geom(const nvn_texdesc *d, unsigned level, unsigned layer, nvn_texlayout *layout_out,
                          uint32_t *row_bytes, uint32_t *rows, uint32_t *slices, uint64_t *base,
                          uint32_t *lvl_gobs, unsigned *th, unsigned *td, uint32_t *bpb) {
    if (!d || level >= 32 || !row_bytes || !rows || !slices || !base || !th || !td || !bpb) return -1;
    if (d->target == 5 || d->target == 6 || d->target == 10 || (d->flags & 0x50) || d->samples > 1) return -1;
    int bw, bh;
    *bpb = (uint32_t)nvn_fmt_bpb(d->format, &bw, &bh);
    if (!*bpb || level >= (d->levels ? d->levels : 1)) return -1;
    uint64_t layer_off = 0;
    if (layout_out || layer > 0) {
        nvn_texlayout L;
        nvn_tex_layout(d, &L);
        if (layer >= L.layers) return -1;
        layer_off = (uint64_t)layer * L.layer_size;
        if (layout_out) *layout_out = L;
    }
    int one_d = d->target == 0 || d->target == 3;
    uint32_t w = deswz_gpu_mip(d->width, level), h = one_d ? 1 : deswz_gpu_mip(d->height, level);
    *slices = d->target == 2 ? deswz_gpu_mip(d->depth ? d->depth : 1, level) : 1;
    uint64_t rb64 = ((uint64_t)w + (uint32_t)bw - 1) / (uint32_t)bw * *bpb;
    uint64_t rows64 = ((uint64_t)h + (uint32_t)bh - 1) / (uint32_t)bh;
    if (rb64 > UINT32_MAX || rows64 > UINT32_MAX) return -1;
    *row_bytes = (uint32_t)rb64;
    *rows = (uint32_t)rows64;
    uint64_t loff = 0;
    nvn_tex_level_info(d, level, &loff, lvl_gobs, th, td);
    *base = layer_off + loff;
    return 0;
}

int nvn_deswz_gpu_direct_rid_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                                id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                                const nvn_texdesc *d, unsigned level, MTLResourceID uint_view_rid,
                                NSUInteger view_levels, NSUInteger view_layers) {
    if (!nvn_deswz_gpu_direct_supported(d) || !enc || !table || !params || !src || !uint_view_rid._impl ||
        level >= view_levels || params_off + 64 > params.length) return -1;
    nvn_texlayout layout;
    uint32_t row, rows, slices, bpb, lvl_gobs = 0; uint64_t base; unsigned th, td;
    if (deswz_gpu_geom(d, level, 0, &layout, &row, &rows, &slices, &base, &lvl_gobs, &th, &td, &bpb)) return -1;
    int idx = deswz_direct_bpp_idx(bpb);
    if (idx < 0 || (src_off & (uint64_t)(bpb - 1u)) || layout.size > src.length || src_off > src.length - layout.size) return -1;
    int is3d = d->target == 2;
    uint32_t z_count = 0, blocks_y = 0;
    if (is3d) {
        if (!slices || view_layers != 1) return -1;
        z_count = slices;
        blocks_y = (rows + (8u << th) - 1u) >> (3u + th);
    } else {
        if (slices != 1 || td || layout.layers != view_layers) return -1;
        z_count = layout.layers;
    }
    id<MTLComputePipelineState> ps = is3d ? g_nvn_deswz_direct_3d[idx] : g_nvn_deswz_direct[idx];
    if (!ps) return -1;
    uint32_t w = row / bpb, h = rows;
    if (!w || !h) return -1;
    struct { uint64_t src_off, base, layer_stride; uint32_t width, height, layers, level, th, td, blocks_y, gobs_x, gob2; } p = {
        src_off, base, layout.layer_size, w, h, z_count, level, th, td, blocks_y,
        MAX(lvl_gobs, (row + 63u) / 64u), (uint32_t)nvn_gob_switch2
    };
    _Static_assert(sizeof p <= 64, "deswz_direct param struct must fit in 64-byte cell");
    memcpy((uint8_t *)params.contents + params_off, &p, sizeof p);
    int bstate = NVN_DESWZ_BOUND_DIRECT + (is3d ? 5 : 0) + idx;
    deswz_bind_begin(enc, table, bound, bstate, ps);
    deswz_set_addr0(table, bound, src.gpuAddress);
    [table setAddress:params.gpuAddress + params_off atIndex:2];
    [table setTexture:uint_view_rid atIndex:0];
    [enc dispatchThreadgroups:MTLSizeMake((w + 7u) / 8u, (h + 3u) / 4u, z_count) threadsPerThreadgroup:MTLSizeMake(8, 4, 1)];
    return 0;
}
int nvn_deswz_gpu_direct_b_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                              id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                              const nvn_texdesc *d, unsigned level, id<MTLTexture> view) {
    uint32_t bpb = 0;
    if (!d || !view || !deswz_direct_fmt_ok(d->format, &bpb)) return -1;
    MTLTextureType want_tt = (d->target == 2) ? MTLTextureType3D : MTLTextureType2DArray;
    if (view.pixelFormat != deswz_direct_view_pf(bpb) || view.textureType != want_tt) return -1;
    return nvn_deswz_gpu_direct_rid_m4(enc, table, bound, params, params_off, src, src_off, d, level,
                                       view.gpuResourceID, view.mipmapLevelCount, view.arrayLength);
}
int nvn_deswz_gpu_direct_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table,
                            id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                            const nvn_texdesc *d, unsigned level, id<MTLTexture> view) {
    return nvn_deswz_gpu_direct_b_m4(enc, table, NULL, params, params_off, src, src_off, d, level, view);
}

// Block rows [row0, row0 + nrows) of one level and layer (row0 a multiple of a GOB block's rows, 8 << th; nrows clipped to the level), into dst from dst_off on: the band's GOB blocks lie
// contiguously from base + (row0 / (8 << th)) * gobs_x * block, so the band is a level of its own that starts there. Not for 3D levels (their blocks interleave the depth planes)
static int deswz_encode(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                        id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                        const nvn_texdesc *d, unsigned level, unsigned layer, uint32_t row0, uint32_t nrows,
                        id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch) {
    if (!g_nvn_deswz_pipeline || !enc || !table || !params || !src || !dst || !d) return -1;
    uint32_t row_bytes, rows, slices, bpb, lvl_gobs = 0;
    uint64_t base;
    unsigned th, td;
    if (deswz_gpu_geom(d, level, layer, NULL, &row_bytes, &rows, &slices, &base, &lvl_gobs, &th, &td, &bpb) || dst_pitch < row_bytes || th > 15 || td > 15) return -1;
    uint32_t gobs_x_layout = MAX(lvl_gobs, (row_bytes + 63u) >> 6);
    if (row0 || nrows != UINT32_MAX) {
        uint32_t band = 8u << th;
        if (slices != 1 || row0 % band || row0 >= rows || !nrows) return -1;
        base += (uint64_t)(row0 / band) * gobs_x_layout * 512u * (1u << th);
        rows = MIN(nrows, rows - row0);
    }
    struct { uint64_t src_off, dst_off, base, pitch; uint32_t row_bytes, rows, slices, th, td, gobs_x, gob2; } p = {
        src_off, dst_off, base, dst_pitch, row_bytes, rows, slices, th, td, gobs_x_layout, (uint32_t)nvn_gob_switch2   // GOB columns as laid out (nvn_tex_level_info)
    };
    if (params_off > params.length || sizeof p > params.length - params_off) return -1;
    if (src_off > src.length || base > src.length - src_off) return -1;
    if (row_bytes && rows && slices) {
        uint64_t blocks_y = (((uint64_t)rows - 1u) >> (3u + th)) + 1u;
        uint64_t blocks_z = (((uint64_t)slices - 1u) >> td) + 1u;
        uint64_t block_sz = 512ull << (th + td);
        uint64_t need = 0;
        if (__builtin_mul_overflow((uint64_t)gobs_x_layout, blocks_y, &need) ||
            __builtin_mul_overflow(need, blocks_z, &need) ||
            __builtin_mul_overflow(need, block_sz, &need) ||
            need > src.length - src_off - base) return -1;
    }
    if (dst_off > dst.length || row_bytes > dst.length - dst_off) return -1;
    if (slices && rows) {
        uint64_t total_rows = (uint64_t)slices * rows;
        if (total_rows > 1 && total_rows - 1 > (dst.length - dst_off - row_bytes) / dst_pitch) return -1;
    }
    memcpy((uint8_t *)params.contents + params_off, &p, sizeof p);
    deswz_bind_begin(enc, table, bound, NVN_DESWZ_BOUND_STAGE, g_nvn_deswz_pipeline);
    deswz_set_addr0(table, bound, src.gpuAddress);
    deswz_set_addr1(table, bound, dst.gpuAddress);
    [table setAddress:params.gpuAddress + params_off atIndex:2];
    NSUInteger gobs_x = (row_bytes + 63u) >> 6;
    NSUInteger gobs_y = (rows + 7u) >> 3;
    [enc dispatchThreadgroups:MTLSizeMake(gobs_x, gobs_y, slices) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    return 0;
}
int nvn_deswz_gpu_encode_b_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                              id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                              const nvn_texdesc *d, unsigned level, unsigned layer,
                              id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch) {
    return deswz_encode(enc, table, bound, params, params_off, src, src_off, d, level, layer, 0, UINT32_MAX, dst, dst_off, dst_pitch);
}
int nvn_deswz_gpu_encode_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table,
                            id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                            const nvn_texdesc *d, unsigned level, unsigned layer,
                            id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch) {
    return deswz_encode(enc, table, NULL, params, params_off, src, src_off, d, level, layer, 0, UINT32_MAX, dst, dst_off, dst_pitch);
}
int nvn_deswz_gpu_encode_rows_b_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                                   id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                                   const nvn_texdesc *d, unsigned level, unsigned layer, uint32_t row0, uint32_t nrows,
                                   id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch) {
    if (!nrows || nrows == UINT32_MAX) return -1;
    return deswz_encode(enc, table, bound, params, params_off, src, src_off, d, level, layer, row0, nrows, dst, dst_off, dst_pitch);
}
int nvn_deswz_gpu_encode_rows_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table,
                                 id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                                 const nvn_texdesc *d, unsigned level, unsigned layer, uint32_t row0, uint32_t nrows,
                                 id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch) {
    if (!nrows || nrows == UINT32_MAX) return -1;
    return deswz_encode(enc, table, NULL, params, params_off, src, src_off, d, level, layer, row0, nrows, dst, dst_off, dst_pitch);
}

int nvn_deswz_gpu_encode_layers_b_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                                     id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                                     const nvn_texdesc *d, unsigned level, unsigned layer0, unsigned nlayers,
                                     id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch, size_t dst_layer_stride) {
    if (!g_nvn_deswz_layers || !enc || !table || !params || !src || !dst || !d || !nlayers) return -1;
    nvn_texlayout layout;
    uint32_t row_bytes, rows, slices, bpb, lvl_gobs = 0; uint64_t base; unsigned th, td;
    if (deswz_gpu_geom(d, level, layer0, &layout, &row_bytes, &rows, &slices, &base, &lvl_gobs, &th, &td, &bpb)) return -1;
    if (nlayers > layout.layers - layer0) return -1;
    if (slices != 1 || td != 0 || th > 15 || dst_pitch < row_bytes || dst_pitch > UINT32_MAX) return -1;
    if (nlayers > 1 && rows && dst_layer_stride < (uint64_t)(rows - 1u) * dst_pitch + row_bytes) return -1;
    uint32_t gobs_x = MAX(lvl_gobs, (row_bytes + 63u) >> 6);
    uint32_t flags = (th & 15u) | ((td & 15u) << 4) | (((uint32_t)(nvn_gob_switch2 != 0)) << 8) | 512u;
    struct {
        uint64_t src_off, dst_off, base, src_layer_stride, dst_layer_stride;
        uint32_t pitch, row_bytes, rows, layers, gobs_x, flags;
    } p = {
        src_off, dst_off, base, layout.layer_size, (uint64_t)dst_layer_stride,
        (uint32_t)dst_pitch, row_bytes, rows, nlayers, gobs_x, flags
    };
    _Static_assert(sizeof p <= 64, "deswz_layers param struct must fit in 64-byte cell");
    if (params_off > params.length || sizeof p > params.length - params_off) return -1;
    if (src_off > src.length || base > src.length - src_off) return -1;
    uint64_t src_avail = src.length - src_off - base;
    uint64_t level_span = 0;
    if (row_bytes && rows) {
        uint64_t blocks_y = (((uint64_t)rows - 1u) >> (3u + th)) + 1u;
        uint64_t block_sz = 512ull << th;
        if (__builtin_mul_overflow((uint64_t)gobs_x, blocks_y, &level_span) ||
            __builtin_mul_overflow(level_span, block_sz, &level_span) ||
            level_span > src_avail) return -1;
    }
    if (nlayers > 1 && layout.layer_size && (uint64_t)(nlayers - 1u) > (src_avail - level_span) / layout.layer_size) return -1;
    if (dst_off > dst.length || row_bytes > dst.length - dst_off) return -1;
    if (rows) {
        uint64_t dst_avail = dst.length - dst_off;
        uint64_t one_end = (uint64_t)(rows - 1u) * dst_pitch + row_bytes;
        if (one_end > dst_avail) return -1;
        if (nlayers > 1 && dst_layer_stride && (uint64_t)(nlayers - 1u) > (dst_avail - one_end) / dst_layer_stride) return -1;
    }
    memcpy((uint8_t *)params.contents + params_off, &p, sizeof p);
    deswz_bind_begin(enc, table, bound, NVN_DESWZ_BOUND_LAYERS, g_nvn_deswz_layers);
    deswz_set_addr0(table, bound, src.gpuAddress);
    deswz_set_addr1(table, bound, dst.gpuAddress);
    [table setAddress:params.gpuAddress + params_off atIndex:2];
    NSUInteger gx = (row_bytes + 63u) >> 6;
    NSUInteger gy = (rows + 7u) >> 3;
    [enc dispatchThreadgroups:MTLSizeMake(gx, gy, nlayers) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    return 0;
}
int nvn_deswz_gpu_encode_layers_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table,
                                   id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                                   const nvn_texdesc *d, unsigned level, unsigned layer0, unsigned nlayers,
                                   id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch, size_t dst_layer_stride) {
    return nvn_deswz_gpu_encode_layers_b_m4(enc, table, NULL, params, params_off, src, src_off, d, level, layer0, nlayers, dst, dst_off, dst_pitch, dst_layer_stride);
}

int nvn_deswz_gpu_tile_desc(const nvn_texdesc *d, unsigned level, uint32_t tx, uint32_t ty,
                            uint32_t raw_off, uint32_t dst_off, size_t dst_pitch,
                            nvn_deswz_sparse_tile *out) {
    if (!d || !out) return -1;
    uint32_t row_bytes, rows, slices, bpb; uint64_t base; unsigned th, td;
    if (deswz_gpu_geom(d, level, 0, NULL, &row_bytes, &rows, &slices, &base, NULL, &th, &td, &bpb) || td || slices != 1 || th > 7) return -1;
    uint32_t trb = (128u >> th) * 64u, trows = 8u << th;
    uint64_t x0 = (uint64_t)tx * trb, y0 = (uint64_t)ty * trows;
    if (x0 >= row_bytes || y0 >= rows) return 0;
    uint32_t w = row_bytes - (uint32_t)x0 < trb ? row_bytes - (uint32_t)x0 : trb;
    uint32_t h = rows - (uint32_t)y0 < trows ? rows - (uint32_t)y0 : trows;
    if (dst_pitch < w || dst_pitch > UINT16_MAX || w > UINT16_MAX || h > UINT16_MAX) return -1;
    uint32_t gx = (w + 63u) >> 6;
    if (!gx || gx > UINT8_MAX) return -1;
    *out = (nvn_deswz_sparse_tile){raw_off, dst_off, (uint16_t)w, (uint16_t)h, (uint16_t)dst_pitch, (uint8_t)th, (uint8_t)gx};
    return 1;
}

int nvn_deswz_gpu_tiles_b_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                             id<MTLBuffer> params, size_t params_off,
                             id<MTLBuffer> raw, uint64_t raw_base,
                             id<MTLBuffer> dst, uint64_t dst_base,
                             id<MTLBuffer> tiles_buf, uint64_t tiles_off,
                             const nvn_deswz_sparse_tile *tiles_cpu, uint32_t ntiles) {
    if (!g_nvn_deswz_sparse || !enc || !table || !params || !raw || !dst || !tiles_buf || !tiles_cpu || !ntiles) return -1;
    if (raw_base > raw.length || dst_base > dst.length) return -1;
    if ((tiles_off & 3u) || tiles_off > tiles_buf.length || (uint64_t)ntiles * sizeof(nvn_deswz_sparse_tile) > tiles_buf.length - tiles_off) return -1;
    uint64_t raw_avail = raw.length - raw_base, dst_avail = dst.length - dst_base;
    uint32_t max_gx = 0, max_gy = 0;
    for (uint32_t i = 0; i < ntiles; i++) {
        const nvn_deswz_sparse_tile *t = &tiles_cpu[i];
        if (t->th > 7 || !t->row_bytes || !t->rows || t->tpitch < t->row_bytes) return -1;
        uint32_t trb = (128u >> t->th) * 64u, trows = 8u << t->th;
        if (t->row_bytes > trb || t->rows > trows) return -1;
        uint32_t gx = (t->row_bytes + 63u) >> 6, gy = (t->rows + 7u) >> 3;
        if (t->gobs_x != gx) return -1;
        if ((uint64_t)t->raw_off + 65536ull > raw_avail) return -1;
        uint64_t dst_end = (uint64_t)t->dst_off + (uint64_t)(t->rows - 1u) * t->tpitch + t->row_bytes;
        if (dst_end > dst_avail) return -1;
        if (gx > max_gx) max_gx = gx;
        if (gy > max_gy) max_gy = gy;
    }
    struct { uint64_t raw_base, dst_base; uint32_t ntiles, gob2; } p = {
        raw_base, dst_base, ntiles, (uint32_t)(nvn_gob_switch2 != 0)
    };
    _Static_assert(sizeof p <= 64, "deswz_sparse_tiles param struct must fit in 64-byte cell");
    if (params_off > params.length || sizeof p > params.length - params_off) return -1;
    memcpy((uint8_t *)params.contents + params_off, &p, sizeof p);
    deswz_bind_begin(enc, table, bound, NVN_DESWZ_BOUND_SPARSE, g_nvn_deswz_sparse);
    deswz_set_addr0(table, bound, raw.gpuAddress);
    deswz_set_addr1(table, bound, dst.gpuAddress);
    [table setAddress:params.gpuAddress + params_off atIndex:2];
    [table setAddress:tiles_buf.gpuAddress + tiles_off atIndex:3];
    [enc dispatchThreadgroups:MTLSizeMake(max_gx, max_gy, ntiles) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    return 0;
}
int nvn_deswz_gpu_tiles_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table,
                           id<MTLBuffer> params, size_t params_off,
                           id<MTLBuffer> raw, uint64_t raw_base,
                           id<MTLBuffer> dst, uint64_t dst_base,
                           id<MTLBuffer> tiles_buf, uint64_t tiles_off,
                           const nvn_deswz_sparse_tile *tiles_cpu, uint32_t ntiles) {
    return nvn_deswz_gpu_tiles_b_m4(enc, table, NULL, params, params_off, raw, raw_base, dst, dst_base, tiles_buf, tiles_off, tiles_cpu, ntiles);
}
