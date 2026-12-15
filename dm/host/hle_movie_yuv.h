// libvpx decoders and their pictures in the layouts games read (hle_movie.c), shared with the Switch 2 decoder API (hle_codec_video.c)
#pragma once
#include <stddef.h>
#include <stdint.h>
#include "vpx/vpx_image.h"
#include "vpx/vpx_decoder.h"

// I420 or NV12 → NV12 into separate Y and interleaved UV planes (strides ystride / uvstride); a smaller picture is padded with black, a larger one cropped
void md_nv12_planes(const vpx_image_t *im, uint8_t *ydst, size_t ystride, uint8_t *uvdst, size_t uvstride, int w, int h);
// I420 or NV12 → NV12 at dst: the Y plane (stride w, h rows), then the interleaved UV plane (stride w, h / 2 rows); a smaller picture is padded with black, a larger one cropped
void md_nv12(const vpx_image_t *im, uint8_t *dst, int w, int h);
// I420 or NV12 → RGBA (row stride dst_stride) by the colour space (BT.601 / BT.709 / BT.2020) and range the picture declares; a smaller picture is padded with black, a larger one cropped
void md_rgba_strided(const vpx_image_t *im, uint8_t *dst, int w, int h, size_t dst_stride);
// I420 or NV12 → RGBA (stride 4 w) by the colour space and range the picture declares; a smaller picture is padded with black, a larger one cropped
void md_rgba(const vpx_image_t *im, uint8_t *dst, int w, int h);
// A libvpx decoder as both movie paths make it: 4 threads on a machine with 8 cores or more (2 below), and VP9 decoding rows in parallel within a tile (VP9D_SET_ROW_MT).
// → vpx_codec_dec_init's result
vpx_codec_err_t md_vpx_open(vpx_codec_ctx_t *ctx, int vp9, unsigned w, unsigned h);
