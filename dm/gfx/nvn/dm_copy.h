// dm_copy_big: the host's large CPU copies (64 KB and more) through the SME unit in streaming-SVE mode where the CPU has SME2 (the A20, the M4), memcpy elsewhere (M1, M2,
// M3) and below 64 KB (dm_copy.c). memmove semantics: overlapping ranges are copied by memmove. Switch: DM_SSVE_COPY=1 enables streaming (default on iPhone/iOS, off on macOS).
// site: which caller, for the big-copy line of the power tick (hle_nvn.c power_line, dm_copy_big_text).
#pragma once
#define NX_DM_COPY_H 1
#include <stddef.h>
#include <stdint.h>
enum { DMC_SPARSE,     // a sparse pool's texture gathered from its page table (hle_nvn.c nvn_sparse_copy), runs of consecutive physical pages; a placement
                       // sparse texture's 64 KB tile (nvn_mtl.m)
       DMC_LINEAR,     // a linear texture's rows into the upload staging buffer (nvn_mtl.m pkg_upload_'s CPU path)
       DMC_POOL,       // a texture pool table copied for its next version (nvn_mtl.m pool_patch_take)
       DMC_VBUF,       // a vertex stream not 4-byte aligned copied into the arena (nvn_mtl.m vbuf_unaligned)
       DMC_CAPTURE,    // DM_NVN_CAPTURE's new pool regions (nvn_capture.inc cap_reg_write)
       DMC_OTHER,      // tests
       DMC_N };
#define DMC_MIN (64u << 10)   // below this, memcpy: the switch in and out (10-16 ns) and the page touches do not pay
void dm_copy_big(void *dst, const void *src, size_t n, int site);
int dm_copy_ssve(void);   // 1 when copies of DMC_MIN or more go through the SME unit (SME2 present, DM_SSVE_COPY not 0); read once
// The copies since the last call, one part per site that copied (calls, MB, ms, MB streamed), into out; 0 (out empty) when nothing was copied
int dm_copy_big_text(char *out, size_t n);
// Tests: -1 as the CPU and DM_SSVE_COPY decide (the default), 0 memcpy only, 1 streaming whenever the CPU can
void dm_copy_big_force(int mode);

// Cluster-wide SME2 runtime gate (<= 2 concurrent streaming threads per cluster, Apple Silicon CPU Optimization Guide 5.0 Ch. 6):
int dm_sme2_available(void);
int dm_sme2_try_enter(void);
void dm_sme2_leave(void);

// Streaming-SVE (FEAT_SME2, SVL=64 B) bulk kernels (dm_copy_ssve.S); callers must guard with dm_sme2_try_enter() or dm_sme2_available():
size_t dm_ssve_zero_sparse(void *page_aligned_dst, size_t page_aligned_len);
int dm_ssve_has_nonfinite(const void *data, size_t byte_len, int elem_bytes);
void dm_ssve_deswizzle_gobs(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src, size_t num_gobs_x, size_t gob_stride);
void dm_ssve_deswizzle_gobs_sw2(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src, size_t num_gobs_x, size_t gob_stride);
void dm_ssve_swizzle_rb_u8(uint8_t *dst, const uint8_t *src, size_t npixels);
void dm_fast_swizzle_rb_u8(uint8_t *dst, const uint8_t *src, size_t npixels);
void dm_ssve_nv12_to_rgba(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *y_plane, size_t y_stride,
                          const uint8_t *uv_plane, size_t uv_stride, uint32_t width, uint32_t height,
                          const int32_t coeffs[6]);
int dm_fast_nv12_to_rgba_try(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *y_plane, size_t y_stride,
                             const uint8_t *uv_plane, size_t uv_stride, uint32_t width, uint32_t height,
                             const int32_t coeffs[6]);
void dm_fast_nv12_to_rgba(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *y_plane, size_t y_stride,
                          const uint8_t *uv_plane, size_t uv_stride, uint32_t width, uint32_t height,
                          const int32_t coeffs[6]);

// Wave 60 Track 4: FEAT_SME2 SSVE + wide-NEON BC1/BC2/BC3 block texture decode and TexAneNet RGBA8 <-> Planar NCHW FP16 pack/fusion:
#define DM_TEX_ANE_PACK_DZ_MAX(dz_u16, max_u16) (((uint32_t)(uint16_t)(max_u16) << 16) | (uint32_t)(uint16_t)(dz_u16))
#define DM_TEX_ANE_DZ_MAX_F16 0x7BFF1C19u   // lo16=0x1C19 ((_Float16)0.004f), hi16=0x7BFF ((_Float16)65504.0f)

void dm_ssve_decode_bc_blocks(uint8_t *dst_blocks_rgba64, const uint8_t *src_bc, size_t nblocks, int bc_type);
void dm_fast_decode_bc(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc, uint32_t w, uint32_t h, int bc_type);
int dm_fast_decode_bc_try(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc, uint32_t w, uint32_t h, int bc_type);
void dm_ssve_rgba8_to_nchw_f16(uint16_t *dst_r, uint16_t *dst_g, uint16_t *dst_b, const uint8_t *src_rgba, size_t npixels);
int dm_fast_rgba8_to_nchw_f16_try(uint16_t *dst_r, uint16_t *dst_g, uint16_t *dst_b, const uint8_t *src_rgba, size_t npixels);
void dm_ssve_nchw_f16_delta_to_rgba8(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                     const uint16_t *delta_r, const uint16_t *delta_g, const uint16_t *delta_b,
                                     size_t npixels, uint32_t dz_max_f16_packed);
int dm_fast_nchw_f16_delta_to_rgba8_try(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                        const uint16_t *delta_r, const uint16_t *delta_g, const uint16_t *delta_b,
                                        size_t npixels, uint32_t dz_max_f16_packed);

// Wave 61 Track 4: FEAT_SME2 2D tile-batched 4-channel TexAneNet pack/delta-restore, multi-band GOB deswizzle & write-side GOB swizzle:
#define DM_GOB_BAND_BH_REM(bh, init_rem) (((uint64_t)(uint32_t)(bh) << 32) | (uint32_t)(init_rem))

void dm_ssve_deswizzle_gobs_bands(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src,
                                  size_t num_gobs_x, size_t gob_stride, size_t num_bands,
                                  size_t band_wrap_step, uint64_t bh_and_rem);
void dm_ssve_deswizzle_gobs_sw2_bands(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src,
                                      size_t num_gobs_x, size_t gob_stride, size_t num_bands,
                                      size_t band_wrap_step, uint64_t bh_and_rem);
void dm_ssve_swizzle_gobs(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
                          size_t num_gobs_x, size_t gob_stride);
void dm_ssve_swizzle_gobs_sw2(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
                              size_t num_gobs_x, size_t gob_stride);
void dm_ssve_swizzle_gobs_bands(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
                                size_t num_gobs_x, size_t gob_stride, size_t num_bands,
                                size_t band_wrap_step, uint64_t bh_and_rem);
void dm_ssve_swizzle_gobs_sw2_bands(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
                                    size_t num_gobs_x, size_t gob_stride, size_t num_bands,
                                    size_t band_wrap_step, uint64_t bh_and_rem);

void dm_ssve_rgba8_to_nchw4_f16_2d(uint16_t *const dst_planes[4], const uint8_t *src_rgba,
                                   size_t src_stride_bytes, size_t dst_row_stride_elems,
                                   uint32_t row_px, uint32_t nrows);
int dm_fast_rgba8_to_nchw4_f16_2d_try(uint16_t *dst_r, uint16_t *dst_g, uint16_t *dst_b, uint16_t *dst_a,
                                      const uint8_t *src_rgba, size_t src_stride_bytes,
                                      size_t dst_row_stride_elems, uint32_t row_px, uint32_t nrows);
void dm_ssve_nchw_f16_delta_to_rgba8_2d(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                        size_t rgba_stride_bytes,
                                        const uint16_t *const delta_planes[3],
                                        size_t delta_row_stride_elems,
                                        uint32_t row_px, uint32_t nrows,
                                        uint32_t dz_max_f16_packed);
int dm_fast_nchw_f16_delta_to_rgba8_2d_try(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                           size_t rgba_stride_bytes,
                                           const uint16_t *delta_r, const uint16_t *delta_g, const uint16_t *delta_b,
                                           size_t delta_row_stride_elems, uint32_t row_px, uint32_t nrows,
                                           uint32_t dz_max_f16_packed);

// Wave 62 Track 4: FEAT_SME2 Streaming-SVE + wide-NEON BC4 (UNORM/SNORM) & BC5 (UNORM/SNORM) block texture decode:
enum { DM_BC4_UNORM = 4, DM_BC4_SNORM = 5, DM_BC5_UNORM = 6, DM_BC5_SNORM = 7 };
void dm_ssve_decode_bc45_blocks(uint8_t *dst_blocks_rgba64, const uint8_t *src_bc, size_t nblocks, int bc_type);
void dm_fast_decode_bc45(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc, uint32_t w, uint32_t h, int bc_type);
int dm_fast_decode_bc45_try(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc, uint32_t w, uint32_t h, int bc_type);
// Wave 63 Track 4: FEAT_SME2 SSVE + wide-NEON TexAneNet overlap-add accum/norm, BC7 decode, I420->RGBA & UV interleave,
// and NEON vertex conversion (vconv_fill) + 3-component RGB expansion/packing:
#define DM_TEX_ANE_ACCUM_FLAGS(wy_f16, first_visit) (((uint32_t)(uint16_t)(wy_f16)) | ((uint32_t)((first_visit) != 0) << 16))
void dm_ssve_tex_ane_accum_f16(uint16_t *const acc_planes[3], const uint8_t *base_rgba,
                               const uint16_t *const delta_planes[3], const uint16_t *wx_f16,
                               size_t npixels, uint32_t wy_and_flags, uint32_t dz_max_f16_packed);
int dm_tex_ane_accum_f16(uint16_t *acc_r, uint16_t *acc_g, uint16_t *acc_b,
                         const uint8_t *base_rgba,
                         const uint16_t *delta_r, const uint16_t *delta_g, const uint16_t *delta_b,
                         const uint16_t *wx_f16, size_t npixels, uint16_t wy_f16,
                         int first_visit, uint32_t dz_max_f16_packed);
void dm_ssve_tex_ane_norm_rgba8(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                const uint16_t *const acc_planes[3], const uint16_t *inv_wx_f16,
                                size_t npixels, uint16_t row_sc_f16);
int dm_tex_ane_norm_rgba8(uint8_t *dst_rgba, const uint8_t *base_rgba,
                          const uint16_t *acc_r, const uint16_t *acc_g, const uint16_t *acc_b,
                          const uint16_t *inv_wx_f16, size_t npixels, uint16_t row_sc_f16);

enum { DM_BC7_UNORM = 8 };
void dm_fast_decode_bc7(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc, uint32_t w, uint32_t h);
int dm_fast_decode_bc7_try(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc, uint32_t w, uint32_t h);

void dm_ssve_i420_to_rgba(uint8_t *dst_rgba, size_t dst_stride,
                          const uint8_t *const yuv_planes[3], const size_t yuv_strides[3],
                          uint32_t width, uint32_t height, const int32_t coeffs[6]);
int dm_i420_to_rgba(uint8_t *dst_rgba, size_t dst_stride,
                    const uint8_t *y_plane, size_t y_stride,
                    const uint8_t *u_plane, size_t u_stride,
                    const uint8_t *v_plane, size_t v_stride,
                    uint32_t width, uint32_t height, const int32_t coeffs[6]);
void dm_ssve_i420_uv_interleave(uint8_t *dst_uv, size_t dst_stride,
                                const uint8_t *u_plane, size_t u_stride,
                                const uint8_t *v_plane, size_t v_stride,
                                uint32_t pairs_per_row, uint32_t nrows);
int dm_i420_uv_interleave(uint8_t *dst_uv, size_t dst_stride,
                          const uint8_t *u_plane, size_t u_stride,
                          const uint8_t *v_plane, size_t v_stride,
                          uint32_t pairs_per_row, uint32_t nrows);

int dm_fast_vconv_fill_try(void *dst, const void *src, uint32_t count, uint32_t src_stride, uint32_t dst_stride, uint32_t fmt);
int dm_fast_rgb3_pack_try(void *dst, const void *src, size_t pixels, uint32_t bpc);
int dm_fast_rgb3_expand_alpha_try(void *dst, const void *src, size_t pixels, uint32_t bpc, uint32_t alpha_bits);
int dm_fast_rgba4_to_rgb3_try(void *dst, const void *src, size_t pixels, uint32_t bpc);
