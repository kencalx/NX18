// VP8 and VP9 decoding for both movie paths (hle_movie.c's movie::Decoder, hle_codec_video.c's nn::codec): VP9 on Apple's VideoToolbox where the device has a hardware VP9
// decoder, libvpx otherwise and for any stream VideoToolbox refuses or fails; VP8 always on libvpx. See hle_movie_vp9.c
#pragma once
#include <stddef.h>
#include <stdint.h>
#include "vpx/vpx_image.h"

typedef struct mvpx mvpx;
struct __CVBuffer;
struct movie_vt_control;
// vp9 0: VP8. w, h: libvpx's size hint (0 = from the stream). control: the owner's VideoToolbox wait, which Stop / Flush / Finalize cancel (hle_movie_vt.h)
mvpx *mvpx_new(int vp9, unsigned w, unsigned h, struct movie_vt_control *control);
void mvpx_free(mvpx *v);
void mvpx_reset(mvpx *v);   // a new stream (Stop, nn::codec's Flush): both decoders start over at the next key frame, VideoToolbox again where it is available
void mvpx_flush(mvpx *v);   // movie::Decoder's Flush (a seek): the decoders are kept, as libvpx was; the replay history is dropped
// One packet (a frame or a superframe). 1: a picture in *out, I420 from libvpx or NV12 (VPX_IMG_FMT_NV12, planes[2] = planes[1] + 1) from VideoToolbox, with the stream's colour
// space and range; valid until the next call. 0: nothing to show (a hidden frame, nothing before the first key frame on VideoToolbox, a cancelled wait). -1: libvpx refused it (mvpx_error)
int mvpx_decode(mvpx *v, const uint8_t *p, size_t n, const vpx_image_t **out);
struct __CVBuffer *mvpx_pixel_buffer(const mvpx *v);   // the locked VideoToolbox CVPixelBuffer of the last picture, or NULL for libvpx / no picture
const char *mvpx_error(mvpx *v);            // libvpx's message for the last -1
const char *mvpx_backend(const mvpx *v);    // "VideoToolbox" or "libvpx": what decodes the stream now (what will try first before its first key frame)
unsigned mvpx_fallbacks(const mvpx *v);     // streams VideoToolbox gave over to libvpx in the middle, since mvpx_new
unsigned mvpx_vt_streams(const mvpx *v);    // streams VideoToolbox decoded pictures of, since mvpx_new
int mvpx_vp9_hardware(void);                // VideoToolbox has a hardware VP9 decoder here (after registering Apple's supplemental one), whatever DM_VP9_LIBVPX says
// Exposed for its test: the 12-byte vpcC box (VP Codec ISO Media File Format Binding 2.2: version 1, flags, the VPCodecConfigurationRecord) of a VP9 key frame, from its
// uncompressed header (or the first key frame of a superframe); 0 when the packet holds no key frame the host can read. *w, *h: its size; *profile, *full_range, *color_space
// (vpx_color_space_t) as the header says
int mvpx_vpcc(const uint8_t *p, size_t n, uint8_t box[12], int *w, int *h, int *profile, int *full_range, int *color_space);
