#import "nvn_deswizzle_gpu.h"
#import "../nvn/host_msl.h"

static id<MTLComputePipelineState> g_nvn_deswz_pipeline, g_nvn_deswz_direct;

// The kernels deswz and deswz_direct: dm/gfx/msl/deswz.metal

int nvn_deswz_gpu_init(id<MTLDevice> dev, id<MTL4Compiler> comp) {
    if (g_nvn_deswz_pipeline) return 0;
    if (!dev || !comp) return -1;
    NSError *error = nil;
    id<MTLLibrary> library = host_msl_lib(dev, "deswz", &error);   // compiled when the host is built (dm/gfx/msl/deswz.metal)
    if (!library) return -1;
    g_nvn_deswz_pipeline = host_msl_cps_simd(comp, library, @"deswz", nil, &error);   // 1D (32,1,1) kernel through the Metal 4 compiler
    NSError *de = nil; g_nvn_deswz_direct = host_msl_cps(comp, library, @"deswz_direct", nil, &de);   // 2D (8,4,1), optional: nil when the library has none
    return g_nvn_deswz_pipeline ? 0 : -1;
}

int nvn_deswz_gpu_direct_supported(const nvn_texdesc *d) {
    // Prefer retained compression for large images. This path targets many
    // small array layers where per-face dispatch/copy overhead dominates.
    return g_nvn_deswz_direct && d && d->format == 0x29 && (d->target == 4 || d->target == 9) &&
        !(d->flags & 0x78) && d->samples <= 1 && d->width && d->height && d->width <= 64 && d->height <= 64 && d->depth >= 32;
}
int nvn_deswz_gpu_direct_rid_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                                id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                                const nvn_texdesc *d, unsigned level, MTLResourceID uint_view_rid,
                                NSUInteger view_levels, NSUInteger view_layers) {
    if (!nvn_deswz_gpu_direct_supported(d) || !enc || !table || !params || !src || !uint_view_rid._impl ||
        level >= view_levels || (src_off & 7) || params_off + 64 > params.length) return -1;
    nvn_texlayout layout; nvn_tex_layout(d, &layout);
    uint32_t row,rows,slices,bpb;uint64_t base;unsigned th,td;
    if (nvn_deswizzle_geom(d,level,0,&row,&rows,&slices,&base,&th,&td,&bpb) || bpb != 8 || slices != 1 || td ||
        layout.size > src.length || src_off > src.length-layout.size || layout.layers != view_layers) return -1;
    struct {uint64_t src_off,base,layer_stride;uint32_t width,height,layers,level,th,gobs_x,gob2;} p = {
        src_off,base,layout.layer_size,MAX(d->width>>level,1u),MAX(d->height>>level,1u),layout.layers,level,th,MAX(nvn_tex_level_gobs(d,level),(row+63u)/64u),(uint32_t)nvn_gob_switch2};
    memcpy((uint8_t*)params.contents+params_off,&p,sizeof p);
    if (!bound) { [enc setArgumentTable:table]; [enc setComputePipelineState:g_nvn_deswz_direct]; }
    else if (*bound != NVN_DESWZ_BOUND_DIRECT) { [enc setComputePipelineState:g_nvn_deswz_direct]; *bound = NVN_DESWZ_BOUND_DIRECT; }
    [table setAddress:src.gpuAddress atIndex:0];[table setAddress:params.gpuAddress+params_off atIndex:2];[table setTexture:uint_view_rid atIndex:0];
    [enc dispatchThreadgroups:MTLSizeMake((p.width+7)/8,(p.height+3)/4,p.layers) threadsPerThreadgroup:MTLSizeMake(8,4,1)];
    return 0;
}
int nvn_deswz_gpu_direct_b_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                              id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                              const nvn_texdesc *d, unsigned level, id<MTLTexture> view) {
    if (!view || view.pixelFormat != MTLPixelFormatRGBA16Uint || view.textureType != MTLTextureType2DArray) return -1;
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
    uint32_t row_bytes, rows, slices, bpb;
    uint64_t base;
    unsigned th, td;
    if (nvn_deswizzle_geom(d, level, layer, &row_bytes, &rows, &slices, &base, &th, &td, &bpb) || dst_pitch < row_bytes) return -1;
    if (row0 || nrows != UINT32_MAX) {
        uint32_t band = 8u << th;
        if (slices != 1 || row0 % band || row0 >= rows || !nrows) return -1;
        base += (uint64_t)(row0 / band) * MAX(nvn_tex_level_gobs(d, level), (row_bytes + 63u) >> 6) * 512u * (1u << th);
        rows = MIN(nrows, rows - row0);
    }
    struct { uint64_t src_off, dst_off, base, pitch; uint32_t row_bytes, rows, slices, th, td, gobs_x, gob2; } p = {
        src_off, dst_off, base, dst_pitch, row_bytes, rows, slices, th, td, MAX(nvn_tex_level_gobs(d, level), (row_bytes + 63u) >> 6), (uint32_t)nvn_gob_switch2   // GOB columns as laid out (nvn_tex_level_gobs)
    };
    if (params_off > params.length || sizeof p > params.length - params_off) return -1;
    if (src_off > src.length || base > src.length - src_off) return -1;
    if (dst_off > dst.length || row_bytes > dst.length - dst_off) return -1;
    if (slices && rows) {
        uint64_t total_rows = (uint64_t)slices * rows;
        if (total_rows > 1 && total_rows - 1 > (dst.length - dst_off - row_bytes) / dst_pitch) return -1;
    }
    memcpy((uint8_t *)params.contents + params_off, &p, sizeof p);
    if (!bound) {
        [enc setArgumentTable:table];
        [enc setComputePipelineState:g_nvn_deswz_pipeline];
    } else if (*bound != NVN_DESWZ_BOUND_STAGE) {
        [enc setComputePipelineState:g_nvn_deswz_pipeline];
        *bound = NVN_DESWZ_BOUND_STAGE;
    }
    [table setAddress:src.gpuAddress atIndex:0];
    [table setAddress:dst.gpuAddress atIndex:1];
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
