// The Switch 2's video decoder API as the host serves it (hle_codec_video.c), without a guest: the buffer protocol, results, sync handles, sync point events and the
// readback, on synthetic red key frames: 16x16 VP9 and VP8 (the ones t_movie_vpx.c decodes), a 64x64 H.264 baseline frame (ffmpeg's libx264, SEI removed) and a 64x64 AV1 frame
// (SVT-AV1 through PyAV, preset 12, CRF 30); no game data. The SystemEvent functions are stubs that record each event's state.
#include "../hle.h"
#undef HLE_FORCE
#define HLE_FORCE(mangled, why, ret, cname, ...) static ret cname(__VA_ARGS__)
#include <VideoToolbox/VideoToolbox.h>
static OSStatus vt_test_decode(VTDecompressionSessionRef, CMSampleBufferRef, VTDecodeFrameFlags, void *, VTDecodeInfoFlags *);
static OSStatus vt_test_create(CFAllocatorRef, CMVideoFormatDescriptionRef, CFDictionaryRef, CFDictionaryRef, const VTDecompressionOutputCallbackRecord *, VTDecompressionSessionRef *);
static int vt_no_hw;   // 1: VideoToolbox has no hardware AV1 decoder, as on an M1 or M2 (the host asks VTIsHardwareDecodeSupported)
static Boolean vt_test_hw(CMVideoCodecType t) { return !vt_no_hw && VTIsHardwareDecodeSupported(t); }
#define VTDecompressionSessionDecodeFrame vt_test_decode
#define VTDecompressionSessionCreate vt_test_create
#define VTIsHardwareDecodeSupported vt_test_hw
#include "../hle_movie.c"
#include "../hle_codec_video.c"
#include "../hle_movie_avc.c"
#include "../hle_movie_av1.c"
#include "../hle_movie_vp9.c"
#undef VTDecompressionSessionDecodeFrame
#undef VTDecompressionSessionCreate
#undef VTIsHardwareDecodeSupported
#include <assert.h>
#include <unistd.h>
#include "movie_vt_data.h"
#include "movie_vp9_data.h"
// VideoToolbox's decode and session creation are wrapped (before hle_movie.c, whose hle_movie_vt.h calls them) so a test can play iOS invalidating a session in the background
// (kVTInvalidSessionErr) and refusing a new hardware session while the app is inactive (kVTVideoDecoderNotAvailableNowErr).
// NX 18's: vt_fail 1 = the next decode returns kVTInvalidSessionErr, 2 = it gives that error to the callback and returns noErr (then 0 again); vt_create_fail: the next creation returns it.
// Upstream's (PR #2877): a callback error, a refused creation that also makes the app inactive, and a second loss during the replay or the resubmission
static int vt_fail, vt_calls;
static mavc *vt_avc; static mav1 *vt_av1;   // whose callback mode 2 calls
static OSStatus vt_create_fail; static int vt_creates;
static _Atomic int vt_callback_error, vt_refuse_create, vt_refused;
static _Atomic int vt_double_loss, vt_initial_failed;
static mavc *vt_callback_avc; static mav1 *vt_callback_av1;
static OSStatus vt_test_decode(VTDecompressionSessionRef session, CMSampleBufferRef sample, VTDecodeFrameFlags flags, void *source, VTDecodeInfoFlags *info) {
    vt_calls++;
    int f = vt_fail; vt_fail = 0;
    if (f == 1) return kVTInvalidSessionErr;
    if (f == 2) { if (vt_avc) on_frame(vt_avc, source, kVTInvalidSessionErr, 0, NULL, kCMTimeInvalid, kCMTimeInvalid); else av1_on_frame(vt_av1, source, kVTInvalidSessionErr, 0, NULL, kCMTimeInvalid, kCMTimeInvalid); return noErr; }
    int second = atomic_load(&vt_double_loss);
    if (second && atomic_load(&vt_initial_failed) &&
        ((second == 1 && (flags & kVTDecodeFrame_DoNotOutputFrame)) || (second == 2 && !flags))) {
        atomic_store(&vt_double_loss, 0); VTDecompressionSessionInvalidate(session);
    }
    if (atomic_exchange(&vt_callback_error, 0)) {
        if (vt_callback_avc) on_frame(vt_callback_avc, source, kVTInvalidSessionErr, 0, NULL, kCMTimeInvalid, kCMTimeInvalid);
        else av1_on_frame(vt_callback_av1, source, kVTInvalidSessionErr, 0, NULL, kCMTimeInvalid, kCMTimeInvalid);
        return noErr;
    }
    OSStatus status = VTDecompressionSessionDecodeFrame(session, sample, flags, source, info);
    if (status == kVTInvalidSessionErr) atomic_store(&vt_initial_failed, 1);
    return status;
}
static OSStatus vt_test_create(CFAllocatorRef allocator, CMVideoFormatDescriptionRef format, CFDictionaryRef specification, CFDictionaryRef attributes,
                                const VTDecompressionOutputCallbackRecord *callback, VTDecompressionSessionRef *session) {
    vt_creates++;
    OSStatus f = vt_create_fail; vt_create_fail = 0;
    if (f) { *session = NULL; return f; }
    if (atomic_exchange(&vt_refuse_create, 0)) {
        *session = NULL; dm_movie_active(0); atomic_store(&vt_refused, 1);
        return kVTVideoDecoderNotAvailableNowErr;
    }
    return VTDecompressionSessionCreate(allocator, format, specification, attributes, callback, session);
}
static char g_err[8192];   // what one call logged
#define LOGGED(stmt) do { fflush(stderr); int s_ = dup(2); FILE *t_ = tmpfile(); assert(s_ >= 0 && t_); dup2(fileno(t_), 2); stmt; fflush(stderr); dup2(s_, 2); close(s_); \
                          rewind(t_); size_t k_ = fread(g_err, 1, sizeof g_err - 1, t_); g_err[k_] = 0; fclose(t_); } while (0)
static int reds(void) { int n = 0; for (const char *p = g_err; (p = strstr(p, "[RED]")); p++) n++; return n; }   // red lines in what one call logged

uint64_t now_ns(void) { return 1; }
int mtl_cv_nv12_to_rgba_try(void *cv_pb, uint32_t src_w, uint32_t src_h, void *dst_mem, uint32_t dst_w, uint32_t dst_h, uint32_t dst_stride, int cs_code, int full_range) {
    (void)cv_pb; (void)src_w; (void)src_h; (void)dst_mem; (void)dst_w; (void)dst_h; (void)dst_stride; (void)cs_code; (void)full_range; return 0;
}
static uint64_t test_guest;   // the guest clock (hle_os.c guest_ns: frozen while the app is in the background), which the pacing's movie clock runs on
uint64_t guest_ns(void) { return test_guest; }
__thread _Atomic int dm_host_work;   // hle_thread.c
static struct { void *ev; int bound, set; } g_ev[32];
static int ev_slot(void *e) { for (int i = 0; i < 32; i++) if (g_ev[i].ev == e) return i; for (int i = 0; i < 32; i++) if (!g_ev[i].ev) { g_ev[i].ev = e; return i; } abort(); }
void hle_bind_system_event(void *e, int autoclear) { (void)autoclear; g_ev[ev_slot(e)].bound = 1; }
void hle_signal_system_event(void *e) { g_ev[ev_slot(e)].set = 1; }
void hle_clear_system_event(void *e) { g_ev[ev_slot(e)].set = 0; }
static int ev_set(void *e) { return g_ev[ev_slot(e)].set; }
static void destroy_ev(void *e) { g_ev[ev_slot(e)].bound = g_ev[ev_slot(e)].set = 0; }   // nn::os::DestroySystemEvent: closing the handle unbinds the event
void *guest_sym(const char *n) { return !strcmp(n, "_ZN2nn2os18DestroySystemEventEPNS0_15SystemEventTypeE") ? (void *)destroy_ev : NULL; }
static vpx_image_t *black_i420(unsigned w, unsigned h) {
    vpx_image_t *c = vpx_img_alloc(NULL, VPX_IMG_FMT_I420, w, h, 1); if (!c) return NULL;
    memset(c->planes[0], 16, (size_t)c->stride[0] * h);
    memset(c->planes[1], 128, (size_t)c->stride[1] * ((h + 1) / 2)); memset(c->planes[2], 128, (size_t)c->stride[2] * ((h + 1) / 2));
    return c;
}

static const uint8_t vp8[] = {
    0xf0,0x02,0x00,0x9d,0x01,0x2a,0x10,0x00,0x10,0x00,0x00,0x47,0x08,0x85,0x85,0x88,
    0x85,0x84,0x88,0x02,0x02,0x02,0x75,0xaa,0x03,0xf8,0x03,0xfa,0x02,0x0d,0x4d,0x18,
    0x00,0xfe,0xfd,0x6e,0xf3,0xff,0xe3,0x99,0x37,0x30,0xc4,0xff,0x8e,0x6d,0xff,0xf1,
    0x61,0x3c,0x0e,0x28,0xc8,0xff,0xf1,0x51,0x00,
};
static const uint8_t av1[] = {   // one temporal unit: temporal delimiter, sequence header (profile 0, 64x64), frame
    0x12,0x00,0x0a,0x0b,0x02,0x00,0x00,0x04,0x95,0x7f,0xfc,0x0a,0xf9,0x00,0x40,0x32,0x15,0x10,0x00,0xbc,0x00,0x49,0x22,0x08,0x08,0x21,0x10,0x00,0xad,0x3b,0x67,0x00,
    0x1e,0xb5,0xdb,0x79,0x52,0x90,
};
static const uint8_t h264[] = {   // Annex B: SPS, PPS, one IDR slice
    0x00,0x00,0x00,0x01,0x67,0x42,0xc0,0x0a,0xdc,0x42,0x6c,0x04,0x40,0x00,0x00,0x03,0x00,0x40,0x00,0x00,0x0c,0xa3,0xc4,0x89,
    0xe0,0x00,0x00,0x00,0x01,0x68,0xce,0x0f,0xc8,0x00,0x00,0x01,0x65,0x88,0x84,0x3a,0x11,0x8a,0x00,0x02,0x18,0xf1,0xc0,0x00,
    0x40,0xf6,0x38,0x00,0x08,0x79,0x49,0xc9,0xc9,0xd7,0x5d,0x75,0xd7,0x5d,0x75,0xd7,0x5d,0x75,0xe0,
};
static const uint8_t vp9[] = {
    0x82,0x49,0x83,0x42,0x00,0x00,0xf0,0x00,0xf6,0x00,0x38,0x24,0x1c,0x18,0x4a,0x00,
    0x00,0x30,0x60,0x00,0x00,0x10,0xbf,0xff,0xf7,0x1d,0xaf,0xff,0xff,0xff,0x5f,0xdf,
    0xff,0xff,0xff,0xf2,0x2a,0xc0,0x00,
};

// Pacing by the pictures' times (hle_codec_video.c CV_PACE): a player that takes one picture per game frame, as Ocarina of Time's movie library does, at frame_ns of guest time a
// frame, against n pictures of a 60 fps stream (the 16x16 VP9 key frame again and again). It holds bufs buffers, each acquired, waited for, read and released in turn. The feeder sends
// packets while the submission event is up, either until the decoder refuses one (busy: Ocarina of Time's, which kept CV_HOLD pictures waiting) or one packet per signal it
// clears (Mario Tennis Fever's). Frames from bg_from for bg_n run with the guest clock frozen (the app in the background); at frame gap_at the guest clock jumps by gap_ns.
// A picture asked for at a frame's release is shown bufs frames later (the buffers are taken in turn), so that is where the background and the jump show
#define PACE_ITV(k) ((int64_t)(((k) * 1000000000ll + 30) / 60))   // picture k's time (ns)
typedef struct { int frames, shown, starved, mono, eos_last, fps60, bg_skips, gap_jump, max_jump; } pace_res;
static pace_res pace_play(uint64_t frame_ns, int n, int until_busy, int bufs, int bg_from, int bg_n, int gap_at, uint64_t gap_ns) {
    _Alignas(16) static uint8_t pd[0x400], pp[4][0x40], pm[4][16 * 16 * 4];
    memset(pd, 0, sizeof pd);
    cv_pref pf = h_cv_pref(16, 16, 3, 0); uint64_t sz, al; assert(!h_cv_poolsize(&sz, &al, &pf, 1));
    for (int i = 0; i < bufs; i++) assert(!h_cv_pool(pp[i], pm[i], sz, &pf, 1, 0));
    assert(!h_cv_vp9init2(pd, 0x10000, 16, 16, 1, 1, 3, NULL, 0)); void *ev = pd + CV_EVENT_OFF;
    uint32_t idx = 0; cv_sync sy; uint16_t w, h, cw, ch; int64_t ts, last = -1; bool eos;
    for (uint32_t i = 0; i < (uint32_t)bufs; i++) assert(!h_cv_vp9reg(pd, i, pp[i], 0));
    for (int i = 0; i < bufs; i++) { assert(!h_cv_vp9acq(&idx, &sy, pd)); h_cv_vp9rel(pd, idx, sy); }   // every buffer asks for a picture
    pace_res r = {.mono = 1}; int sent = 0, have = 0;
    while (r.frames < 4 * n) {
        r.frames++;
        if (!(r.frames >= bg_from && r.frames < bg_from + bg_n)) test_guest += r.frames == gap_at ? gap_ns : frame_ns;
        while (sent < n && ev_set(ev)) {
            if (!until_busy) hle_clear_system_event(ev);
            uint64_t id; Result x = h_cv_vp9submit(&id, pd, vp9, sizeof vp9, PACE_ITV(sent), sent == n - 1);
            if (x == CV_BUSY) break;
            assert(!x); sent++;
        }
        if (!have) { assert(!h_cv_vp9acq(&idx, &sy, pd)); have = 1; }
        if (!h_gs_trywait(&sy)) { r.starved++; assert(h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, pd, idx) == CV_NONE); continue; }   // its sync handle: not signalled until filled
        assert(!h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, pd, idx) && w == 16);
        int jump = last < 0 ? 1 : (int)((ts - last + PACE_ITV(1) / 2) / PACE_ITV(1));   // pictures this frame moved on
        if (last >= 0 && ts <= last) r.mono = 0;
        if (jump > r.max_jump) r.max_jump = jump;
        if (r.frames - bufs >= bg_from && r.frames - bufs < bg_from + bg_n && jump != 1) r.bg_skips++;
        if (r.frames - bufs == gap_at) r.gap_jump = jump;
        last = ts; r.shown++; r.fps60 += dm_movie_fps() == 60;
        if (eos) { r.eos_last = ts == PACE_ITV(n - 1) && sent == n; break; }
        h_cv_vp9rel(pd, idx, sy); have = 0;
    }
    assert(!dm_movie_playing() && !dm_movie_fps());   // the end of stream ended the movie signal
    assert(!h_cv_vp9fin(pd));
    for (int i = 0; i < bufs; i++) h_cv_poolfin(pp[i]);
    return r;
}
// A player that paces itself by the pictures' times (Donkey Kong Bananza's, Mario Tennis Fever's kind): it holds bufs buffers and shows the newest filled picture whose time is at or
// before its own playback clock, giving the older ones back. Its clock starts start_ns after the first picture is filled (it fills its buffers first), and stops for pause_n frames
// from pause_at (a pause menu: the guest clock runs, the player gives nothing back). Returns the distinct pictures it showed; with the host's pacing it must show every one
static int pace_self(uint64_t frame_ns, int64_t itv, int n, int bufs, uint64_t start_ns, int pause_at, int pause_n, uint64_t *skipped) {
    _Alignas(16) static uint8_t pd[0x400], pp[4][0x40], pm[4][16 * 16 * 4];
    memset(pd, 0, sizeof pd);
    cv_pref pf = h_cv_pref(16, 16, 3, 0); uint64_t sz, al; assert(!h_cv_poolsize(&sz, &al, &pf, 1));
    for (int i = 0; i < bufs; i++) assert(!h_cv_pool(pp[i], pm[i], sz, &pf, 1, 0));
    assert(!h_cv_vp9init2(pd, 0x10000, 16, 16, 1, 1, 3, NULL, 0)); void *ev = pd + CV_EVENT_OFF; cv_dec *dd = cv_of(pd);
    uint32_t idx[4]; cv_sync sy[4]; int64_t bts[4]; int full[4] = {0};
    for (uint32_t i = 0; i < (uint32_t)bufs; i++) assert(!h_cv_vp9reg(pd, i, pp[i], 0));
    for (int i = 0; i < bufs; i++) { assert(!h_cv_vp9acq(&idx[i], &sy[i], pd)); h_cv_vp9rel(pd, idx[i], sy[i]); }
    for (int i = 0; i < bufs; i++) assert(!h_cv_vp9acq(&idx[i], &sy[i], pd));
    int sent = 0, shown = 0, started = 0; int64_t cur = -1, play = 0; uint64_t first = 0; uint16_t w, h, cw, ch; int64_t ts; bool eos;
    for (int f = 1; f < 40 * n && cur < (int64_t)(n - 1) * itv; f++) {
        int paused = f >= pause_at && f < pause_at + pause_n;
        test_guest += frame_ns; if (started && !paused) play += (int64_t)frame_ns;
        while (sent < n && ev_set(ev)) { uint64_t id; Result x = h_cv_vp9submit(&id, pd, vp9, sizeof vp9, (int64_t)sent * itv, sent == n - 1); if (x == CV_BUSY) break; assert(!x); sent++; }
        for (int i = 0; i < bufs; i++) if (!full[i] && h_gs_trywait(&sy[i])) { assert(!h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, pd, idx[i])); full[i] = 1; bts[i] = ts; if (!first) first = test_guest; }
        if (!started && first && test_guest - first >= start_ns) started = 1;
        if (!started || paused) continue;
        int best = -1; for (int i = 0; i < bufs; i++) if (full[i] && bts[i] <= play && (best < 0 || bts[i] > bts[best])) best = i;
        if (best < 0) continue;
        if (bts[best] != cur) { cur = bts[best]; shown++; }
        for (int i = 0; i < bufs; i++) if (full[i] && bts[i] < bts[best]) { h_cv_vp9rel(pd, idx[i], sy[i]); assert(!h_cv_vp9acq(&idx[i], &sy[i], pd)); full[i] = 0; }
    }
    *skipped = dd->mv_skip;   // before the end of stream's pace line (the last picture is shown while its buffer is held)
    assert(!h_cv_vp9fin(pd));
    for (int i = 0; i < bufs; i++) h_cv_poolfin(pp[i]);
    return shown;
}
static void pace_print(const char *what, const pace_res *r) {
    printf("  %s: %d frames, %d pictures shown, at most %d skipped in a frame, starved %d, monotonic %d, end of stream on the last %d, 60 fps signal %d, %d skips in the background, %d pictures on at the jump\n",
           what, r->frames, r->shown, r->max_jump - 1, r->starved, r->mono, r->eos_last, r->fps60, r->bg_skips, r->gap_jump);
}

// A VideoToolbox session iOS invalidated in the background (hle_movie_avc.c, hle_movie_av1.c; Ocarina of Time's opening movie after the notification panel), when no replay can
// rebuild it (hle_movie_vt.h; these cases empty the replay history first, as when no key frame came since the session began): with movie_vt_restart the session is dropped and a
// new one starts at the next key frame. The units before it reach no decoder and show the last picture again at their own times; one plain line says so, no red one. Off, as before.
// An error found at a key frame itself is replayed (the history holds that key frame alone)
static const uint8_t h264_p[] = {0x00, 0x00, 0x00, 0x01, 0x41, 0x9a, 0x00, 0x10};   // a non-IDR slice header alone: it must never reach a decoder (vt_fail fails it before)
static const uint8_t av1_inter[] = {0x12, 0x00, 0x32, 0x02, 0x30, 0x00};   // temporal delimiter, then a frame OBU whose header starts show_existing_frame 0, frame_type 1 (inter)
static int red_y(const uint8_t *y, size_t stride, int w, int h) { for (int r = 0; r < h; r++) for (int x = 0; x < w; x++) if (abs(y[(size_t)r * stride + x] - 81) > 4) return 0; return 1; }
static void vt_restart_avc(void) {
    static uint8_t nv12[64 * 64 * 3 / 2]; int64_t pts; int r, calls;
    setenv("DM_MOVIE_RESTART", "1", 1);
    mavc *a = mavc_new(NULL); vt_avc = a;
    assert(!mavc_decode(a, h264, sizeof h264, 0) && a->vs && mavc_take(a, 0, nv12, 64, 64, &pts) == 1 && red_y(nv12, 64, 64, 64));
    // Pictures before the IDR show the last picture taken again, at their own times (STILL(t): the red frame at t, and nothing else queued)
    #define STILL(t) (mavc_queued(a) == 1 && mavc_take(a, 0, nv12, 64, 64, &pts) == 1 && pts == (t) && red_y(nv12, 64, 64, 64))
    movie_vt_clear(&a->history); vt_fail = 1; LOGGED(r = mavc_decode(a, h264_p, sizeof h264_p, 1000));   // the session died while the app was away: a non-IDR packet finds it
    assert(!r && !a->vs && a->restart && a->restarts == 1 && STILL(1000));
    assert(strstr(g_err, "[movie] AVC: VideoToolbox's session was invalidated") && strstr(g_err, "at the next IDR picture") && !strstr(g_err, "[RED]"));
    calls = vt_calls; LOGGED(r = mavc_decode(a, h264_p, sizeof h264_p, 2000));   // skipped until the IDR: no decoder, the still picture, nothing logged
    assert(!r && vt_calls == calls && !a->vs && STILL(2000) && !g_err[0]);
    assert(!mavc_decode(a, h264_p, sizeof h264_p, 1500) && !mavc_queued(a));   // a picture whose time is before one shown (a B picture): none, the times stay in order
    assert(!mavc_decode(a, h264, sizeof h264, 3000) && a->vs && !a->restart && vt_calls == calls + 1);   // the IDR: a new session from the parameter sets
    assert(mavc_take(a, 0, nv12, 64, 64, &pts) == 1 && pts == 3000 && red_y(nv12, 64, 64, 64));
    vt_fail = 1; LOGGED(r = mavc_decode(a, h264, sizeof h264, 4000));   // found at an IDR: replayed, a new session decodes that same picture, no restart
    assert(!r && a->vs && !a->restart && a->restarts == 1 && !strstr(g_err, "invalidated") && !strstr(g_err, "[RED]"));
    assert(mavc_take(a, 0, nv12, 64, 64, &pts) == 1 && pts == 4000 && red_y(nv12, 64, 64, 64));
    movie_vt_clear(&a->history); vt_fail = 2; LOGGED(r = mavc_decode(a, h264_p, sizeof h264_p, 5000));   // the error in the callback, the decode returning noErr
    assert(!r && !a->vs && a->restart && a->restarts == 2 && !strstr(g_err, "[RED]") && STILL(5000));
    assert(!mavc_decode(a, h264, sizeof h264, 6000) && a->vs && mavc_take(a, 0, nv12, 64, 64, &pts) == 1 && pts == 6000);
    // iOS refuses the new session (the app still inactive, kVTVideoDecoderNotAvailableNowErr): still waiting for an IDR, so the P pictures after it reach no session that lacks their reference
    movie_vt_clear(&a->history); vt_fail = 1; LOGGED(r = mavc_decode(a, h264_p, sizeof h264_p, 7000)); assert(!r && !a->vs && a->restart && a->restarts == 3 && STILL(7000));
    vt_create_fail = kVTVideoDecoderNotAvailableNowErr; calls = vt_creates; LOGGED(r = mavc_decode(a, h264, sizeof h264, 8000));
    assert(!r && vt_creates == calls + 1 && !a->vs && a->restart && STILL(8000) && strstr(g_err, "not available yet") && !strstr(g_err, "[RED]"));
    calls = vt_calls; LOGGED(r = mavc_decode(a, h264_p, sizeof h264_p, 9000)); assert(!r && vt_calls == calls && !a->vs && a->restart && STILL(9000) && !g_err[0]);
    assert(!mavc_decode(a, h264, sizeof h264, 10000) && a->vs && !a->restart && mavc_take(a, 0, nv12, 64, 64, &pts) == 1 && pts == 10000 && red_y(nv12, 64, 64, 64));
    // Found at an IDR, and the replay's new session refused while the app is active: the restart at this IDR, whose own new session decodes it
    vt_fail = 1; vt_create_fail = kVTVideoDecoderNotAvailableNowErr; LOGGED(r = mavc_decode(a, h264, sizeof h264, 11000));
    assert(!r && a->vs && !a->restart && a->restarts == 4 && strstr(g_err, "at this IDR picture") && !strstr(g_err, "[RED]"));
    assert(mavc_take(a, 0, nv12, 64, 64, &pts) == 1 && pts == 11000 && red_y(nv12, 64, 64, 64));
    movie_vt_clear(&a->history); vt_fail = 1; LOGGED(r = mavc_decode(a, h264_p, sizeof h264_p, 14000)); assert(a->restart && STILL(14000));   // any other refusal: the old red line, and still the next IDR
    vt_create_fail = kVTVideoDecoderMalfunctionErr; LOGGED(r = mavc_decode(a, h264, sizeof h264, 15000));
    assert(r == -1 && !a->vs && a->restart && strstr(g_err, "[RED] movie: VideoToolbox cannot create an AVC decode session") && STILL(15000));
    LOGGED(r = mavc_decode(a, h264_p, sizeof h264_p, 16000)); assert(!r && !a->vs && a->restart && STILL(16000));
    assert(!mavc_decode(a, h264, sizeof h264, 17000) && a->vs && !a->restart && mavc_take(a, 0, nv12, 64, 64, &pts) == 1 && pts == 17000);
    mavc_drop(a); assert(!a->last);   // a Flush or Stop: nothing of the old stream is shown again
    #undef STILL
    mavc_free(a);
    // Off (DM_MOVIE_RESTART=0, or a profile without movie_restart): as before, the packet fails with a red line and the session is kept
    setenv("DM_MOVIE_RESTART", "0", 1);
    a = mavc_new(NULL); vt_avc = a;
    assert(!mavc_decode(a, h264, sizeof h264, 0) && mavc_take(a, 0, nv12, 64, 64, &pts) == 1);
    movie_vt_clear(&a->history); vt_fail = 1; LOGGED(r = mavc_decode(a, h264_p, sizeof h264_p, 1000));
    assert(r == -1 && a->vs && !a->restart && !a->restarts && !a->last && !mavc_queued(a) && strstr(g_err, "[RED] movie: AVC decode submission failed (-12903"));
    vt_fail = 2; LOGGED(r = mavc_decode(a, h264_p, sizeof h264_p, 2000));
    assert(r == -1 && a->vs && !a->restart);   // the callback's error fails the submission too (movie_vt_submit returns it), its red line already logged once for this decoder
    mavc_free(a); vt_avc = NULL;
    unsetenv("DM_MOVIE_RESTART"); assert(movie_vt_restart() == DM_GAME_MOVIE_RESTART);   // without the variable: the profile's movie_restart
    setenv("DM_MOVIE_RESTART", "1", 1); assert(movie_vt_restart()); setenv("DM_MOVIE_RESTART", "0", 1); assert(!movie_vt_restart()); unsetenv("DM_MOVIE_RESTART");
}
// Ocarina of Time's opening after a restart, as its player sees it (CV_PACE: one picture a game frame, 60 fps, packets sent until the decoder refuses one): a key frame, then
// `gap` temporal units the invalidated session cannot decode (the first fails with kVTInvalidSessionErr), then key frames. Returns the frame at which the key frame after the gap
// (picture `gap`) is first shown; *stills the pictures shown before it with a time inside the gap
static int av1_gap_play(int gap, int *stills) {
    _Alignas(16) static uint8_t da[0x400], pp[3][0x40], pm[3][64 * 64 * 4]; memset(da, 0, sizeof da);
    cv_pref pf = h_cv_pref(64, 64, 3, 0); uint64_t sz, al; assert(!h_cv_poolsize(&sz, &al, &pf, 1));
    for (int i = 0; i < 3; i++) assert(!h_cv_pool(pp[i], pm[i], sz, &pf, 1, 0));
    assert(!h_cv_av1tm(da, NULL, 0, 0x10000, 64, 64, 1, 3, 2, 2)); vt_av1 = cv_of(da)->av1;
    uint32_t idx = 0; cv_sync sy; uint16_t w, h, cw, ch; int64_t ts; bool eos;
    for (uint32_t i = 0; i < 3; i++) assert(!h_cv_av1reg(da, i, pp[i], 0));
    for (int i = 0; i < 3; i++) { assert(!h_cv_av1acq(&idx, &sy, da)); h_cv_av1rel(da, idx, sy); }
    int n = gap + 120, sent = 0, have = 0, at = -1; *stills = 0;
    for (int f = 1; f < 4 * n && at < 0; f++) {
        test_guest += 16666667;
        for (int k = 0; k < 8 && sent < n; k++) {
            int key = sent == 0 || sent >= gap; uint64_t id;
            if (sent == 1) { vt_fail = 1; movie_vt_clear(&cv_of(da)->av1->history); }   // the fallback: no replay history
            Result x = h_cv_av1submit(&id, da, key ? av1 : av1_inter, key ? sizeof av1 : sizeof av1_inter, PACE_ITV(sent), sent == n - 1);
            if (x == CV_BUSY) break;
            assert(!x); sent++;
        }
        if (!have) { assert(!h_cv_av1acq(&idx, &sy, da)); have = 1; }
        if (!h_gs_trywait(&sy)) continue;
        assert(!h_cv_av1props(&w, &h, &cw, &ch, &ts, &eos, da, idx) && w == 64);
        if (ts >= PACE_ITV(gap)) at = f; else *stills += ts > 0;
        h_cv_av1rel(da, idx, sy); have = 0;
    }
    assert(!h_cv_av1fin(da)); vt_av1 = NULL;
    for (int i = 0; i < 3; i++) h_cv_poolfin(pp[i]);
    return at;
}
static void vt_restart_av1(void) {
    // Key frames: a sequence header and a key frame; a sequence header beside an inter frame is none
    uint8_t seq_inter[32]; memcpy(seq_inter, av1, 15); memcpy(seq_inter + 15, av1_inter + 2, 4);
    assert(av1_key(av1, sizeof av1) && !av1_key(av1_inter, sizeof av1_inter) && !av1_key(seq_inter, 19) && !av1_key(av1, 2));
    if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) { puts("AV1 session restart: skipped, this Mac has no hardware AV1 decoder"); return; }
    setenv("DM_MOVIE_RESTART", "1", 1); setenv("DM_AV1_DAV1D", "0", 1);
    mav1 *a = mav1_new(NULL); vt_av1 = a; mav1_picture pic; int r, calls;
    assert(mav1_decode(a, av1, sizeof av1, &pic) == 1 && red_y(pic.y, pic.ystride, 64, 64));
    // Units before the key frame show the last picture again (STILL: the red frame), for their own times
    #define STILL (r == 1 && red_y(pic.y, pic.ystride, 64, 64))
    movie_vt_clear(&a->history); vt_fail = 1; LOGGED(r = mav1_decode(a, av1_inter, sizeof av1_inter, &pic));
    assert(STILL && !a->vs && a->restart && a->restarts == 1 && !a->soft);
    assert(strstr(g_err, "[movie] AV1: VideoToolbox's session was invalidated") && strstr(g_err, "at the next key frame") && !strstr(g_err, "[RED]"));
    calls = vt_calls; LOGGED(r = mav1_decode(a, av1_inter, sizeof av1_inter, &pic)); assert(STILL && vt_calls == calls && !g_err[0]);
    LOGGED(r = mav1_decode(a, seq_inter, 19, &pic)); assert(STILL && vt_calls == calls && !a->vs && a->restart && !g_err[0]);   // a sequence header alone does not start it
    assert(mav1_decode(a, av1, sizeof av1, &pic) == 1 && a->vs && !a->restart && red_y(pic.y, pic.ystride, 64, 64));
    vt_fail = 1; LOGGED(r = mav1_decode(a, av1, sizeof av1, &pic));   // found at a key frame: replayed, a new session decodes it, no restart
    assert(r == 1 && a->vs && !a->restart && a->restarts == 1 && !strstr(g_err, "invalidated") && !strstr(g_err, "[RED]") && red_y(pic.y, pic.ystride, 64, 64));
    movie_vt_clear(&a->history); vt_fail = 2; LOGGED(r = mav1_decode(a, av1_inter, sizeof av1_inter, &pic));   // the error in the callback
    assert(STILL && !a->vs && a->restart && a->restarts == 2 && !strstr(g_err, "[RED]"));
    // iOS refuses the new session (the app still inactive, kVTVideoDecoderNotAvailableNowErr): still waiting for a key frame on VideoToolbox, not dav1d for the rest of the movie
    vt_create_fail = kVTVideoDecoderNotAvailableNowErr; calls = vt_creates; LOGGED(r = mav1_decode(a, av1, sizeof av1, &pic));
    assert(STILL && vt_creates == calls + 1 && !a->vs && a->restart && !a->soft && strstr(g_err, "not available yet") && !strstr(g_err, "[RED]"));
    calls = vt_calls; LOGGED(r = mav1_decode(a, av1_inter, sizeof av1_inter, &pic)); assert(STILL && vt_calls == calls && !a->vs && a->restart && !g_err[0]);
    assert(mav1_decode(a, av1, sizeof av1, &pic) == 1 && a->vs && !a->restart && !a->soft && red_y(pic.y, pic.ystride, 64, 64));
    // Found at a key frame, and the replay's new session refused while the app is active: the restart at this key frame, whose own new session decodes it
    vt_fail = 1; vt_create_fail = kVTVideoDecoderNotAvailableNowErr; LOGGED(r = mav1_decode(a, av1, sizeof av1, &pic));
    assert(r == 1 && a->vs && !a->restart && !a->soft && a->restarts == 3 && strstr(g_err, "at this key frame") && !strstr(g_err, "[RED]") && red_y(pic.y, pic.ystride, 64, 64));
    assert(mav1_decode(a, av1, sizeof av1, &pic) == 1 && a->vs && !a->restart && !a->soft);
    #undef STILL
    mav1_reset(a); assert(!a->restart && !a->last);   // a new stream (Stop / Flush) starts as before, with no picture to show again
    mav1_free(a);
    // Through nn::codec (hle_codec_video.c), as Ocarina of Time's opening: the last picture again for each unit until the key frame, each held for a buffer, and no red line
    _Alignas(16) static uint8_t da[0x400]; memset(da, 0, sizeof da); uint64_t id;
    assert(!h_cv_av1tm(da, NULL, 0, 0x10000, 64, 64, 1, 3, 2, 2) && cv_of(da)); vt_av1 = cv_of(da)->av1;
    assert(!h_cv_av1submit(&id, da, av1, sizeof av1, 0, false) && cv_of(da)->nheld == 1);
    movie_vt_clear(&cv_of(da)->av1->history); vt_fail = 1; LOGGED(assert(!h_cv_av1submit(&id, da, av1_inter, sizeof av1_inter, 16666667, false))); assert(cv_of(da)->nheld == 2 && cv_of(da)->held_ts[1] == 16666667 && !strstr(g_err, "[RED]"));
    assert(!h_cv_av1submit(&id, da, av1_inter, sizeof av1_inter, 33333333, false) && cv_of(da)->nheld == 3 && cv_of(da)->held_ts[2] == 33333333);
    assert(!h_cv_av1submit(&id, da, av1, sizeof av1, 50000000, false) && cv_of(da)->nheld == 4 && cv_of(da)->held_ts[3] == 50000000);
    assert(!h_cv_av1fin(da)); vt_av1 = NULL;
    // The gap at real speed: the units before the key frame repeat the last picture at their own times, so the player's clock runs through them and the key frame comes on time
    // (before, they gave no picture: sent at once, the clock stopped while the buffers waited, and the key frame 1 s on was shown at frame 8, the movie 1 s ahead of the game's sound)
    int stills, at; LOGGED(at = av1_gap_play(60, &stills));
    printf("  restart gap of 1 s through nn::codec: the key frame after it shown at frame %d, %d still pictures before it\n", at, stills);
    assert(at >= 60 && at <= 66 && stills >= 50 && !strstr(g_err, "[RED]"));
    // Off: as before
    setenv("DM_MOVIE_RESTART", "0", 1);
    a = mav1_new(NULL); vt_av1 = a;
    assert(mav1_decode(a, av1, sizeof av1, &pic) == 1);
    movie_vt_clear(&a->history); vt_fail = 1; LOGGED(r = mav1_decode(a, av1_inter, sizeof av1_inter, &pic));
    assert(r == -1 && a->vs && !a->restart && !a->restarts && !a->last && strstr(g_err, "[RED] movie: AV1 decode submission failed (-12903"));
    mav1_free(a); vt_av1 = NULL;
    // A replay whose new session VideoToolbox refuses: one red line, with that refusal (the iOS build without dav1d too, where av1_open only keeps the reason for no_decoder)
    a = mav1_new(NULL); vt_av1 = a;
    assert(mav1_decode(a, av1, sizeof av1, &pic) == 1 && a->history.key);
    vt_fail = 1; vt_create_fail = kVTVideoDecoderMalfunctionErr; LOGGED(r = mav1_decode(a, av1_inter, sizeof av1_inter, &pic));
    assert(r == -1 && !a->soft && reds() == 1 && strstr(g_err, "[RED] movie: VideoToolbox cannot create an AV1 session (-12911)"));
    mav1_free(a); vt_av1 = NULL;
    unsetenv("DM_MOVIE_RESTART"); unsetenv("DM_AV1_DAV1D");
}

// Real VideoToolbox sessions invalidated between packets, as can happen while
// iOS takes the app out of focus. The decoder must still return every picture.
static void vt_session_lifecycle(void) {
    mavc *c = mavc_new(NULL); uint8_t nv12[64 * 64 * 3 / 2]; int64_t pts;
    int avc_pictures = 0, av1_pictures = 3;
    for (int i = 0; i < 3; i++) {
        if (i == 1) { assert(c->vs); VTDecompressionSessionInvalidate(c->vs); }
        mavc_decode(c, h264, sizeof h264, i * 1000);
        if (i == 0) {
            // End-of-sequence (NAL 10) and end-of-stream (NAL 11) packets carry no picture; VideoToolbox returns -12909 if submitted.
            static const uint8_t eoseq[] = {0, 0, 0, 1, 10}, eostr[] = {0, 0, 0, 1, 11};
            assert(!mavc_decode(c, eoseq, sizeof eoseq, i * 1000) && !mavc_decode(c, eostr, sizeof eostr, i * 1000) && !c->red);
        }
        while (mavc_take(c, 1, nv12, 64, 64, &pts)) avc_pictures++;
    }
    mavc_free(c);
    if (VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) {
        mav1 *a = mav1_new(NULL); mav1_picture pic; av1_pictures = 0;
        for (int i = 0; i < 3; i++) {
            if (i == 1) { assert(a->vs && !a->soft); VTDecompressionSessionInvalidate(a->vs); }
            if (mav1_decode(a, av1, sizeof av1, &pic) == 1) av1_pictures++;
        }
        mav1_free(a);
    } else puts("VideoToolbox lifecycle: hardware AV1 unavailable; AV1 case skipped");
    printf("invalidated VideoToolbox sessions: H.264 %d/3 pictures, AV1 %d/3 pictures\n", avc_pictures, av1_pictures);
    fflush(stdout);
    assert(avc_pictures == 3 && av1_pictures == 3);
}
static uint64_t vt_hash(const uint8_t *p, size_t stride, int width, int height) {
    uint64_t hash = 0;
    for (int y = 0; y < height; y++) for (int x = 0; x < width; x++) hash = hash * 31 + p[(size_t)y * stride + x];
    return hash;
}
static void vt_reference_recovery(void) {
    uint64_t expected_avc[36], expected_av1[36];
    for (int loss = -1; loss < 14; loss++) {
        mavc *c = mavc_new(NULL); uint8_t nv12[64 * 64 * 3 / 2]; int64_t pts; int got = 0;
        // Three loops without Flush, with PTS restarting at zero. Reordering
        // can leave pictures from the preceding loop queued at an invalidation.
        for (int loop = 0; loop < 3; loop++) {
            for (int i = 0; i < 12; i++) {
                if ((loss < 12 ? loss : 7) == i && c->vs) {
                    atomic_store(&vt_initial_failed, 0); atomic_store(&vt_double_loss, loss < 12 ? 0 : loss - 11);
                    VTDecompressionSessionInvalidate(c->vs);
                }
                assert(!mavc_decode(c, vt_avc_data + vt_avc_packets[i].offset, (int)vt_avc_packets[i].size, vt_avc_packets[i].pts * 33333));
                while (mavc_take(c, 0, nv12, 64, 64, &pts)) {
                    assert(got < 36 && pts == (got % 12) * 33333);
                    uint64_t hash = vt_hash(nv12, 64, 64, 96);
                    if (loss < 0) expected_avc[got] = hash; else assert(expected_avc[got] == hash);
                    got++;
                }
            }
        }
        while (mavc_take(c, 1, nv12, 64, 64, &pts)) {
            assert(got < 36 && pts == (got % 12) * 33333);
            uint64_t hash = vt_hash(nv12, 64, 64, 96);
            if (loss < 0) expected_avc[got] = hash; else assert(expected_avc[got] == hash);
            got++;
        }
        assert(got == 36); mavc_drop(c); assert(!c->history.count); mavc_free(c);
        if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) continue;
        mav1 *a = mav1_new(NULL); mav1_picture pic; got = 0;
        for (int loop = 0; loop < 3; loop++) for (int i = 0; i < 12; i++) {
            if ((loss < 12 ? loss : 7) == i && a->vs) {
                atomic_store(&vt_initial_failed, 0); atomic_store(&vt_double_loss, loss < 12 ? 0 : loss - 11);
                VTDecompressionSessionInvalidate(a->vs);
            }
            assert(mav1_decode(a, vt_av1_data + vt_av1_packets[i].offset, vt_av1_packets[i].size, &pic) == 1);   // NX 18's AV1 pictures carry no time: one a unit, in order
            uint64_t hash = vt_hash(pic.y, pic.ystride, pic.w, pic.h) ^ vt_hash(pic.uv, pic.uvstride, pic.w, pic.h / 2);
            if (loss < 0) expected_av1[got] = hash; else assert(expected_av1[got] == hash);
            got++;
        }
        assert(got == 36 && !a->soft); mav1_reset(a); assert(!a->history.count); mav1_free(a);
    }
    puts("VideoToolbox reference recovery: all 36 original pictures and timestamps across three loops, loss at each packet and again during replay/resubmission");
}
static void vt_avc_mmco_zero_pts(void) {
    uint64_t expected[12];
    for (int zero_pts = 0; zero_pts < 2; zero_pts++) {
        mavc *c = mavc_new(NULL); uint8_t nv12[64 * 64 * 3 / 2]; int64_t pts; int got = 0, prev_y = -1;
        for (int i = 0; i < 12; i++) {
            int64_t in_pts = zero_pts ? 0 : (int64_t)vt_avc_mmco_packets[i].pts * 33333;
            assert(!mavc_decode(c, vt_avc_mmco_data + vt_avc_mmco_packets[i].offset, (int)vt_avc_mmco_packets[i].size, in_pts));
            assert(c->ordered && c->dpb_tracked);
            while (mavc_take(c, 0, nv12, 64, 64, &pts)) {
                assert(got < 12 && pts == (zero_pts ? 0 : (int64_t)got * 33333));
                assert((int)nv12[0] > prev_y); prev_y = nv12[0];
                uint64_t hash = vt_hash(nv12, 64, 64, 96);
                if (!zero_pts) expected[got] = hash; else assert(expected[got] == hash);
                got++;
            }
        }
        while (mavc_take(c, 1, nv12, 64, 64, &pts)) {
            assert(got < 12 && pts == (zero_pts ? 0 : (int64_t)got * 33333));
            assert((int)nv12[0] > prev_y); prev_y = nv12[0];
            uint64_t hash = vt_hash(nv12, 64, 64, 96);
            if (!zero_pts) expected[got] = hash; else assert(expected[got] == hash);
            got++;
        }
        assert(got == 12); mavc_free(c);
    }
    puts("VideoToolbox H.264 b-pyramid strict (MMCO 1) with zero PTS: all 12 pictures in presentation order");
}
static void vt_av1_random_access(void) {
    mav1 a = {0}; size_t n = 0; const uint8_t *seq = find_seq(av1, sizeof av1, &n);
    assert(seq && n <= sizeof a.seq); memcpy(a.seq, seq, n); a.nseq = n;
    const uint8_t shown[] = {0x32, 1, 0x10}, hidden[] = {0x32, 1, 0}, inter[] = {0x32, 1, 0x30}, existing[] = {0x32, 1, 0x80};
    assert(av1_shown_key(&a, shown, sizeof shown));
    assert(!av1_shown_key(&a, hidden, sizeof hidden));   // a hidden key frame may refresh only selected reference slots
    assert(!av1_shown_key(&a, inter, sizeof inter) && !av1_shown_key(&a, existing, sizeof existing));
    assert(!av1_shown_key(&a, seq, n));   // a sequence header alone is no picture
    a.seq[2] |= 8;   // reduced_still_picture_header implies a shown key frame
    assert(av1_shown_key(&a, hidden, sizeof hidden));
}
// NX 18 decodes an nn::codec packet inside its submission (no worker thread), so a submission whose replay waits for the app to become active waits on the submitting thread,
// holding the decoder's lock; Flush / Stop (cv_dec_reset) and Finalize cancel the wait before they take the lock
typedef struct { uint8_t *dec; const uint8_t *p; size_t n; int64_t ts; Result r; } vt_sub;
static void *vt_submit_thread(void *arg) { vt_sub *s = arg; uint64_t id; s->r = cv_dec_submit(&id, s->dec, s->p, s->n, s->ts, false); return NULL; }
static void vt_worker_lifecycle(void) {
    for (int codec = CV_H264; codec <= CV_AV1; codec++) {
        if (codec == CV_AV1 && !VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) continue;
        for (int action = 0; action < 4; action++) {
            _Alignas(16) uint8_t dec[0x400] = {0}; uint64_t id;
            const uint8_t *packet = codec == CV_H264 ? h264 : av1;
            size_t size = codec == CV_H264 ? sizeof h264 : sizeof av1;
            assert(!cv_dec_init(dec, codec, 64, 64, 1, 3, NULL, 0));
            cv_dec *d = cv_of(dec); vt_callback_avc = d->avc; vt_callback_av1 = d->av1;
            assert(!cv_dec_submit(&id, dec, packet, size, 1000, false));
            assert(d->nheld == 1 && d->held_ts[0] == 1000);
            atomic_store(&vt_callback_error, 1);
            atomic_store(&vt_refused, 0); atomic_store(&vt_refuse_create, 1);
            vt_sub sub = {dec, packet, size, 2000, -1}; pthread_t th;
            assert(!pthread_create(&th, NULL, vt_submit_thread, &sub));
            alarm(5);   // a lifecycle cancellation deadlock is a test failure
            while (!atomic_load(&vt_refused)) usleep(200);
            usleep(2000); assert(sub.r == -1);   // still waiting for the app to become active
            if (action == 3) { assert(!cv_dec_fin(dec)); pthread_join(th, NULL); assert(!sub.r); }   // Finalize must finish while still inactive
            else {
                if (action) {   // Flush or Stop cancels the interrupted packet, then a new stream can start
                    assert(!cv_dec_reset(dec)); pthread_join(th, NULL); assert(!sub.r && !d->nheld);
                    dm_movie_active(1);
                    assert(!cv_dec_submit(&id, dec, packet, size, 3000, false));
                } else { dm_movie_active(1); pthread_join(th, NULL); assert(!sub.r); }
                assert(d->nheld == (action ? 1 : 2));
                assert(d->held_ts[action ? 0 : 1] == (action ? 3000 : 2000));
                assert(!cv_dec_fin(dec));
            }
            dm_movie_active(1); alarm(0);
            vt_callback_avc = NULL; vt_callback_av1 = NULL;
        }
    }
    puts("VideoToolbox submissions: callback invalidation, inactive session refusal, resume, Flush, Stop and Finalize");
}
// VP9 through nn::codec on VideoToolbox and on libvpx (hle_movie_vp9.c, DM_VP9_LIBVPX=1): the same NV12 pictures, times and end of stream, read back as a player does
// (movie_vp9_data.h's 96x64 stream: superframes, a second key frame). Pacing off, so every picture is handed out. → pictures read
#define VP9_NV12 (96 * 64 * 3 / 2)
static int vp9_codec_play(int libvpx, uint8_t (*out)[VP9_NV12], int64_t *times, int *eos_at) {
    if (libvpx) setenv("DM_VP9_LIBVPX", "1", 1); else unsetenv("DM_VP9_LIBVPX");
    setenv("DM_CODEC_PACE", "0", 1);
    _Alignas(16) static uint8_t pd[0x400], pp[2][0x40], pm[2][96 * 64 * 4]; memset(pd, 0, sizeof pd);
    cv_pref pf = h_cv_pref(96, 64, 3, 0); uint64_t sz, al; assert(!h_cv_poolsize(&sz, &al, &pf, 1));
    for (int i = 0; i < 2; i++) assert(!h_cv_pool(pp[i], pm[i], sz, &pf, 1, 0));
    assert(!h_cv_vp9init2(pd, 0x10000, 96, 64, 1, 1, 3, NULL, 0));
    uint32_t idx = 0; cv_sync sy; uint16_t w, h, cw, ch; int64_t ts; bool eos; int have = 0, got = 0; *eos_at = -1;
    for (uint32_t i = 0; i < 2; i++) assert(!h_cv_vp9reg(pd, i, pp[i], 0));
    for (int i = 0; i < 2; i++) { assert(!h_cv_vp9acq(&idx, &sy, pd)); h_cv_vp9rel(pd, idx, sy); }
    int n = (int)(sizeof vp9_main_len / sizeof vp9_main_len[0]); size_t off = 0;
    for (int i = 0; i < n; i++) {
        uint64_t id; assert(!h_cv_vp9submit(&id, pd, vp9_main + off, vp9_main_len[i], (int64_t)i * 33333333, i == n - 1)); off += vp9_main_len[i];
        for (;;) {
            if (!have) { if (h_cv_vp9acq(&idx, &sy, pd)) break; have = 1; }
            if (!h_gs_trywait(&sy)) break;
            assert(!h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, pd, idx) && w == 96 && h == 64 && got < 40);
            uint8_t *nv = out[got];
            assert(!h_cv_nv12(pp[idx], 0, 0, 0, 96, 64, nv, 96, 96 * 64, nv + 96 * 64, 96, 96 * 32));
            times[got] = ts; if (eos) *eos_at = got;
            got++; h_cv_vp9rel(pd, idx, sy); have = 0;
        }
    }
    assert(!h_cv_vp9fin(pd));
    for (int i = 0; i < 2; i++) h_cv_poolfin(pp[i]);
    unsetenv("DM_CODEC_PACE"); unsetenv("DM_VP9_LIBVPX");
    return got;
}
static void vt_vp9_codec(void) {
    static uint8_t a[40][VP9_NV12], b[40][VP9_NV12]; int64_t ta[40], tb[40]; int ea, eb;
    int na = vp9_codec_play(1, a, ta, &ea), nb = vp9_codec_play(0, b, tb, &eb);
    assert(na == 36 && nb == na && ea == na - 1 && eb == ea && !memcmp(ta, tb, sizeof ta[0] * (size_t)na) && !memcmp(a, b, sizeof a[0] * (size_t)na));
    printf("VP9 through nn::codec: %d pictures to the end of stream, %s and libvpx the same\n", na, mvpx_vp9_hardware() ? "VideoToolbox" : "libvpx (no hardware VP9 decoder)");
}
#ifdef DM_NO_DAV1D
// The iOS build, without dav1d (t_codec_video_nodav1d is built with DM_NO_DAV1D and without libdav1d.a, as the iOS app): a device without the hardware decoder, or a stream
// VideoToolbox refuses, gives one red line naming the stream and no picture for any unit, and through nn::codec the end of the stream still comes, so the movie ends and the
// game goes on; DM_AV1_DAV1D=1 says dav1d is not in this build and VideoToolbox decodes
static void av1_without_dav1d(void) {
    mav1_picture pic; int r; mav1 *a;
    vt_no_hw = 1;   // no hardware decoder
    a = mav1_new(NULL); assert(a->soft && strstr(mav1_backend(a), "no decoder"));
    LOGGED(r = mav1_decode(a, av1, sizeof av1, &pic));
    assert(r == -1 && reds() == 1 && strstr(g_err, "[RED] movie: no decoder for the 64x64 AV1 stream (profile 0, level ") && strstr(g_err, "this device has no hardware AV1 decoder, and this build has no dav1d"));
    LOGGED(r = mav1_decode(a, av1_inter, sizeof av1_inter, &pic)); assert(r == -1 && !g_err[0]);   // one line for the stream
    LOGGED(r = mav1_decode(a, av1, sizeof av1, &pic)); assert(r == -1 && !g_err[0]);
    mav1_reset(a); LOGGED(r = mav1_decode(a, av1, sizeof av1, &pic)); assert(r == -1 && reds() == 1);   // a new stream: its own line
    mav1_free(a);
    {   // through nn::codec: no pictures, and the end of the stream as a buffer of its own
        _Alignas(16) static uint8_t da[0x400], pp[3][0x40], pm[3][64 * 64 * 4];
        cv_pref pf = h_cv_pref(64, 64, 3, 0); uint64_t sz, al, id; assert(!h_cv_poolsize(&sz, &al, &pf, 1));
        for (int i = 0; i < 3; i++) assert(!h_cv_pool(pp[i], pm[i], sz, &pf, 1, 0));
        LOGGED(assert(!h_cv_av1tm(da, NULL, 0, 0x10000, 64, 64, 1, 3, 2, 2))); assert(strstr(g_err, "(no decoder: no AV1 hardware, and no dav1d in this build on the host)"));
        uint32_t idx = 0; cv_sync sy; uint16_t w, h, cw, ch; int64_t ts; bool eos;
        for (uint32_t i = 0; i < 3; i++) assert(!h_cv_av1reg(da, i, pp[i], 0));
        for (int i = 0; i < 3; i++) { assert(!h_cv_av1acq(&idx, &sy, da)); h_cv_av1rel(da, idx, sy); }
        LOGGED(assert(!h_cv_av1submit(&id, da, av1, sizeof av1, 0, false))); assert(reds() == 1 && cv_of(da)->nheld == 0 && !cv_of(da)->eos_pending);
        LOGGED(assert(!h_cv_av1submit(&id, da, av1_inter, sizeof av1_inter, 16666667, false))); assert(!reds() && cv_of(da)->nheld == 0);
        LOGGED(assert(!h_cv_av1submit(&id, da, av1_inter, sizeof av1_inter, 33333333, true))); assert(!reds() && strstr(g_err, "end of stream after 0 pictures"));
        assert(!h_cv_av1acq(&idx, &sy, da) && h_gs_trywait(&sy));
        assert(!h_cv_av1props(&w, &h, &cw, &ch, &ts, &eos, da, idx) && eos && !w && !h);
        h_cv_av1rel(da, idx, sy);
        assert(!h_cv_av1fin(da));
        for (int i = 0; i < 3; i++) h_cv_poolfin(pp[i]);
    }
    vt_no_hw = 0;
    if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) { puts("AV1 without dav1d: VideoToolbox checks skipped, this Mac has no hardware AV1 decoder"); return; }
    setenv("DM_AV1_DAV1D", "1", 1);   // nothing to pick: VideoToolbox decodes, and one line says so
    LOGGED(a = mav1_new(NULL)); assert(!a->soft && !strcmp(mav1_backend(a), "VideoToolbox") && strstr(g_err, "DM_AV1_DAV1D=1 is ignored: dav1d is not in this build"));
    assert(mav1_decode(a, av1, sizeof av1, &pic) == 1 && red_y(pic.y, pic.ystride, 64, 64));
    mav1_free(a); unsetenv("DM_AV1_DAV1D");
    // A stream VideoToolbox refuses: one red line with what it said, then nothing; a new stream tries VideoToolbox again
    a = mav1_new(NULL); vt_create_fail = kVTVideoDecoderUnsupportedDataFormatErr;
    LOGGED(r = mav1_decode(a, av1, sizeof av1, &pic));
    assert(r == -1 && a->soft && reds() == 1 && strstr(g_err, "no decoder for the 64x64 AV1 stream") && strstr(g_err, "VideoToolbox cannot create an AV1 session (-12910), and this build has no dav1d"));
    LOGGED(r = mav1_decode(a, av1, sizeof av1, &pic)); assert(r == -1 && !g_err[0]);
    mav1_reset(a); assert(!a->soft && mav1_decode(a, av1, sizeof av1, &pic) == 1 && red_y(pic.y, pic.ystride, 64, 64));
    mav1_free(a);
    puts("AV1 without dav1d: no hardware decoder and a refused stream give one red line and no picture, the end of the stream still comes; DM_AV1_DAV1D=1 is ignored");
}
#endif
// Pure scalar references for bit-exact verification of NEON md_rgba_strided (BT.601 / BT.709 / BT.2020, studio & full range, I420 & NV12) and md_nv12_planes
static void ref_rgba_strided(const vpx_image_t *im, uint8_t *dst, int w, int h, size_t dst_stride) {
    if (!im || !dst || w <= 0 || h <= 0 || dst_stride < (size_t)w * 4 ||
        !im->planes[0] || !im->planes[1] || (im->fmt != VPX_IMG_FMT_NV12 && !im->planes[2])) return;
    int full = im->range == VPX_CR_FULL_RANGE;
    int b2020 = im->cs == VPX_CS_BT_2020;
    int b709 = !b2020 && (im->cs == VPX_CS_BT_709 || (im->cs == VPX_CS_UNKNOWN && h >= 720));
    double ky = full ? 1.0 : 255.0 / 219.0, kc = full ? 1.0 : 255.0 / 224.0;
    double rv = b2020 ? 1.4746 : b709 ? 1.5748 : 1.402;
    double gu = b2020 ? 0.1646 : b709 ? 0.1873 : 0.3441;
    double gv = b2020 ? 0.5714 : b709 ? 0.4681 : 0.7141;
    double bu = b2020 ? 1.8814 : b709 ? 1.8556 : 1.772;
    int Y = (int)(ky * 65536), RV = (int)(rv * kc * 65536), GU = (int)(gu * kc * 65536), GV = (int)(gv * kc * 65536), BU = (int)(bu * kc * 65536), y0 = full ? 0 : 16;
    int cw = im->d_w < (unsigned)w ? (int)im->d_w : w;
    int ch = im->d_h < (unsigned)h ? (int)im->d_h : h;
    if (cw < w || ch < h) {
        uint32_t blk = 0xff000000u;
        for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) memcpy(dst + (size_t)y * dst_stride + (size_t)x * 4, &blk, 4);
    }
    int nv12 = im->fmt == VPX_IMG_FMT_NV12;
    const uint8_t *pv_base = nv12 ? im->planes[1] + 1 : im->planes[2];
    int sv = nv12 ? im->stride[1] : im->stride[2];
    int cs = nv12 ? 2 : 1;
    for (int y = 0; y < ch; y++) {
        const uint8_t *py = im->planes[0] + (ptrdiff_t)y * im->stride[0];
        const uint8_t *pu = im->planes[1] + (ptrdiff_t)(y >> 1) * im->stride[1];
        const uint8_t *pv = pv_base + (ptrdiff_t)(y >> 1) * sv;
        uint8_t *o = dst + (size_t)y * dst_stride;
        for (int x = 0; x < cw; x++) {
            int l = (py[x] - y0) * Y, u = pu[(x >> 1) * cs] - 128, v = pv[(x >> 1) * cs] - 128;
            int r = (l + RV * v + 32768) >> 16, g = (l - GU * u - GV * v + 32768) >> 16, b = (l + BU * u + 32768) >> 16;
            o[4 * x] = (uint8_t)(r < 0 ? 0 : r > 255 ? 255 : r);
            o[4 * x + 1] = (uint8_t)(g < 0 ? 0 : g > 255 ? 255 : g);
            o[4 * x + 2] = (uint8_t)(b < 0 ? 0 : b > 255 ? 255 : b);
            o[4 * x + 3] = 255;
        }
    }
}
static void ref_nv12_planes(const vpx_image_t *im, uint8_t *ydst, size_t ystride, uint8_t *uvdst, size_t uvstride, int w, int h) {
    int cw = im->d_w < (unsigned)w ? (int)im->d_w : w, ch = im->d_h < (unsigned)h ? (int)im->d_h : h;
    int uvh = h / 2;
    if (cw < w || ch < h) {
        for (int y = 0; y < h; y++) memset(ydst + (size_t)y * ystride, 16, (size_t)w);
        for (int y = 0; y < uvh; y++) memset(uvdst + (size_t)y * uvstride, 128, (size_t)w);
    }
    for (int y = 0; y < ch; y++) memcpy(ydst + (size_t)y * ystride, im->planes[0] + (ptrdiff_t)y * im->stride[0], (size_t)cw);
    int cw2 = (cw + 1) / 2, ch2 = (ch + 1) / 2, uvr = ch2 < uvh ? ch2 : uvh;
    if (im->fmt == VPX_IMG_FMT_NV12) {
        size_t uvb = (size_t)cw2 * 2;
        if (uvb > (size_t)w) uvb = (size_t)w;
        if (im->stride[1] > 0 && uvb > (size_t)im->stride[1]) uvb = (size_t)im->stride[1];
        for (int y = 0; y < uvr; y++) memcpy(uvdst + (size_t)y * uvstride, im->planes[1] + (ptrdiff_t)y * im->stride[1], uvb);
        return;
    }
    for (int y = 0; y < uvr; y++) {
        const uint8_t *u = im->planes[1] + (ptrdiff_t)y * im->stride[1], *v = im->planes[2] + (ptrdiff_t)y * im->stride[2];
        uint8_t *o = uvdst + (size_t)y * uvstride;
        for (int x = 0; x < cw2 && 2 * x + 1 < w; x++) { o[2 * x] = u[x]; o[2 * x + 1] = v[x]; }
    }
}
static uint8_t test_lcg(uint32_t *st) { *st = *st * 1664525u + 1013904223u; return (uint8_t)(*st >> 24); }
static void test_neon_color_engine(void) {
    static const vpx_color_space_t spaces[] = {VPX_CS_BT_601, VPX_CS_BT_709, VPX_CS_BT_2020, VPX_CS_UNKNOWN};
    static const vpx_color_range_t ranges[] = {VPX_CR_STUDIO_RANGE, VPX_CR_FULL_RANGE};
    static const vpx_img_fmt_t fmts[] = {VPX_IMG_FMT_I420, VPX_IMG_FMT_NV12};
    static const int widths[] = {1, 7, 15, 16, 17, 31, 33, 64};
    static const int heights[] = {1, 6, 10};
    static const uint8_t corners[] = {0, 1, 15, 16, 127, 128, 235, 240, 254, 255};
    uint32_t rng = 0x51a11ce1u;
    int checked = 0;
    for (size_t si = 0; si < sizeof spaces / sizeof spaces[0]; si++) {
        for (size_t ri = 0; ri < sizeof ranges / sizeof ranges[0]; ri++) {
            for (size_t fi = 0; fi < sizeof fmts / sizeof fmts[0]; fi++) {
                for (size_t wi = 0; wi < sizeof widths / sizeof widths[0]; wi++) {
                    for (size_t hi = 0; hi < sizeof heights / sizeof heights[0]; hi++) {
                        int sw = widths[wi], sh = heights[hi];
                        int cw2 = (sw + 1) / 2, ch2 = (sh + 1) / 2;
                        int ystr = sw + 7, uvstr = fmts[fi] == VPX_IMG_FMT_NV12 ? cw2 * 2 + 6 : cw2 + 5;
                        uint8_t *py = malloc((size_t)ystr * (size_t)sh);
                        uint8_t *pu = malloc((size_t)uvstr * (size_t)ch2);
                        uint8_t *pv = fmts[fi] == VPX_IMG_FMT_I420 ? malloc((size_t)uvstr * (size_t)ch2) : NULL;
                        assert(py && pu && (fmts[fi] == VPX_IMG_FMT_NV12 || pv));
                        for (int y = 0; y < sh; y++) for (int x = 0; x < ystr; x++)
                            py[(size_t)y * (size_t)ystr + (size_t)x] = (y == 0 && x < (int)sizeof corners) ? corners[x] : test_lcg(&rng);
                        for (int y = 0; y < ch2; y++) for (int x = 0; x < uvstr; x++) {
                            pu[(size_t)y * (size_t)uvstr + (size_t)x] = (y == 0 && x < (int)sizeof corners) ? corners[x] : test_lcg(&rng);
                            if (pv) pv[(size_t)y * (size_t)uvstr + (size_t)x] = (y == 0 && x < (int)sizeof corners) ? corners[(x + 3) % (int)sizeof corners] : test_lcg(&rng);
                        }
                        vpx_image_t im = {0};
                        im.fmt = fmts[fi]; im.cs = spaces[si]; im.range = ranges[ri];
                        im.w = im.d_w = (unsigned)sw; im.h = im.d_h = (unsigned)sh;
                        im.planes[0] = py; im.stride[0] = ystr;
                        im.planes[1] = pu; im.stride[1] = uvstr;
                        // Explicitly keep planes[2] == NULL for NV12 to verify it is not required
                        im.planes[2] = pv; im.stride[2] = pv ? uvstr : 0;
                        // Exact match (tight and padded stride), plus crop and pad destinations
                        int dws[3] = {sw, sw > 3 ? sw - 3 : 1, sw + 9};
                        int dhs[3] = {sh, sh > 2 ? sh - 2 : 1, sh + 4};
                        for (int k = 0; k < 3; k++) {
                            int dw = dws[k], dh = dhs[k];
                            for (int pad = 0; pad < 2; pad++) {
                                size_t dstr = pad ? (((size_t)dw * 4 + 63u) & ~63u) + 16u : (size_t)dw * 4;
                                uint8_t *got = malloc(dstr * (size_t)dh), *ref = malloc(dstr * (size_t)dh);
                                assert(got && ref);
                                memset(got, 0xa5, dstr * (size_t)dh);
                                memset(ref, 0xa5, dstr * (size_t)dh);
                                md_rgba_strided(&im, got, dw, dh, dstr);
                                ref_rgba_strided(&im, ref, dw, dh, dstr);
                                assert(!memcmp(got, ref, dstr * (size_t)dh));
                                free(got); free(ref);
                                checked++;
                            }
                            if (si == 0 && ri == 0) {
                                size_t dys = (size_t)dw + 13, duvs = (size_t)dw + 19;
                                int duvh = dh / 2;
                                uint8_t *gy = malloc(dys * (size_t)dh), *ry = malloc(dys * (size_t)dh);
                                uint8_t *guv = malloc(duvs * (size_t)(duvh ? duvh : 1)), *ruv = malloc(duvs * (size_t)(duvh ? duvh : 1));
                                assert(gy && ry && guv && ruv);
                                memset(gy, 0x5a, dys * (size_t)dh); memset(ry, 0x5a, dys * (size_t)dh);
                                memset(guv, 0x5a, duvs * (size_t)(duvh ? duvh : 1)); memset(ruv, 0x5a, duvs * (size_t)(duvh ? duvh : 1));
                                md_nv12_planes(&im, gy, dys, guv, duvs, dw, dh);
                                ref_nv12_planes(&im, ry, dys, ruv, duvs, dw, dh);
                                assert(!memcmp(gy, ry, dys * (size_t)dh));
                                assert(!memcmp(guv, ruv, duvs * (size_t)(duvh ? duvh : 1)));
                                free(gy); free(ry); free(guv); free(ruv);
                            }
                        }
                        free(py); free(pu); free(pv);
                    }
                }
            }
        }
    }
    // Contiguous NV12 single-memcpy fast path check
    {
        uint8_t src_y[32 * 16], src_uv[32 * 8], dst_y[32 * 16], dst_uv[32 * 8];
        for (size_t i = 0; i < sizeof src_y; i++) src_y[i] = (uint8_t)(i * 7 + 3);
        for (size_t i = 0; i < sizeof src_uv; i++) src_uv[i] = (uint8_t)(i * 11 + 5);
        vpx_image_t im = {0};
        im.fmt = VPX_IMG_FMT_NV12; im.w = im.d_w = 32; im.h = im.d_h = 16;
        im.planes[0] = src_y; im.stride[0] = 32;
        im.planes[1] = src_uv; im.stride[1] = 32;
        md_nv12_planes(&im, dst_y, 32, dst_uv, 32, 32, 16);
        assert(!memcmp(src_y, dst_y, sizeof src_y) && !memcmp(src_uv, dst_uv, sizeof src_uv));
    }
    // Verify BT.2020 matrix is distinct from BT.601 and BT.709, and VPX_CS_UNKNOWN switches to BT.709 at h >= 720
    {
        uint8_t py[16 * 720], puv[16 * 360], out601[16 * 4], out709[16 * 4], out2020[16 * 4];
        memset(py, 128, sizeof py);
        for (size_t i = 0; i < sizeof puv; i += 2) { puv[i] = 40; puv[i + 1] = 220; }
        vpx_image_t im = {0};
        im.fmt = VPX_IMG_FMT_NV12; im.range = VPX_CR_STUDIO_RANGE;
        im.w = im.d_w = 16; im.h = im.d_h = 1;
        im.planes[0] = py; im.stride[0] = 16; im.planes[1] = puv; im.stride[1] = 16;
        im.cs = VPX_CS_BT_601; md_rgba(&im, out601, 16, 1);
        im.cs = VPX_CS_BT_709; md_rgba(&im, out709, 16, 1);
        im.cs = VPX_CS_BT_2020; md_rgba(&im, out2020, 16, 1);
        assert(memcmp(out2020, out601, sizeof out2020) != 0 && memcmp(out2020, out709, sizeof out2020) != 0);
        uint8_t *unk720 = malloc(16 * 720 * 4), *exp709 = malloc(16 * 720 * 4);
        assert(unk720 && exp709);
        im.h = im.d_h = 720; im.cs = VPX_CS_UNKNOWN; md_rgba(&im, unk720, 16, 720);
        im.cs = VPX_CS_BT_709; md_rgba(&im, exp709, 16, 720);
        assert(!memcmp(unk720, exp709, 16 * 720 * 4));
        free(unk720); free(exp709);
    }
    printf("NEON color engine: %d bit-exact RGBA cases (BT.601/709/2020, studio/full, I420/NV12, crop/pad, strided) + md_nv12_planes passed\n", checked);
}
static void test_zerocopy_and_strided_pool(void) {
    unsetenv("DM_CODEC_PACE");
    uint64_t sz, al, id; uint32_t idx; cv_sync sy; uint16_t w, h, cw, ch; int64_t ts; bool eos;
    // 1. H.264 zero-copy fb_priv != NULL, strided separate-plane h_cv_nv12, and CV_PACE skipping of zero-copy frames
    {
        _Alignas(16) static uint8_t dh[0x400], ph[0x40], mh[64 * 64 * 4];
        memset(dh, 0, sizeof dh);
        cv_pref p64 = h_cv_pref(64, 64, 3, 0);
        assert(!h_cv_poolsize(&sz, &al, &p64, 1) && !h_cv_pool(ph, mh, sz, &p64, 1, 0));
        assert(!h_cv_h264init2(dh, 0x10000, 64, 64, 1, 1, 3, NULL, 0));
        assert(!h_cv_h264reg(dh, 0, ph, 0) && !h_cv_h264acq(&idx, &sy, dh));
        h_cv_h264rel(dh, 0, sy); assert(!h_cv_h264acq(&idx, &sy, dh));
        assert(!h_cv_h264submit(&id, dh, h264, sizeof h264, 0, false) && h_gs_trywait(&sy));
        cv_pool *pp = pool_of(ph);
        assert(pp && pp->img[0] && pp->img[0]->fb_priv != NULL && pp->img[0]->fmt == VPX_IMG_FMT_NV12);
        // Separate-plane strided h_cv_nv12 readback (ystride = 128, uvstride = 128) leaves padding untouched
        static uint8_t tight[64 * 64 * 3 / 2], sy_buf[128 * 64], suv_buf[128 * 32], rgba[64 * 64 * 4];
        memset(sy_buf, 0x5a, sizeof sy_buf); memset(suv_buf, 0x5a, sizeof suv_buf);
        assert(!h_cv_nv12(ph, 0, 0, 0, 64, 64, tight, 64, 4096, tight + 4096, 64, 2048));
        assert(!h_cv_nv12(ph, 0, 0, 0, 64, 64, sy_buf, 128, sizeof sy_buf, suv_buf, 128, sizeof suv_buf));
        for (int r = 0; r < 64; r++) {
            assert(!memcmp(sy_buf + (size_t)r * 128, tight + (size_t)r * 64, 64));
            for (int c = 64; c < 128; c++) assert(sy_buf[(size_t)r * 128 + (size_t)c] == 0x5a);
        }
        for (int r = 0; r < 32; r++) {
            assert(!memcmp(suv_buf + (size_t)r * 128, tight + 4096 + (size_t)r * 64, 64));
            for (int c = 64; c < 128; c++) assert(suv_buf[(size_t)r * 128 + (size_t)c] == 0x5a);
        }
        assert(!h_cv_rgba(ph, 0, 0, 0, 64, 64, rgba, 64 * 4, sizeof rgba));
        for (int i = 0; i < 64 * 64 * 4; i += 4) assert(rgba[i] >= 245 && rgba[i + 1] <= 10 && rgba[i + 2] <= 10 && rgba[i + 3] == 255);
        // CV_PACE skipping on held zero-copy H.264 CVPixelBufferRef frames
        for (int k = 1; k <= 8; k++) assert(!h_cv_h264submit(&id, dh, h264, sizeof h264, PACE_ITV(k), false));
        assert(cv_of(dh)->nheld == 8 && cv_of(dh)->held[0]->fb_priv != NULL);
        test_guest += 16666667; h_cv_h264rel(dh, 0, sy); assert(!h_cv_h264acq(&idx, &sy, dh));
        test_guest += 100000000; h_cv_h264rel(dh, 0, sy); assert(!h_cv_h264acq(&idx, &sy, dh));
        assert(cv_of(dh)->mv_skip >= 4 && !h_cv_h264props(&w, &h, &cw, &ch, &ts, &eos, dh, 0) && ts >= PACE_ITV(5));
        assert(!h_cv_h264fin(dh)); h_cv_poolfin(ph);
    }
    // 2. VP9 zero-copy fb_priv != NULL when VideoToolbox HW VP9 is available (96x64 stream; 16x16 is below VideoToolbox HW min size), plus CV_PACE skipping
    if (mvpx_vp9_hardware()) {
        unsetenv("DM_VP9_LIBVPX");
        _Alignas(16) static uint8_t d9[0x400], p9[0x40], m9[96 * 64 * 4];
        memset(d9, 0, sizeof d9);
        cv_pref p96 = h_cv_pref(96, 64, 3, 0);
        assert(!h_cv_poolsize(&sz, &al, &p96, 1) && !h_cv_pool(p9, m9, sz, &p96, 1, 0));
        assert(!h_cv_vp9init2(d9, 0x10000, 96, 64, 1, 1, 3, NULL, 0));
        assert(!h_cv_vp9reg(d9, 0, p9, 0) && !h_cv_vp9acq(&idx, &sy, d9));
        h_cv_vp9rel(d9, 0, sy); assert(!h_cv_vp9acq(&idx, &sy, d9));
        assert(!h_cv_vp9submit(&id, d9, vp9_main, vp9_main_len[0], 0, false) && h_gs_trywait(&sy));
        assert(pool_of(p9)->img[0] && pool_of(p9)->img[0]->fb_priv != NULL && pool_of(p9)->img[0]->fmt == VPX_IMG_FMT_NV12);
        for (int k = 1; k <= 8; k++) assert(!h_cv_vp9submit(&id, d9, vp9_main, vp9_main_len[0], PACE_ITV(k), false));
        assert(cv_of(d9)->nheld == 8 && cv_of(d9)->held[0]->fb_priv != NULL);
        test_guest += 16666667; h_cv_vp9rel(d9, 0, sy); assert(!h_cv_vp9acq(&idx, &sy, d9));
        test_guest += 100000000; h_cv_vp9rel(d9, 0, sy); assert(!h_cv_vp9acq(&idx, &sy, d9));
        assert(cv_of(d9)->mv_skip >= 4);
        assert(!h_cv_vp9fin(d9)); h_cv_poolfin(p9);
    }
    // 3. AV1 zero-copy fb_priv != NULL on VideoToolbox HW (and owned NV12 on dav1d when built with dav1d)
    if (VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) {
        setenv("DM_AV1_DAV1D", "0", 1);
        _Alignas(16) static uint8_t da[0x400], pa[0x40], ma[64 * 64 * 4];
        memset(da, 0, sizeof da);
        cv_pref p64 = h_cv_pref(64, 64, 3, 0);
        assert(!h_cv_poolsize(&sz, &al, &p64, 1) && !h_cv_pool(pa, ma, sz, &p64, 1, 0));
        assert(!h_cv_av1tm(da, NULL, 0, 0x10000, 64, 64, 1, 3, 2, 2));
        assert(!h_cv_av1reg(da, 0, pa, 0) && !h_cv_av1acq(&idx, &sy, da));
        h_cv_av1rel(da, 0, sy); assert(!h_cv_av1acq(&idx, &sy, da));
        assert(!h_cv_av1submit(&id, da, av1, sizeof av1, 0, false) && h_gs_trywait(&sy));
        assert(pool_of(pa)->img[0] && pool_of(pa)->img[0]->fb_priv != NULL && pool_of(pa)->img[0]->fmt == VPX_IMG_FMT_NV12);
        static uint8_t rgba[64 * 64 * 4];
        assert(!h_cv_rgba(pa, 0, 0, 0, 64, 64, rgba, 64 * 4, sizeof rgba));
        for (int i = 0; i < 64 * 64 * 4; i += 4) assert(rgba[i] >= 245 && rgba[i + 1] <= 10 && rgba[i + 2] <= 10 && rgba[i + 3] == 255);
        for (int k = 1; k <= 8; k++) assert(!h_cv_av1submit(&id, da, av1, sizeof av1, PACE_ITV(k), false));
        test_guest += 16666667; h_cv_av1rel(da, 0, sy); assert(!h_cv_av1acq(&idx, &sy, da));
        test_guest += 100000000; h_cv_av1rel(da, 0, sy); assert(!h_cv_av1acq(&idx, &sy, da));
        assert(cv_of(da)->mv_skip >= 4);
        assert(!h_cv_av1fin(da)); h_cv_poolfin(pa);
        unsetenv("DM_AV1_DAV1D");
    }
#ifndef DM_NO_DAV1D
    {
        setenv("DM_AV1_DAV1D", "1", 1);
        _Alignas(16) static uint8_t da[0x400], pa[0x40], ma[64 * 64 * 4];
        memset(da, 0, sizeof da);
        cv_pref p64 = h_cv_pref(64, 64, 3, 0);
        assert(!h_cv_poolsize(&sz, &al, &p64, 1) && !h_cv_pool(pa, ma, sz, &p64, 1, 0));
        assert(!h_cv_av1tm(da, NULL, 0, 0x10000, 64, 64, 1, 3, 2, 2));
        assert(!h_cv_av1reg(da, 0, pa, 0) && !h_cv_av1acq(&idx, &sy, da));
        h_cv_av1rel(da, 0, sy); assert(!h_cv_av1acq(&idx, &sy, da));
        assert(!h_cv_av1submit(&id, da, av1, sizeof av1, 0, false) && h_gs_trywait(&sy));
        assert(pool_of(pa)->img[0] && pool_of(pa)->img[0]->fb_priv == NULL && pool_of(pa)->img[0]->fmt == VPX_IMG_FMT_NV12);
        static uint8_t rgba[64 * 64 * 4];
        assert(!h_cv_rgba(pa, 0, 0, 0, 64, 64, rgba, 64 * 4, sizeof rgba));
        for (int i = 0; i < 64 * 64 * 4; i += 4) assert(rgba[i] >= 245 && rgba[i + 1] <= 10 && rgba[i + 2] <= 10 && rgba[i + 3] == 255);
        assert(!h_cv_av1fin(da)); h_cv_poolfin(pa);
        unsetenv("DM_AV1_DAV1D");
    }
#endif
    // 4. Non-16-aligned strided pool_native_write (w = 18, h = 10, stride = 128) on both I420 and zero-copy CVPixelBufferRef NV12, plus separate-plane h_cv_nv12
    {
        cv_pref p18 = h_cv_pref22(18, 10, 2, 2);
        assert(native_stride(18) == 128);
        assert(!h_cv_poolsize(&sz, &al, &p18, 1) && al == CV_NATIVE_ALIGN);
        void *mem = NULL; assert(!posix_memalign(&mem, al, sz));
        uint8_t pt[0x40] = {0};
        assert(!h_cv_pool22(pt, mem, sz, &p18, 1));
        uint32_t ha = h_cv_native(pt, 0), nw = 0, nh = 0, ns = 0; uint8_t *nm = NULL; uint64_t nz = 0;
        assert(ha && dm_native_image(ha, &nm, &nz, &nw, &nh, &ns) && nw == 18 && nh == 10 && ns == 128);
        uint8_t exp[10 * 128];
        // Case A: I420 BT.2020 studio range
        vpx_image_t *i420 = vpx_img_alloc(NULL, VPX_IMG_FMT_I420, 18, 10, 1);
        assert(i420);
        i420->cs = VPX_CS_BT_2020; i420->range = VPX_CR_STUDIO_RANGE;
        for (int y = 0; y < 10; y++) for (int x = 0; x < 18; x++) i420->planes[0][(size_t)y * (size_t)i420->stride[0] + (size_t)x] = (uint8_t)(20 + y * 15 + x * 3);
        for (int y = 0; y < 5; y++) for (int x = 0; x < 9; x++) {
            i420->planes[1][(size_t)y * (size_t)i420->stride[1] + (size_t)x] = (uint8_t)(60 + y * 17 + x * 9);
            i420->planes[2][(size_t)y * (size_t)i420->stride[2] + (size_t)x] = (uint8_t)(210 - y * 13 - x * 7);
        }
        memset(nm, 0xa5, sizeof exp); memset(exp, 0xa5, sizeof exp);
        pool_native_write(pool_of(pt), 0, i420);
        ref_rgba_strided(i420, exp, 18, 10, 128);
        assert(!memcmp(nm, exp, sizeof exp));
        for (int y = 0; y < 10; y++) for (int c = 18 * 4; c < 128; c++) assert(nm[(size_t)y * 128 + (size_t)c] == 0xa5);
        vpx_img_free(i420);
        // Case B: Zero-copy CVPixelBufferRef NV12 (18x10, BT.709 studio range)
        CVPixelBufferRef pb = NULL;
        assert(!CVPixelBufferCreate(NULL, 18, 10, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL, &pb) && pb);
        assert(!CVPixelBufferLockBaseAddress(pb, 0));
        uint8_t *py = CVPixelBufferGetBaseAddressOfPlane(pb, 0), *puv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
        size_t pys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), puvs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
        for (int y = 0; y < 10; y++) for (int x = 0; x < 18; x++) py[(size_t)y * pys + (size_t)x] = (uint8_t)(30 + y * 14 + x * 4);
        for (int y = 0; y < 5; y++) for (int x = 0; x < 9; x++) {
            puv[(size_t)y * puvs + (size_t)(2 * x)] = (uint8_t)(50 + y * 19 + x * 7);
            puv[(size_t)y * puvs + (size_t)(2 * x + 1)] = (uint8_t)(200 - y * 11 - x * 5);
        }
        CVPixelBufferUnlockBaseAddress(pb, 0);
        vpx_image_t *zc = cv_img_from_pb(pb, VPX_CS_BT_709, VPX_CR_STUDIO_RANGE);
        CVPixelBufferRelease(pb);
        assert(zc && zc->fb_priv != NULL);
        memset(nm, 0xa5, sizeof exp); memset(exp, 0xa5, sizeof exp);
        pool_native_write(pool_of(pt), 0, zc);
        vpx_image_t view; assert(cv_img_map(zc, &view));
        ref_rgba_strided(&view, exp, 18, 10, 128);
        assert(!memcmp(nm, exp, sizeof exp));
        for (int y = 0; y < 10; y++) for (int c = 18 * 4; c < 128; c++) assert(nm[(size_t)y * 128 + (size_t)c] == 0xa5);
        // Separate-plane strided h_cv_nv12 readback directly from zero-copy CVPixelBufferRef
        pool_of(pt)->img[0] = zc;
        uint8_t gy[10 * 64], guv[5 * 64], ry[10 * 64], ruv[5 * 64];
        memset(gy, 0x5a, sizeof gy); memset(guv, 0x5a, sizeof guv);
        memset(ry, 0x5a, sizeof ry); memset(ruv, 0x5a, sizeof ruv);
        assert(!h_cv_nv12(pt, 0, 0, 0, 18, 10, gy, 64, sizeof gy, guv, 64, sizeof guv));
        ref_nv12_planes(&view, ry, 64, ruv, 64, 18, 10);
        cv_img_unmap(zc);
        assert(!memcmp(gy, ry, sizeof gy) && !memcmp(guv, ruv, sizeof guv));
        h_cv_poolfin(pt); free(mem);
    }
    puts("Zero-copy VideoToolbox NV12 pipeline, CV_PACE skip, strided pool_native_write (18x10, stride 128), and separate-plane h_cv_nv12: all passed");
}
int main(void) {
#ifdef DM_NO_DAV1D
    av1_without_dav1d();
#endif
    vt_vp9_codec();
    vt_session_lifecycle();
    vt_reference_recovery();
    vt_avc_mmco_zero_pts();
    vt_av1_random_access();
    vt_worker_lifecycle();
    _Alignas(16) static uint8_t dec[0x400], pool[3][0x40], spt[0x80], mem[16 * 16 * 4];
    uint64_t size, align, id; uint32_t idx; cv_sync sync; uint16_t w, h, cw, ch; int64_t ts; bool eos;

    // Pools: one picture each, NV12 (format 3, as Bananza asks)
    cv_pref pref = h_cv_pref(16, 16, 3, 0);
    assert(!h_cv_poolsize(&size, &align, &pref, 1) && size >= 16 * 16 * 4 && align == CV_NATIVE_ALIGN);
    for (int i = 0; i < 3; i++) assert(!h_cv_pool(pool[i], mem, size, &pref, 1, 0) && pool_of(pool[i]));

    // Decoder: the submission-ready event is bound in its type and signalled
    assert(!h_cv_vp9init2(dec, 0x10000, 16, 16, 1, 1, 3, NULL, 0));
    cv_dec *d = cv_of(dec); assert(d && d->vpx_ok);
    void *ev = NULL; assert(!h_cv_vp9event(&ev, dec) && ev == dec + CV_EVENT_OFF && g_ev[ev_slot(ev)].bound && ev_set(ev));

    // Registering queues a buffer for the decoder to fill, acquirable at once with an unsignalled sync handle; an empty queue answers 3604
    for (uint32_t i = 0; i < 2; i++) assert(!h_cv_vp9reg(dec, i, pool[i], 0));
    cv_sync reg_sy[2];
    for (uint32_t i = 0; i < 2; i++) { assert(!h_cv_vp9acq(&idx, &reg_sy[i], dec) && idx == i && reg_sy[i].magic == CV_SYNC && reg_sy[i].gen == 1 && !h_gs_trywait(&reg_sy[i])); }
    sync = reg_sy[0];
    assert(h_cv_vp9acq(&idx, &sync, dec) == CV_NONE);
    assert(h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, dec, 0) == CV_NONE);

    // NintendoSDK_movie (subsdk2) sequence: Register → Acquire → SetFence (RequestSyncPointEvent) → Start → Submit, with no intervening Release.
    // The initial sync handle must stay unsignalled across Start so OnSyncPointCallback does not read CV_NONE on an unfilled buffer and permanently drop it.
    assert(!h_spt_create(spt) && g_ev[ev_slot(spt)].bound);
    assert(!h_spt_request(spt, &reg_sy[0]) && !ev_set(spt) && SPT(spt)->armed);
    assert(!h_cv_vp9start(dec) && ev_set(ev) && !ev_set(spt) && SPT(spt)->armed);
    assert(!h_cv_vp9submit(&id, dec, vp9, sizeof vp9, 500, false) && id == 1);
    assert(ev_set(spt) && !SPT(spt)->armed && h_gs_trywait(&reg_sy[0]) && !h_gs_trywait(&reg_sy[1]));
    assert(!h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, dec, 0) && w == 16 && h == 16 && ts == 500 && !eos);
    // Drain the second registered buffer before testing Release → Acquire → Submit
    assert(!h_cv_vp9submit(&id, dec, vp9, sizeof vp9, 750, false) && id == 2 && h_gs_trywait(&reg_sy[1]));
    assert(!h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, dec, 1) && w == 16 && h == 16 && ts == 750 && !eos);

    // Released: acquirable again with a new handle that signals once a picture is in the buffer; the picture's properties and its NV12 / RGBA readback
    h_cv_vp9rel(dec, 0, reg_sy[0]);
    assert(!h_cv_vp9acq(&idx, &sync, dec) && idx == 0 && sync.gen == 2 && !h_gs_trywait(&sync));
    assert(h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, dec, 0) == CV_NONE);
    assert(!h_cv_vp9submit(&id, dec, vp9, sizeof vp9, 1000, false) && id == 3);
    assert(h_gs_trywait(&sync));
    assert(!h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, dec, 0) && w == 16 && h == 16 && cw == 16 && ch == 16 && ts == 1000 && !eos);
    uint32_t cs = 7; w = h = 0;   // SDK 19's form: the same properties, and colour space 0
    assert(!h_cv_vp9props19(&w, &h, &cw, &ch, &cs, &ts, &eos, dec, 0) && w == 16 && h == 16 && ts == 1000 && !eos && cs == 0);
    uint8_t nv12[16 * 16 * 3 / 2], rgba[16 * 16 * 4];
    assert(!h_cv_nv12(pool[0], 0, 0, 0, 16, 16, nv12, 16, 256, nv12 + 256, 16, 128));
    for (int i = 0; i < 256; i++) assert(abs(nv12[i] - 81) <= 3);
    for (int i = 256; i < 384; i += 2) { assert(abs(nv12[i] - 90) <= 3); assert(abs(nv12[i + 1] - 240) <= 3); }
    uint8_t y[256], uv[128];   // separate planes
    assert(!h_cv_nv12(pool[0], 0, 0, 0, 16, 16, y, 16, 256, uv, 16, 128) && !memcmp(y, nv12, 256) && !memcmp(uv, nv12 + 256, 128));
    assert(!h_cv_rgba(pool[0], 0, 0, 0, 16, 16, rgba, 64, sizeof rgba));
    for (int i = 0; i < 1024; i += 4) assert(rgba[i] >= 250 && rgba[i + 1] <= 5 && rgba[i + 2] <= 5 && rgba[i + 3] == 255);

    // No released buffer: pictures wait; the event goes down at CV_READY, with room left for a client's signal in flight, and packets are refused (3603) at CV_HOLD
    for (int i = 0; i < CV_READY; i++) assert(!h_cv_vp9submit(&id, dec, vp9, sizeof vp9, 2000 + i, false));
    assert(d->nheld == CV_READY && !ev_set(ev));
    for (int i = CV_READY; i < CV_HOLD; i++) assert(!h_cv_vp9submit(&id, dec, vp9, sizeof vp9, 2000 + i, false));
    assert(d->nheld == CV_HOLD && !ev_set(ev));
    assert(h_cv_vp9submit(&id, dec, vp9, sizeof vp9, 9999, false) == CV_BUSY);
    // A release takes the oldest; the event comes back below CV_READY
    for (int i = CV_HOLD; i > CV_READY; i--) { h_cv_vp9rel(dec, 1, sync); assert(d->nheld == i - 1 && !ev_set(ev)); assert(!h_cv_vp9acq(&idx, &sync, dec) && idx == 1); }
    h_cv_vp9rel(dec, 1, sync);
    assert(d->nheld == CV_READY - 1 && ev_set(ev));
    assert(!h_cv_vp9acq(&idx, &sync, dec) && idx == 1 && h_gs_trywait(&sync));
    // Start signals it again: a client may drop the signal Initialize gave
    hle_clear_system_event(ev); assert(!ev_set(ev));
    assert(!h_cv_vp9start(dec) && ev_set(ev));
    // A release below CV_READY with no packet taken signals nothing: a client counts each signal as one packet it may send. A packet taken does
    hle_clear_system_event(ev);
    h_cv_vp9rel(dec, 1, sync); assert(d->nheld == CV_READY - 2 && !ev_set(ev));
    assert(!h_cv_vp9acq(&idx, &sync, dec) && idx == 1);
    assert(!h_cv_vp9submit(&id, dec, vp9, sizeof vp9, 2000 + CV_HOLD, false) && d->nheld == CV_READY - 1 && ev_set(ev));
    assert(!h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, dec, 1) && ts == 2000 + CV_HOLD - CV_READY + 1);

    // Sync point event: armed on an unfilled buffer, signalled when the picture lands; one armed on a filled buffer is signalled at once
    h_cv_vp9rel(dec, 0, sync);   // buffer 0 takes the next waiting picture at once
    assert(!h_cv_vp9acq(&idx, &sync, dec) && idx == 0);
    assert(!h_spt_request(spt, &sync) && ev_set(spt) && !SPT(spt)->armed);
    assert(!h_cv_vp9reg(dec, 2, pool[2], 0) && !h_cv_vp9acq(&idx, &sync, dec) && idx == 2 && h_gs_trywait(&sync));   // takes one waiting picture at once
    h_cv_vp9rel(dec, 0, sync); assert(!h_cv_vp9acq(&idx, &sync, dec));   // the last waiting picture goes out
    h_cv_vp9rel(dec, 2, sync); assert(!h_cv_vp9acq(&idx, &sync, dec) && idx == 2 && !h_gs_trywait(&sync));
    assert(!h_spt_request(spt, &sync) && !ev_set(spt) && SPT(spt)->armed);
    assert(!h_cv_vp9submit(&id, dec, vp9, sizeof vp9, 3000, false) && ev_set(spt) && !SPT(spt)->armed && h_gs_trywait(&sync));

    // End of stream with no data: the next released buffer carries it, with no picture
    assert(!h_cv_vp9submit(&id, dec, NULL, 0, 0, true) && d->eos_pending);
    h_cv_vp9rel(dec, 2, sync); assert(!h_cv_vp9acq(&idx, &sync, dec) && idx == 2 && h_gs_trywait(&sync));
    assert(!h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, dec, 2) && eos && w == 0 && h == 0);

    // A pool finalized while its buffer is still registered: the buffer keeps working, its picture has nowhere to go (ASan checks no freed pool is written)
    h_cv_poolfin(pool[1]); assert(!pool_of(pool[1]) && d->buf[1].pool == NULL);
    h_cv_vp9rel(dec, 1, sync); assert(!h_cv_vp9acq(&idx, &sync, dec) && idx == 1 && !h_gs_trywait(&sync));
    assert(!h_cv_vp9submit(&id, dec, vp9, sizeof vp9, 4000, false) && h_gs_trywait(&sync));
    assert(!h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, dec, 1) && ts == 4000 && w == 16);
    // A flush drops the waiting pictures and restarts the decoder; finalize frees it and destroys its event
    assert(!h_cv_vp9flush(dec) && d->nheld == 0 && d->vpx_ok && ev_set(ev));
    assert(!h_cv_vp9fin(dec) && !cv_of(dec) && !g_ev[ev_slot(ev)].bound);
    // A decoder initialised again in the same memory, cleared in between (Donkey Kong Bananza's second movie): its event is bound anew
    memset(dec, 0, sizeof dec);
    assert(!h_cv_vp9init2(dec, 0x10000, 16, 16, 1, 1, 3, NULL, 0) && cv_of(dec) && g_ev[ev_slot(ev)].bound && ev_set(ev));
    assert(!h_cv_vp9fin(dec) && !cv_of(dec) && !g_ev[ev_slot(ev)].bound);
    for (int i = 0; i < 3; i += 2) { h_cv_poolfin(pool[i]); assert(!pool_of(pool[i])); }
    // VP8 (libvpx) and H.264 (VideoToolbox) take the same protocol: one released buffer, one key frame, its picture read back red
    {   _Alignas(16) static uint8_t d8[0x400], p8[0x40], m8[16 * 16 * 4];
        assert(!h_cv_poolsize(&size, &align, &pref, 1) && !h_cv_pool(p8, m8, size, &pref, 1, 0));
        assert(!h_cv_vp8init2(d8, 0x10000, 16, 16, 1, 1, 3, NULL, 0) && cv_of(d8) && cv_of(d8)->codec == CV_VP8 && cv_of(d8)->vpx_ok);
        assert(!h_cv_vp8reg(d8, 0, p8, 0) && !h_cv_vp8acq(&idx, &sync, d8) && idx == 0);
        h_cv_vp8rel(d8, 0, sync); assert(!h_cv_vp8acq(&idx, &sync, d8) && !h_gs_trywait(&sync));
        assert(!h_cv_vp8submit(&id, d8, vp8, sizeof vp8, 7000, false) && h_gs_trywait(&sync));
        assert(!h_cv_vp8props(&w, &h, &cw, &ch, &ts, &eos, d8, 0) && w == 16 && h == 16 && ts == 7000);
        assert(!h_cv_nv12(p8, 0, 0, 0, 16, 16, nv12, 16, 256, nv12 + 256, 16, 128));
        for (int i = 0; i < 256; i++) assert(abs(nv12[i] - 81) <= 3);
        for (int i = 256; i < 384; i += 2) { assert(abs(nv12[i] - 90) <= 4); assert(abs(nv12[i + 1] - 240) <= 4); }
        // Unregistered: no longer acquirable or filled
        h_cv_vp8rel(d8, 0, sync); assert(!h_cv_vp8unreg(d8, 0) && h_cv_vp8acq(&idx, &sync, d8) == CV_NONE && !cv_of(d8)->buf[0].reg);
        assert(!h_cv_vp8fin(d8) && !cv_of(d8)); h_cv_poolfin(p8);
    }
    {   _Alignas(16) static uint8_t dh[0x400], ph[0x40], mh[64 * 64 * 4]; static uint8_t yuv[64 * 64 * 3 / 2];
        cv_pref p64 = h_cv_pref(64, 64, 3, 0);
        assert(!h_cv_poolsize(&size, &align, &p64, 1) && !h_cv_pool(ph, mh, size, &p64, 1, 0));
        assert(!h_cv_h264init2(dh, 0x10000, 64, 64, 1, 1, 3, NULL, 0) && cv_of(dh) && cv_of(dh)->codec == CV_H264 && cv_of(dh)->avc);
        assert(!h_cv_h264reg(dh, 0, ph, 0) && !h_cv_h264acq(&idx, &sync, dh));
        h_cv_h264rel(dh, 0, sync); assert(!h_cv_h264acq(&idx, &sync, dh) && !h_gs_trywait(&sync));
        assert(!h_cv_h264submit(&id, dh, h264, sizeof h264, 5000000, true) && h_gs_trywait(&sync));   // end of stream: VideoToolbox gives its picture out
        assert(!h_cv_h264props(&w, &h, &cw, &ch, &ts, &eos, dh, 0) && w == 64 && h == 64 && ts == 5000000 && eos);
        assert(!h_cv_nv12(ph, 0, 0, 0, 64, 64, yuv, 64, 4096, yuv + 4096, 64, 2048));
        for (int i = 0; i < 4096; i++) assert(abs(yuv[i] - 81) <= 4);
        for (int i = 4096; i < 6144; i += 2) { assert(abs(yuv[i] - 90) <= 6); assert(abs(yuv[i + 1] - 240) <= 6); }
        assert(!h_cv_h264fin(dh) && !cv_of(dh)); h_cv_poolfin(ph);
    }
    {   // AV1: a decoder of its own codec through SDK 22's entry point, whose last two arguments lie on the stack (the guest's 8-byte slots), and a packet with no sequence header yet gives no picture
        uint8_t da[0x400]; memset(da, 0, sizeof da);
        assert(!h_cv_av1tm(da, NULL, 0, 0x10000, 0xabcd0080, 0xabcd0040, 1, 3, 2, 2) && cv_of(da) && cv_of(da)->codec == CV_AV1 && cv_of(da)->w == 0x80 && cv_of(da)->h == 0x40);
        assert(h_cv_av1ev22(da) == da + CV_EVENT_OFF && ev_set(da + CV_EVENT_OFF));
        static const uint8_t delimiter[] = {0x12, 0x00};   // a temporal delimiter OBU alone
        uint64_t n; assert(!h_cv_av1submit(&n, da, delimiter, sizeof delimiter, 0, false) && !cv_of(da)->nheld);
        assert(!h_cv_av1fin(da) && !cv_of(da));
        // The av1C record from a sequence header: profile 0, one operating point at level 12 (tier 0), 2560x1440, 8-bit 4:2:0 with chroma position 0, written field by field
        uint8_t obu[32] = {0x0a, 0}; size_t bit = 16;
        #define PUT(v, nb) do { for (int k_ = (nb) - 1; k_ >= 0; k_--, bit++) if (((uint32_t)(v) >> k_) & 1) obu[bit / 8] |= (uint8_t)(0x80 >> (bit % 8)); } while (0)
        PUT(0, 3); PUT(0, 1); PUT(0, 1);            // profile, still picture, reduced header
        PUT(0, 1); PUT(0, 1); PUT(0, 5);            // no timing info, no display delay, one operating point
        PUT(0, 12); PUT(12, 5); PUT(0, 1);          // idc, level 12, tier
        PUT(11, 4); PUT(10, 4); PUT(2559, 12); PUT(1439, 11);   // frame size bits and frame size
        PUT(0, 1); PUT(0, 3); PUT(0, 4);            // no frame ids, block tools, inter tools
        PUT(1, 1); PUT(0, 2);                       // order hint, jnt_comp and ref_frame_mvs
        PUT(1, 1); PUT(1, 1);                       // screen content tools: choose; integer mv: choose
        PUT(6, 3); PUT(0, 3);                       // order hint bits, superres / cdef / restoration
        PUT(0, 1); PUT(0, 1); PUT(0, 1);            // not high bit depth, not monochrome, no colour description
        PUT(0, 1); PUT(0, 2); PUT(0, 1);            // colour range, chroma position, separate delta q
        #undef PUT
        obu[1] = (uint8_t)((bit + 7) / 8 - 2);
        uint8_t c[4]; int aw = 0, ah = 0;
        assert(mav1_av1c(obu, (bit + 7) / 8, c, &aw, &ah) && aw == 2560 && ah == 1440);
        assert(c[0] == 0x81 && c[1] == 12 && c[2] == 0x0c && c[3] == 0);
        size_t seqn = 0; assert(find_seq(obu, (bit + 7) / 8, &seqn) == obu && seqn == (bit + 7) / 8);
        assert(!mav1_av1c(delimiter, sizeof delimiter, c, &aw, &ah) && !find_seq(delimiter, sizeof delimiter, &seqn));
        // The red frame on each backend this Mac has (VideoToolbox where the chip decodes AV1, and dav1d, which DM_AV1_DAV1D=1 picks), as NV12: Y 81, Cb 90, Cr 240 (BT.601, video range)
#ifndef DM_NO_DAV1D
        for (int soft = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) ? 0 : 1; soft < 2; soft++) {
#else
        for (int soft = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) ? 0 : 1; soft < 1; soft++) {   // no dav1d in this build (t_codec_video_nodav1d, as iOS): VideoToolbox only
#endif
            setenv("DM_AV1_DAV1D", soft ? "1" : "0", 1);
            mav1 *a = mav1_new(NULL); assert(!strcmp(mav1_backend(a), soft ? "dav1d" : "VideoToolbox"));
            mav1_picture pic; assert(mav1_decode(a, av1, sizeof av1, &pic) == 1 && pic.w == 64 && pic.h == 64 && pic.matrix == 1 && !pic.full_range);   // no matrix in the stream: BT.601 at 64 lines
            for (int y = 0; y < 64; y++) for (int x = 0; x < 64; x++) assert(abs(pic.y[(size_t)y * pic.ystride + x] - 81) <= 4);
            for (int y = 0; y < 32; y++) for (int x = 0; x < 64; x += 2) { assert(abs(pic.uv[(size_t)y * pic.uvstride + x] - 90) <= 6); assert(abs(pic.uv[(size_t)y * pic.uvstride + x + 1] - 240) <= 6); }
            mav1_reset(a); assert(mav1_decode(a, delimiter, sizeof delimiter, &pic) == 0);   // a new stream: nothing until its sequence header
            mav1_free(a);
        }
        unsetenv("DM_AV1_DAV1D");
    }
    {   // A native image: SDK 22's preference and pool, the handle names the pool's memory, and a picture lands there as RGBA in NVN's linear layout
        cv_pref p = h_cv_pref22(0xffff0020, 0xffff0010, 2, 2); assert(p.w == 32 && p.h == 16);
        uint64_t sz, al; assert(!h_cv_poolsize(&sz, &al, &p, 2) && al == CV_NATIVE_ALIGN && sz == 2 * CV_NATIVE_ALIGN);
        uint8_t pt[0x40] = {0}; void *m; assert(!posix_memalign(&m, al, sz)); memset(m, 0, sz);
        assert(!h_cv_pool22(pt, m, sz, &p, 2));
        uint32_t ha = h_cv_native(pt, 1), nw, nh, ns; uint8_t *nm = NULL; uint64_t nz;
        assert(ha && dm_native_image(ha, &nm, &nz, &nw, &nh, &ns) && nm == (uint8_t *)m + CV_NATIVE_ALIGN && nz == CV_NATIVE_ALIGN && nw == 32 && nh == 16 && ns == 128);
        vpx_image_t *im = black_i420(32, 16); im->range = VPX_CR_STUDIO_RANGE;
        pool_native_write(pool_of(pt), 1, im); vpx_img_free(im);
        assert(nm[0] == 0 && nm[3] == 255 && nm[ns * 15 + 31 * 4 + 3] == 255);
        h_cv_poolfin(pt); assert(!dm_native_image(ha, &nm, &nz, &nw, &nh, &ns)); free(m);
    }
    {   // SDK 19's Initialize by remote memory (two sizes before the picture size) and its preference: a VP9 decoder as the other forms make
        _Alignas(16) static uint8_t d19[0x400];
        cv_pref p19 = h_cv_pref19(0xffff0000u | 64, 32, 3, 1);   // the 16-bit sizes come unextended
        assert(p19.w == 64 && p19.h == 32 && p19.fmt == 3 && p19.magic == CV_MAGIC);
        assert(!h_cv_vp9rm19(d19, 0x10000, 0x200000, 0xabcd0000u | 16, 16, 1, 1, 3) && cv_of(d19) && cv_of(d19)->w == 16);
        assert(!h_cv_vp9fin(d19));
    }
    {   // Blank native images (GameChat's camera pictures with no camera): zeroed storage with room for 16 bytes a pixel, apart from the decoder pools' handles, gone once freed
        uint32_t a = dm_native_image_blank(384, 216), b = dm_native_image_blank(384, 216), nw, nh, ns; uint8_t *nm = NULL; uint64_t nz;
        assert(a && b && a != b && a >> 31 && b >> 31);
        assert(dm_native_image(a, &nm, &nz, &nw, &nh, &ns) && nw == 384 && nh == 216 && ns >= 384 * 16 && ns % 64 == 0 && nz >= (uint64_t)ns * 216);
        for (uint64_t k = 0; k < nz; k++) assert(!nm[k]);
        dm_native_image_blank_free(a); assert(!dm_native_image(a, &nm, &nz, &nw, &nh, &ns)); assert(dm_native_image(b, &nm, &nz, &nw, &nh, &ns));
        dm_native_image_blank_free(b); dm_native_image_blank_free(b); dm_native_image_blank_free(0x100);   // twice, and a decoder pool's handle: nothing happens
        uint32_t k[BLANK_MAX + 1]; for (int i = 0; i < BLANK_MAX; i++) assert((k[i] = dm_native_image_blank(32, 32)));
        assert(!(k[BLANK_MAX] = dm_native_image_blank(32, 32)));   // full
        for (int i = 0; i < BLANK_MAX; i++) dm_native_image_blank_free(k[i]);
    }
    {   // Pacing: a 60 fps movie of 600 pictures (10 s) against a player that takes a picture a game frame
        const int n = 600;
        pace_res r = pace_play(33333333, n, 1, 2, 0, 0, 0, 0); pace_print("30 Hz", &r);
        assert(r.mono && r.eos_last && !r.starved && r.max_jump <= 3);
        assert(r.shown >= n / 2 - 6 && r.shown <= n / 2 + 6);                   // about half skipped
        assert(r.frames >= n / 2 - 6 && r.frames <= n / 2 + 6);                  // the movie takes its own 10 s, not 20
        assert(r.fps60 >= r.shown - 6);   // the frame step's movie signal says 60 pictures a second (from the 8th picture decoded)
        r = pace_play(27777778, n, 1, 2, 0, 0, 0, 0); pace_print("36 Hz", &r);   // the iPhone's 36 fps
        assert(r.mono && r.eos_last && !r.starved && r.max_jump <= 3);
        assert(r.shown >= n * 6 / 10 - 6 && r.shown <= n * 6 / 10 + 6);          // 40% skipped
        assert(r.frames >= n * 6 / 10 - 6 && r.frames <= n * 6 / 10 + 6);
        r = pace_play(16666667, n, 1, 2, 0, 0, 0, 0); pace_print("60 Hz", &r);   // a game at the movie's rate: every picture, in order
        assert(r.mono && r.eos_last && !r.starved && r.shown >= n - 3 && r.max_jump <= 2);
        // The feeder that sends one packet per signal keeps 4 pictures waiting, not 12: at 30 Hz and at 15 Hz (4 pictures a frame) no frame waits for its picture
        r = pace_play(33333333, n, 0, 2, 0, 0, 0, 0); pace_print("30 Hz, one packet per signal", &r);
        assert(r.mono && r.eos_last && !r.starved && r.shown >= n / 2 - 6 && r.shown <= n / 2 + 6);
        r = pace_play(66666667, n, 0, 2, 0, 0, 0, 0); pace_print("15 Hz, one packet per signal", &r);
        assert(r.mono && r.eos_last && !r.starved && r.frames >= n / 4 - 6 && r.frames <= n / 4 + 6);
        // Four buffers in flight, as a player that asks ahead
        r = pace_play(33333333, n, 1, 4, 0, 0, 0, 0); pace_print("30 Hz, four buffers", &r);
        assert(r.mono && r.eos_last && !r.starved && r.frames >= n / 2 - 6 && r.frames <= n / 2 + 6);
        // The app in the background for 60 frames (the guest clock frozen): the clock waits, each of those frames takes the next picture
        r = pace_play(33333333, n, 1, 2, 100, 60, 0, 0); pace_print("30 Hz, 60 frames in the background", &r);
        assert(r.mono && r.eos_last && !r.starved && !r.bg_skips && r.frames >= n / 2 + 30 - 6 && r.frames <= n / 2 + 30 + 6);
        // A player that stops asking for 2 s (a pause, a load): the clock does not run across a gap of CV_PACE_GAP or more (the movie takes its 10 s plus the stall frame).
        // A 0.2 s hitch is run through: the movie still takes 10 s, the 12 pictures caught up over the next frames (about 4 wait at a time)
        r = pace_play(33333333, n, 1, 2, 0, 0, 200, 2000000000ull); pace_print("30 Hz, a 2 s stall", &r);
        assert(r.mono && r.eos_last && !r.starved && r.gap_jump == 1 && r.frames >= n / 2 - 5 && r.frames <= n / 2 + 7);
        r = pace_play(33333333, n, 1, 2, 0, 0, 200, 200000000ull); pace_print("30 Hz, a 0.2 s hitch", &r);
        assert(r.mono && r.eos_last && !r.starved && r.gap_jump >= 2 && r.frames >= n / 2 - 6 - 6 && r.frames <= n / 2);
        // A player that paces itself by the pictures' times loses no picture to the host's pacing: starting 0.2 s after its buffers are filled (the clock started at the first
        // hand-out ran that far ahead of it, and a 30 fps movie showed 102 of 300 pictures), after a 1 s pause (0.25 s ahead: 135 of 300), at 24 and 60 fps
        uint64_t sk; int shown;
        shown = pace_self(16666667, 33333333, 300, 4, 200000000, 0, 0, &sk); printf("  self-paced, 30 fps, started 0.2 s late: %d of 300 shown, %llu skipped\n", shown, (unsigned long long)sk); assert(shown == 300 && !sk);
        shown = pace_self(16666667, 33333333, 300, 4, 0, 100, 60, &sk); printf("  self-paced, 30 fps, a 1 s pause: %d of 300 shown, %llu skipped\n", shown, (unsigned long long)sk); assert(shown == 300 && !sk);
        shown = pace_self(16666667, 41666667, 240, 4, 200000000, 0, 0, &sk); printf("  self-paced, 24 fps, started 0.2 s late: %d of 240 shown, %llu skipped\n", shown, (unsigned long long)sk); assert(shown == 240 && !sk);
        shown = pace_self(16666667, PACE_ITV(1), 600, 3, 100000000, 0, 0, &sk); printf("  self-paced, 60 fps, started 0.1 s late: %d of 600 shown, %llu skipped\n", shown, (unsigned long long)sk); assert(shown == 600 && !sk);
        shown = pace_self(33333333, PACE_ITV(1), 600, 4, 0, 0, 0, &sk); printf("  self-paced at 30 Hz, 60 fps: %d of 600 shown, %llu skipped\n", shown, (unsigned long long)sk); assert(shown >= 295 && shown <= 305);
        // DM_CODEC_PACE=0: every picture in order, as before
        setenv("DM_CODEC_PACE", "0", 1);
        r = pace_play(33333333, n, 1, 2, 0, 0, 0, 0); pace_print("30 Hz, DM_CODEC_PACE=0", &r);
        assert(r.mono && r.eos_last && !r.starved && r.shown == n && r.frames == n && r.max_jump == 1 && r.fps60 >= n - 6);
        unsetenv("DM_CODEC_PACE");
    }
    {   // A flush starts the clock again: a new stream from time 0 hands out its first picture, not the picture the old clock is at
        _Alignas(16) static uint8_t fd[0x400], fp[0x40], fm[16 * 16 * 4];
        cv_pref pf = h_cv_pref(16, 16, 3, 0); uint64_t sz, al; assert(!h_cv_poolsize(&sz, &al, &pf, 1) && !h_cv_pool(fp, fm, sz, &pf, 1, 0));
        assert(!h_cv_vp9init2(fd, 0x10000, 16, 16, 1, 1, 3, NULL, 0)); cv_dec *fdd = cv_of(fd);
        assert(!h_cv_vp9reg(fd, 0, fp, 0) && !h_cv_vp9acq(&idx, &sync, fd)); h_cv_vp9rel(fd, 0, sync);
        for (int k = 0; k < 8; k++) assert(!h_cv_vp9submit(&id, fd, vp9, sizeof vp9, PACE_ITV(k), false));
        assert(!h_cv_vp9acq(&idx, &sync, fd) && h_gs_trywait(&sync) && !h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, fd, 0) && ts == 0);
        test_guest += 16666667; h_cv_vp9rel(fd, 0, sync);   // picture 0 given back: the clock starts at its time, and picture 1 is next
        assert(!h_cv_vp9acq(&idx, &sync, fd) && !h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, fd, 0) && ts == PACE_ITV(1) && fdd->pace_run && !fdd->mv_skip);
        test_guest += 100000000; h_cv_vp9rel(fd, 0, sync);   // 100 ms on: pictures 2-5 skipped, picture 6 handed out
        assert(!h_cv_vp9acq(&idx, &sync, fd) && !h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, fd, 0) && ts == PACE_ITV(6) && fdd->mv_skip == 4 && dm_movie_fps() == 60);
        assert(!h_cv_vp9flush(fd) && !dm_movie_playing() && !fdd->pace_on);   // the flush ends the movie signal and the clock
        h_cv_vp9rel(fd, 0, sync); test_guest += 100000000;   // the old stream's picture given back starts no clock
        for (int k = 0; k < 8; k++) assert(!h_cv_vp9submit(&id, fd, vp9, sizeof vp9, PACE_ITV(k), false));
        assert(!h_cv_vp9acq(&idx, &sync, fd) && h_gs_trywait(&sync) && !h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, fd, 0) && ts == 0 && !fdd->pace_run);
        test_guest += 33333333; h_cv_vp9rel(fd, 0, sync);
        assert(!h_cv_vp9acq(&idx, &sync, fd) && !h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, fd, 0) && ts == PACE_ITV(1));
        test_guest += 66666667; h_cv_vp9rel(fd, 0, sync);
        assert(!h_cv_vp9acq(&idx, &sync, fd) && !h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, fd, 0) && ts == PACE_ITV(4));
        // Times that start again without a flush (a looped stream) start a new clock too
        assert(!h_cv_vp9flush(fd));
        for (int k = 0; k < 3; k++) assert(!h_cv_vp9submit(&id, fd, vp9, sizeof vp9, PACE_ITV(100 + k), false));
        h_cv_vp9rel(fd, 0, sync); assert(!h_cv_vp9acq(&idx, &sync, fd) && !h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, fd, 0) && ts == PACE_ITV(100));
        test_guest += 33333333;
        for (int k = 0; k < 3; k++) assert(!h_cv_vp9submit(&id, fd, vp9, sizeof vp9, PACE_ITV(k), false));   // back to time 0 behind 101 and 102
        h_cv_vp9rel(fd, 0, sync); assert(!h_cv_vp9acq(&idx, &sync, fd) && !h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, fd, 0) && ts == PACE_ITV(101));
        test_guest += 100000000;
        h_cv_vp9rel(fd, 0, sync); assert(!h_cv_vp9acq(&idx, &sync, fd) && !h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, fd, 0) && ts == PACE_ITV(102));   // never across the drop in times
        test_guest += 33333333;
        h_cv_vp9rel(fd, 0, sync); assert(!h_cv_vp9acq(&idx, &sync, fd) && !h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, fd, 0) && ts == 0);   // the new times' first picture
        test_guest += 100000000;
        h_cv_vp9rel(fd, 0, sync); assert(!h_cv_vp9acq(&idx, &sync, fd) && !h_cv_vp9props(&w, &h, &cw, &ch, &ts, &eos, fd, 0) && ts == PACE_ITV(1));   // a new clock, from picture 0's time
        assert(!h_cv_vp9fin(fd) && !dm_movie_playing()); h_cv_poolfin(fp);
    }
    {   // Two decoders at once (a title movie's decoder finalized while the next movie plays): the movie signal stays until the last one stops
        _Alignas(16) static uint8_t td[2][0x400], tp[2][0x40], tm[2][16 * 16 * 4];
        cv_pref pf = h_cv_pref(16, 16, 3, 0); uint64_t sz, al; assert(!h_cv_poolsize(&sz, &al, &pf, 1));
        for (int j = 0; j < 2; j++) {
            assert(!h_cv_pool(tp[j], tm[j], sz, &pf, 1, 0) && !h_cv_vp9init2(td[j], 0x10000, 16, 16, 1, 1, 3, NULL, 0));
            assert(!h_cv_vp9reg(td[j], 0, tp[j], 0) && !h_cv_vp9acq(&idx, &sync, td[j])); h_cv_vp9rel(td[j], 0, sync);
            for (int k = 0; k < 9; k++) assert(!h_cv_vp9submit(&id, td[j], vp9, sizeof vp9, PACE_ITV(k), false));
            assert(!h_cv_vp9acq(&idx, &sync, td[j])); h_cv_vp9rel(td[j], 0, sync);   // the second picture, handed out with 9 decoded: the signal is up
        }
        assert(dm_movie_fps() == 60 && g_cv_sig == 2);
        // the movies' state for the first innocent-victim GPU error's line (dm_movie_state): the signal and both decoders; a busy decoder is not waited for
        char st[1024]; dm_movie_state(st, sizeof st); printf("movie state: %s\n", st);
        assert(strstr(st, "the last picture ") == st && strstr(st, "(interval 16666 us); VP9 decoder ") && strstr(st, "16x16: 2 pictures handed out, 2 of them in this movie, 7 decoded and waiting, its clock running"));
        assert(strstr(strstr(st, "VP9 decoder") + 1, "VP9 decoder"));
        pthread_mutex_lock(&cv_of(td[1])->mu); dm_movie_state(st, sizeof st); pthread_mutex_unlock(&cv_of(td[1])->mu);
        assert(strstr(st, ": busy (decoding)"));
        pthread_mutex_lock(&g_cv_mu); dm_movie_state(st, sizeof st); pthread_mutex_unlock(&g_cv_mu);
        assert(strstr(st, "; the decoder table busy"));
        char tiny[16]; dm_movie_state(tiny, sizeof tiny); assert(strlen(tiny) == sizeof tiny - 1);   // cut, not overrun
        assert(!h_cv_vp9fin(td[0]) && dm_movie_playing() && dm_movie_fps() == 60);   // the first one's end does not end the second one's movie
        assert(!h_cv_vp9fin(td[1]) && !dm_movie_playing() && !g_cv_sig);
        for (int j = 0; j < 2; j++) h_cv_poolfin(tp[j]);
        dm_movie_state(st, sizeof st); printf("movie state: %s\n", st);
        assert(strstr(st, "no movie picture since the last stop; no video decoder; the last stop or flush ") && strstr(st, "; the last image pool finalized 0.0"));
    }
    vt_restart_avc(); vt_restart_av1();
    puts("VideoToolbox session restart: an invalidated session is dropped, the units before the next key frame skipped, one plain line; off, the red line as before");
    test_neon_color_engine();
    test_zerocopy_and_strided_pool();
    printf("t_codec_video: all passed\n");
    return 0;
}
