// AV1 for the nn::codec decoders (hle_codec_video.c): Fire Emblem Fortune's Weave's 82 movies are AV1 in WebM (2560x1440). Two backends behind one interface: Apple's VideoToolbox, whose AV1
// decoder is hardware only (Apple M3 and A17 Pro on), and dav1d (dm/third_party/dav1d) on older chips, for a stream VideoToolbox refuses, or with DM_AV1_DAV1D=1 on any chip. The movie module
// aborts on a decoder that does not initialize (movie::detail::InitializeDecoderByTransferMemory, subsdk2+0xf9b4), so without one a game with AV1 movies could not run there.
// The iOS build has no dav1d (DM_NO_DAV1D, dm/host/Makefile NO_DAV1D=1): every supported iPhone and iPad (iPhone 18 on, iPad with M3 on) decodes AV1 in hardware. There a stream
// VideoToolbox refuses, or a device without the decoder, gives one red line naming the stream, and its units no picture: the movie runs to its end without pictures, the game goes on
// VideoToolbox wants a format description holding the stream's av1C record (ISO-BMFF AV1 binding, 2.3.3): four bytes read from the sequence header, then that header's OBU. The decoder API takes no
// configuration for AV1, so the sequence header comes from the stream, where every key frame carries one (AV1 5.5); a changed one makes a new session. A temporal unit goes in whole, its OBUs in
// the low-overhead format WebM and the SDK's demuxer keep them in (each with its size). Decoding is synchronous and a temporal unit shows at most one frame, in presentation order, so no queue
#include "hle.h"
#if defined(__aarch64__)
#include <arm_neon.h>
#endif
#include <VideoToolbox/VideoToolbox.h>
#ifndef DM_NO_DAV1D
#include "dav1d/dav1d.h"
#endif
#include "hle_movie_av1.h"
#include "hle_movie_vt.h"

struct mav1 {
    uint8_t seq[512]; size_t nseq;
    CMVideoFormatDescriptionRef fd; VTDecompressionSessionRef vs;
    CVPixelBufferRef got, pending, locked;
    int soft;                     // dav1d decodes: no hardware decoder, DM_AV1_DAV1D=1, or a stream VideoToolbox refused (until mav1_reset). DM_NO_DAV1D: no decoder for the stream
#ifndef DM_NO_DAV1D
    Dav1dContext *dav1d; Dav1dPicture pic; int has_pic;
    uint8_t *y8, *uv; size_t ny8, nuv;   // dav1d's picture as NV12: the chroma interleaved, and the luma of a 10- or 12-bit stream shifted to 8 bits
#else
    int told;                     // the stream's red line is out (until mav1_reset)
    char why[128];                // what VideoToolbox refused (av1_open), for that line
#endif
    int red;
    int restart, restarts;         // movie_vt_restart: replaying into a new session was not possible (hle_movie_vt.h), so a new one starts at the next key frame
    CVPixelBufferRef last;         // movie_vt_restart: the last picture VideoToolbox gave (retained), shown again for each unit while waiting for a key frame
    movie_vt_history history;      // the compressed units since the last shown key frame, replayed into a new session after iOS invalidated the old one (hle_movie_vt.h)
};
#ifndef DM_NO_DAV1D
static int hw_av1(void) { const char *e = getenv("DM_AV1_DAV1D"); return !(e && *e && *e != '0') && VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1); }
#else
static int hw_av1(void) {   // DM_AV1_DAV1D=1 has nothing to pick here: VideoToolbox decodes
    const char *e = getenv("DM_AV1_DAV1D");
    if (e && *e && *e != '0') { static int once; if (!once++) LOG("[movie] AV1: DM_AV1_DAV1D=1 is ignored: dav1d is not in this build (iPhone and iPad decode AV1 in hardware), VideoToolbox decodes"); }
    return VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1);
}
#endif
mav1 *mav1_new(movie_vt_control *control) { mav1 *a = calloc(1, sizeof *a); if (!a) die("movie: AV1 decoder allocation failed"); a->soft = !hw_av1(); a->history.control = control; return a; }
#ifndef DM_NO_DAV1D
const char *mav1_backend(const mav1 *a) { return a->soft ? "dav1d" : "VideoToolbox"; }
#else
const char *mav1_backend(const mav1 *a) { return a->soft ? "no decoder: no AV1 hardware, and no dav1d in this build" : "VideoToolbox"; }
#endif
static void unlock_picture(mav1 *a) {
    if (a->locked) { CVPixelBufferUnlockBaseAddress(a->locked, kCVPixelBufferLock_ReadOnly); CVPixelBufferRelease(a->locked); a->locked = NULL; }
    if (a->pending) { CVPixelBufferRelease(a->pending); a->pending = NULL; }
#ifndef DM_NO_DAV1D
    if (a->has_pic) { dav1d_picture_unref(&a->pic); a->has_pic = 0; }
#endif
}
static void av1_close(mav1 *a) {
    if (a->vs) { VTDecompressionSessionWaitForAsynchronousFrames(a->vs); VTDecompressionSessionInvalidate(a->vs); CFRelease(a->vs); a->vs = NULL; }
    if (a->fd) { CFRelease(a->fd); a->fd = NULL; }
    if (a->got) { CVPixelBufferRelease(a->got); a->got = NULL; }
}
#ifndef DM_NO_DAV1D
void mav1_reset(mav1 *a) { unlock_picture(a); av1_close(a); movie_vt_clear(&a->history); if (a->last) { CVPixelBufferRelease(a->last); a->last = NULL; } a->nseq = 0; a->restart = 0; if (a->dav1d) dav1d_flush(a->dav1d); a->soft = !hw_av1(); }
void mav1_free(mav1 *a) { if (a) { mav1_reset(a); if (a->dav1d) dav1d_close(&a->dav1d); free(a->y8); free(a->uv); free(a); } }
#else
void mav1_reset(mav1 *a) { unlock_picture(a); av1_close(a); movie_vt_clear(&a->history); if (a->last) { CVPixelBufferRelease(a->last); a->last = NULL; } a->nseq = 0; a->restart = 0; a->told = 0; a->why[0] = 0; a->soft = !hw_av1(); }
void mav1_free(mav1 *a) { if (a) { mav1_reset(a); free(a); } }
#endif

// ---- The sequence header (AV1 5.5), read as far as the colour config ----
typedef struct { const uint8_t *p; size_t n, bit; int bad; } av1_bits;
static uint32_t rb(av1_bits *b, unsigned n) {
    uint32_t v = 0;
    if (n > 32 || b->n > SIZE_MAX / 8 || b->bit > b->n * 8 || n > b->n * 8 - b->bit) { b->bad = 1; return 0; }
    while (n--) { v = v << 1 | ((b->p[b->bit / 8] >> (7 - b->bit % 8)) & 1); b->bit++; }
    return v;
}
static void uvlc(av1_bits *b) { unsigned z = 0; while (!b->bad && !rb(b, 1)) if (++z >= 32) return; if (z < 32) rb(b, z); }
static size_t leb128(const uint8_t *p, size_t n, uint64_t *v) {
    *v = 0;
    for (size_t i = 0; i < n && i < 8; i++) { *v |= (uint64_t)(p[i] & 0x7f) << (i * 7); if (!(p[i] & 0x80)) return i + 1; }
    return 0;
}
int mav1_av1c(const uint8_t *obu, size_t n, uint8_t c[4], int *w, int *h) {
    if (n < 2 || (obu[0] >> 3 & 15) != 1 || !(obu[0] & 2)) return 0;   // a sequence header with a size field
    size_t at = obu[0] & 4 ? 2 : 1; uint64_t size;
    size_t l = at < n ? leb128(obu + at, n - at, &size) : 0;
    if (!l || size > n - at - l) return 0;
    av1_bits b = {obu + at + l, (size_t)size, 0, 0};
    unsigned profile = rb(&b, 3); rb(&b, 1); unsigned reduced = rb(&b, 1), level = 0, tier = 0;
    unsigned decoder_model = 0, delay_len = 0;
    if (reduced) level = rb(&b, 5);
    else {
        if (rb(&b, 1)) {   // timing_info
            rb(&b, 32); rb(&b, 32); if (rb(&b, 1)) uvlc(&b);
            if ((decoder_model = rb(&b, 1))) { delay_len = rb(&b, 5) + 1; rb(&b, 32); rb(&b, 5); rb(&b, 5); }
        }
        unsigned display_delay = rb(&b, 1), points = rb(&b, 5) + 1;
        for (unsigned i = 0; i < points && !b.bad; i++) {
            rb(&b, 12); unsigned lv = rb(&b, 5), t = lv > 7 ? rb(&b, 1) : 0;
            if (!i) { level = lv; tier = t; }
            if (decoder_model && rb(&b, 1)) { rb(&b, delay_len); rb(&b, delay_len); rb(&b, 1); }
            if (display_delay && rb(&b, 1)) rb(&b, 4);
        }
    }
    unsigned wb = rb(&b, 4) + 1, hb = rb(&b, 4) + 1;
    *w = (int)rb(&b, wb) + 1; *h = (int)rb(&b, hb) + 1;
    if (!reduced && rb(&b, 1)) { rb(&b, 4); rb(&b, 3); }   // frame ids
    rb(&b, 3);   // 128x128 superblocks, filter intra, intra edge filter
    if (!reduced) {
        rb(&b, 4);   // inter-intra, masked compound, warped motion, dual filter
        unsigned order_hint = rb(&b, 1);
        if (order_hint) rb(&b, 2);   // jnt_comp, ref_frame_mvs
        unsigned tools = rb(&b, 1) ? 2 : rb(&b, 1);
        if (tools && !rb(&b, 1)) rb(&b, 1);   // force_integer_mv
        if (order_hint) rb(&b, 3);
    }
    rb(&b, 3);   // superres, cdef, restoration
    unsigned hbd = rb(&b, 1), twelve = profile == 2 && hbd ? rb(&b, 1) : 0, mono = profile == 1 ? 0 : rb(&b, 1), cp = 2, tc = 2, mc = 2, ssx = 1, ssy = 1, pos = 0;
    if (rb(&b, 1)) { cp = rb(&b, 8); tc = rb(&b, 8); mc = rb(&b, 8); }
    if (!mono) {
        if (cp == 1 && tc == 13 && mc == 0) ssx = ssy = 0;   // sRGB
        else {
            rb(&b, 1);   // colour range
            if (profile == 1) ssx = ssy = 0;
            else if (profile == 2) { if (twelve) { ssx = rb(&b, 1); ssy = ssx ? rb(&b, 1) : 0; } else { ssx = 1; ssy = 0; } }
            if (ssx && ssy) pos = rb(&b, 2);
        }
    }
    if (b.bad) return 0;
    c[0] = 0x81;   // marker, version 1
    c[1] = (uint8_t)(profile << 5 | (level & 31));
    c[2] = (uint8_t)(tier << 7 | hbd << 6 | twelve << 5 | mono << 4 | ssx << 3 | ssy << 2 | pos);
    c[3] = 0;
    return 1;
}
// The first OBU of a type (or of either of two) in a temporal unit, or none; *pay is its payload
static const uint8_t *find_obu(const uint8_t *p, size_t n, unsigned t1, unsigned t2, size_t *len, const uint8_t **pay) {
    for (size_t i = 0; i < n;) {
        if (!(p[i] & 2)) return NULL;   // no size field: not the low-overhead format
        size_t hdr = p[i] & 4 ? 2 : 1; uint64_t size;
        size_t l = i + hdr < n ? leb128(p + i + hdr, n - i - hdr, &size) : 0;
        if (!l || size > n - i - hdr - l) return NULL;
        unsigned t = p[i] >> 3 & 15;
        if (t == t1 || t == t2) { *len = hdr + l + (size_t)size; if (pay) *pay = size ? p + i + hdr + l : NULL; return p + i; }
        i += hdr + l + (size_t)size;
    }
    return NULL;
}
// The sequence header OBU of a temporal unit, or none
static const uint8_t *find_seq(const uint8_t *p, size_t n, size_t *len) { return find_obu(p, n, 1, 1, len, NULL); }
// A temporal unit a new decoder can start at: its sequence header, and a key frame (AV1 5.9.2: reduced_still_picture_header's frames are key frames; otherwise show_existing_frame 0
// and frame_type 0 in the first bits of the frame header, of an OBU_FRAME_HEADER or an OBU_FRAME)
static int av1_key(const uint8_t *p, size_t n) {
    size_t len; const uint8_t *seq = NULL, *fh = NULL;
    if (!find_obu(p, n, 1, 1, &len, &seq) || !seq) return 0;
    if (seq[0] >> 3 & 1) return 1;   // reduced_still_picture_header (after seq_profile and still_picture)
    if (!find_obu(p, n, 3, 6, &len, &fh) || !fh) return 0;
    return !(fh[0] >> 7) && !(fh[0] >> 5 & 3);
}
// A unit the replay history can start at (hle_movie_vt.h): only a shown key frame resets every reference slot (AV1 5.9.2); a hidden key frame can keep references to
// pictures before it. Unlike av1_key it needs no sequence header in the unit: the session keeps the stream's
static int av1_shown_key(const mav1 *a, const uint8_t *data, size_t n) {
    int key = 0;
    for (size_t i = 0; i < n;) {
        size_t hdr = data[i] & 4 ? 2 : 1; uint64_t size;
        size_t l = i + hdr < n ? leb128(data + i + hdr, n - i - hdr, &size) : 0;
        if (!(data[i] & 2) || !l || size > n - i - hdr - l) break;
        unsigned type = data[i] >> 3 & 15;
        if ((type == 3 || type == 6) && size && a->nseq) {
            size_t sh = a->seq[0] & 4 ? 2 : 1; uint64_t sn;
            size_t sl = leb128(a->seq + sh, a->nseq - sh, &sn);
            uint8_t frame = data[i + hdr + l];
            key = sl && sn && ((a->seq[sh + sl] & 8) || (frame & 0xf0) == 0x10);
            break;
        }
        i += hdr + l + (size_t)size;
    }
    return key;
}
static void av1_on_frame(void *ref, void *src, OSStatus st, VTDecodeInfoFlags fl, CVImageBufferRef img, CMTime pts, CMTime dur) {
    (void)src; (void)fl; (void)pts; (void)dur; mav1 *a = ref;
    if (st) { a->history.status = st; return; }   // movie_vt_submit returns it: kVTInvalidSessionErr replays into a new session, any other error is the submission's red line
    if (a->history.replaying || !img) return;
    if (a->got) CVPixelBufferRelease(a->got);
    a->got = CVPixelBufferRetain(img);
}
// Why av1_open has no session: the decoder's first red line; without dav1d, the reason the stream's own red line gives (no_decoder)
#ifndef DM_NO_DAV1D
#define OPEN_FAIL(...) do { if (!a->red++) LOG("[RED] movie: " __VA_ARGS__); } while (0)
#else
#define OPEN_FAIL(...) snprintf(a->why, sizeof a->why, __VA_ARGS__)
#endif
// 1 = a session; 0 = none (a red line); -1 = none yet: restarting after iOS invalidated the session, and iOS refused a new hardware session for now; -2 = Stop / Flush / Finalize
// cancelled a wait for the app to become active (hle_movie_vt.h)
static int av1_open(mav1 *a, const uint8_t *seq, size_t n, int restarting) {
    av1_close(a);
    uint8_t rec[4 + sizeof a->seq]; int w = 0, h = 0;
    if (n > sizeof a->seq || !mav1_av1c(seq, n, rec, &w, &h)) { OPEN_FAIL("an AV1 sequence header the host cannot read (%zu bytes)", n); return 0; }
    memcpy(rec + 4, seq, n);
    CFDataRef data = CFDataCreate(NULL, rec, (CFIndex)(4 + n));
    const void *ak[] = {CFSTR("av1C")}, *av[] = {data};
    CFDictionaryRef atoms = CFDictionaryCreate(NULL, ak, av, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks); CFRelease(data);
    const void *ek[] = {kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms}, *ev[] = {atoms};
    CFDictionaryRef ext = CFDictionaryCreate(NULL, ek, ev, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks); CFRelease(atoms);
    OSStatus st = CMVideoFormatDescriptionCreate(NULL, kCMVideoCodecType_AV1, w, h, ext, &a->fd); CFRelease(ext);
    if (st) { OPEN_FAIL("no format description for AV1 (%d)", (int)st); return 0; }
    int32_t pf = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    CFNumberRef num = CFNumberCreate(NULL, kCFNumberSInt32Type, &pf);
    const void *k[] = {kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferMetalCompatibilityKey}, *v[] = {num, kCFBooleanTrue};
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, k, v, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks); CFRelease(num);
    VTDecompressionOutputCallbackRecord cb = {av1_on_frame, a};
    st = movie_vt_create(&a->history, a->fd, attrs, &cb, &a->vs); CFRelease(attrs);   // waits while the app is inactive (hle_movie_vt.h)
    if (st == MOVIE_VT_CANCELLED) { a->vs = NULL; return -2; }
    if (st && restarting && st == kVTVideoDecoderNotAvailableNowErr) { a->vs = NULL; return -1; }
    if (st) { OPEN_FAIL("VideoToolbox cannot create an AV1 session (%d)", (int)st); a->vs = NULL; return 0; }
    if (a->seq != seq) memcpy(a->seq, seq, n); a->nseq = n;
    static int once; if (!once++) LOG("[movie] AV1: VideoToolbox decoding %dx%d, profile %d level %d", w, h, rec[1] >> 5, rec[1] & 31);
    return 1;
}
#ifndef DM_NO_DAV1D
// ---- dav1d ----
static void d_log(void *cookie, const char *fmt, va_list ap) {
    (void)cookie; char b[256]; vsnprintf(b, sizeof b, fmt, ap);
    size_t l = strlen(b); if (l && b[l - 1] == '\n') b[l - 1] = 0;
    LOG("[movie] dav1d: %s", b);
}
static int grow(uint8_t **p, size_t *have, size_t want) {
    if (*have >= want) return 1;
    uint8_t *q = realloc(*p, want); if (!q) return 0;
    *p = q; *have = want; return 1;
}
// dav1d's planar picture as the NV12 the interface gives: the luma in place for 8 bits, else shifted down into y8; the chroma interleaved into uv (subsampled from 4:2:2 and 4:4:4, grey for 4:0:0)
static int dav1d_nv12(mav1 *a, const Dav1dPicture *p, mav1_picture *out) {
    if (!p || !p->seq_hdr || p->p.w <= 0 || p->p.h <= 0 || p->p.bpc < 8 || p->p.bpc > 16 || !p->data[0]) return 0;
    int w = p->p.w, h = p->p.h, sh = p->p.bpc - 8, l = p->p.layout, cw = (w + 1) / 2, ch = (h + 1) / 2;
    if (l != DAV1D_PIXEL_LAYOUT_I400 && (!p->data[1] || !p->data[2])) return 0;
    int sx = l != DAV1D_PIXEL_LAYOUT_I444, sy = l == DAV1D_PIXEL_LAYOUT_I420;
    if ((size_t)w > SIZE_MAX / (size_t)h || (size_t)cw > SIZE_MAX / 2 / (size_t)ch) return 0;
    if (!grow(&a->uv, &a->nuv, (size_t)cw * 2 * ch) || (sh && !grow(&a->y8, &a->ny8, (size_t)w * h))) return 0;
    const uint8_t *y = p->data[0]; size_t ys = (size_t)p->stride[0];
    if (sh) {
        for (int r = 0; r < h; r++) {
            const uint16_t *s = (const uint16_t *)((const uint8_t *)p->data[0] + (ptrdiff_t)r * p->stride[0]);
            uint8_t *o = a->y8 + (size_t)r * w;
            int x = 0;
#if defined(__aarch64__)
            int16x8_t vsh = vdupq_n_s16((int16_t)-sh);
            for (; x + 16 <= w; x += 16) {
                uint8x8_t lo = vmovn_u16(vshlq_u16(vld1q_u16(s + x), vsh));
                uint8x8_t hi = vmovn_u16(vshlq_u16(vld1q_u16(s + x + 8), vsh));
                vst1q_u8(o + x, vcombine_u8(lo, hi));
            }
#endif
            for (; x < w; x++) o[x] = (uint8_t)(s[x] >> sh);
        }
        y = a->y8; ys = (size_t)w;
    }
    for (int r = 0; r < ch; r++) {
        uint8_t *o = a->uv + (size_t)r * cw * 2;
        if (l == DAV1D_PIXEL_LAYOUT_I400) { memset(o, 128, (size_t)cw * 2); continue; }
        const uint8_t *u = (const uint8_t *)p->data[1] + (ptrdiff_t)(sy ? r : 2 * r) * p->stride[1], *v = (const uint8_t *)p->data[2] + (ptrdiff_t)(sy ? r : 2 * r) * p->stride[1];
        int x = 0;
#if defined(__aarch64__)
        if (!sh && sx && sy) {
            for (; x + 16 <= cw; x += 16) {
                uint8x16x2_t pair = { { vld1q_u8(u + x), vld1q_u8(v + x) } };
                vst2q_u8(o + 2 * x, pair);
            }
        } else if (sh && sx && sy) {
            int16x8_t vsh = vdupq_n_s16((int16_t)-sh);
            const uint16_t *u16 = (const uint16_t *)u, *v16 = (const uint16_t *)v;
            for (; x + 8 <= cw; x += 8) {
                uint8x8x2_t pair = { { vmovn_u16(vshlq_u16(vld1q_u16(u16 + x), vsh)),
                                       vmovn_u16(vshlq_u16(vld1q_u16(v16 + x), vsh)) } };
                vst2_u8(o + 2 * x, pair);
            }
        }
#endif
        for (; x < cw; x++) {
            int c = sx ? x : 2 * x;
            o[2 * x] = sh ? (uint8_t)(((const uint16_t *)u)[c] >> sh) : u[c]; o[2 * x + 1] = sh ? (uint8_t)(((const uint16_t *)v)[c] >> sh) : v[c];
        }
    }
    unsigned mc = p->seq_hdr->mtrx;   // matrix coefficients (AV1 6.4.2); unspecified, BT.601 below 720 lines and BT.709 from there, as VideoToolbox attaches to such a stream's pictures
    if (mc == DAV1D_MC_UNKNOWN) mc = h < 720 ? DAV1D_MC_BT601 : DAV1D_MC_BT709;
    *out = (mav1_picture){y, a->uv, ys, (size_t)cw * 2, w, h, mc == DAV1D_MC_BT709 ? 2 : mc == DAV1D_MC_BT2020_NCL || mc == DAV1D_MC_BT2020_CL ? 5 : 1, p->seq_hdr->color_range, NULL};
    return 1;
}
static int decode_dav1d(mav1 *a, const uint8_t *data, size_t n, mav1_picture *out) {
    if (!a->dav1d) {
        Dav1dSettings st; dav1d_default_settings(&st);
        st.n_threads = 2; st.max_frame_delay = 1;   // a temporal unit's picture before its send returns: one frame at a time, two task threads decoding it while the submitting thread waits
        st.logger.cookie = a; st.logger.callback = d_log;
        if (dav1d_open(&a->dav1d, &st)) { a->dav1d = NULL; if (!a->red++) LOG("[RED] movie: dav1d could not be opened"); return -1; }
        static int once; if (!once++) LOG("[movie] AV1: dav1d %s decoding (%s)", dav1d_version(), hw_av1() ? "a stream VideoToolbox refused" : getenv("DM_AV1_DAV1D") ? "DM_AV1_DAV1D" : "no hardware AV1 decoder");
    }
    Dav1dData d = {0}; uint8_t *buf = dav1d_data_create(&d, n);
    if (!buf) return -1;
    memcpy(buf, data, n);
    Dav1dPicture p = {0}; int got = 0;
    for (int tries = 0; d.sz && tries < 64; tries++) {
        int r = dav1d_send_data(a->dav1d, &d);
        if (r && r != DAV1D_ERR(EAGAIN)) { dav1d_data_unref(&d); if (!a->red++) LOG("[RED] movie: dav1d refused a temporal unit (%d, first case)", r); return -1; }
        while (!dav1d_get_picture(a->dav1d, &p)) { if (a->has_pic) dav1d_picture_unref(&a->pic); a->pic = p; a->has_pic = 1; got = 1; }   // one shown picture a temporal unit; a later one replaces it
    }
    if (d.sz) { dav1d_data_unref(&d); if (!a->red++) LOG("[RED] movie: dav1d took no more data, a temporal unit dropped (first case)"); return -1; }
    if (!got) return 0;
    if (!dav1d_nv12(a, &a->pic, out)) { if (!a->red++) LOG("[RED] movie: no memory for a %dx%d AV1 picture", a->pic.p.w, a->pic.p.h); return -1; }
    return 1;
}
#else
// ---- No decoder (the iOS build, no dav1d) ----
// One red line for the stream, naming it from its sequence header (this unit's, else the last one VideoToolbox took), then no picture for any unit until mav1_reset: as when a
// decoder refuses every unit, the player gets no pictures, the end of the stream still comes (hle_codec_video.c eos_pending), and the movie ends there
static int no_decoder(mav1 *a, const uint8_t *data, size_t n) {
    if (a->told) return -1;
    a->told = 1;
    size_t seqn = 0; const uint8_t *seq = find_seq(data, n, &seqn);
    if (!seq && a->nseq) { seq = a->seq; seqn = a->nseq; }
    uint8_t c[4]; int w = 0, h = 0; char stream[64] = "an AV1 stream";
    if (seq && mav1_av1c(seq, seqn, c, &w, &h)) snprintf(stream, sizeof stream, "the %dx%d AV1 stream (profile %d, level %d)", w, h, c[1] >> 5, c[1] & 31);
    LOG("[RED] movie: no decoder for %s: %s, and this build has no dav1d; the movie plays to its end without pictures", stream,
        a->why[0] ? a->why : "this device has no hardware AV1 decoder");
    return -1;
}
#endif

// A VideoToolbox picture; when lock_now == 0, defer CVPixelBufferLockBaseAddress until pixel read (cv_img_map),
// skipping IOSurface kernel lock on pace_skip frames.
static int vt_picture_ex(mav1 *a, CVPixelBufferRef pb, mav1_picture *out, int lock_now) {
    int w = (int)CVPixelBufferGetWidthOfPlane(pb, 0), h = (int)CVPixelBufferGetHeightOfPlane(pb, 0);
    if (w <= 0 || h <= 0) { CVPixelBufferRelease(pb); return 0; }
    CFStringRef m = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, NULL);
    int full_range = (CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ? 1 : 0;
    int matrix = !m || CFEqual(m, kCVImageBufferYCbCrMatrix_ITU_R_709_2) ? 2 : CFEqual(m, kCVImageBufferYCbCrMatrix_ITU_R_2020) ? 5 : 1;
    if (m) CFRelease(m);
    if (!lock_now) {
        a->pending = pb;
        *out = (mav1_picture){NULL, NULL, 0, 0, w, h, matrix, full_range, pb};
        return 1;
    }
    a->locked = pb;
    if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        a->locked = NULL;
        CVPixelBufferRelease(pb);
        return 0;
    }
    const uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(pb, 0), *uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    if (!y || !uv) { unlock_picture(a); return 0; }
    *out = (mav1_picture){y, uv, CVPixelBufferGetBytesPerRowOfPlane(pb, 0), CVPixelBufferGetBytesPerRowOfPlane(pb, 1),
                          w, h, matrix, full_range, pb};
    return 1;
}
// While waiting for a key frame after a restart: the last picture again, for this unit's time, so the movie's pictures keep their times and the player's clock runs through the
// gap at real speed (a still picture) instead of jumping to the key frame and running ahead of the game's sound for the rest of the movie. None before the first picture
static int av1_still_ex(mav1 *a, mav1_picture *out, int lock_now) { return a->last ? vt_picture_ex(a, CVPixelBufferRetain(a->last), out, lock_now) : 0; }
static int mav1_decode_ex(mav1 *a, const uint8_t *data, size_t n, mav1_picture *out, int lock_now) {
    unlock_picture(a);
    if (!data || !n) return 0;
#ifndef DM_NO_DAV1D
    if (a->soft) return decode_dav1d(a, data, n, out);
#else
    if (a->soft) return no_decoder(a, data, n);
#endif
    size_t seqn = 0; const uint8_t *seq = find_seq(data, n, &seqn);
    int restarting = a->restart;
    if (a->restart) {   // iOS invalidated the session and no replay could rebuild it: the temporal units before the next key frame refer to pictures that went with it, so none is decoded (no garbage: the last picture again)
        if (!av1_key(data, n)) return av1_still_ex(a, out, lock_now);
        a->restart = 0;
    }
    if (seq && (seqn != a->nseq || memcmp(seq, a->seq, seqn))) movie_vt_clear(&a->history);   // another stream: its units cannot rebuild this one's references
    for (int again = 0;; again++) {
        int o = seq && (seqn != a->nseq || memcmp(seq, a->seq, seqn) || !a->vs) ? av1_open(a, seq, seqn, restarting) : 1;
        if (o == -2) return 0;   // Stop / Flush / Finalize cancelled a wait for the app to become active
        if (o < 0) {   // no new session for this key frame: the units after it still wait for the next one, on VideoToolbox (not dav1d for the rest of the movie)
            static int log; if (log++ < 8) LOG("[movie] AV1: VideoToolbox's decoder is not available yet (the app still inactive), restarting at the next key frame");
            av1_close(a); a->restart = 1; return av1_still_ex(a, out, lock_now);
        }
        if (!o) {   // a stream VideoToolbox does not take: dav1d from this temporal unit on (it holds the sequence header); without dav1d, no decoder for it
#ifndef DM_NO_DAV1D
            LOG("[movie] AV1: dav1d decodes the stream instead"); av1_close(a); a->soft = 1;
            return decode_dav1d(a, data, n, out);
#else
            av1_close(a); a->soft = 1;
            return no_decoder(a, data, n);
#endif
        }
        if (!a->vs) return 0;   // the stream's first sequence header has not come
        CMBlockBufferRef bb = NULL; CMSampleBufferRef sb = NULL; size_t ssz = n;
        OSStatus st = CMBlockBufferCreateWithMemoryBlock(NULL, NULL, n, NULL, NULL, 0, n, 0, &bb);
        if (!st) st = CMBlockBufferReplaceDataBytes(data, bb, 0, n);
        if (!st) st = CMSampleBufferCreateReady(NULL, bb, a->fd, 1, 0, NULL, 1, &ssz, &sb);
        if (!st) {
            if (av1_shown_key(a, data, n)) { movie_vt_clear(&a->history); a->history.key = 1; }
            st = movie_vt_submit(&a->history, a->vs, sb, NULL);   // synchronous, the callback has run when this returns
            // iOS ended the hardware session while the app was in the background (Fire Emblem Fortune's Weave, Ocarina of Time's opening): a new session, waiting for the app to be
            // active, takes the units since the last shown key frame without showing them, then this one, so no picture is lost and each keeps its time (upstream PR #2877)
            for (int tries = 0; st == kVTInvalidSessionErr && a->history.key && tries < 4; tries++) {
                int opened = av1_open(a, a->seq, a->nseq, 1);
                if (opened == -2) st = MOVIE_VT_CANCELLED;
                else if (opened == 1) {
                    st = movie_vt_replay(&a->history, a->vs);
                    if (!st) st = movie_vt_submit(&a->history, a->vs, sb, NULL);
                } else {   // no new session: movie_vt_restart below, or the red line
#ifdef DM_NO_DAV1D
                    if (!opened && !a->red++) LOG("[RED] movie: %s", a->why);   // av1_open's reason, as the Mac logs it there (no_decoder, which gives it otherwise, is not reached from here)
#endif
                    break;
                }
            }
            if (!st) movie_vt_remember(&a->history, sb);
        }
        if (sb) CFRelease(sb);
        if (bb) CFRelease(bb);
        if (st == MOVIE_VT_CANCELLED) return 0;
        // No replay was possible (no shown key frame since the session began, or no new session): only that error, and only with movie_vt_restart, a new session at once when this
        // unit is a key frame, else at the next one; the units until then show the last picture again (X1.0's restart, kept as the fallback)
        if (st == kVTInvalidSessionErr && movie_vt_restart()) {
            int now = !again && av1_key(data, n);
            av1_close(a); a->restart = !now; restarting = 1;
            if (++a->restarts <= 8) LOG("[movie] AV1: VideoToolbox's session was invalidated (the app was in the background), restarting %s (restart %d)", now ? "at this key frame" : "at the next key frame", a->restarts);
            if (now) continue;
            return av1_still_ex(a, out, lock_now);
        }
        if (st) { if (!a->red++) LOG("[RED] movie: AV1 decode submission failed (%d, first case)", (int)st); return -1; }
        break;
    }
    if (!a->got) return 0;
    CVPixelBufferRef pb = a->got; a->got = NULL;
    if (movie_vt_restart()) { if (a->last) CVPixelBufferRelease(a->last); a->last = CVPixelBufferRetain(pb); }
    return vt_picture_ex(a, pb, out, lock_now);
}
int mav1_decode_deferred(mav1 *a, const uint8_t *data, size_t n, mav1_picture *out) {
    return mav1_decode_ex(a, data, n, out, 0);
}
int mav1_decode(mav1 *a, const uint8_t *data, size_t n, mav1_picture *out) {
    return mav1_decode_ex(a, data, n, out, 1);
}
