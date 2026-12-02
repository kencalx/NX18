// VP9 on VideoToolbox against libvpx (hle_movie_vp9.c), on synthetic libvpx streams (movie_vp9_data.h); no game data. Every stream is decoded through both decoders and their
// pictures compared sample for sample (VP9 decoding is exact, so the two must agree): superframes, a show_existing_frame packet, a key frame of another size (a new session),
// a size change on an inter frame (VideoToolbox refuses it, libvpx takes the stream with the packets since its key frame first), a picture smaller than VideoToolbox
// takes (its session is refused: libvpx), BT.709 full range; then through movie::Decoder
// (hle_movie.c) with a Flush in the middle and the end of stream, as NV12 and as RGBA; a session invalidated as iOS does in the background (a new session, no fallback), and
// one that cannot be made again (libvpx takes over, no picture lost); a new session refused while the app is inactive (it waits); hidden alt-ref frames sent outside a superframe;
// DM_VP9_LIBVPX=1; the vpcC box. Without a hardware VP9 decoder both runs are libvpx and the
// VideoToolbox checks are skipped.
#include "../hle.h"
#undef HLE_FORCE
#define HLE_FORCE(mangled, why, ret, cname, ...) static ret cname(__VA_ARGS__)
#include <VideoToolbox/VideoToolbox.h>
static OSStatus vt_test_decode(VTDecompressionSessionRef, CMSampleBufferRef, VTDecodeFrameFlags, void *, VTDecodeInfoFlags *);
static OSStatus vt_test_create(CFAllocatorRef, CMVideoFormatDescriptionRef, CFDictionaryRef, CFDictionaryRef, const VTDecompressionOutputCallbackRecord *, VTDecompressionSessionRef *);
#define VTDecompressionSessionDecodeFrame vt_test_decode
#define VTDecompressionSessionCreate vt_test_create
#include "../hle_movie.c"
#include "../hle_movie_vp9.c"
#undef VTDecompressionSessionDecodeFrame
#undef VTDecompressionSessionCreate
#include <assert.h>
#include "movie_vp9_data.h"

// vt_invalidate_at: the decode with that number (vt_decodes counts them) finds its session invalidated, as iOS leaves it after the app was in the background.
// vt_create_fail: the session creation with the number vt_create_fail_at (vt_creates counts them) fails with it; kVTVideoDecoderNotAvailableNowErr also makes the app inactive
static int vt_decodes, vt_invalidate_at = -1, vt_creates, vt_create_fail_at = -1; static OSStatus vt_create_fail;
static OSStatus vt_test_decode(VTDecompressionSessionRef s, CMSampleBufferRef sample, VTDecodeFrameFlags flags, void *src, VTDecodeInfoFlags *info) {
    if (++vt_decodes == vt_invalidate_at) VTDecompressionSessionInvalidate(s);
    return VTDecompressionSessionDecodeFrame(s, sample, flags, src, info);
}
static OSStatus vt_test_create(CFAllocatorRef a, CMVideoFormatDescriptionRef f, CFDictionaryRef spec, CFDictionaryRef attrs, const VTDecompressionOutputCallbackRecord *cb, VTDecompressionSessionRef *s) {
    if (++vt_creates == vt_create_fail_at) { *s = NULL; if (vt_create_fail == kVTVideoDecoderNotAvailableNowErr) dm_movie_active(0); return vt_create_fail; }   // iOS refusing while the app goes inactive
    return VTDecompressionSessionCreate(a, f, spec, attrs, cb, s);
}

uint64_t now_ns(void) { return 1; }
__thread _Atomic int dm_host_work;   // hle_thread.c
void dm_host_lock(pthread_mutex_t *m) { pthread_mutex_lock(m); }
void dm_host_helper_qos(qos_class_t q) { (void)q; }
void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int prio, size_t stack_size) { (void)fn; (void)arg; (void)prio; (void)stack_size; return NULL; }   // the deferred signals' thread: its queue is dropped by hand
void *guest_sym(const char *n) { (void)n; return NULL; }
// No H.264 here (hle_movie_avc.c is not linked)
mavc *mavc_new(struct movie_vt_control *control) { (void)control; abort(); }
void mavc_free(mavc *a) { (void)a; abort(); }
void mavc_drop(mavc *a) { (void)a; }
void mavc_set_rgba(mavc *a) { (void)a; abort(); }
void mavc_param_sets(mavc *a, const uint8_t *p, size_t n) { (void)a; (void)p; (void)n; abort(); }
void mavc_avcc(mavc *a, const uint8_t *p, size_t n) { (void)a; (void)p; (void)n; abort(); }
int mavc_decode(mavc *a, const uint8_t *p, int n, int64_t pts_us) { (void)a; (void)p; (void)n; (void)pts_us; abort(); }
int mavc_take(mavc *a, int flush, uint8_t *nv12, int w, int h, int64_t *pts_us) { (void)a; (void)flush; (void)nv12; (void)w; (void)h; (void)pts_us; abort(); }
int mavc_bt709(const mavc *a, int h) { (void)a; (void)h; abort(); }
int mavc_ready(const mavc *a) { (void)a; abort(); }   // md_pump asks only for a decoder with an AVC stream

typedef struct { const uint8_t *d; const uint16_t *len; int n; } stream;
#define STREAM(x) ((stream){x, x##_len, (int)(sizeof x##_len / sizeof x##_len[0])})
static const uint8_t *packet(stream s, int i, size_t *n) { size_t off = 0; for (int k = 0; k < i; k++) off += s.len[k]; *n = s.len[i]; return s.d + off; }
// A picture as planar I420, whichever decoder gave it
typedef struct { int w, h, cs, full; uint8_t *p; } pic;
typedef struct { pic v[64]; int n; } pics;
static void keep(pics *o, const vpx_image_t *im) {
    assert(o->n < 64);
    pic *c = &o->v[o->n++]; c->w = (int)im->d_w; c->h = (int)im->d_h; c->cs = im->cs; c->full = im->range == VPX_CR_FULL_RANGE;
    int cw = (c->w + 1) / 2, ch = (c->h + 1) / 2, nv12 = im->fmt == VPX_IMG_FMT_NV12;
    assert(nv12 || im->fmt == VPX_IMG_FMT_I420);
    c->p = malloc((size_t)c->w * c->h + 2 * (size_t)cw * ch);
    for (int y = 0; y < c->h; y++) memcpy(c->p + (size_t)y * c->w, im->planes[0] + (size_t)y * im->stride[0], (size_t)c->w);
    uint8_t *u = c->p + (size_t)c->w * c->h, *v = u + (size_t)cw * ch;
    for (int y = 0; y < ch; y++) for (int x = 0; x < cw; x++) {
        u[y * cw + x] = nv12 ? im->planes[1][(size_t)y * im->stride[1] + 2 * x] : im->planes[1][(size_t)y * im->stride[1] + x];
        v[y * cw + x] = nv12 ? im->planes[1][(size_t)y * im->stride[1] + 2 * x + 1] : im->planes[2][(size_t)y * im->stride[2] + x];
    }
}
static void drop(pics *o) { for (int i = 0; i < o->n; i++) free(o->v[i].p); o->n = 0; }
static void same(const pics *a, const pics *b, const char *what) {
    if (a->n != b->n) { printf("%s: %d pictures against %d\n", what, a->n, b->n); abort(); }
    for (int i = 0; i < a->n; i++) {
        const pic *x = &a->v[i], *y = &b->v[i];
        assert(x->w == y->w && x->h == y->h && x->cs == y->cs && x->full == y->full);
        size_t n = (size_t)x->w * x->h + 2 * (size_t)((x->w + 1) / 2) * ((x->h + 1) / 2);
        if (memcmp(x->p, y->p, n)) { printf("%s: picture %d differs\n", what, i); abort(); }
    }
}
static void force_libvpx(int on) { if (on) setenv("DM_VP9_LIBVPX", "1", 1); else unsetenv("DM_VP9_LIBVPX"); }
// The stream through the module, every picture kept; extra: a show_existing_frame packet (slot 0) after each packet in it. → its fallbacks
static unsigned run(stream s, int libvpx, pics *o, const int *extra, int nextra, const char **backend) {
    force_libvpx(libvpx);
    mvpx *v = mvpx_new(1, 0, 0, NULL); const vpx_image_t *im;
    for (int i = 0; i < s.n; i++) {
        size_t n; const uint8_t *p = packet(s, i, &n);
        int r = mvpx_decode(v, p, n, &im); assert(r >= 0);
        if (r) keep(o, im);
        for (int k = 0; k < nextra; k++) if (extra[k] == i) { static const uint8_t show0 = 0x88; assert(mvpx_decode(v, &show0, 1, &im) == 1); keep(o, im); }
    }
    unsigned f = mvpx_fallbacks(v); if (backend) *backend = mvpx_backend(v);
    mvpx_free(v); force_libvpx(0);
    return f;
}
static int hw;
static void both(stream s, const char *what, int pictures, unsigned want_falls, const int *extra, int nextra) {
    pics a = {0}, b = {0}; const char *be = NULL; int c0 = vt_creates;
    assert(run(s, 1, &a, extra, nextra, NULL) == 0 && vt_creates == c0);   // DM_VP9_LIBVPX=1: no session is made
    unsigned f = run(s, 0, &b, extra, nextra, &be);
    assert(a.n == pictures);
    same(&a, &b, what);
    if (hw) assert(f == want_falls && !strcmp(be, want_falls ? "libvpx" : "VideoToolbox"));
    printf("  %s: %d pictures, VideoToolbox and libvpx the same%s\n", what, b.n, hw && want_falls ? " (VideoToolbox gave the stream over to libvpx)" : "");
    drop(&a); drop(&b);
}
static void streams(void) {
    stream m = STREAM(vp9_main); size_t off[8], len[8]; int super = 0;
    for (int i = 0; i < m.n; i++) { size_t n; const uint8_t *p = packet(m, i, &n); if (vp9_split(p, n, off, len) > 1) super++; }
    assert(super == 6);
    both(m, "superframes", 36, 0, NULL, 0);
    static const int extra[] = {3, 25};
    both(m, "show_existing_frame packets", 38, 0, extra, 2);
    both(STREAM(vp9_full), "BT.709 full range", 16, 0, NULL, 0);
    pics a = {0}; run(STREAM(vp9_full), 1, &a, NULL, 0, NULL); assert(a.v[0].cs == VPX_CS_BT_709 && a.v[0].full); drop(&a);
    int c0 = vt_creates;
    both(STREAM(vp9_kresz), "a key frame of another size", 24, 0, NULL, 0);
    if (hw) assert(vt_creates == c0 + 2);   // a session for each size
    run(STREAM(vp9_kresz), 1, &a, NULL, 0, NULL); assert(a.v[11].w == 96 && a.v[12].w == 64 && a.v[12].h == 64); drop(&a);
    // the same stream with each superframe's frames sent as packets of their own: a hidden alt-ref frame alone shows nothing (VideoToolbox gives its picture, which is dropped)
    static uint8_t sd[sizeof vp9_main]; static uint16_t sl[64]; size_t at = 0; int np = 0;
    for (int i = 0; i < m.n; i++) {
        size_t n; const uint8_t *p = packet(m, i, &n); int k = vp9_split(p, n, off, len);
        for (int j = 0; j < k; j++) { assert(np < 64); memcpy(sd + at, p + off[j], len[j]); sl[np++] = (uint16_t)len[j]; at += len[j]; }
    }
    assert(np == 36 + 6);
    both((stream){sd, sl, np}, "hidden alt-ref frames as packets of their own", 36, 0, NULL, 0);
    both(STREAM(vp9_iresz), "a size change on an inter frame", 24, 1, NULL, 0);
    both(STREAM(vp9_small), "48x48, below VideoToolbox's 64x64", 6, 1, NULL, 0);
}
// iOS invalidates the session in the background: a new session takes the packets since the key frame without showing them, then the packet; no fallback, the same pictures
static void invalidated(void) {
    if (!hw) { puts("  invalidated session: no hardware VP9 decoder, skipped"); return; }
    stream m = STREAM(vp9_main); pics a = {0}, b = {0}, c = {0};
    run(m, 1, &a, NULL, 0, NULL);
    int c0 = vt_creates; vt_invalidate_at = vt_decodes + 25;   // packet 24: 6 packets after the second key frame
    assert(run(m, 0, &b, NULL, 0, NULL) == 0 && vt_creates == c0 + 2);
    same(&a, &b, "invalidated session");
    // and no new session can be made: libvpx takes the stream, with the packets since the key frame first
    vt_invalidate_at = vt_decodes + 10; vt_create_fail = kVTVideoDecoderMalfunctionErr; c0 = vt_creates; vt_create_fail_at = c0 + 2;   // packet 9; the session after it
    const char *be; assert(run(m, 0, &c, NULL, 0, &be) == 1 && !strcmp(be, "libvpx") && vt_creates == c0 + 2);
    same(&a, &c, "no new session");
    // nor a first one: libvpx from the start
    pics e = {0}; vt_create_fail = kVTCouldNotFindVideoDecoderErr; vt_create_fail_at = vt_creates + 1;
    assert(run(m, 0, &e, NULL, 0, &be) == 1 && !strcmp(be, "libvpx"));
    same(&a, &e, "session refused");
    puts("  invalidated session: a new session, the same pictures; no new session or none at all: libvpx, the same pictures");
    drop(&a); drop(&b); drop(&c); drop(&e);
}
// iOS refuses a new hardware session while the app is inactive (kVTVideoDecoderNotAvailableNowErr): the decoder waits for the app to become active and goes on on VideoToolbox,
// at the stream's first session and at the one after an invalidation; no fallback, the same pictures
typedef struct { pics *o; unsigned falls; } bg_run;
static void *bg(void *arg) { bg_run *r = arg; r->falls = run(STREAM(vp9_main), 0, r->o, NULL, 0, NULL); return NULL; }
static int inactive_now(void) { pthread_mutex_lock(&g_vt_mu); int a = g_vt_active; pthread_mutex_unlock(&g_vt_mu); return !a; }
static void inactive(void) {
    if (!hw) { puts("  inactive app: no hardware VP9 decoder, skipped"); return; }
    pics a = {0}; run(STREAM(vp9_main), 1, &a, NULL, 0, NULL);
    for (int mid = 0; mid < 2; mid++) {
        pics b = {0}; bg_run r = {&b, 9}; int c0 = vt_creates;
        vt_create_fail = kVTVideoDecoderNotAvailableNowErr; vt_create_fail_at = c0 + 1 + mid;
        if (mid) vt_invalidate_at = vt_decodes + 25;   // packet 24, then the new session is refused
        pthread_t t; assert(!pthread_create(&t, NULL, bg, &r));
        while (!inactive_now()) usleep(1000);
        usleep(50000); assert(vt_creates == c0 + 1 + mid && !b.n == !mid);   // waiting: no new session tried, no picture after the refused one
        dm_movie_active(1); pthread_join(t, NULL);
        assert(r.falls == 0 && vt_creates == c0 + 2 + mid);
        same(&a, &b, mid ? "inactive after an invalidation" : "inactive at the start");
        drop(&b);
    }
    vt_create_fail_at = -1; drop(&a);
    puts("  inactive app: the session refused until the app is active, then VideoToolbox goes on with the same pictures");
}
// Through movie::Decoder: packets 0-9, a Flush, packets 18-35 (from the second key frame), the last with the end-of-stream flag; every output with its time and flags
typedef struct { int n; int64_t pts[64]; uint32_t flags[64]; uint8_t *frm[64]; size_t size; unsigned vt, falls; } outs;
static void decoder(int fmt, int libvpx, outs *o) {
    force_libvpx(libvpx);
    static mdec_t d; d = (mdec_t){ .type = MD_TYPE_VP9, .fmt = fmt, .mode = fmt == MD_FMT_ABGR ? MD_MODE_TEX : 1, .nout = MD_NOUT_VIDEO, .started = 1 };
    pthread_mutex_init(&d.mu, NULL); pthread_mutex_init(&d.dmu, NULL); pthread_mutex_init(&d.wmu, NULL); pthread_cond_init(&d.wcv, NULL);
    pthread_mutex_init(&d.pkm, NULL); pthread_cond_init(&d.pkc, NULL);
    for (int i = 0; i < MD_NIN; i++) { d.in[i] = malloc(MD_INCAP); d.infree[i] = i; }
    d.ninfree = MD_NIN;
    assert(!pthread_create(&d.wk, NULL, md_worker, &d));
    void *self[2] = { NULL, &d }; stream m = STREAM(vp9_main); int idx, left;
    for (int i = 0; i < m.n; i++) {
        if (i == 10) { assert(!h_movie_Flush(self)); i = 17; continue; }
        size_t n; const uint8_t *p = packet(m, i, &n);
        assert(!h_movie_AcqIn(self, &idx, &left)); memcpy(d.in[idx], p, n);
        assert(!h_movie_SendIn(self, idx, 0, (int)n, i * 33333, i == m.n - 1 ? 4 : 0));   // decodes here: no pump thread (md_pump_async)
        md_defer_drop(&d);
        int64_t pts; uint32_t flags;
        while (!h_movie_AcqOut(self, &idx, &pts, &flags, &left)) {
            assert(o->n < 64 && d.out[idx].pic);
            o->size = (size_t)d.w * d.h * (fmt == MD_FMT_ABGR ? 4 : 3) / (fmt == MD_FMT_ABGR ? 1 : 2);
            o->pts[o->n] = pts; o->flags[o->n] = flags; o->frm[o->n] = malloc(o->size); memcpy(o->frm[o->n], d.out[idx].frm, o->size); o->n++;
            assert(md_rel(&d, idx)); md_defer_drop(&d);
        }
    }
    assert(!h_movie_Stop(self));   // closes the stream's decoder (its counts go to the destroyed line's)
    o->vt = d.vp9_vt; o->falls = d.vp9_falls;
    md_defer_drop(&d); md_job(&d, MDJ_QUIT); pthread_join(d.wk, NULL);
    for (int i = 0; i < MD_NIN; i++) free(d.in[i]);
    for (int i = 0; i < MD_NOUT; i++) free(d.out[i].frm);
    force_libvpx(0);
}
static void movie_decoder(int fmt) {
    outs a = {0}, b = {0};
    decoder(fmt, 1, &a); decoder(fmt, 0, &b);
    assert(a.n == 10 + 18 && b.n == a.n && a.size == b.size && a.vt == 0);
    for (int i = 0; i < a.n; i++) { assert(a.pts[i] == b.pts[i] && a.flags[i] == b.flags[i] && !memcmp(a.frm[i], b.frm[i], a.size)); free(a.frm[i]); free(b.frm[i]); }
    assert(a.flags[a.n - 1] == 4 && a.pts[a.n - 1] == 35 * 33333);   // the end of stream with the last picture
    if (hw) assert(b.vt == 1 && b.falls == 0);
    printf("  movie::Decoder %s: %d outputs across a Flush to the end of stream, VideoToolbox and libvpx the same\n", fmt == MD_FMT_ABGR ? "RGBA" : "NV12", a.n);
}
// The vpcC box from a key frame's uncompressed header, written bit by bit: marker, profile, frame type, sync code, colour config, size
typedef struct { uint8_t p[16]; unsigned bit; } writer;
static void put(writer *w, unsigned v, unsigned n) { while (n--) { w->p[w->bit / 8] |= ((v >> n) & 1) << (7 - w->bit % 8); w->bit++; } }
static size_t key_header(uint8_t out[16], int profile, int ten, int cs, int full, int w, int h) {
    writer x = {{0}, 0};
    put(&x, 2, 2); put(&x, profile & 1, 1); put(&x, profile >> 1, 1); if (profile == 3) put(&x, 0, 1);
    put(&x, 0, 1); put(&x, 0, 1); put(&x, 1, 1); put(&x, 0, 1);   // show_existing_frame, key frame, show_frame, error_resilient_mode
    put(&x, 0x498342, 24);
    if (profile >= 2) put(&x, ten ? 0 : 1, 1);
    put(&x, (unsigned)cs, 3); put(&x, (unsigned)full, 1);
    if (profile == 1 || profile == 3) { put(&x, 1, 1); put(&x, 1, 1); put(&x, 0, 1); }
    put(&x, (unsigned)w - 1, 16); put(&x, (unsigned)h - 1, 16);
    memcpy(out, x.p, 16); return 16;
}
static void vpcc(void) {
    uint8_t k[16], box[12]; int w, h, prof, full, cs; size_t n = key_header(k, 0, 0, VPX_CS_BT_709, 1, 1920, 1080);
    assert(mvpx_vpcc(k, n, box, &w, &h, &prof, &full, &cs) && w == 1920 && h == 1080 && !prof && full && cs == VPX_CS_BT_709);
    static const uint8_t want[12] = {1, 0, 0, 0, 0, 40, 8 << 4 | 1 << 1 | 1, 1, 1, 1, 0, 0};
    assert(!memcmp(box, want, 12));
    n = key_header(k, 2, 1, VPX_CS_BT_2020, 0, 3840, 2160);
    assert(mvpx_vpcc(k, n, box, &w, &h, &prof, &full, &cs) && prof == 2 && box[4] == 2 && box[5] == 50 && box[6] == (10 << 4 | 1 << 1) && box[7] == 9 && box[9] == 9);
    uint8_t inter[4] = {0x86, 0, 0, 0}; assert(!mvpx_vpcc(inter, 4, box, &w, &h, &prof, &full, &cs));   // frame_type 1
    // a profile 2 stream is not given to VideoToolbox: libvpx (built without high bit depth) refuses it as it did before
    mvpx *v = mvpx_new(1, 0, 0, NULL); const vpx_image_t *im;
    assert(mvpx_decode(v, k, n, &im) < 0 && !strcmp(mvpx_backend(v), "libvpx") && mvpx_fallbacks(v) == (unsigned)hw);
    mvpx_free(v);
    puts("  vpcC: profile, level, bit depth, subsampling, range and colour from the key frame; profile 2 goes to libvpx");
}
int main(void) {
    hw = mvpx_vp9_hardware();
    printf("VP9 on VideoToolbox: %s\n", hw ? "a hardware decoder" : "no hardware decoder here, both runs are libvpx");
    vpcc();
    streams();
    invalidated();
    inactive();
    movie_decoder(MD_FMT_NV12);
    movie_decoder(MD_FMT_ABGR);
    puts("t_movie_vp9: all passed");
    return 0;
}
