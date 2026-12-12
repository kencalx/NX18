#pragma once
#include <stddef.h>
#include <stdint.h>
#import <Metal/Metal.h>
#include "nvn_deswizzle.h"

int nvn_deswz_gpu_init(id<MTLDevice> dev, id<MTL4Compiler> comp);   // the kernels' pipelines, built through comp (the host's MTL4Compiler)
// Small RGBA16F arrays: write raw component bits through an integer texture
// view, across all layers in one dispatch per mip (no per-face staging/copies).
enum { NVN_DESWZ_BOUND_NONE = 0, NVN_DESWZ_BOUND_STAGE = 1, NVN_DESWZ_BOUND_DIRECT = 2, NVN_DESWZ_BOUND_LAYERS = 12, NVN_DESWZ_BOUND_SPARSE = 13 };
int nvn_deswz_gpu_direct_supported(const nvn_texdesc *d);
int nvn_deswz_gpu_layers_supported(void);
int nvn_deswz_gpu_sparse_supported(void);
int nvn_deswz_gpu_direct_rid_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                                id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                                const nvn_texdesc *d, unsigned level, MTLResourceID uint_view_rid,
                                NSUInteger view_levels, NSUInteger view_layers);
int nvn_deswz_gpu_direct_b_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                              id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                              const nvn_texdesc *d, unsigned level, id<MTLTexture> uint_view);
int nvn_deswz_gpu_direct_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table,
                            id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                            const nvn_texdesc *d, unsigned level, id<MTLTexture> uint_view);
int nvn_deswz_gpu_encode_b_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                              id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                              const nvn_texdesc *d, unsigned level, unsigned layer,
                              id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch);
int nvn_deswz_gpu_encode_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table,
                            id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                            const nvn_texdesc *d, unsigned level, unsigned layer,
                            id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch);
// Block rows [row0, row0 + nrows) only (row0 a multiple of the level's GOB block rows, 8 << its block height; not 3D): a band of a level re-uploaded where its storage was written (nvn_mtl.m
// pkg_upload_), into dst as rows of dst_pitch from dst_off
int nvn_deswz_gpu_encode_rows_b_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                                   id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                                   const nvn_texdesc *d, unsigned level, unsigned layer, uint32_t row0, uint32_t nrows,
                                   id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch);
int nvn_deswz_gpu_encode_rows_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table,
                                 id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                                 const nvn_texdesc *d, unsigned level, unsigned layer, uint32_t row0, uint32_t nrows,
                                 id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch);
// Contiguous layers [layer0, layer0 + nlayers) of one non-3D level (2D_ARRAY / CUBE / CUBE_ARRAY / 1D_ARRAY) in a single compute dispatch.
int nvn_deswz_gpu_encode_layers_b_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                                     id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                                     const nvn_texdesc *d, unsigned level, unsigned layer0, unsigned nlayers,
                                     id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch, size_t dst_layer_stride);
int nvn_deswz_gpu_encode_layers_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table,
                                   id<MTLBuffer> params, size_t params_off, id<MTLBuffer> src, uint64_t src_off,
                                   const nvn_texdesc *d, unsigned level, unsigned layer0, unsigned nlayers,
                                   id<MTLBuffer> dst, uint64_t dst_off, size_t dst_pitch, size_t dst_layer_stride);
// Per-tile descriptor (16 bytes, matches struct ST in deswz.metal) for batched 64 KB sparse-tile GPU deswizzle.
typedef struct {
    uint32_t raw_off, dst_off;
    uint16_t row_bytes, rows, tpitch;
    uint8_t  th, gobs_x;
} nvn_deswz_sparse_tile;
_Static_assert(sizeof(nvn_deswz_sparse_tile) == 16, "nvn_deswz_sparse_tile must be 16 bytes");
// Populate one sparse-tile descriptor matching nvn_deswizzle_tile's exact clipping: 1 valid, 0 outside level, -1 unsupported.
int nvn_deswz_gpu_tile_desc(const nvn_texdesc *d, unsigned level, uint32_t tx, uint32_t ty,
                            uint32_t raw_off, uint32_t dst_off, size_t dst_pitch,
                            nvn_deswz_sparse_tile *out);
// Deswizzle ntiles 64 KB sparse tiles in a single compute dispatch (tiles_buf + tiles_off holds the GPU copy of tiles_cpu[0..ntiles-1]).
int nvn_deswz_gpu_tiles_b_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table, int *bound,
                             id<MTLBuffer> params, size_t params_off,
                             id<MTLBuffer> raw, uint64_t raw_base,
                             id<MTLBuffer> dst, uint64_t dst_base,
                             id<MTLBuffer> tiles_buf, uint64_t tiles_off,
                             const nvn_deswz_sparse_tile *tiles_cpu, uint32_t ntiles);
int nvn_deswz_gpu_tiles_m4(id<MTL4ComputeCommandEncoder> enc, id<MTL4ArgumentTable> table,
                           id<MTLBuffer> params, size_t params_off,
                           id<MTLBuffer> raw, uint64_t raw_base,
                           id<MTLBuffer> dst, uint64_t dst_base,
                           id<MTLBuffer> tiles_buf, uint64_t tiles_off,
                           const nvn_deswz_sparse_tile *tiles_cpu, uint32_t ntiles);
