// VP8 and VP9 for both movie paths: movie::Decoder (hle_movie.c: Unity, Unreal's Switch movie player, CRIWARE Sofdec) and nn::codec (hle_codec_video.c: Donkey Kong Bananza's
// guide movie). VP9 goes to Apple's VideoToolbox where the device has a hardware VP9 decoder, so a movie's picture costs the CPU almost nothing; libvpx (dm/third_party/libvpx)
// decodes everywhere else, VP8 always, and with DM_VP9_LIBVPX=1 (the off side, to compare).
// VideoToolbox's VP9 decoder is a supplemental one: VTRegisterSupplementalVideoDecoderIfAvailable registers it (macOS 11, iOS 26.2 on), and VTIsHardwareDecodeSupported
// then says whether it is the chip's. Its format description holds the stream's vpcC box (VP Codec ISO Media File Format Binding 2.2), built here from the first key frame's
// uncompressed header (VP9 6.2: profile, bit depth, colour space and range, subsampling, size); a key frame with another size or colour config makes a new description and
// session (the old session refuses it, -12909). A packet goes in whole: a superframe (a hidden alt-ref frame and the frame shown after it, VP9 Annex B) as WebM and MP4 keep
// it, and VideoToolbox shows one picture for it, as libvpx does; a show_existing_frame packet shows its picture. Decoding is synchronous (no asynchronous or temporal
// processing flags), so the picture is there when the submission returns. Only profile 0 (8-bit 4:2:0, every game seen) goes to VideoToolbox; others go to libvpx, as before.
// VideoToolbox gives the stream over to libvpx (per stream: a new stream tries VideoToolbox again) when it refuses the session or a packet: libvpx then takes the packets
// since the stream's last key frame (the replay history VideoToolbox keeps for iOS invalidating its session in the background, hle_movie_vt.h) without showing them, then
// the packet that failed, so no picture is lost and none is wrong. Found that way: a size change on an inter frame (VP9 reference scaling), which libvpx decodes and
// VideoToolbox refuses (-12909). iOS invalidating the session in the background is the AV1 / H.264 path's: a new session, made once the app is active, takes the history
// without showing it, then the interrupted packet. Pictures come out NV12 at the stream's range (420v / 420f), the same samples libvpx gives (checked bit for bit in t_movie_vp9)
#include "hle.h"
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <VideoToolbox/VideoToolbox.h>
#include "vpx/vpx_decoder.h"
#include "vpx/vp8dx.h"
#include "hle_movie_yuv.h"   // md_vpx_open
#include "hle_movie_vp9.h"
#include "hle_movie_vt.h"

#define MVPX_LINES 16        // decoder lines logged at most (a looped menu movie starts a stream at every loop)
#define MVPX_FALL_LINES 32   // fallback lines logged at most, counted apart so a looped movie's decoder lines cannot use them up
#define MVPX_RECREATES 4     // new sessions a packet tries after iOS invalidated the session, before libvpx takes the stream

struct mvpx {
    int vp9; unsigned w, h;
    vpx_codec_ctx_t vpx; int vpx_on; char err[256];
    int soft;                               // libvpx decodes this stream (VP8, no hardware decoder, DM_VP9_LIBVPX, or VideoToolbox gave the stream over)
    int said;                               // this stream's decoder line was logged
    CMVideoFormatDescriptionRef fd; VTDecompressionSessionRef vs; CVPixelBufferRef got, locked; int pb_locked;
    int fw, fh, fprof, ffull, fcs;          // the key frame the format description was made from
    OSStatus vt_err;                        // why the last session was not made
    vpx_image_t view;                       // the VideoToolbox picture as NV12
    unsigned fallbacks, vt_streams; int vt_pics;   // vt_pics: VideoToolbox pictures in this stream
    movie_vt_history history;               // the packets since the stream's last key frame (hle_movie_vt.h)
};

static _Atomic int g_vp9_lines, g_vp9_fall_lines;
static void vp9_say(_Atomic int *lines, int most, const char *fmt, ...) __attribute__((format(printf, 3, 4)));
static void vp9_say(_Atomic int *lines, int most, const char *fmt, ...) {
    if (atomic_fetch_add(lines, 1) >= most) return;
    char b[320]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof b, fmt, ap); va_end(ap);
    LOG("[movie] %s", b);
}
static int g_vp9_hw; static pthread_once_t g_vp9_hw_once = PTHREAD_ONCE_INIT;
static void vp9_hw_probe(void) { VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9); g_vp9_hw = VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9); }
int mvpx_vp9_hardware(void) { pthread_once(&g_vp9_hw_once, vp9_hw_probe); return g_vp9_hw; }
static int vp9_forced_libvpx(void) { const char *e = getenv("DM_VP9_LIBVPX"); return e && *e && *e != '0'; }   // read at each stream's start: a test can switch it
static int vp9_want_vt(const mvpx *v) { return v->vp9 && !vp9_forced_libvpx() && mvpx_vp9_hardware(); }

// ---- VP9 headers ----
typedef struct { const uint8_t *p; size_t n, bit; int bad; } vp9_bits;
static unsigned vp9_rb(vp9_bits *b, unsigned k) {
    unsigned v = 0;
    if (k > 32 || b->n > SIZE_MAX / 8 || b->bit > b->n * 8 || k > b->n * 8 - b->bit) { b->bad = 1; return 0; }
    while (k--) { v = v << 1 | ((b->p[b->bit / 8] >> (7 - b->bit % 8)) & 1); b->bit++; }
    return v;
}
typedef struct { int key, profile, bitdepth, cs, full, ssx, ssy, w, h; } vp9_hdr;
// One frame's uncompressed header (VP9 6.2) as far as a key frame's frame_size: 1 = a key frame, its config in *f; 0 = another frame or unreadable
static int vp9_key_frame(const uint8_t *p, size_t n, vp9_hdr *f) {
    vp9_bits b = {p, n, 0, 0}; *f = (vp9_hdr){0};
    if (vp9_rb(&b, 2) != 2) return 0;   // frame_marker
    unsigned lo = vp9_rb(&b, 1), hi = vp9_rb(&b, 1); f->profile = (int)(hi << 1 | lo);
    if (f->profile == 3) vp9_rb(&b, 1);
    if (vp9_rb(&b, 1)) return 0;   // show_existing_frame
    if (vp9_rb(&b, 1)) return 0;   // frame_type 1: not a key frame
    vp9_rb(&b, 2);   // show_frame, error_resilient_mode
    if (vp9_rb(&b, 24) != 0x498342) return 0;   // frame_sync_code
    f->bitdepth = f->profile >= 2 ? (vp9_rb(&b, 1) ? 12 : 10) : 8;
    f->cs = (int)vp9_rb(&b, 3);
    if (f->cs != VPX_CS_SRGB) {
        f->full = (int)vp9_rb(&b, 1);
        if (f->profile == 1 || f->profile == 3) { f->ssx = (int)vp9_rb(&b, 1); f->ssy = (int)vp9_rb(&b, 1); vp9_rb(&b, 1); } else f->ssx = f->ssy = 1;
    } else { f->full = 1; if (f->profile == 1 || f->profile == 3) vp9_rb(&b, 1); }
    f->w = (int)vp9_rb(&b, 16) + 1; f->h = (int)vp9_rb(&b, 16) + 1;
    f->key = !b.bad;
    return f->key;
}
// The frames of a packet: a superframe's from its index (VP9 Annex B: the marker byte 110 mag frames-1 at both ends of the index, then each frame's size, little-endian), else one
static int vp9_split(const uint8_t *p, size_t n, size_t off[8], size_t len[8]) {
    if (!n) return 0;
    uint8_t m = p[n - 1];
    if ((m & 0xe0) == 0xc0) {
        size_t frames = (m & 7) + 1, mag = ((m >> 3) & 3) + 1, idx = 2 + mag * frames;
        if (n >= idx && p[n - idx] == m) {
            const uint8_t *q = p + n - idx + 1; size_t at = 0;
            for (size_t i = 0; i < frames; i++) {
                size_t s = 0; for (size_t k = 0; k < mag; k++) s |= (size_t)q[i * mag + k] << (8 * k);
                if (s > n - idx - at) return 0;
                off[i] = at; len[i] = s; at += s;
            }
            return (int)frames;
        }
    }
    off[0] = 0; len[0] = n; return 1;
}
// The packet's first key frame (a key frame resets every reference slot, VP9 8.4.2, so the packet that holds one can start a stream and its replay history)
static int vp9_key(const uint8_t *p, size_t n, vp9_hdr *f) {
    size_t off[8], len[8]; int k = vp9_split(p, n, off, len);
    for (int i = 0; i < k; i++) if (vp9_key_frame(p + off[i], len[i], f)) return 1;
    return 0;
}
// 0: no frame of the packet is shown (show_existing_frame 0 and show_frame 0 in every frame's uncompressed header, VP9 6.2): an invisible alt-ref frame sent on its own, outside
// a superframe. libvpx shows nothing for it; VideoToolbox still gives its picture, which would be an extra picture in the movie. 1: a frame is shown, or a header is unreadable
static int vp9_shows(const uint8_t *p, size_t n) {
    size_t off[8], len[8]; int k = vp9_split(p, n, off, len);
    if (!k) return 1;
    for (int i = 0; i < k; i++) {
        vp9_bits b = {p + off[i], len[i], 0, 0};
        if (vp9_rb(&b, 2) != 2) return 1;   // frame_marker
        unsigned lo = vp9_rb(&b, 1), hi = vp9_rb(&b, 1);
        if ((hi << 1 | lo) == 3) vp9_rb(&b, 1);
        if (vp9_rb(&b, 1)) return 1;   // show_existing_frame
        vp9_rb(&b, 1);                  // frame_type
        if (vp9_rb(&b, 1) || b.bad) return 1;   // show_frame
    }
    return 0;
}
int mvpx_vpcc(const uint8_t *p, size_t n, uint8_t box[12], int *w, int *h, int *profile, int *full_range, int *color_space) {
    vp9_hdr f; if (!vp9_key(p, n, &f)) return 0;
    // the lowest level (VP9 Annex A) whose picture size the stream's fits; the level is not checked against the rate, which the packets do not give
    static const struct { uint32_t px; uint8_t level; } lv[] = {{36864, 10}, {73728, 11}, {122880, 20}, {245760, 21}, {552960, 30}, {983040, 31}, {2228224, 40}, {8912896, 50}, {35651584, 60}};
    uint8_t level = 62; for (size_t i = 0; i < sizeof lv / sizeof lv[0]; i++) if ((uint64_t)f.w * (uint64_t)f.h <= lv[i].px) { level = lv[i].level; break; }
    // vpx_color_space_t → ISO/IEC 23091-2 colour primaries, transfer characteristics, matrix coefficients (2 = unspecified)
    uint8_t pri = 2, trc = 2, mtx = 2;
    switch (f.cs) {
    case VPX_CS_BT_601: case VPX_CS_SMPTE_170: pri = 6; trc = 6; mtx = 6; break;
    case VPX_CS_SMPTE_240: pri = 7; trc = 7; mtx = 7; break;
    case VPX_CS_BT_709: pri = 1; trc = 1; mtx = 1; break;
    case VPX_CS_BT_2020: pri = 9; trc = f.bitdepth == 12 ? 15 : 14; mtx = 9; break;
    case VPX_CS_SRGB: pri = 1; trc = 13; mtx = 0; break;
    default: break;
    }
    // chroma subsampling (2.2): 1 = 4:2:0 co-sited with luma (VP9 signals no siting; FFmpeg writes this too), 2 = 4:2:2, 3 = 4:4:4
    uint8_t sub = f.ssx && f.ssy ? 1 : f.ssx ? 2 : 3;
    uint8_t b[12] = {1, 0, 0, 0, (uint8_t)f.profile, level, (uint8_t)(f.bitdepth << 4 | sub << 1 | (f.full & 1)), pri, trc, mtx, 0, 0};   // version 1, flags 0, ..., codecInitializationDataSize 0
    memcpy(box, b, sizeof b);
    *w = f.w; *h = f.h; *profile = f.profile; *full_range = f.full; *color_space = f.cs;
    return 1;
}

// ---- libvpx ----
static int vp9_soft_open(mvpx *v) {
    if (v->vpx_on) return 1;
    vpx_codec_err_t e = md_vpx_open(&v->vpx, v->vp9, v->w, v->h);
    if (e) { snprintf(v->err, sizeof v->err, "libvpx failed to create the decoder: %s", vpx_codec_err_to_string(e)); return 0; }
    v->vpx_on = 1; return 1;
}
static void vp9_soft_close(mvpx *v) { if (v->vpx_on) { vpx_codec_destroy(&v->vpx); v->vpx_on = 0; } }
static int vp9_soft_decode(mvpx *v, const uint8_t *p, size_t n, const vpx_image_t **out) {
    if (!p || n > UINT32_MAX || !vp9_soft_open(v)) return -1;
    if (vpx_codec_decode(&v->vpx, p, (unsigned)n, NULL, 0)) {
        const char *d = vpx_codec_error_detail(&v->vpx);
        snprintf(v->err, sizeof v->err, "%s %s", vpx_codec_error(&v->vpx), d ? d : "");
        return -1;
    }
    vpx_codec_iter_t it = NULL; vpx_image_t *im, *last = NULL;
    while ((im = vpx_codec_get_frame(&v->vpx, &it))) last = im;
    if (!last) return 0;
    *out = last; return 1;
}

// ---- VideoToolbox ----
static void vp9_unlock_picture(mvpx *v) {
    if (v->locked) {
        if (v->pb_locked) { CVPixelBufferUnlockBaseAddress(v->locked, kCVPixelBufferLock_ReadOnly); v->pb_locked = 0; }
        CVPixelBufferRelease(v->locked);
        v->locked = NULL;
    }
}
static void vp9_vt_close_session(mvpx *v) {
    if (v->vs) { VTDecompressionSessionWaitForAsynchronousFrames(v->vs); VTDecompressionSessionInvalidate(v->vs); CFRelease(v->vs); v->vs = NULL; }
    if (v->got) { CVPixelBufferRelease(v->got); v->got = NULL; }
}
static void vp9_vt_close(mvpx *v) { vp9_vt_close_session(v); if (v->fd) { CFRelease(v->fd); v->fd = NULL; } }
static void vp9_vt_on_frame(void *ref, void *src, OSStatus st, VTDecodeInfoFlags fl, CVImageBufferRef img, CMTime pts, CMTime dur) {
    (void)src; (void)fl; (void)pts; (void)dur; mvpx *v = ref;
    if (st) { v->history.status = st; return; }   // movie_vt_submit returns it
    if (v->history.replaying || !img) return;      // a replayed packet, or a packet with no shown frame
    if (v->got) CVPixelBufferRelease(v->got);
    v->got = CVPixelBufferRetain(img);
}
// The format description of a key frame's stream: 1, or 0 when the host cannot make one
static int vp9_vt_format(mvpx *v, const uint8_t *p, size_t n) {
    uint8_t box[12]; int w, h, prof, full, cs;
    if (!mvpx_vpcc(p, n, box, &w, &h, &prof, &full, &cs)) return 0;
    vp9_vt_close(v);
    CFDataRef data = CFDataCreate(NULL, box, sizeof box);
    const void *ak[] = {CFSTR("vpcC")}, *av[] = {data};
    CFDictionaryRef atoms = CFDictionaryCreate(NULL, ak, av, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks); CFRelease(data);
    const void *ek[] = {kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms, kCMFormatDescriptionExtension_FullRangeVideo}, *ev[] = {atoms, full ? kCFBooleanTrue : kCFBooleanFalse};
    CFDictionaryRef ext = CFDictionaryCreate(NULL, ek, ev, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks); CFRelease(atoms);
    OSStatus st = CMVideoFormatDescriptionCreate(NULL, kCMVideoCodecType_VP9, w, h, ext, &v->fd); CFRelease(ext);
    if (st) { v->fd = NULL; v->vt_err = st; return 0; }
    v->fw = w; v->fh = h; v->fprof = prof; v->ffull = full; v->fcs = cs;
    return 1;
}
// A session for the format description: 1; 0 = VideoToolbox refused it (vt_err); -2 = Stop / Flush / Finalize cancelled a wait for the app to become active (hle_movie_vt.h)
static int vp9_vt_session(mvpx *v) {
    vp9_vt_close_session(v);
    int32_t pf = v->ffull ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;   // the stream's own range: its samples as they are
    CFNumberRef num = CFNumberCreate(NULL, kCFNumberSInt32Type, &pf);
    const void *k[] = {kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferMetalCompatibilityKey}, *val[] = {num, kCFBooleanTrue};
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, k, val, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks); CFRelease(num);
    VTDecompressionOutputCallbackRecord cb = {vp9_vt_on_frame, v};
    OSStatus st = movie_vt_create(&v->history, v->fd, attrs, &cb, &v->vs); CFRelease(attrs);   // waits while the app is inactive (hle_movie_vt.h)
    if (st == MOVIE_VT_CANCELLED) { v->vs = NULL; return -2; }
    if (st) { v->vs = NULL; v->vt_err = st; return 0; }
    return 1;
}
static int vp9_vt_wrap_ex(mvpx *v, CVPixelBufferRef pb, const vpx_image_t **out, int lock_now) {
    vpx_image_t *im = &v->view; memset(im, 0, sizeof *im);
    im->fmt = VPX_IMG_FMT_NV12; im->bit_depth = 8; im->bps = 12; im->x_chroma_shift = im->y_chroma_shift = 1;
    im->w = im->d_w = (unsigned)CVPixelBufferGetWidthOfPlane(pb, 0); im->h = im->d_h = (unsigned)CVPixelBufferGetHeightOfPlane(pb, 0);
    if (!im->w || !im->h) { CVPixelBufferRelease(pb); return 0; }
    im->cs = (vpx_color_space_t)v->fcs; im->range = v->ffull ? VPX_CR_FULL_RANGE : VPX_CR_STUDIO_RANGE;
    v->locked = pb;
    v->pb_locked = 0;
    if (!lock_now) {
        // Defer CVPixelBufferLockBaseAddress until pixel read (md_vpx / cv_img_map), skipping IOSurface lock on pace_skip frames.
        *out = im;
        return 1;
    }
    if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        v->locked = NULL;
        CVPixelBufferRelease(pb);
        return 0;
    }
    v->pb_locked = 1;
    im->planes[0] = CVPixelBufferGetBaseAddressOfPlane(pb, 0); im->planes[1] = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    if (!im->planes[0] || !im->planes[1]) { vp9_unlock_picture(v); return 0; }
    im->planes[2] = im->planes[1] + 1;
    im->stride[0] = (int)CVPixelBufferGetBytesPerRowOfPlane(pb, 0); im->stride[1] = im->stride[2] = (int)CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    *out = im;
    return 1;
}
// VideoToolbox gives the stream over to libvpx: libvpx takes the packets since the stream's last key frame without showing them, then this one
static int vp9_fallback(mvpx *v, const uint8_t *p, size_t n, const vpx_image_t **out, const char *why, OSStatus st) {
    vp9_vt_close(v); v->soft = 1; v->fallbacks++;
    size_t replayed = 0;
    if (vp9_soft_open(v)) for (size_t i = 0; i < v->history.count; i++) {
        CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(v->history.samples[i]); char *data = NULL; size_t len = 0;
        if (!bb || CMBlockBufferGetDataPointer(bb, 0, NULL, &len, &data) || !data) continue;   // made from one memory block, so contiguous
        if (!vpx_codec_decode(&v->vpx, (const uint8_t *)data, (unsigned)len, NULL, 0)) { vpx_codec_iter_t it = NULL; while (vpx_codec_get_frame(&v->vpx, &it)) {} }
        replayed++;
    }
    movie_vt_clear(&v->history);
    vp9_say(&g_vp9_fall_lines, MVPX_FALL_LINES, "VP9: libvpx decodes the stream from here: %s (%d); %zu packet(s) since its key frame given to libvpx first (fallback %u)", why, (int)st, replayed, v->fallbacks);
    v->said = 1;
    return vp9_soft_decode(v, p, n, out);
}
static int vp9_vt_decode_ex(mvpx *v, const uint8_t *p, size_t n, const vpx_image_t **out, int lock_now) {
    vp9_hdr k; int key = vp9_key(p, n, &k);
    if (key && (!v->fd || k.w != v->fw || k.h != v->fh || k.profile != v->fprof || k.full != v->ffull || k.cs != v->fcs)) {
        // the stream's first key frame, or one of another size or colour config, which the session made for the last one refuses: a new description and session
        if (k.profile) { char why[64]; snprintf(why, sizeof why, "profile %d (%d-bit), which only libvpx is given", k.profile, k.bitdepth); return vp9_fallback(v, p, n, out, why, 0); }
        int first = !v->fd;
        if (!vp9_vt_format(v, p, n)) return vp9_fallback(v, p, n, out, "no format description for the stream", v->vt_err);
        int s = vp9_vt_session(v);
        if (s == -2) return 0;
        if (!s) return vp9_fallback(v, p, n, out, "VideoToolbox refused the session", v->vt_err);
        if (first && !v->said) { v->said = 1; vp9_say(&g_vp9_lines, MVPX_LINES, "VP9: VideoToolbox decoding %dx%d (hardware), profile 0, %s range", k.w, k.h, k.full ? "full" : "video"); }
        else if (!first) vp9_say(&g_vp9_lines, MVPX_LINES, "VP9: a key frame of %dx%d, a new VideoToolbox session", k.w, k.h);
    }
    if (!v->vs) {
        if (!v->fd) return 0;   // nothing before the stream's first key frame: those frames refer to pictures this decoder never had (libvpx refuses them as well)
        int s = vp9_vt_session(v);  // the last wait for the app to become active was cancelled
        if (s == -2) return 0;
        if (!s) return vp9_fallback(v, p, n, out, "VideoToolbox refused the session", v->vt_err);
    }
    if (key) { movie_vt_clear(&v->history); v->history.key = 1; }   // the history starts at a key frame
    CMBlockBufferRef bb = NULL; CMSampleBufferRef sb = NULL; size_t ssz = n;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(NULL, NULL, n, NULL, NULL, 0, n, 0, &bb);   // its own copy: the history keeps it past the caller's buffer
    if (!st) st = CMBlockBufferReplaceDataBytes(p, bb, 0, n);
    if (!st) st = CMSampleBufferCreateReady(NULL, bb, v->fd, 1, 0, NULL, 1, &ssz, &sb);
    if (!st) {
        st = movie_vt_submit(&v->history, v->vs, sb, NULL);   // synchronous: the callback has run when this returns
        // iOS ended the hardware session while the app was in the background: a new one, made once the app is active, takes the packets since the key frame without showing them, then this one
        for (int tries = 0; st == kVTInvalidSessionErr && v->history.key && tries < MVPX_RECREATES; tries++) {
            int s = vp9_vt_session(v);
            if (s == -2) st = MOVIE_VT_CANCELLED;
            else if (s == 1) { st = movie_vt_replay(&v->history, v->vs); if (!st) st = movie_vt_submit(&v->history, v->vs, sb, NULL); }
            else break;
        }
        if (!st) movie_vt_remember(&v->history, sb);
    }
    if (sb) CFRelease(sb);
    if (bb) CFRelease(bb);
    if (st == MOVIE_VT_CANCELLED) return 0;
    if (st) return vp9_fallback(v, p, n, out, st == kVTInvalidSessionErr ? "the session was invalidated and no new one could be made" : "VideoToolbox could not decode a packet", st);
    if (v->got && !vp9_shows(p, n)) { CVPixelBufferRelease(v->got); v->got = NULL; }   // a hidden frame on its own: nothing to show, as libvpx
    if (!v->got) return 0;
    CVPixelBufferRef pb = v->got; v->got = NULL;
    if (!v->vt_pics++) v->vt_streams++;
    if (!vp9_vt_wrap_ex(v, pb, out, lock_now)) return 0;
    return 1;
}

mvpx *mvpx_new(int vp9, unsigned w, unsigned h, movie_vt_control *control) {
    mvpx *v = calloc(1, sizeof *v); if (!v) die("movie: VP8 / VP9 decoder allocation failed");
    v->vp9 = vp9; v->w = w; v->h = h; v->history.control = control; v->soft = !vp9_want_vt(v);
    return v;
}
void mvpx_reset(mvpx *v) {
    vp9_unlock_picture(v); vp9_vt_close(v); movie_vt_clear(&v->history); vp9_soft_close(v);
    v->soft = !vp9_want_vt(v); v->said = 0; v->vt_pics = 0;
}
void mvpx_flush(mvpx *v) { movie_vt_clear(&v->history); }   // the next packet is another position's: the packets before it rebuild nothing (a key frame starts the history again)
void mvpx_free(mvpx *v) { if (v) { mvpx_reset(v); free(v); } }
const char *mvpx_error(mvpx *v) { return v->err; }
const char *mvpx_backend(const mvpx *v) { return v->soft ? "libvpx" : "VideoToolbox"; }
unsigned mvpx_fallbacks(const mvpx *v) { return v->fallbacks; }
unsigned mvpx_vt_streams(const mvpx *v) { return v->vt_streams; }
struct __CVBuffer *mvpx_pixel_buffer(const mvpx *v) { return v ? v->locked : NULL; }
int mvpx_lock_picture(mvpx *v, const vpx_image_t **out) {
    if (!v) return 0;
    if (v->locked) {
        if (v->pb_locked) { if (out) *out = &v->view; return 1; }
        CVPixelBufferRef pb = v->locked;
        v->locked = NULL;
        const vpx_image_t *tmp = NULL;
        return vp9_vt_wrap_ex(v, pb, out ? out : &tmp, 1);
    }
    return 1;
}
static int mvpx_decode_ex(mvpx *v, const uint8_t *p, size_t n, const vpx_image_t **out, int lock_now) {
    *out = NULL;
    vp9_unlock_picture(v);
    if (!p || !n) return 0;
    if (!v->soft) return vp9_vt_decode_ex(v, p, n, out, lock_now);
    if (!v->said) {
        v->said = 1;
        if (!v->vp9) vp9_say(&g_vp9_lines, MVPX_LINES, "libvpx %s: VP8 decoder", vpx_codec_version_str());
        else vp9_say(&g_vp9_lines, MVPX_LINES, "libvpx %s: VP9 decoder (%s)", vpx_codec_version_str(), vp9_forced_libvpx() ? "DM_VP9_LIBVPX=1" : "no hardware VP9 decoder in VideoToolbox");
    }
    return vp9_soft_decode(v, p, n, out);
}
int mvpx_decode_deferred(mvpx *v, const uint8_t *p, size_t n, const vpx_image_t **out) {
    return mvpx_decode_ex(v, p, n, out, 0);
}
int mvpx_decode(mvpx *v, const uint8_t *p, size_t n, const vpx_image_t **out) {
    return mvpx_decode_ex(v, p, n, out, 1);
}
