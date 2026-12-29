// Wave 64 Track 4 unit tests:
//   1. Virtual Switch 2 Nmouse & Jcms emulation (GetMergedNmouseHandle, GetNmouseStates, GetNmouseTypeSet,
//      2.5 s lift-off decay, physical Joy-Con 2 priority).
//   2. Late-attached NFP Amiibo event signaling (availability, activate, deactivate, lock-free delivery).
//   3. AudRen / AudioOut rel_sem teardown under count < initial without libdispatch SIGTRAP.
//   4. 39-bit hle_svc allocator layout fit under constrained Mac VA space.
#define DM_GAME_MEM_39BIT 1
#ifndef DM_GAME_DISPLAY_VERSIONS
#define DM_GAME_DISPLAY_VERSIONS {NULL, NULL}
#endif
#ifndef DM_GAME_DISPLAY_VERSION
#define DM_GAME_DISPLAY_VERSION "1.0.0"
#endif
#include "../dm.h"
#include "../front.h"
#include <assert.h>
#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int g_checks, g_fails;
#define CHECK(c, msg) do { g_checks++; if (!(c)) { g_fails++; fprintf(stderr, "FAIL: %s (line %d)\n", msg, __LINE__); } } while (0)

// ---- Shared controllable clock (real monotonic by default, mockable for deterministic 2.5 s lift-off tests) ----
static _Atomic int g_mock_clock_on;
static _Atomic uint64_t g_mock_now_ns = 1000000000ull;
static uint64_t real_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}
uint64_t now_ns(void) {
    return atomic_load_explicit(&g_mock_clock_on, memory_order_acquire)
        ? atomic_load_explicit(&g_mock_now_ns, memory_order_acquire)
        : real_now_ns();
}
uint64_t guest_ns(void) { return now_ns(); }
uint64_t guest_ns_at_host_time(uint64_t host_ns) { return host_ns; }
int guest_clock_pinned(void) { return 0; }
uint64_t dm_guest_frame(void) { return 0; }
static int g_opmode = 1;
int dm_opmode(void) { return g_opmode; }

// ---- Minimal objmap for hle_audio.c ----
static struct { const void *k; void *v; } g_objmap[64];
static pthread_mutex_t g_objmap_mu = PTHREAD_MUTEX_INITIALIZER;
void *objmap_get(const void *k) {
    pthread_mutex_lock(&g_objmap_mu);
    void *r = NULL;
    for (int i = 0; i < 64; i++) if (g_objmap[i].k == k) { r = g_objmap[i].v; break; }
    pthread_mutex_unlock(&g_objmap_mu);
    return r;
}
void objmap_put(const void *k, void *v) {
    pthread_mutex_lock(&g_objmap_mu);
    for (int i = 0; i < 64; i++) if (!g_objmap[i].k || g_objmap[i].k == k) { g_objmap[i].k = k; g_objmap[i].v = v; break; }
    pthread_mutex_unlock(&g_objmap_mu);
}
void *objmap_del(const void *k) {
    pthread_mutex_lock(&g_objmap_mu);
    void *r = NULL;
    for (int i = 0; i < 64; i++) if (g_objmap[i].k == k) { r = g_objmap[i].v; g_objmap[i].k = NULL; g_objmap[i].v = NULL; break; }
    pthread_mutex_unlock(&g_objmap_mu);
    return r;
}

// ---- System event stubs (used by hle_sdk16.c and hle_hid.c) ----
static _Atomic uint64_t g_ev_next = 100;
static _Atomic int g_ev_sig_count;
static _Atomic uint64_t g_ev_last_binding;
static _Atomic int g_ev_held_nfp_lock;
static pthread_mutex_t *g_nfp_mu_ref;
void hle_bind_system_event(void *g, int autoclear) {
    (void)autoclear;
    uint64_t b = atomic_fetch_add(&g_ev_next, 1);
    if (g) memcpy(g, &b, sizeof b);
}
uint64_t hle_system_event_binding(void *g) {
    uint64_t b = 0;
    if (g) memcpy(&b, g, sizeof b);
    return b;
}
void hle_signal_system_event(void *g) { (void)g; }
int hle_signal_bound_system_event(void *g) { (void)g; return 1; }
int hle_signal_system_event_binding(uint64_t b) {
    if (!b) return 0;
    if (g_nfp_mu_ref) {
        if (pthread_mutex_trylock(g_nfp_mu_ref) == 0) pthread_mutex_unlock(g_nfp_mu_ref);
        else atomic_fetch_add(&g_ev_held_nfp_lock, 1);
    }
    atomic_store(&g_ev_last_binding, b);
    atomic_fetch_add(&g_ev_sig_count, 1);
    return 1;
}
void hle_os_signal_event(void *ev) { (void)ev; }
int hle_os_event_is_bound(const void *ev) { (void)ev; return 0; }

// ---- Host stubs required by hle_hid.c, hle_sdk16.c, hle_audio.c, hle_svc.c ----
void dm_oe_execute(int index, const void *param, size_t n) { (void)index; (void)param; (void)n; }
void front_web_shot(const char *path) { (void)path; }
int front_ctrl_support(int min, int max) { (void)min; (void)max; return -1; }
void (*_Atomic dm_touch_observer)(const dm_touch *t, int n);
void dm_touch_set(const dm_touch *t, int n) { (void)t; (void)n; }
void dm_touch_script(const dm_touch *t, int n) { (void)t; (void)n; }
int touch_fill_n(void *out, int max, uint64_t now, int points) { (void)out; (void)max; (void)now; (void)points; return 0; }
int gesture_fill(void *out, int n, uint64_t now) { (void)out; (void)n; (void)now; return 0; }
void dm_gfx_shot_at(long frame, const char *path) { (void)frame; (void)path; }
void dm_gfx_texlist(int target) { (void)target; }
void dm_gfx_restop(void) {}
void dm_gfx_memtrim(void) {}
void dm_gfx_texraw(uint64_t serial, const char *path) { (void)serial; (void)path; }
void dm_ctl_peek(uint64_t a, int n) { (void)a; (void)n; }
void crash_dump_now(const char *why) { (void)why; }
void dm_ctl_memdump(uint64_t a, uint64_t n, const char *path) { (void)a; (void)n; (void)path; }
void dm_ctl_cvar_i32(uint64_t off, int32_t v) { (void)off; (void)v; }
void dm_ctl_cvar_f32(uint64_t off, float v) { (void)off; (void)v; }
void dm_gfx_texdump_next(const char *path) { (void)path; }
void dm_gfx_passdump_next(long n) { (void)n; }
void dm_gfx_addr_note(uint64_t a, char *note, size_t n) { (void)a; if (n) note[0] = 0; }
void dm_gfx_bufsnap(const char *key, uint64_t a, size_t n, const char *path) { (void)key; (void)a; (void)n; (void)path; }
void probe_atrace(uint64_t lo, uint64_t n) { (void)lo; (void)n; }
void dm_applet_enter(const char *name) { (void)name; }
void dm_applet_leave(void) {}
void dm_audio_device_changed(void) {}
void dm_host_helper_qos(qos_class_t q) { (void)q; }
int dm_nvn_vsync_hz(void) { return 60; }
int dm_sdk_ounce(void) { return 0; }
int dm_sdk_major(void) { return 21; }
int dm_nvn_mem_is_shared(uint64_t addr, uint64_t size) { (void)addr; (void)size; return 0; }
void dm_nvn_dirty_invalidate(uint64_t addr, uint64_t size) { (void)addr; (void)size; }
uint64_t dm_guest_file_min_free(void) { return 0; }
const char *dm_guest_file_dir(void) { return NULL; }
int hle_fs_save_mounted(void) { return 0; }
module_t *module_of(const void *p) { (void)p; return NULL; }
int g_nmod;
static module_t g_mod_storage[16];
module_t *g_mod = g_mod_storage;
void *guest_sym(const char *n) { (void)n; return NULL; }
int dm_display_link_active(void) { return 0; }
uint64_t dm_display_link_wait(uint64_t last) { (void)last; return 0; }
int dm_present_fps_cap(void) { return 60; }
void dm_thread_sleep_ns(uint64_t ns) { (void)ns; }
void dm_thread_yield(void) {}
void dm_backtrace(uint64_t fp) { (void)fp; }
int hle_thread_current_core(void) { return 0; }
int hle_thread_current_priority(void) { return 16; }
uint32_t hle_thread_current_handle(void) { return 1; }
int hle_svc_wait_sync(uint32_t *out, const uint32_t *handles, int n, int64_t timeout) { (void)out; (void)handles; (void)n; (void)timeout; return 0; }
int hle_svc_signal_event(uint32_t h) { (void)h; return 0; }
int hle_svc_clear_event(uint32_t h) { (void)h; return 0; }
int hle_svc_close_handle(uint32_t h) { (void)h; return 0; }
int hle_svc_create_thread(uint32_t *out, uint64_t entry, uint64_t arg, uint64_t sp, int prio, int core) { (void)out; (void)entry; (void)arg; (void)sp; (void)prio; (void)core; return 0; }
int hle_svc_start_thread(uint32_t h) { (void)h; return 0; }
void hle_svc_exit_thread(void) {}
int hle_svc_set_thread_prio(uint32_t h, int prio) { (void)h; (void)prio; return 0; }
int hle_svc_get_thread_prio(int *out, uint32_t h) { (void)h; if (out) *out = 16; return 0; }
int hle_svc_get_thread_core_mask(int *ideal, uint64_t *aff, uint32_t h) { (void)h; if (ideal) *ideal = 0; if (aff) *aff = 1; return 0; }
int hle_svc_set_thread_core_mask(uint32_t h, int ideal, uint64_t aff) { (void)h; (void)ideal; (void)aff; return 0; }
int hle_svc_wait_addr(uint64_t addr, uint32_t op, uint32_t val, int64_t timeout) { (void)addr; (void)op; (void)val; (void)timeout; return 0; }
int hle_svc_signal_addr(uint64_t addr, uint32_t op, uint32_t val, int32_t count) { (void)addr; (void)op; (void)val; (void)count; return 0; }
int hle_svc_arbitrate_lock(uint32_t wait_h, uint64_t addr, uint32_t self_h) { (void)wait_h; (void)addr; (void)self_h; return 0; }
int hle_svc_arbitrate_unlock(uint64_t addr) { (void)addr; return 0; }
int hle_svc_wait_condvar(uint64_t cv, uint64_t mu, uint32_t self_h, int64_t timeout) { (void)cv; (void)mu; (void)self_h; (void)timeout; return 0; }
void hle_svc_signal_condvar(uint64_t cv, int32_t count) { (void)cv; (void)count; }
int hle_svc_get_thread_id(uint64_t *out, uint32_t h) { (void)h; if (out) *out = 1; return 0; }
int hle_svc_set_thread_activity(uint32_t h, uint32_t act) { (void)h; (void)act; return 0; }
void hle_svc_cancel_sync(uint32_t h) { (void)h; }
void hle_svc_sleep_thread(int64_t ns) { (void)ns; }
int hle_svc_create_transfer_memory(uint32_t *out, uint64_t addr, uint64_t size, uint32_t perm) { (void)out; (void)addr; (void)size; (void)perm; return 0; }
int hle_svc_create_shared_memory(uint32_t *out, uint64_t size, uint32_t perm, uint32_t other) { (void)out; (void)size; (void)perm; (void)other; return 0; }
int hle_svc_map_shared_memory(uint32_t h, uint64_t addr, uint64_t size, uint32_t perm) { (void)h; (void)addr; (void)size; (void)perm; return 0; }
int hle_svc_unmap_shared_memory(uint32_t h, uint64_t addr, uint64_t size) { (void)h; (void)addr; (void)size; return 0; }
int hle_svc_map_transfer_memory(uint32_t h, uint64_t addr, uint64_t size, uint32_t perm) { (void)h; (void)addr; (void)size; (void)perm; return 0; }
int hle_svc_unmap_transfer_memory(uint32_t h, uint64_t addr, uint64_t size) { (void)h; (void)addr; (void)size; return 0; }
int hle_svc_connect_named_port(uint32_t *out, const char *name) { (void)out; (void)name; return 0; }
int hle_svc_send_sync_request(uint32_t h) { (void)h; return 0; }
void hle_svc_break(uint32_t reason, uint64_t a, uint64_t b) { (void)reason; (void)a; (void)b; }
void hle_svc_output_debug_string(const char *s, size_t n) { (void)s; (void)n; }
int dm_svc_dispatch_extra(uint32_t n, uint64_t *r) { (void)n; (void)r; return -1; }
void dm_thread_register_stack(void *lo, void *hi) { (void)lo; (void)hi; }
void dm_thread_unregister_stack(void *lo) { (void)lo; }
void dm_guest_stack_mark_unmapped(uint64_t addr, uint64_t size) { (void)addr; (void)size; }
void dm_audio_mix_update(void) {}
__thread _Atomic int dm_host_work;
uint64_t g_t0_ns;
struct dm_flags g_flag;
void dm_ctl_scale(double f) { (void)f; }
uint64_t dm_entropy64(void) { return 0x123456789abcdef0ull; }
int dm_game_imports(const char *prefix) { (void)prefix; return 0; }
void dm_gfx_pressure(int level) { (void)level; }
void dm_guest_write_prepare(void *addr, size_t len) { (void)addr; (void)len; }
int dm_ue_heap_owns(uint64_t a, uint64_t n) { (void)a; (void)n; return 0; }
void gate_obs_set(int id, void (*fn)(uint64_t *regs, int param)) { (void)id; (void)fn; }
void guest_clock_read_wait(void) {}
uint64_t guest_ticks(void) { return 0; }
void hlecount_svc(int num) { (void)num; }
int svc_thread(int num, uint64_t *regs) { (void)num; (void)regs; return 0; }
int thr_limit_used(void) { return 0; }

// ---- Include the 4 production modules directly ----
#include "../hle_hid.c"
#include "../hle_sdk16.c"
#include "../hle_audio.c"

static size_t g_svc_mmap_limit;
static void *w64_svc_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    if (g_svc_mmap_limit && len > g_svc_mmap_limit) { errno = ENOMEM; return MAP_FAILED; }
    return mmap(addr, len, prot, flags, fd, off);
}
#define mmap w64_svc_mmap
#include "../hle_svc.c"
#undef mmap

// ---- Test 1: Virtual Switch 2 Nmouse & Jcms ----
static void test_nmouse(void) {
    atomic_store(&g_mock_now_ns, 1000000000ull);
    atomic_store(&g_mock_clock_on, 1);

    uint32_t ids[2] = {0, NPAD_HANDHELD};
    h_hid_SetIds(ids, 2);
    dm_pad_players(1);

    uint64_t nh[4] = {0}, std_h = 7, merged_h = 99;
    uint32_t types = 99;
    NmouseState st[4];
    JcmsState jst[4];
    int count = -1, rw = 0, rh = 0;

    CHECK(!dm_joy_mouse_wanted(), "nmouse not wanted before init");
    CHECK(!dm_joy_mouse_physical_active(), "no physical Joy-Con 2 active initially");
    h_hid_NmouseInit(NULL, 0, 1920, 1080);
    h_hid_NmouseGetRange(&rw, &rh);
    CHECK(dm_joy_mouse_wanted() && rw == 1920 && rh == 1080, "InitializeNmouse enables wanted and stores range");
    CHECK(h_hid_NmouseMerged(&merged_h) == 1 && merged_h == 0, "GetMergedNmouseHandle returns 0");
    CHECK(h_hid_NmouseHandles(nh, 4, 0) == 0, "no virtual handle before first host mouse event");
    CHECK(!h_hid_NmouseStd(&std_h) && std_h == 7, "no standard mouse handle before first event");
    CHECK(h_hid_NmouseTypes(&types, 0) == 1 && types == 0u, "GetNmouseTypeSet is 0 before first event");
    CHECK(h_hid_NmouseStates(&count, st, 4, 0) == 1 && count == 0, "GetNmouseStates count is 0 before first event");
    uint32_t hr = h_hid_JcmsHandle(&(uint32_t){0}, &(uint32_t){1});
    CHECK(h_hid_JcmsStates(jst, 4, &hr) == 0, "GetJcmsStates returns 0 before first event");

    // First absolute placement + surface contact
    dm_host_mouse(0.5f, 0.5f, 0.f, 0.f, 0, 0, 0, DM_HOST_MOUSE_FLAG_ABS | DM_HOST_MOUSE_FLAG_SURFACE);
    CHECK(h_hid_NmouseHandles(nh, 4, 0) == 1 && nh[0] == NMOUSE_HOST_HANDLE, "virtual handle exposed for player 1");
    CHECK(h_hid_NmouseHandles(nh, 4, NPAD_HANDHELD) == 1 && nh[0] == NMOUSE_HOST_HANDLE, "virtual handle exposed for handheld npad");
    CHECK(h_hid_NmouseStd(&std_h) && std_h == NMOUSE_HOST_HANDLE, "GetStandardMouseNmouseHandle returns virtual handle");
    CHECK(h_hid_NmouseEnable(NMOUSE_HOST_HANDLE, 1), "EnableNmousePointer accepts active virtual handle");
    CHECK(h_hid_NmouseTypes(&types, NMOUSE_HOST_HANDLE) == 1 && types == 4u, "GetNmouseTypeSet reports standard mouse (4) for virtual handle");
    CHECK(h_hid_NmouseTypes(&types, 0) == 1 && types == 4u, "GetNmouseTypeSet reports standard mouse (4) for merged handle 0");

    // Relative movement + wheel + click accumulation
    dm_host_mouse(0.f, 0.f, 10.f, -4.f, 0, 2, DM_HOST_MOUSE_LEFT, DM_HOST_MOUSE_FLAG_REL | DM_HOST_MOUSE_FLAG_SURFACE);
    dm_host_mouse(0.f, 0.f, 6.f, 8.f, 1, -1, DM_HOST_MOUSE_LEFT | DM_HOST_MOUSE_RIGHT, DM_HOST_MOUSE_FLAG_REL | DM_HOST_MOUSE_FLAG_SURFACE);
    CHECK(h_hid_NmouseStates(&count, st, 4, 0) == 1 && count == 3, "GetNmouseStates on merged handle 0 returns 3 samples newest first");
    CHECK(st[0].sampling == 3 && st[0].dx == 6 && st[0].dy == 8 && st[0].wheel_x == 1 && st[0].wheel_y == -1 && st[0].buttons == 3u && st[0].attributes == 3u,
          "newest NmouseState reflects latest delta, wheel, buttons, connected+surface");
    CHECK(st[1].sampling == 2 && st[1].dx == 10 && st[1].dy == -4 && st[1].buttons == 1u, "second NmouseState reflects previous sample");

    NmouseState single = {0};
    CHECK(h_hid_NmouseState(&single, 0), "GetNmouseState readable via merged handle 0");
    CHECK(single.dx == 16 && single.dy == 4 && single.wheel_x == 1 && single.wheel_y == 1 && single.buttons == 3u,
          "GetNmouseState returns accumulated deltas across events");
    CHECK(h_hid_NmouseState(&single, 0) && single.dx == 0 && single.dy == 0 && single.wheel_x == 0 && single.wheel_y == 0,
          "GetNmouseState clears delta accumulators after read");

    // Virtual Jcms states (DK Bananza path)
    int jc = h_hid_JcmsStates(jst, 4, &hr);
    CHECK(jc == 3 && jst[0].sampling == 3 && jst[0].dx == 24 && jst[0].dy == 32 && jst[0].attributes == (DM_JOYMOUSE_CONNECTED | DM_JOYMOUSE_ON_SURFACE),
          "GetJcmsStates returns scaled virtual Jcms samples newest first");

    // Held button suppresses 2.5 s lift-off decay
    atomic_fetch_add(&g_mock_now_ns, 3000000000ull);
    CHECK(h_hid_NmouseStates(&count, st, 1, 0) == 1 && count == 1 && st[0].attributes == 3u,
          "held mouse button suppresses 2.5 s lift-off decay");

    // Release buttons -> 2.5 s lift-off decay clears on-surface bit at >= 2500 ms
    dm_host_mouse(0.f, 0.f, 0.f, 0.f, 0, 0, 0, DM_HOST_MOUSE_FLAG_REL | DM_HOST_MOUSE_FLAG_SURFACE);
    atomic_fetch_add(&g_mock_now_ns, 2499000000ull);
    CHECK(h_hid_NmouseStates(&count, st, 1, 0) == 1 && count == 1 && (st[0].attributes & 1u) == 1u,
          "virtual Nmouse stays on surface at 2499 ms");
    CHECK(h_hid_JcmsStates(jst, 1, &hr) == 1 && (jst[0].attributes & DM_JOYMOUSE_ON_SURFACE) != 0,
          "virtual Jcms stays on surface at 2499 ms");
    atomic_fetch_add(&g_mock_now_ns, 2000000ull);
    CHECK(h_hid_NmouseStates(&count, st, 1, 0) == 1 && count == 1 && st[0].attributes == 2u,
          "virtual Nmouse clears on-surface bit after 2.5 s idle while staying connected");
    CHECK(h_hid_JcmsStates(jst, 1, &hr) == 1 && jst[0].attributes == DM_JOYMOUSE_CONNECTED,
          "virtual Jcms clears on-surface bit after 2.5 s idle while staying connected");

    // Physical Joy-Con 2 priority preempts virtual mouse across Nmouse & Jcms
    dm_joy_mouse(0, 1, 12, -8, DM_JOYMOUSE_CONNECTED | DM_JOYMOUSE_ON_SURFACE);
    CHECK(dm_joy_mouse_physical_active() == 1, "dm_joy_mouse_physical_active reports 1 once physical Joy-Con 2 reports");
    CHECK(h_hid_NmouseHandles(nh, 4, 0) == 1 && nh[0] != NMOUSE_HOST_HANDLE && (nh[0] & 0xffffull) == 0x0001ull,
          "physical Joy-Con 2 preempts virtual handle in GetNmouseHandles");
    CHECK(!h_hid_NmouseStd(&std_h), "GetStandardMouseNmouseHandle yields while physical Joy-Con 2 is connected");
    CHECK(h_hid_NmouseTypes(&types, 0) == 1 && types == 2u, "GetNmouseTypeSet(0) switches to Joy-Con Right (2)");
    CHECK(h_hid_JcmsStates(jst, 4, &hr) == 1 && jst[0].dx == 12 && jst[0].dy == -8,
          "GetJcmsStates returns physical Joy-Con 2 samples instead of virtual samples");

    atomic_store(&g_mock_clock_on, 0);
}

static void test_nmouse_dual_hand(void) {
    atomic_store(&g_mock_now_ns, 2000000000ull);
    atomic_store(&g_mock_clock_on, 1);

    // Clear physical/virtual state left over by test_nmouse()
    pthread_mutex_lock(&g_jcms_mu);
    memset(g_jcms_n, 0, sizeof g_jcms_n);
    memset(g_nm_state, 0, sizeof g_nm_state);
    memset(g_vm_jcms_n, 0, sizeof g_vm_jcms_n);
    memset(g_vm_jcms_on_surface, 0, sizeof g_vm_jcms_on_surface);
    memset(g_vm_jcms_active_ns, 0, sizeof g_vm_jcms_active_ns);
    g_vm_buttons = 0;
    pthread_mutex_unlock(&g_jcms_mu);

    uint32_t hl = h_hid_JcmsHandle(&(uint32_t){0}, &(uint32_t){0});
    uint32_t hr = h_hid_JcmsHandle(&(uint32_t){0}, &(uint32_t){1});
    JcmsState jl[4], jr[4];

    // Left-hand flag routes dm_host_mouse to side 0 (Left) without changing side 1 (Right)
    dm_host_mouse(0.f, 0.f, 4.f, -2.f, 0, 0, 0, DM_HOST_MOUSE_FLAG_REL | DM_HOST_MOUSE_FLAG_SURFACE | DM_HOST_MOUSE_FLAG_LEFT_HAND);
    int nl = h_hid_JcmsStates(jl, 4, &hl);
    int nr = h_hid_JcmsStates(jr, 4, &hr);
    CHECK(nl == 1 && jl[0].dx == 16 && jl[0].dy == -8 && jl[0].attributes == (DM_JOYMOUSE_CONNECTED | DM_JOYMOUSE_ON_SURFACE),
          "DM_HOST_MOUSE_FLAG_LEFT_HAND routes virtual Jcms to side 0 (Left)");
    CHECK(nr == 0, "DM_HOST_MOUSE_FLAG_LEFT_HAND leaves side 1 (Right) empty");

    // Independent dual-hand Jcms strokes (Dual Trackpad Split L/R path)
    dm_host_mouse_jcms(0, -5.f, 3.f, DM_HOST_MOUSE_FLAG_REL | DM_HOST_MOUSE_FLAG_SURFACE);
    dm_host_mouse_jcms(1, 7.f, -4.f, DM_HOST_MOUSE_FLAG_REL | DM_HOST_MOUSE_FLAG_SURFACE);
    nl = h_hid_JcmsStates(jl, 4, &hl);
    nr = h_hid_JcmsStates(jr, 4, &hr);
    CHECK(nl == 2 && jl[0].dx == -20 && jl[0].dy == 12 && (jl[0].attributes & DM_JOYMOUSE_ON_SURFACE) != 0,
          "dm_host_mouse_jcms(0) drives Left Jcms independently");
    CHECK(nr == 1 && jr[0].dx == 28 && jr[0].dy == -16 && (jr[0].attributes & DM_JOYMOUSE_ON_SURFACE) != 0,
          "dm_host_mouse_jcms(1) drives Right Jcms independently");

    // Lifting Left hand clears Left on-surface immediately while Right stays on surface
    dm_host_mouse_jcms(0, 0.f, 0.f, DM_HOST_MOUSE_FLAG_REL);
    nl = h_hid_JcmsStates(jl, 1, &hl);
    nr = h_hid_JcmsStates(jr, 1, &hr);
    CHECK(nl == 1 && jl[0].attributes == DM_JOYMOUSE_CONNECTED,
          "lifting Left hand clears Left on-surface bit immediately");
    CHECK(nr == 1 && jr[0].attributes == (DM_JOYMOUSE_CONNECTED | DM_JOYMOUSE_ON_SURFACE),
          "lifting Left hand leaves Right on-surface bit active");

    // 2.5 s lift-off decay clears Right side on-surface bit
    atomic_fetch_add(&g_mock_now_ns, 2500000000ull);
    nr = h_hid_JcmsStates(jr, 1, &hr);
    CHECK(nr == 1 && jr[0].attributes == DM_JOYMOUSE_CONNECTED,
          "2.5 s lift-off decay clears Right virtual Jcms on-surface bit");

    // Re-activate both, then RESET clears both sides
    dm_host_mouse_jcms(0, 2.f, 2.f, DM_HOST_MOUSE_FLAG_REL | DM_HOST_MOUSE_FLAG_SURFACE);
    dm_host_mouse_jcms(1, 2.f, 2.f, DM_HOST_MOUSE_FLAG_REL | DM_HOST_MOUSE_FLAG_SURFACE);
    dm_host_mouse(0.f, 0.f, 0.f, 0.f, 0, 0, 0, DM_HOST_MOUSE_FLAG_RESET);
    nl = h_hid_JcmsStates(jl, 1, &hl);
    nr = h_hid_JcmsStates(jr, 1, &hr);
    CHECK(nl == 1 && jl[0].attributes == DM_JOYMOUSE_CONNECTED && nr == 1 && jr[0].attributes == DM_JOYMOUSE_CONNECTED,
          "DM_HOST_MOUSE_FLAG_RESET clears both virtual Jcms sides");

    // Physical Joy-Con 2 preempts virtual Jcms on Left (side 0) as well
    dm_joy_mouse(0, 0, 9, -9, DM_JOYMOUSE_CONNECTED | DM_JOYMOUSE_ON_SURFACE);
    dm_joy_mouse(0, 1, 12, -8, DM_JOYMOUSE_CONNECTED | DM_JOYMOUSE_ON_SURFACE);
    nl = h_hid_JcmsStates(jl, 4, &hl);
    nr = h_hid_JcmsStates(jr, 4, &hr);
    CHECK(nl == 1 && jl[0].dx == 9 && jl[0].dy == -9, "physical Left Joy-Con 2 preempts virtual Left Jcms");
    CHECK(nr == 1 && jr[0].dx == 12 && jr[0].dy == -8, "physical Right Joy-Con 2 preempts virtual Right Jcms");

    atomic_store(&g_mock_clock_on, 0);
}

// ---- Test 2: Late-attached NFP Amiibo events ----
static void test_nfp_late_events(void) {
    g_nfp_mu_ref = &g_nfp_mu;
    atomic_store(&g_mock_now_ns, 5000000000ull);
    atomic_store(&g_mock_clock_on, 1);

    char dir[] = "/tmp/w64_nfp_XXXXXX";
    CHECK(mkdtemp(dir) != NULL, "create temp dir for NFP test");
    setenv("DM_SYSTEM_DIR", dir, 1);
    char bin_path[256];
    snprintf(bin_path, sizeof bin_path, "%s/Zelda.bin", dir);
    uint8_t raw[540];
    memset(raw, 0, sizeof raw);
    raw[0] = 0x04; raw[1] = 0x22; raw[2] = 0x33; raw[4] = 0x44; raw[5] = 0x55; raw[6] = 0x66; raw[7] = 0x77;
    raw[0x0C] = 0xF1; raw[0x0D] = 0x10; raw[0x0E] = 0xFF; raw[0x0F] = 0xEE;
    raw[0x54] = 0x01; raw[0x55] = 0x00; raw[0x56] = 0x00; raw[0x57] = 0x09;
    raw[0x58] = 0x03; raw[0x59] = 0x4B; raw[0x5A] = 0x01; raw[0x5B] = 0x02;
    FILE *f = fopen(bin_path, "wb");
    CHECK(f && fwrite(raw, 1, sizeof raw, f) == sizeof raw, "write synthetic 540-byte amiibo .bin");
    if (f) fclose(f);

    NfpDeviceHandle h = { .id = NFP_DEVICE_ID };
    uint64_t ev_avail = 0, ev_on = 0, ev_off = 0;

    h_nfp_Init();
    atomic_store(&g_ev_sig_count, 0);
    atomic_store(&g_ev_held_nfp_lock, 0);

    // Scan and start detection BEFORE attaching any events
    CHECK(dm_amiibo_scan(bin_path) == 1 && h_nfp_Start(&h) == RES_OK && h_nfp_State(&h) == NFP_STATE_FOUND,
          "amiibo scanned and found before events are attached");
    CHECK(atomic_load(&g_ev_sig_count) == 0, "no signals before attaching events");

    // Late AttachAvailabilityChangeEvent while tag is present -> signals immediately
    h_nfp_AttachAvail(&ev_avail);
    CHECK(atomic_load(&g_ev_sig_count) == 1 && atomic_load(&g_ev_last_binding) == ev_avail,
          "late AttachAvailabilityChangeEvent signals immediately while tag is present");

    // Late AttachActivateEvent while FOUND -> signals immediately
    CHECK(h_nfp_AttachAct(&ev_on, &h) == RES_OK, "late AttachActivateEvent while FOUND succeeds");
    CHECK(atomic_load(&g_ev_sig_count) == 2 && atomic_load(&g_ev_last_binding) == ev_on,
          "late AttachActivateEvent signals immediately when FOUND");

    // Late AttachDeactivateEvent while FOUND -> must NOT fire
    CHECK(h_nfp_AttachDeact(&ev_off, &h) == RES_OK && atomic_load(&g_ev_sig_count) == 2,
          "late AttachDeactivateEvent does not fire while FOUND");

    // Mount -> late AttachActivateEvent while MOUNTED -> signals immediately
    CHECK(h_nfp_Mount(&h, 0, 3) == RES_OK && h_nfp_State(&h) == NFP_STATE_MOUNTED, "mount succeeds");
    atomic_store(&g_ev_sig_count, 0);
    CHECK(h_nfp_AttachAct(&ev_on, &h) == RES_OK && atomic_load(&g_ev_sig_count) == 1 && atomic_load(&g_ev_last_binding) == ev_on,
          "late AttachActivateEvent signals immediately when MOUNTED");

    // Late AttachDeactivateEvent while REMOVED -> signals immediately
    h_nfp_Stop(&h);
    h_nfp_Fini();
    h_nfp_Init();
    atomic_store(&g_ev_sig_count, 0);
    CHECK(dm_amiibo_scan(bin_path) == 1 && h_nfp_Start(&h) == RES_OK && h_nfp_State(&h) == NFP_STATE_FOUND,
          "fresh scan found without events");
    dm_amiibo_remove();
    CHECK(h_nfp_State(&h) == NFP_STATE_REMOVED && atomic_load(&g_ev_sig_count) == 0,
          "tag removed before deactivate event attached");
    CHECK(h_nfp_AttachDeact(&ev_off, &h) == RES_OK && atomic_load(&g_ev_sig_count) == 1 && atomic_load(&g_ev_last_binding) == ev_off,
          "late AttachDeactivateEvent signals immediately when REMOVED");
    CHECK(h_nfp_AttachAct(&ev_on, &h) == RES_OK && atomic_load(&g_ev_sig_count) == 1,
          "late AttachActivateEvent does not fire when REMOVED");

    // Attaching while SEARCH with no tag must not fire spuriously
    h_nfp_Stop(&h);
    h_nfp_Start(&h);
    atomic_store(&g_ev_sig_count, 0);
    h_nfp_AttachAvail(&ev_avail);
    CHECK(h_nfp_State(&h) == NFP_STATE_SEARCH && h_nfp_AttachAct(&ev_on, &h) == RES_OK && h_nfp_AttachDeact(&ev_off, &h) == RES_OK && atomic_load(&g_ev_sig_count) == 0,
          "attaching NFP events while SEARCH with no tag does not fire spuriously");
    CHECK(atomic_load(&g_ev_held_nfp_lock) == 0, "NFP events are never signaled while holding g_nfp_mu");

    h_nfp_Stop(&h);
    h_nfp_Fini();
    unlink(bin_path);
    rmdir(dir);
    g_nfp_mu_ref = NULL;
    atomic_store(&g_mock_clock_on, 0);
}

// ---- Test 3: AudRen / AudioOut rel_sem teardown under count < initial without SIGTRAP ----
typedef struct {
    void *pcm;
    _Atomic int entered;
    _Atomic int exited;
    uint64_t elapsed_ms;
} rel_wait_ctx;

static void *rel_wait_worker(void *arg) {
    rel_wait_ctx *c = arg;
    uint64_t t0 = real_now_ns();
    atomic_store_explicit(&c->entered, 1, memory_order_release);
    dm_pcmout_wait(c->pcm, 10000);
    c->elapsed_ms = (real_now_ns() - t0) / 1000000ull;
    atomic_store_explicit(&c->exited, 1, memory_order_release);
    return NULL;
}

typedef struct {
    dispatch_semaphore_t sem;
    _Atomic int entered;
    _Atomic int exited;
} raw_sem_ctx;

static void *raw_sem_worker(void *arg) {
    raw_sem_ctx *c = arg;
    atomic_store_explicit(&c->entered, 1, memory_order_release);
    dispatch_semaphore_wait(c->sem, dispatch_time(DISPATCH_TIME_NOW, 10000LL * 1000000LL));
    atomic_store_explicit(&c->exited, 1, memory_order_release);
    return NULL;
}

static void test_rel_sem_teardown(void) {
    setenv("DM_AUDIO_SILENT", "1", 1);

    // 3a: Close pcmout while a render thread is actively blocked in dm_pcmout_wait (rel_sem count == -1 < 0)
    void *pcm = dm_pcmout_open(2);
    CHECK(pcm != NULL, "dm_pcmout_open succeeds");
    aout *a = ao(pcm);
    CHECK(a && a->rel_box && a->rel_sem == a->rel_box->sem, "pcmout initializes rel_box and rel_sem");

    rel_wait_ctx wctx = { .pcm = pcm };
    pthread_t th;
    CHECK(pthread_create(&th, NULL, rel_wait_worker, &wctx) == 0, "spawn blocked dm_pcmout_wait thread");
    for (int i = 0; i < 200 && atomic_load_explicit(&a->rel_box->waiters, memory_order_acquire) == 0; i++) usleep(1000);
    usleep(5000);   // let thread enter dispatch_semaphore_wait so count < initial (0)
    CHECK(atomic_load_explicit(&a->rel_box->waiters, memory_order_acquire) == 1 && !atomic_load(&wctx.exited),
          "waiter is actively blocked inside dispatch_semaphore_wait (count < initial)");

    dm_pcmout_close(pcm);
    CHECK(pthread_join(th, NULL) == 0, "blocked waiter thread joined after dm_pcmout_close without SIGTRAP");
    CHECK(atomic_load(&wctx.exited) == 1 && wctx.elapsed_ms < 2000,
          "dm_pcmout_close woke blocked rel_sem waiter promptly without SIGTRAP");

    // 3b: dm_pcmout_wake wakes blocked waiter cleanly before close
    void *pcm2 = dm_pcmout_open(2);
    rel_wait_ctx wctx2 = { .pcm = pcm2 };
    CHECK(pthread_create(&th, NULL, rel_wait_worker, &wctx2) == 0, "spawn second dm_pcmout_wait thread");
    for (int i = 0; i < 200 && atomic_load_explicit(&ao(pcm2)->rel_box->waiters, memory_order_acquire) == 0; i++) usleep(1000);
    usleep(5000);
    dm_pcmout_wake(pcm2);
    CHECK(pthread_join(th, NULL) == 0 && atomic_load(&wctx2.exited) == 1 && wctx2.elapsed_ms < 2000,
          "dm_pcmout_wake wakes blocked waiter promptly");
    dm_pcmout_close(pcm2);
    dm_pcmout_close(NULL);

    // 3c: Direct aout_free with raw rel_sem (no rel_box) while count < initial (blocked waiter)
    aout *raw = calloc(1, sizeof *raw);
    pthread_mutex_init(&raw->m, NULL);
    raw->rel_sem = dispatch_semaphore_create(0);
    dispatch_retain(raw->rel_sem);   // test retains for worker safety while aout_free releases its ref
    raw_sem_ctx rctx = { .sem = raw->rel_sem };
    CHECK(pthread_create(&th, NULL, raw_sem_worker, &rctx) == 0, "spawn raw rel_sem waiter");
    for (int i = 0; i < 200 && !atomic_load_explicit(&rctx.entered, memory_order_acquire); i++) usleep(1000);
    usleep(5000);
    aout_free(raw);
    CHECK(pthread_join(th, NULL) == 0 && atomic_load(&rctx.exited) == 1,
          "aout_free drains raw rel_sem below initial count and wakes waiter without SIGTRAP");
    dispatch_release(rctx.sem);
}

// ---- Test 4: 39-bit hle_svc allocator layout fit ----
static uint64_t svc_info(uint32_t id) {
    uint64_t r[8] = {0, id, 0, 0};
    assert(svc_dispatch(0x29, r, 0) == 0);
    return r[1];
}

static void test_svc_39bit_layout(void) {
#if !TARGET_OS_IPHONE
    // 4a: Constrained VA gap (only DM_GAME_MEM_RESERVE fits) must reduce Mac 2 GiB stack down to DM_GAME_MEM_STACK and stay below 2^39
    {
        pid_t p = fork();
        CHECK(p >= 0, "fork child for constrained 39-bit layout");
        if (p == 0) {
            unsetenv("DM_STACK_SIZE");
            unsetenv("DM_ALIAS_SIZE");
            g_svc_mmap_limit = DM_GAME_MEM_RESERVE;
            mem_init();
            assert(g_as != MAP_FAILED);
            assert(svc_info(I_StackSize) == DM_GAME_MEM_STACK);
            assert(svc_info(I_AliasSize) == DM_GAME_MEM_ALIAS);
            assert(svc_info(I_AslrAddr) + svc_info(I_AslrSize) <= (UINT64_C(1) << 39));
            _exit(0);
        }
        int st = 0;
        CHECK(waitpid(p, &st, 0) == p && WIFEXITED(st) && WEXITSTATUS(st) == 0,
              "39-bit layout reduces automatic Mac stack to profile minimum under constrained VA and stays below 2^39");
    }
    // 4b: Default unconstrained 39-bit layout stays below 2^39
    {
        pid_t p = fork();
        CHECK(p >= 0, "fork child for default 39-bit layout");
        if (p == 0) {
            unsetenv("DM_STACK_SIZE");
            unsetenv("DM_ALIAS_SIZE");
            g_svc_mmap_limit = 0;
            mem_init();
            assert(g_as != MAP_FAILED);
            assert(svc_info(I_AslrAddr) + svc_info(I_AslrSize) <= (UINT64_C(1) << 39));
            assert(svc_info(I_AliasSize) >= DM_GAME_MEM_ALIAS);
            _exit(0);
        }
        int st = 0;
        CHECK(waitpid(p, &st, 0) == p && WIFEXITED(st) && WEXITSTATUS(st) == 0,
              "default 39-bit layout fits entirely below 2^39");
    }
    // 4c: Explicit DM_STACK_SIZE is preserved exact
    {
        pid_t p = fork();
        CHECK(p >= 0, "fork child for explicit DM_STACK_SIZE 39-bit layout");
        if (p == 0) {
            setenv("DM_STACK_SIZE", "0x01400000", 1);
            unsetenv("DM_ALIAS_SIZE");
            g_svc_mmap_limit = 0;
            mem_init();
            assert(g_as != MAP_FAILED);
            assert(svc_info(I_StackSize) == 0x01400000u);
            assert(svc_info(I_AslrAddr) + svc_info(I_AslrSize) <= (UINT64_C(1) << 39));
            _exit(0);
        }
        int st = 0;
        CHECK(waitpid(p, &st, 0) == p && WIFEXITED(st) && WEXITSTATUS(st) == 0,
              "explicit DM_STACK_SIZE is preserved under 39-bit layout");
    }
#endif
}

int main(void) {
    test_nmouse();
    test_nmouse_dual_hand();
    test_nfp_late_events();
    test_rel_sem_teardown();
    test_svc_39bit_layout();
    printf("test_w64_host_input_and_teardown: %d/%d checks passed\n", g_checks - g_fails, g_checks);
    return g_fails ? 1 : 0;
}
