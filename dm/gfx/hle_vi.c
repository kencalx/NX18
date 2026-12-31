// nn::vi (display layer): on a real device, the vi service is used to open the display, create a layer and get the native window handle; the handle is passed to NVN's window builder.
// Host: returns host static objects; when hooking up Metal, the native window corresponds to the front end's CAMetalLayer (front_metal_layer()).
#include "../host/hle.h"
#include "../host/front.h"
#include "../host/dm_gov.h"
#include <stdatomic.h>
#include <stdio.h>
#include <strings.h>

static struct { uint32_t magic; } g_display = {0x50534944}, g_layer = {0x5259414c}, g_rec_layer = {0x5259414c};
static struct { uint32_t magic; void *layer; } g_native = {0x4e49574e, 0}, g_rec_native = {0x4e49574e, 0};

HLE_FORCE("_ZN2nn2vi10InitializeEv", "display service init; the host has no vi service", void, h_vi_Init, void) {}
HLE_FORCE("_ZN2nn2vi18OpenDefaultDisplayEPPNS0_7DisplayE", "open default display; the host returns a static object", Result, h_vi_OpenDisp, void **out) {
    *out = &g_display; return RES_OK;
}
// A display returned by ListDisplays can also be opened by name. The SDK's OpenDisplay still reaches the absent vi service even though Initialize is taken over
// (Alien: Isolation, SDK 8.2.0: null read at sdk+0x3b65e4). Share the default display object with OpenDefaultDisplay.
HLE_FORCE("_ZN2nn2vi11OpenDisplayEPPNS0_7DisplayEPKc", "open the named Default display; the host has no vi service", Result, h_vi_OpenNamedDisp, void **out, const char *name) {
    if (!name || strcmp(name, "Default")) return RES_FAIL;
    return h_vi_OpenDisp(out);
}
HLE_FORCE("_ZN2nn2vi11CreateLayerEPPNS0_5LayerEPNS0_7DisplayE", "create layer; the host returns a static object", Result, h_vi_CreateLayer, void **out, void *disp) {
    (void)disp; *out = &g_layer; return RES_OK;
}
// The overload with the layer's size (SDL3's Switch video driver, Absolum: 1920x1080 docked); the SDK's version calls through the vi service object the host never made (SIGSEGV at +0xe4).
// The NVN window's textures decide what is presented; the present shows the picture in the layer's shape (nvn_mtl.m present_shape)
void mtl_present_layer(uint32_t w, uint32_t h);
HLE_FORCE("_ZN2nn2vi11CreateLayerEPPNS0_5LayerEPNS0_7DisplayEii", "create layer of a given size; the host returns a static object", Result, h_vi_CreateLayerWH, void **out, void *disp, int w, int h) {
    (void)disp; LOG("vi::CreateLayer %dx%d", w, h); *out = &g_layer;
    if (w > 0 && h > 0 && w < 0x10000 && h < 0x10000) mtl_present_layer((uint32_t)w, (uint32_t)h);
    return RES_OK;
}
// SDK 22's overload with a LayerCreationSettings, which its constructor LayerCreationSettings(int w, int h) fills as {w, h, 2} (sdk+0x4526a0 in EA SPORTS FC 27; the SDK's own
// constructor runs). The SDK's CreateLayer goes to am::GetSelfController(), which the host never made (SIGSEGV at the load from it, sdk+0x44ea94)
HLE_FORCE("_ZN2nn2vi11CreateLayerEPPNS0_5LayerEPNS0_7DisplayEPKNS0_21LayerCreationSettingsE", "create layer from creation settings (SDK 22); the host returns a static object",
          Result, h_vi_CreateLayerSettings, void **out, void *disp, const int32_t *settings) {
    return h_vi_CreateLayerWH(out, disp, settings ? settings[0] : 0, settings ? settings[1] : 0);
}
HLE_FORCE("_ZN2nn2vi20CreateRecordingLayerEPPNS0_5LayerEPNS0_7DisplayEPKNS0_21LayerCreationSettingsE", "create recording layer; returns an off-screen layer",
          Result, h_vi_CreateRecordingLayer, void **out, void *disp, const int32_t *settings) {
    (void)disp;
    if (settings) LOG("vi::CreateRecordingLayer %dx%d (off-screen)", settings[0], settings[1]);
    else LOG("vi::CreateRecordingLayer (off-screen)");
    if (out) *out = &g_rec_layer;
    return RES_OK;
}
HLE_FORCE("_ZN2nn2vi24SetRecordingLayerEnabledEb", "toggle recording layer", Result, h_vi_SetRecordingLayerEnabled, unsigned on) {
    (void)on; return RES_OK;
}
HLE_FORCE("_ZN2nn2vi35SetRecordingLayerCompositionEnabledEPNS0_5LayerEb", "toggle recording layer composition", void, h_vi_SetRecordingLayerCompEnabled, void *layer, unsigned on) {
    (void)layer; (void)on;
}
HLE_FORCE("_ZN2nn2vi15GetNativeWindowEPPvPNS0_5LayerE", "native window handle, passed to the NVN window builder; the host returns a static object", Result, h_vi_GetNative, void **out, void *layer) {
    if (out) *out = layer == &g_rec_layer ? &g_rec_native : &g_native;
    return RES_OK;
}
// Link's Awakening also crops its layer and tears the display down on exit; the SDK's versions dereference the vi service objects the host never made (SetLayerCrop: SIGSEGV at +0x64).
// The crop is kept for the NVN present when the game sets no window crop of its own (nvnWindowSetCrop; present_crop in hle_nvn.c), where Link's Awakening
// draws 1280x720 into its 1920x1080 window textures in handheld mode and crops the layer to that. It only picks texels: the present stretches them to the layer's shape, as the
// Switch's compositor does (nvn_mtl.m present_shape). Logged only when it changes
static _Atomic uint64_t g_crop;   // x | y << 16 | w << 32 | h << 48, 0 = none
void dm_vi_layer_crop(int c[4]) { uint64_t v = atomic_load_explicit(&g_crop, memory_order_relaxed); c[0] = (int)(v & 0xffff); c[1] = (int)(v >> 16 & 0xffff); c[2] = (int)(v >> 32 & 0xffff); c[3] = (int)(v >> 48); }
HLE_FORCE("_ZN2nn2vi12SetLayerCropEPNS0_5LayerEiiii", "layer crop; the host records it and the present crops by it", Result, h_vi_SetCrop, void *layer, int x, int y, int w, int h) {
    if (layer == &g_rec_layer) return RES_OK;
    uint64_t v = x < 0 || y < 0 || w <= 0 || h <= 0 || x > 0xffff || y > 0xffff || w > 0xffff || h > 0xffff ? 0 : (uint64_t)x | (uint64_t)y << 16 | (uint64_t)w << 32 | (uint64_t)h << 48;
    if (atomic_exchange(&g_crop, v) != v) LOG("vi::SetLayerCrop %d,%d %dx%d", x, y, w, h);
    return RES_OK;
}
// Super Mario Odyssey sets its layer's scaling mode; the SDK's version uses the vi service objects the host never made
HLE_FORCE("_ZN2nn2vi19SetLayerScalingModeEPNS0_5LayerENS0_11ScalingModeE", "layer scaling mode; the host present does its own scaling", Result, h_vi_SetScaling, void *layer, int mode) {
    (void)layer; LOG("vi::SetLayerScalingMode %d (ignored)", mode); return RES_OK;
}
// Unreal Engine paces its frames by the layer's frame number (Octopath Traveler 0, main+0x10140e8); the SDK's versions read the Android surface of the vi service the host never made
// (SIGSEGV in android::Surface::getQueuedFrameNumber). The host's frame number is the count of frames the game has presented
uint64_t dm_nvn_frame_count(void);
HLE_FORCE("_ZN2nn2vi20GetLatestFrameNumberEPmPKNS0_5LayerE", "the layer's latest frame number: the frames presented so far", Result, h_vi_FrameNo, uint64_t *out, const void *layer) {
    (void)layer; *out = dm_nvn_frame_count(); return RES_OK;
}
// The layer's frame history: the last 8 frames presented, newest first, each with whether it reached the screen. Unreal Engine 5's Switch RHI tracks its flips by it: its
// "Viewport Thread" (Minecraft Dungeons II main+0x142afb0) waits for each vsync, asks how many entries there are (a null buffer: the SDK answers 8, the history's size), reads them and
// takes the first one shown as the latest flip, which completes the frame-end fences that wait for the swap chain (r.GTSyncType 2). With no history no flip ever came, and the first
// FlushRenderingCommands, which waits for every fence (FFrameEndSync, main+0x15015f0), waited for ever right after the opening movie: the game thread polled its fence each ms, nothing
// was presented again. FrameInfo is 40 bytes, as the SDK's ListFrameHistory (sdk 20.5.15, sdk+0x4510a0) fills it from the compositor's records: status (2 shown with a present
// time, 1 queued and not shown yet), frame number (the numbering of GetLatestFrameNumber), the queue tick and the present tick twice; sorted by frame number, newest first.
// A frame is shown once the present queue has handed it on (nvn_mtl.m g_pq_done); its present time is the drawable's presented time when Metal reports one, else (headless, before
// the handler runs, or a frame never put on screen) the time it was first seen handed on. A Switch's compositor shows every frame it is handed, in order, so a frame the host
// dropped (presented time -1: Metal's presentedTime 0, a display-link merge, a link-stall drop, the drop before an iPhone suspend) still counts as shown. Listed as queued, the
// newest ones stayed so for ever when the game presented nothing more until their flip came (upstream, an Unreal Engine 5 Switch 2 game: its FFrameEndSync waited for the flip of
// a frame Metal had dropped until Unreal aborted, "GameThread timed out waiting for ...").
// A frame's ticket in that queue is known only once the NVN queue worker has put its present there (nvn_queue.inc, NQ_PRESENT: dm_vi_frame_ticket), after the commands the game
// submitted before it; until then the entry is queued, status 1. Since NXNative's queue worker (ea0c98df) the game's present call only queues a job for the worker, so the queue
// count read at the call (as the history did when it was written, before the worker) was the previous frame's ticket, or an older one when the worker lagged: a frame was
// reported shown, with the previous frame's present time, about a frame before its own present was even handed on, and the very first frame before anything was presented
// (ticket 0). Unreal Engine 5 completes its frame-end fences from the first shown entry (Minecraft Dungeons II, both Octopath Travelers) and Luigi's Mansion 3 paces its render
// thread by the newest one, so they were told of flips that had not happened yet. The worker and the game's call may come in either order: whichever is first makes the entry.
// A present the call did not queue (an invalid window texture index) gets no ticket and stays queued until the ring reuses its slot; a newer frame shown is listed before it.
// DM_VI_FRAME_TICKET=0 takes the ticket at the game's call again, the history as before this fix, for an A/B of the games above on a device (logged once at the first present)
#define VFH 8
typedef struct { uint64_t frame, ticket, queued_ns, seen_ns; } vfh_ent;
static vfh_ent g_vfh[VFH];
#ifdef __APPLE__
#include <os/lock.h>
static os_unfair_lock g_vfh_lk = OS_UNFAIR_LOCK_INIT;
static inline void vfh_lock(void) { os_unfair_lock_lock(&g_vfh_lk); }
static inline void vfh_unlock(void) { os_unfair_lock_unlock(&g_vfh_lk); }
#else
static pthread_mutex_t g_vfh_lk = PTHREAD_MUTEX_INITIALIZER;
static inline void vfh_lock(void) { pthread_mutex_lock(&g_vfh_lk); }
static inline void vfh_unlock(void) { pthread_mutex_unlock(&g_vfh_lk); }
#endif
void mtl_present_progress(uint64_t *queued, uint64_t *done);   // nvn_mtl.m
double mtl_presented_time(uint64_t n);                         // nvn_mtl.m: CACurrentMediaTime seconds (the now_ns clock), 0 not yet, -1 dropped by the system
const volatile uint64_t *mtl_pq_done_word(void);                 // nvn_mtl.m: the present queue's handed-on count (g_pq_done)
void dm_vihist_note(const volatile uint64_t *done, uint64_t ticket);   // hle_thread.c: the thread's next vsync sleep waits for that ticket to be handed on (DM_VI_HISTORY_WAKE)
#define VFH_UNSENT UINT64_MAX   // an entry's ticket until its present is in the present queue: above every handed-on count, so it reads as queued
static _Atomic int g_vfh_worker = -1;   // 1: the queue worker gives each frame its ticket (the default); 0: DM_VI_FRAME_TICKET=0, the ticket is read at the game's call; -1 not read yet
static int vfh_worker_ticket(void) {
    int v = atomic_load_explicit(&g_vfh_worker, memory_order_acquire);
    if (__builtin_expect(v >= 0, 1)) return v;
    const char *e = getenv("DM_VI_FRAME_TICKET"); v = !(e && !strcmp(e, "0"));
    if (atomic_exchange_explicit(&g_vfh_worker, v, memory_order_acq_rel) < 0 && !v) LOG("vi::ListFrameHistory: DM_VI_FRAME_TICKET=0: a frame takes the present queue's count at the game's present call, as before the fix (shown about a frame early)");
    return v;
}
void dm_vi_frame_queued(uint64_t frame) {   // hle_nvn.c, at each present the game queues: frame = GetLatestFrameNumber's count with it
    uint64_t tk = VFH_UNSENT;
    if (!vfh_worker_ticket()) { uint64_t q, d; mtl_present_progress(&q, &d); tk = q; }   // DM_VI_FRAME_TICKET=0: the count at the call
    vfh_lock();
    vfh_ent *e = &g_vfh[frame % VFH];
    if (tk == VFH_UNSENT && e->frame == frame) tk = e->ticket;   // the worker has put this frame's present in the queue already: keep its ticket
    *e = (vfh_ent){frame, tk, guest_ns(), 0};
    vfh_unlock();
}
void dm_vi_frame_ticket(uint64_t frame, uint64_t ticket) {   // nvn_queue.inc, once the worker has put that frame's present in the present queue: its ticket there (g_pq_in)
    if (!vfh_worker_ticket()) return;
    vfh_lock();
    vfh_ent *e = &g_vfh[frame % VFH];
    // Before the game's call recorded the frame (the worker can be that quick): the entry is made here, with a queue time of now so that it never reads as 0; the call keeps the
    // ticket and sets its own queue time. A slot that holds a newer frame already (the worker 8 or more frames behind the game) is left alone: this frame has dropped out of the
    // last 8, which the history lists, and writing it there would drop the newer frame from the history until the worker reached that one
    if (e->frame > frame) { vfh_unlock(); return; }
    if (e->frame != frame) *e = (vfh_ent){frame, ticket, guest_ns(), 0}; else e->ticket = ticket;
    vfh_unlock();
}
static uint64_t vfh_ticks(uint64_t ns) { return dm_sdk_ounce() ? ns / 32 : ns * 12 / 625; }   // as guest_ticks (hle_os.c)
HLE_FORCE("_ZN2nn2vi16ListFrameHistoryEPNS0_9FrameInfoEiPKNS0_5LayerE", "the layer's frame history: the last 8 presents, newest first, shown once the present queue handed them on", int, h_vi_FrameHist, void *out, int n, const void *layer) {
    (void)layer;
    if (!out || n <= 0) return VFH;
    uint64_t q, d; mtl_present_progress(&q, &d); (void)q;
    uint64_t gnow = guest_ns(), hnow = now_ns(), latest = dm_nvn_frame_count();
    vfh_ent snap[VFH]; int m = 0;
    if (latest) {
        vfh_lock();
        for (uint64_t f = latest; f > 0 && latest - f < VFH && m < n; f--) {
            vfh_ent *e = &g_vfh[f % VFH]; if (e->frame != f) continue;
            snap[m++] = *e;
        }
        vfh_unlock();
    }
    uint64_t queued_tk = 0;   // the newest entry's ticket when it is listed queued with one (DM_VI_HISTORY_WAKE)
    for (int i = 0; i < m; i++) {
        uint64_t *o = (uint64_t *)out + 5 * i, shown = 0;
        double pt = snap[i].ticket <= d ? mtl_presented_time(snap[i].ticket) : 0;
        if (pt > 0) { uint64_t ago = hnow > (uint64_t)(pt * 1e9) ? hnow - (uint64_t)(pt * 1e9) : 0; shown = gnow > ago ? gnow - ago : 1; }
        else if (snap[i].ticket <= d) {
            if (snap[i].seen_ns) shown = snap[i].seen_ns;
            else {
                vfh_lock();
                vfh_ent *e = &g_vfh[snap[i].frame % VFH];
                if (e->frame == snap[i].frame) { if (!e->seen_ns) e->seen_ns = gnow; shown = e->seen_ns; }
                else shown = gnow;
                vfh_unlock();
            }
        }
        o[0] = shown ? 2 : 1; o[1] = snap[i].frame; o[2] = vfh_ticks(snap[i].queued_ns); o[3] = o[4] = shown ? vfh_ticks(shown) : 0;
        if (i == 0 && !shown && snap[i].ticket != VFH_UNSENT) queued_tk = snap[i].ticket;
    }
    // The newest frame queued: a SleepThread right after this read ends once the present queue hands it on (hle_thread.c dm_vihist_note, DM_VI_HISTORY_WAKE; Luigi's Mansion 3's render
    // thread sleeps a vsync for it before its present, main+0xb7a534). A frame whose present the worker has not put in the queue yet has no ticket to wait for: its sleep is as before
    if (queued_tk) dm_vihist_note(mtl_pq_done_word(), queued_tk);
    static _Atomic int once;
    if (m && __builtin_expect(!atomic_load_explicit(&once, memory_order_relaxed), 0) && !atomic_exchange_explicit(&once, 1, memory_order_relaxed))
        LOG("vi::ListFrameHistory: %d of the last %d presents returned (up to frame %llu, the present queue at %llu)", m, VFH, (unsigned long long)latest, (unsigned long long)d);
    return m;
}
// Rhythm Heaven Groove (SDK 21) asks for the built-in panel's identity at start (main+0xa9a4); the SDK's version calls through the vi service object the host never made (SIGSEGV at +0x20).
//   The game reads a u32 kind and, when it is 2 or more, 0x14 more bytes that it hands on; any other answer makes it hand on zeros. The host has no panel: an all-zero identifier, kind 0
HLE_FORCE("_ZN2nn2vi32GetDefaultDisplayPanelIdentifierEPNS0_15PanelIdentifierE", "built-in panel identity; the host has no panel: all zero", Result, h_vi_PanelId, void *out) {
    memset(out, 0, 0x18); return RES_OK;
}
// Switch 2 BufferMaxResolution tiers. Handheld and an unknown docked display report 1080p; a known docked display gets the largest tier it holds.
__attribute__((weak)) int front_display_pixels(int *w, int *h) { (void)w; (void)h; return 0; }   // front_mac.m, front_ios.m; graphics unit tests have none
static const int k_buf_max_res[4][2] = {{1280, 720}, {1920, 1080}, {2560, 1440}, {3840, 2160}};
static uint32_t buf_max_cap(uint32_t r);
static uint32_t buf_max_res(int *w, int *h) {
    *w = *h = 0;
    if (dm_opmode() != 1 || !front_display_pixels(w, h)) return buf_max_cap(1);
    if (*w < *h) { int t = *w; *w = *h; *h = t; }
    uint32_t r = 0;
    for (uint32_t i = 1; i < 4; i++) if (*w >= k_buf_max_res[i][0] && *h >= k_buf_max_res[i][1]) r = i;
    return buf_max_cap(r);
}
// A cap on that tier, a picture trade of the launcher's presets: Fire Emblem Fortune's Weave told 1280x720 renders 640x360 and its DLSS (MetalFX's temporal scaler here) outputs
// 1280x720, 2.25 times fewer pixels than at 1080p (960x540 into 1920x1080). DM_VI_BUFMAX=720, 1080, 1440 or 2160 caps the answer in either mode (Battery Saver's preset line);
// 0 or off answers as above; unset or empty takes the profile's vi_bufmax for the mode (DM_GAME_VI_BUFMAX_HANDHELD / _DOCKED, -1 none). The game asks every frame
// (main+0x18141a8) and picks its render and DLSS sizes again when the tier changes (main+0x1818600, main+0x64a660), as a Switch 2 does at a dock or undock, so the switch
// is read again about once a second (front_env_copy, under the in-game menu's lock) and a preset change in game applies within a second
#ifndef DM_GAME_VI_BUFMAX_HANDHELD
#define DM_GAME_VI_BUFMAX_HANDHELD -1
#define DM_GAME_VI_BUFMAX_DOCKED -1
#endif
static int vi_bufmax_parse(const char *e) {   // the tier 0-3, -1 no cap (0, off), -2 the profile's (unset, empty), -3 anything else
    if (!e || !*e) return -2;
    if (!strcmp(e, "0") || !strcmp(e, "off")) return -1;
    for (int i = 0; i < 4; i++) { char b[8]; snprintf(b, sizeof b, "%d", k_buf_max_res[i][1]); if (!strcmp(e, b)) return i; }
    return -3;
}
_Alignas(128) static union {
    struct {
        _Atomic uint64_t bad_since_ns;
        _Atomic uint64_t good_since_ns;
        _Atomic int      stepped;
    };
    char pad[128];
} g_vi_gov_tier;
static uint32_t buf_max_cap(uint32_t r) {
    static _Atomic uint64_t next_ns; static _Atomic int env = -2, logged = -9;
    uint64_t t = now_ns();
    if (t >= atomic_load_explicit(&next_ns, memory_order_relaxed)) {
        atomic_store_explicit(&next_ns, t + 1000000000ull, memory_order_relaxed);
        char e[16]; int v = vi_bufmax_parse(front_env_copy("DM_VI_BUFMAX", e, sizeof e) ? e : NULL);
        if (v == -3) { static atomic_int red; if (!atomic_exchange(&red, 1)) LOG("[RED] DM_VI_BUFMAX=%s: 720, 1080, 1440, 2160, 0 or off; the profile's", e); v = -2; }
        atomic_store_explicit(&env, v, memory_order_relaxed);
    }
    int v = atomic_load_explicit(&env, memory_order_relaxed), docked = dm_opmode() == 1;
    int cap = v != -2 ? v : docked ? DM_GAME_VI_BUFMAX_DOCKED : DM_GAME_VI_BUFMAX_HANDHELD;
    int key = cap * 2 + docked;   // a line when the cap or the mode changes
    int was = atomic_load_explicit(&logged, memory_order_relaxed);   // -9 at first; a key of 0 or more had a cap
    if (__builtin_expect(was != key, 0)) {
        was = atomic_exchange_explicit(&logged, key, memory_order_relaxed);
        if (was != key && (cap >= 0 || v == -1 || was >= 0))
            LOG("vi: display buffer tier %s (%s, %s)", cap >= 0 ? (const char *[]){"at most 1280x720", "at most 1920x1080", "at most 2560x1440", "at most 3840x2160"}[cap] : "not capped",
                docked ? "docked" : "handheld", v != -2 ? "DM_VI_BUFMAX" : "the profile's vi_bufmax");
    }
    if (v == -2 && cap < 0 && r >= 1u) {
        uint32_t avail = dm_gov_avail_mb();
        int emerg = dm_gov_is_active() &&
                    dm_gov_phase_now() == NX_GOV_PHASE_THERMAL_PRECOOL &&
                    dm_gov_drs_target_delta_pm() <= -120 &&
                    avail > 0u && avail < 1350u;
        int stepped = atomic_load_explicit(&g_vi_gov_tier.stepped, memory_order_relaxed);
        if (!stepped) {
            if (emerg) {
                uint64_t since = atomic_load_explicit(&g_vi_gov_tier.bad_since_ns, memory_order_relaxed);
                if (!since) {
                    atomic_store_explicit(&g_vi_gov_tier.bad_since_ns, t ? t : 1ull, memory_order_relaxed);
                } else if (t >= since && t - since >= 15000000000ull) {
                    atomic_store_explicit(&g_vi_gov_tier.stepped, 1, memory_order_relaxed);
                    atomic_store_explicit(&g_vi_gov_tier.good_since_ns, 0ull, memory_order_relaxed);
                    stepped = 1;
                    LOG("vi: Bowser emergency survival tier step-down %dx%d -> %dx%d (avail=%u MiB)",
                        k_buf_max_res[r][0], k_buf_max_res[r][1],
                        k_buf_max_res[r - 1u][0], k_buf_max_res[r - 1u][1],
                        (unsigned)avail);
                }
            } else {
                atomic_store_explicit(&g_vi_gov_tier.bad_since_ns, 0ull, memory_order_relaxed);
            }
        } else {
            int recovered = !dm_gov_is_precooling() && (avail == 0u || avail >= 1900u);
            if (recovered) {
                uint64_t since = atomic_load_explicit(&g_vi_gov_tier.good_since_ns, memory_order_relaxed);
                if (!since) {
                    atomic_store_explicit(&g_vi_gov_tier.good_since_ns, t ? t : 1ull, memory_order_relaxed);
                } else if (t >= since && t - since >= 30000000000ull) {
                    atomic_store_explicit(&g_vi_gov_tier.stepped, 0, memory_order_relaxed);
                    atomic_store_explicit(&g_vi_gov_tier.bad_since_ns, 0ull, memory_order_relaxed);
                    atomic_store_explicit(&g_vi_gov_tier.good_since_ns, 0ull, memory_order_relaxed);
                    stepped = 0;
                    LOG("vi: Bowser emergency survival tier restored -> %dx%d (avail=%u MiB)",
                        k_buf_max_res[r][0], k_buf_max_res[r][1], (unsigned)avail);
                }
            } else {
                atomic_store_explicit(&g_vi_gov_tier.good_since_ns, 0ull, memory_order_relaxed);
            }
        }
        if (stepped) return r - 1u;
    }
    return cap >= 0 && (uint32_t)cap < r ? (uint32_t)cap : r;
}
// The Great Ace Attorney Chronicles (SDK 10) lists up to 10 displays before opening the default one (main+0x808f08) and does not read the list. DisplayInfo is 0x60 bytes:
//   name[0x40], bool has a layer limit at +0x40, then u64 layer count limit, largest layer width and height. One display, "Default", as Horizon lists for an application.
// Star Fox sizes its docked window from the largest layer and clamps it to QueryDisplayBufferMaxResolution. Both replies use the same tier for Switch 2.
HLE_FORCE("_ZN2nn2vi12ListDisplaysEPNS0_11DisplayInfoEi", "list the Default display and its largest layer", int, h_vi_ListDisp, void *out, int n) {
    if (n <= 0 || !out) return 0;
    int w, h;
    uint32_t r = dm_sdk_ounce() ? buf_max_res(&w, &h) : 1;
    uint8_t *p = out; memset(p, 0, 0x60); strcpy((char *)p, "Default");
    p[0x40] = 1; uint64_t lim[3] = {1, (uint64_t)k_buf_max_res[r][0], (uint64_t)k_buf_max_res[r][1]}; memcpy(p + 0x48, lim, sizeof lim);
    static atomic_int once; if (!atomic_exchange(&once, 1)) LOG("vi::ListDisplays: \"Default\", largest layer %dx%d", k_buf_max_res[r][0], k_buf_max_res[r][1]);
    return 1;
}
HLE_FORCE("_ZN2nn2vi12DestroyLayerEPNS0_5LayerE", "destroy layer; host static object", void, h_vi_DestroyLayer, void *layer) { (void)layer; }
HLE_FORCE("_ZN2nn2vi12CloseDisplayEPNS0_7DisplayE", "close display; host static object", void, h_vi_CloseDisp, void *disp) { (void)disp; }
HLE_FORCE("_ZN2nn2vi8FinalizeEv", "display service shutdown; the host has no vi service", void, h_vi_Fini, void) {}

// ---------- Switch 2 SDKs: HDR, VRR and extended swap intervals ----------
// The SDK's versions check the display against its own default display object and forward the layer to vi2, whose layer object the host never made (Donkey Kong Bananza: a call
// through null from SetLayerNextHdrContentGamutMetadata, main+0x2036f4). HdrOutputFormat 0 = SDR, 1 = HDR10 PQ/BT.2020 (verified from SDK 22 DefaultDisplay::QueryHdrStatus);
// paper white is the BT.2408 reference, 203 nits (= 1.0 in Apple EDR). When DM_AUTO_HDR is enabled (1/curve or 2/neural, Ounce +), report native HDR10 so Switch 2 games render wide-gamut HDR directly.
__attribute__((weak)) float mtl_present_edr_headroom_get(void) { return 1.0f; }
static _Atomic int g_vi_hdr_active;
int dm_vi_hdr_active(void) { return atomic_load_explicit(&g_vi_hdr_active, memory_order_relaxed); }
static int parse_auto_hdr(const char *v) {
    if (!v || !*v || !strcasecmp(v, "off")) return 0;
    if (!strcasecmp(v, "neural")) return 2;
    if (!strcasecmp(v, "curve")) return 1;
    int n = atoi(v);
    return n == 2 ? 2 : (n != 0 ? 1 : 0);
}
HLE_FORCE("_ZN2nn2vi21QueryDisplayHdrStatusEPbPNS0_15HdrOutputFormatEPtPKNS0_7DisplayE", "display HDR status: HDR10 when DM_AUTO_HDR is enabled (1/curve or 2/neural), else SDR", Result, h_vi_HdrStatus,
          uint8_t *on, uint32_t *fmt, uint16_t *peak, const void *disp) {
    (void)disp;
    char ah_env[32];
    int hdr = parse_auto_hdr(front_env_copy("DM_AUTO_HDR", ah_env, sizeof ah_env) ? ah_env : NULL);
    atomic_store_explicit(&g_vi_hdr_active, hdr ? 1 : 0, memory_order_relaxed);
    if (hdr) {
        float hr = mtl_present_edr_headroom_get();
        uint16_t nits = hr > 1.2f ? (uint16_t)(hr * 203.0f < 400.0f ? 400.0f : hr * 203.0f > 1000.0f ? 1000.0f : hr * 203.0f) : 1000;
        if (on) *on = 1;
        if (fmt) *fmt = 1;
        if (peak) *peak = nits;
        static atomic_int once;
        if (!atomic_exchange(&once, 1)) LOG("vi::QueryDisplayHdrStatus: native HDR10 on (peak %u nits, paper white 203 nits, DM_AUTO_HDR=%d (%s))",
                                            (unsigned)nits, hdr, hdr == 2 ? "Neural" : "Curve");
        return RES_OK;
    }
    if (on) *on = 0; if (fmt) *fmt = 0; if (peak) *peak = 0; return RES_OK;
}
HLE_FORCE("_ZN2nn2vi25QueryDisplayHdrPaperWhiteEPtPKNS0_7DisplayE", "display HDR paper white: 203 nits (BT.2408)", Result, h_vi_PaperWhite, uint16_t *nits, const void *disp) {
    (void)disp; if (nits) *nits = 203; return RES_OK; }
HLE_FORCE("_ZN2nn2vi24QueryDisplayVrrSupportedEPbPKNS0_7DisplayE", "display VRR: not supported (fixed refresh rate)", Result, h_vi_VrrSupported, uint8_t *on, const void *disp) {
    (void)disp; if (on) *on = 0; return RES_OK; }
HLE_FORCE("_ZN2nn2vi23SetDisplayVrrCapabilityEPNS0_7DisplayEb", "display VRR capability: the host has no VRR", Result, h_vi_SetVrr, void *disp, unsigned on) {
    (void)disp; (void)on; return RES_OK; }
HLE_FORCE("_ZN2nn2vi36SetDisplay120HzRefreshRateCapabilityEPNS0_7DisplayEb", "display 120 Hz capability (SDK 22); the host paces presents at its own refresh rate", Result, h_vi_Set120Hz, void *disp, unsigned on) {
    (void)disp; (void)on; return RES_OK; }
// The largest display buffer (vi2 through the SDK, sdk+0x5e10c0, which the host does not serve: Result 0x272 and the output left as the game set it). BufferMaxResolution is
// 0 1280x720, 1 1920x1080, 2 2560x1440, 3 3840x2160 (Fire Emblem Fortune's Weave's own table, main+0x1abc2c0 / +0x1abc050). Fire Emblem Fortune's Weave sets 0 first, so the failed call
// told it 720p: it chose its 1280x720 DLSS network and rendered at 640x360, and the host scaled that to the window.
HLE_FORCE("_ZN2nn2vi31QueryDisplayBufferMaxResolutionEPNS0_19BufferMaxResolutionEPKNS0_7DisplayE", "largest display buffer: the Switch 2's screen handheld, the host display's docked",
          Result, h_vi_BufMaxRes, uint32_t *out, const void *disp) {
    (void)disp; int w, h; uint32_t r = buf_max_res(&w, &h);
    static atomic_int once;
    if (__builtin_expect(!atomic_load_explicit(&once, memory_order_relaxed), 0) && !atomic_exchange_explicit(&once, 1, memory_order_relaxed))
        LOG("vi::QueryDisplayBufferMaxResolution: %dx%d (%s, display %dx%d)", k_buf_max_res[r][0], k_buf_max_res[r][1], dm_opmode() == 1 ? "docked" : "handheld", w, h);
    if (out) *out = r; return RES_OK;
}
// The display's current refresh rate (vi2 through the SDK, which the host does not serve: every call was a failing round trip, the output left as the game set it). RefreshRate's
// first u32 is the rate in Hz: Fast Fusion asks at every frame's begin (main+0x120d0c in main+0x120ce0, build e76e60ef) and keeps 120 when it reads 120, else 60; Star Fox
// (main+0xba66474, +0xba69758) and Ocarina of Time (the overload with a flag, main+0x4dc164, +0x4dc210, +0x346c624, +0x3b4eab4) set 60 before they ask, and Ocarina's failure
// path stores 60 and false itself. Answered 60 Hz, not 120: the host paces the presents itself, and 120 could steer a game's script to a 120 fps path; the flag (what Ocarina's
// failure path clears) false. DM_VI_REFRESH_RATE=0 answers a failure as the unserved call did, for an A/B
static atomic_int g_vi_rate = -1;   // 1 answered, 0 failed (DM_VI_REFRESH_RATE=0); -1 until the first call reads the switch (t_vi_history sets it back)
static int vi_rate_on(void) {
    int r = atomic_load_explicit(&g_vi_rate, memory_order_relaxed);
    if (__builtin_expect(r >= 0, 1)) return r;
    const char *e = getenv("DM_VI_REFRESH_RATE"); r = !(e && !strcmp(e, "0")); atomic_store_explicit(&g_vi_rate, r, memory_order_relaxed);
    return r;
}
static Result vi_rate(uint32_t *hz, uint8_t *flag, const char *who) {
    int on = vi_rate_on();
    static atomic_int once;
    if (__builtin_expect(!atomic_load_explicit(&once, memory_order_relaxed), 0) && !atomic_exchange_explicit(&once, 1, memory_order_relaxed)) { if (on) LOG("vi::%s: 60 Hz (DM_VI_REFRESH_RATE=0: the call fails as unserved)", who); else LOG("vi::%s: DM_VI_REFRESH_RATE=0, the call fails as unserved and the game's own value stays", who); }
    if (!on) return 0x272;
    if (hz) *hz = 60;
    if (flag) *flag = 0;
    return RES_OK;
}
HLE_FORCE("_ZN2nn2vi30QueryDisplayCurrentRefreshRateEPNS0_11RefreshRateEPKNS0_7DisplayE", "display refresh rate: 60 Hz (the host paces its presents; vi2 is not served)", Result, h_vi_RefreshRate,
          uint32_t *out, const void *disp) { (void)disp; return vi_rate(out, NULL, "QueryDisplayCurrentRefreshRate"); }
HLE_FORCE("_ZN2nn2vi30QueryDisplayCurrentRefreshRateEPNS0_11RefreshRateEPbPKNS0_7DisplayE", "display refresh rate: 60 Hz and the flag false (the host paces its presents; vi2 is not served)", Result, h_vi_RefreshRateB,
          uint32_t *out, uint8_t *flag, const void *disp) { (void)disp; return vi_rate(out, flag, "QueryDisplayCurrentRefreshRate (with its flag)"); }
// The extended swap interval asks for a presentation rate between whole vsync intervals (VRR); when b > 60 (e.g. a 120 Hz base clock such as FF7 Remake's (4, 120) for 30 fps),
// convert to 60 Hz vsyncs (ceil(a * 60 / b)) even without VRR so stock 30 fps does not pace at 15 fps (nvnWindowSetPresentInterval(4) alone).
__attribute__((weak)) void nvn_set_vi_ext_interval_60hz(int itv);
HLE_FORCE("_ZN2nn2vi28SetLayerExtendedSwapIntervalEPNS0_5LayerEii", "layer extended swap interval: >60 Hz base converted to 60 Hz vsyncs; otherwise NVN's swap interval stays", Result, h_vi_ExtSwap,
          void *layer, int a, int b) {
    if (layer == &g_rec_layer) return RES_OK;
    int itv60 = (a > 0 && b > 60) ? (a * 60 + b - 1) / b : 0;
    if (nvn_set_vi_ext_interval_60hz) nvn_set_vi_ext_interval_60hz(itv60);
    static atomic_int once;
    if (!atomic_exchange(&once, 1)) {
        if (itv60 > 0) LOG("vi::SetLayerExtendedSwapInterval %d %d: >60 Hz base converted to %d 60 Hz vsync(s)", a, b, itv60);
        else LOG("vi::SetLayerExtendedSwapInterval %d %d: no VRR on the host, the NVN swap interval stays", a, b);
    }
    return RES_OK;
}
HLE_FORCE("_ZN2nn2vi30ClearLayerExtendedSwapIntervalEPNS0_5LayerE", "layer extended swap interval cleared", Result, h_vi_ExtSwapClear, void *layer) {
    (void)layer;
    if (nvn_set_vi_ext_interval_60hz) nvn_set_vi_ext_interval_60hz(0);
    return RES_OK;
}
HLE_FORCE("_ZN2nn2vi35SetLayerNextHdrContentGamutMetadataEPNS0_5LayerENS0_15HdrContentGamutE", "layer HDR metadata: SDR output, nothing to apply", Result, h_vi_HdrGamut, void *layer, int g) {
    (void)layer; (void)g; return RES_OK; }
HLE_FORCE("_ZN2nn2vi39SetLayerNextHdrToSdrToneMappingMetadataEPNS0_5LayerENS0_14HdrToneMappingE", "layer HDR metadata: SDR output, nothing to apply", Result, h_vi_HdrToneMap, void *layer, int m) {
    (void)layer; (void)m; return RES_OK; }
HLE_FORCE("_ZN2nn2vi52SetLayerNextHdrExtendedContentLuminanceRangeMetadataEPNS0_5LayerEtt", "layer HDR metadata: SDR output, nothing to apply", Result, h_vi_HdrExtLum,
          void *layer, uint32_t lo, uint32_t hi) { (void)layer; (void)lo; (void)hi; return RES_OK; }
HLE_FORCE("_ZN2nn2vi52SetLayerNextHdrStandardContentLuminanceRangeMetadataEPNS0_5LayerEtt", "layer HDR metadata: SDR output, nothing to apply", Result, h_vi_HdrStdLum,
          void *layer, uint32_t lo, uint32_t hi) { (void)layer; (void)lo; (void)hi; return RES_OK; }
// The rest of SDK 22's layer HDR metadata calls (the Bezier tone curve and the clears): the SDK forwards them through a table its graphics system fills, which is null on the host, so
// unanswered they call through null (Mario Kart World 1.8.0 sets the curve every frame, by pull request #1116)
HLE_FORCE("_ZN2nn2vi39SetLayerNextHdrAdjustableBezierMetadataEPNS0_5LayerEfff", "layer HDR metadata: SDR output, nothing to apply", Result, h_vi_HdrBezier,
          void *layer, float a, float b, float c) { (void)layer; (void)a; (void)b; (void)c; return RES_OK; }
HLE_FORCE("_ZN2nn2vi41ClearLayerNextHdrAdjustableBezierMetadataEPNS0_5LayerE", "layer HDR metadata cleared: SDR output", Result, h_vi_HdrBezierClear, void *layer) { (void)layer; return RES_OK; }
HLE_FORCE("_ZN2nn2vi37ClearLayerNextHdrContentGamutMetadataEPNS0_5LayerE", "layer HDR metadata cleared: SDR output", Result, h_vi_HdrGamutClear, void *layer) { (void)layer; return RES_OK; }
HLE_FORCE("_ZN2nn2vi41ClearLayerNextHdrToSdrToneMappingMetadataEPNS0_5LayerE", "layer HDR metadata cleared: SDR output", Result, h_vi_HdrToneMapClear, void *layer) { (void)layer; return RES_OK; }
