// Wave 63 Track 5 upstream compatibility unit tests:
//   1. SDK 5 AdjustableUserSystemClock::Adjust / AdjustableNetworkSystemClock::Adjust (seedds/nxnative 6da820a, MIT)
//   2. SDK 4 ConsoleSixAxisSensorHandle (0x13) hooks (seedds/nxnative ebc62a4, MIT)
//   3. Clean-room frozen controller IMU 500 ms stale fallback vs changing samples & phone gyro (first reported by S2Arm)
//   4. nn::ro::LookupSymbol forced HLE override vs unhooked symbol vs missing probe (seedds/nxnative e1f2c6e, MIT)
//   5. hle_fs closed-stdin fd == 0 FileHandle encoding (fd + 1) & 512 MB / 256 MB no-NACP save fallback (seedds/nxnative 568fa75, 4e6ff0d, MIT)
//   6. hle_svc alias lazy-zero / exposure preservation on remap (first reported by S2Arm)
//   7. hle_bigstack active-stack teardown guard in bs_free (LNPANDY/NX2Apple 0050, MIT)

#include "../dm_input.h"
#include "../loader.c"
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/getsect.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// ---- Minimal host stubs required when linking hle_time, hle_hid, hle_haptics, hle_ro, hle_fs, save_sync, hle_svc, hle_bigstack ----
struct dm_flags g_flag;
uint64_t g_t0_ns;
pthread_key_t g_key18, g_keytls, g_keytlr, g_keygate;
__thread _Atomic int dm_host_work;

static _Atomic uint64_t g_test_now_ns = 100000000000ull;   // 100 s deterministic monotonic clock
uint64_t now_ns(void) { return atomic_load_explicit(&g_test_now_ns, memory_order_relaxed); }
uint64_t guest_ns(void) { return now_ns(); }
uint64_t guest_ns_at_host_time(uint64_t host_ns) { return host_ns; }
int guest_clock_pinned(void) { return 0; }
uint64_t dm_guest_frame(void) { return 0; }
int dm_opmode(void) { return 1; }
int dm_mii_standin(const char *dir) { (void)dir; return 0; }
void dm_thread_service_request(void) {}
void dm_thread_service_connect(void) {}
void dm_clock_fast_refresh(void) {}
void mtl_present_screen(uint32_t w, uint32_t h) { (void)w; (void)h; }
void dm_oe_execute(int index, const void *param, size_t n) { (void)index; (void)param; (void)n; }
void front_web_shot(const char *path) { (void)path; }
int dm_amiibo_scan(const char *path) { (void)path; return 0; }
void dm_amiibo_remove(void) {}
int front_ctrl_support(int min, int max) { (void)min; (void)max; return 1; }
int front_env_copy(const char *name, char *out, size_t cap) {
    const char *e = getenv(name);
    if (cap) snprintf(out, cap, "%s", e ? e : "");
    return e != NULL;
}
void *hle_lookup(const char *name) { (void)name; return NULL; }
void *hle_stub(const char *name) { (void)name; return NULL; }
void *hlecount_wrap(const char *kind, const char *name, void *fn) { (void)kind; (void)name; return fn; }
void hlecount_seal(void) {}
void dm_thread_set_name(const char *name) { (void)name; }
void dm_thread_on_park(int parking) { (void)parking; }
void dm_thread_exit_current(void) {}
int dm_thread_sleep_ns(int64_t ns) { (void)ns; return 0; }
void dm_thread_yield(void) {}
void dm_thread_signal_event(void *ev) { (void)ev; }
void dm_thread_clear_event(void *ev) { (void)ev; }
void *dm_thread_create_guest(uint64_t entry, uint64_t arg, uint64_t stack_top, int prio, int core) {
    (void)entry; (void)arg; (void)stack_top; (void)prio; (void)core; return NULL;
}
int dm_thread_start_guest(void *t) { (void)t; return 0; }
int dm_thread_set_prio(void *t, int prio) { (void)t; (void)prio; return 0; }
int dm_thread_get_prio(void *t) { (void)t; return 44; }
int dm_thread_get_core(void) { return 0; }
void dm_thread_set_core_mask(void *t, int32_t core, uint64_t mask) { (void)t; (void)core; (void)mask; }
void dm_thread_get_core_mask(void *t, int32_t *core, uint64_t *mask) { (void)t; if (core) *core = 0; if (mask) *mask = 1; }
uint64_t dm_thread_id(void *t) { (void)t; return 1; }
int dm_thread_wait_sync(int32_t *out, const uint32_t *handles, int32_t n, int64_t timeout) {
    (void)out; (void)handles; (void)n; (void)timeout; return 0;
}
int dm_thread_cancel_sync(void *t) { (void)t; return 0; }
int dm_thread_wait_addr(uint32_t *addr, uint32_t op, uint32_t val, int64_t timeout) {
    (void)addr; (void)op; (void)val; (void)timeout; return 0;
}
int dm_thread_signal_addr(uint32_t *addr, uint32_t op, uint32_t val, int32_t n) {
    (void)addr; (void)op; (void)val; (void)n; return 0;
}
int dm_thread_arb_lock(uint32_t owner, uint32_t *addr, uint32_t self) { (void)owner; (void)addr; (void)self; return 0; }
int dm_thread_arb_unlock(uint32_t *addr) { (void)addr; return 0; }
int dm_thread_wait_key(uint32_t *addr, uint32_t *key, uint32_t self, uint32_t val, int64_t timeout) {
    (void)addr; (void)key; (void)self; (void)val; (void)timeout; return 0;
}
void dm_thread_signal_key(uint32_t *key, int32_t n) { (void)key; (void)n; }
int dm_thread_wait_arb(uint32_t *addr, uint32_t op, uint32_t val, int64_t timeout) {
    (void)addr; (void)op; (void)val; (void)timeout; return 0;
}
void dm_thread_pause_check(void) {}
void dm_nvn_memory_unmapped(uint64_t addr, uint64_t size) { (void)addr; (void)size; }
int dm_nvn_memory_range_held(uint64_t addr, uint64_t size, uint64_t *h_lo, uint64_t *h_hi) {
    (void)addr; (void)size; (void)h_lo; (void)h_hi; return 0;
}
void dm_guest_write_prepare(void *dst, size_t n) { (void)dst; (void)n; }
void dm_copy_big(void *dst, const void *src, size_t n, int tag) { (void)tag; memcpy(dst, src, n); }
void dm_zero_big(void *dst, size_t n, int tag) { (void)tag; memset(dst, 0, n); }
void dm_nvn_dirty_clear(uintptr_t lo, uintptr_t hi) { (void)lo; (void)hi; }
void dm_nvn_dirty_clear_alias(uint64_t off, uint64_t size) { (void)off; (void)size; }
void dm_nvn_dirty_mark(uintptr_t lo, uintptr_t hi) { (void)lo; (void)hi; }
void dm_nvn_dirty_protect(uintptr_t lo, uintptr_t hi) { (void)lo; (void)hi; }
void dm_nvn_dirty_untrack(uintptr_t lo, uintptr_t hi) { (void)lo; (void)hi; }
int dm_nvn_dirty_active(void) { return 0; }
void dm_nvn_dirty_note_map(uintptr_t lo, uintptr_t hi) { (void)lo; (void)hi; }
void front_save_failed(int err) { (void)err; }
void dm_save_sync_log(const char *msg) { (void)msg; }
void dm_pad_map_notify_menu(void) {}
void crash_dump_now(const char *why) { (void)why; }
void dm_applet_enter(const char *name) { (void)name; }
void dm_applet_leave(void) {}
void dm_backtrace(uint64_t fp) { (void)fp; }
void dm_ctl_cvar_f32(uint64_t off, float v) { (void)off; (void)v; }
void dm_ctl_cvar_i32(uint64_t off, int32_t v) { (void)off; (void)v; }
void dm_ctl_memdump(uint64_t a, uint64_t n, const char *path) { (void)a; (void)n; (void)path; }
void dm_ctl_peek(uint64_t a, int n) { (void)a; (void)n; }
void dm_ctl_scale(double f) { (void)f; }
uint64_t dm_entropy64(void) { return 0x123456789abcdef0ull; }
void dm_gfx_addr_note(uint64_t a, char *note, size_t n) { (void)a; if (note && n) note[0] = 0; }
void dm_gfx_bufsnap(const char *key, uint64_t a, size_t n, const char *path) { (void)key; (void)a; (void)n; (void)path; }
void dm_gfx_passdump_next(long n) { (void)n; }
void dm_gfx_pressure(int level) { (void)level; }
void dm_gfx_restop(void) {}
void dm_gfx_shot_at(long k, const char *path) { (void)k; (void)path; }
void dm_gfx_texdump_next(const char *path) { (void)path; }
void dm_gfx_texlist(int target) { (void)target; }
void dm_gfx_texraw(uint64_t serial, const char *path) { (void)serial; (void)path; }
void dm_touch_observer(void (*fn)(const void *t, int n)) { (void)fn; }
void dm_touch_script(const void *t, int n) { (void)t; (void)n; }
int dm_ue_heap_owns(uint64_t a, uint64_t n) { (void)a; (void)n; return 0; }
void gate_obs_set(int id, void (*fn)(uint64_t *regs, int param)) { (void)id; (void)fn; }
void gate_register(uint64_t ret_addr, const char *kind, int arg, uint64_t orig) { (void)ret_addr; (void)kind; (void)arg; (void)orig; }
int gesture_fill(void *out, int max) { (void)out; (void)max; return 0; }
void guest_clock_read_wait(void) {}
uint64_t guest_ticks(void) { return (now_ns() * 192ull) / 10000ull; }
void hle_bind_system_event(void *g, int autoclear) { (void)g; (void)autoclear; }
int hle_implements(const char *name) { (void)name; return 0; }
int hle_signal_bound_system_event(void *g) { (void)g; return 0; }
void hle_signal_system_event(void *g) { (void)g; }
void hlecount_svc(int num) { (void)num; }
void probe_atrace(uint64_t lo, uint64_t n) { (void)lo; (void)n; }
uint64_t resolve_import(module_t *m, const char *name) { (void)m; (void)name; return 0; }
int svc_thread(int num, uint64_t *regs) { (void)num; (void)regs; return 0; }
int thr_limit_used(void) { return 0; }
int touch_fill_n(void *out, int max) { (void)out; (void)max; return 0; }

// External APIs from linked translation units
extern uint64_t svc_dispatch(int num, uint64_t *regs, uint64_t orig_addr);
extern void dm_pad_players(uint32_t mask);
extern void dm_motion_set(int p, const float acc[3], const float rot[3]);
extern void dm_motion_set_switch(int p, const float acc[3], const float rot[3]);
extern void dm_motion_set_hid(int p, const float acc[3], const float rot[3], uint64_t t);
extern void dm_motion_clear(int p);
extern void dm_motion_clear_hid(int p);
extern void dm_fs_unmount_all(void);

static int g_checks, g_fails;
#define CHECK(cond, msg) do { \
    g_checks++; \
    if (!(cond)) { \
        g_fails++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (msg), __LINE__); \
    } \
} while (0)

static void *swforce_fn(const char *name, unsigned *count_out) {
    unsigned long sz = 0;
    const hle_force_ent *e = (const hle_force_ent *)getsectiondata(&_mh_execute_header, "__DATA", "swforce", &sz);
    unsigned n = 0;
    void *fn = NULL;
    for (size_t i = 0; e && i < sz / sizeof *e; i++) {
        if (!strcmp(e[i].name, name)) {
            n++;
            fn = e[i].fn;
        }
    }
    if (count_out) *count_out = n;
    return fn;
}

// =========================================================================
// 1. SDK 5 Adjustable*SystemClock::Adjust
// =========================================================================
static void test_sdk5_adjustable_clock_adjust(void) {
    unsigned n1 = 0, n2 = 0, n3 = 0, n4 = 0;
    void (*adj_user)(void) = (void (*)(void))swforce_fn("_ZN2nn4time25AdjustableUserSystemClock6AdjustEv", &n1);
    void (*adj_net)(void)  = (void (*)(void))swforce_fn("_ZN2nn4time28AdjustableNetworkSystemClock6AdjustEv", &n2);
    Result (*get_user)(int64_t *) = (Result (*)(int64_t *))swforce_fn("_ZN2nn4time25AdjustableUserSystemClock14GetCurrentTimeEPNS0_9PosixTimeE", &n3);
    Result (*get_net)(int64_t *)  = (Result (*)(int64_t *))swforce_fn("_ZN2nn4time28AdjustableNetworkSystemClock14GetCurrentTimeEPNS0_9PosixTimeE", &n4);

    CHECK(n1 == 1 && adj_user != NULL, "SDK 5 AdjustableUserSystemClock::Adjust registered once in swforce");
    CHECK(n2 == 1 && adj_net != NULL,  "SDK 5 AdjustableNetworkSystemClock::Adjust registered once in swforce");
    CHECK(n3 == 1 && get_user != NULL, "AdjustableUserSystemClock::GetCurrentTime present");
    CHECK(n4 == 1 && get_net != NULL,  "AdjustableNetworkSystemClock::GetCurrentTime present");

    if (adj_user) adj_user();
    if (adj_net)  adj_net();

    int64_t tu = 0, tn = 0;
    CHECK(get_user && get_user(&tu) == RES_OK && tu > 1500000000ll, "AdjustableUserSystemClock::GetCurrentTime still returns valid time after Adjust");
    CHECK(get_net  && get_net(&tn)  == RES_OK && tn > 1500000000ll, "AdjustableNetworkSystemClock::GetCurrentTime still returns valid time after Adjust");
    puts("1. SDK 5 Adjustable*SystemClock::Adjust: OK");
}

// =========================================================================
// 2. SDK 4 ConsoleSixAxisSensorHandle (0x13)
// =========================================================================
typedef struct {
    int64_t delta_ns, sampling;
    float acc[3], gyro[3], angle[3], dir[9];
    uint32_t attributes, _pad;
} TestSixAxisState;
_Static_assert(sizeof(TestSixAxisState) == 0x60, "SixAxisState layout");

static void test_sdk4_console_motion_handles(void) {
    unsigned ni = 0, nh = 0, nst = 0, nsp = 0, nget = 0;
    void (*c_init)(void) = (void (*)(void))swforce_fn("_ZN2nn3hid30InitializeConsoleSixAxisSensorEv", &ni);
    void (*c_handle)(uint32_t *) = (void (*)(uint32_t *))swforce_fn("_ZN2nn3hid22GetSixAxisSensorHandleEPNS0_26ConsoleSixAxisSensorHandleE", &nh);
    void (*c_start)(const uint32_t *) = (void (*)(const uint32_t *))swforce_fn("_ZN2nn3hid18StartSixAxisSensorERKNS0_26ConsoleSixAxisSensorHandleE", &nst);
    void (*c_stop)(const uint32_t *)  = (void (*)(const uint32_t *))swforce_fn("_ZN2nn3hid17StopSixAxisSensorERKNS0_26ConsoleSixAxisSensorHandleE", &nsp);
    int (*get_states)(TestSixAxisState *, int, const uint32_t *) =
        (int (*)(TestSixAxisState *, int, const uint32_t *))swforce_fn("_ZN2nn3hid22GetSixAxisSensorStatesEPNS0_18SixAxisSensorStateEiRKNS0_19SixAxisSensorHandleE", &nget);

    CHECK(ni == 1 && c_init != NULL, "SDK 4 InitializeConsoleSixAxisSensor registered once");
    CHECK(nh == 1 && c_handle != NULL, "SDK 4 GetSixAxisSensorHandle(ConsoleSixAxisSensorHandle*) registered once");
    CHECK(nst == 1 && c_start != NULL, "SDK 4 StartSixAxisSensor(ConsoleSixAxisSensorHandle) registered once");
    CHECK(nsp == 1 && c_stop != NULL,  "SDK 4 StopSixAxisSensor(ConsoleSixAxisSensorHandle) registered once");
    CHECK(nget == 1 && get_states != NULL, "GetSixAxisSensorStates present");

    if (c_handle) c_handle(NULL);   // NULL safety
    uint32_t h = 0;
    if (c_handle) c_handle(&h);
    CHECK(h == 0x13u, "ConsoleSixAxisSensorHandle returns 0x13");

    if (c_init) c_init();
    if (c_start) c_start(&h);
    TestSixAxisState st[2];
    memset(st, 0, sizeof st);
    CHECK(get_states && get_states(st, 2, &h) == 0, "GetSixAxisSensorStates rejects console handle 0x13 cleanly");
    if (c_stop) c_stop(&h);

    // Ensure Npad handle 0x3 still works unaffected
    dm_pad_players(1);
    uint32_t npad_h = 0x3u;
    int got = get_states ? get_states(st, 2, &npad_h) : 0;
    CHECK(got > 0, "Npad six-axis sensor handle 0x3 unaffected by ConsoleSixAxisSensor stop");
    puts("2. SDK 4 ConsoleSixAxisSensorHandle (0x13): OK");
}

// =========================================================================
// 3. Frozen Controller IMU 500 ms Stale Fallback vs Changing Samples
// =========================================================================
static void test_frozen_controller_imu(void) {
    setenv("DM_PHONE_MOTION", "auto", 1);
    dm_pad_players(1);
    int (*get_states)(TestSixAxisState *, int, const uint32_t *) =
        (int (*)(TestSixAxisState *, int, const uint32_t *))swforce_fn("_ZN2nn3hid22GetSixAxisSensorStatesEPNS0_18SixAxisSensorStateEiRKNS0_19SixAxisSensorHandleE", NULL);
    CHECK(get_states != NULL, "GetSixAxisSensorStates resolved for frozen IMU test");
    if (!get_states) return;

    uint32_t h = 0x3u;
    TestSixAxisState st;
    uint64_t t = 200000000000ull;   // 200 s
    atomic_store(&g_test_now_ns, t);
    dm_motion_clear(0);
    dm_motion_clear_hid(0);

    // Phone reads clearly distinct acceleration (+0.0, -1.0, 0.0); controller reads (0.8, 0.0, -0.6)
    const float phone_acc[3] = {0.0f, -1.0f, 0.0f}, phone_rot[3] = {0.0f, 0.0f, 0.0f};
    const float ctrl_acc[3]  = {0.8f,  0.0f, -0.6f}, ctrl_rot[3]  = {0.0f, 0.0f, 0.0f};

    // 3a. GameController (kind == 0): controller wins initially, freezes at 500 ms -> falls back to phone after +300 ms stale
    dm_motion_set_switch(0, phone_acc, phone_rot);
    dm_motion_set(0, ctrl_acc, ctrl_rot);
    CHECK(get_states(&st, 1, &h) == 1 && fabsf(st.acc[0] - 0.8f) < 0.05f,
          "frozen IMU (gc): fresh controller initially wins over phone gyro");

    // Advance 450 ms with bit-identical controller samples + live phone gyro: still live (< 500 ms)
    for (int i = 0; i < 30; i++) {
        t += 15000000ull;
        atomic_store(&g_test_now_ns, t);
        dm_motion_set_switch(0, phone_acc, phone_rot);
        dm_motion_set(0, ctrl_acc, ctrl_rot);
    }
    CHECK(get_states(&st, 1, &h) == 1 && fabsf(st.acc[0] - 0.8f) < 0.05f,
          "frozen IMU (gc): identical samples under 500 ms stay live");

    // Advance another 450 ms (total 900 ms >= 500 ms freeze + 300 ms stale timeout): must fall back to phone gyro!
    for (int i = 0; i < 30; i++) {
        t += 15000000ull;
        atomic_store(&g_test_now_ns, t);
        dm_motion_set_switch(0, phone_acc, phone_rot);
        dm_motion_set(0, ctrl_acc, ctrl_rot);
    }
    CHECK(get_states(&st, 1, &h) == 1 && fabsf(st.acc[1] - (-1.0f)) < 0.05f && fabsf(st.acc[0]) < 0.05f,
          "frozen IMU (gc): bit-identical controller >= 500 ms ages out and falls back to phone gyro");

    // Single-bit change on controller immediately resets frozen state and reclaims control
    float ctrl_changed[3] = {0.799f, 0.0f, -0.601f};
    t += 15000000ull;
    atomic_store(&g_test_now_ns, t);
    dm_motion_set_switch(0, phone_acc, phone_rot);
    dm_motion_set(0, ctrl_changed, ctrl_rot);
    CHECK(get_states(&st, 1, &h) == 1 && fabsf(st.acc[0] - 0.799f) < 0.05f,
          "frozen IMU (gc): single changed sample immediately restores live controller");

    // 3b. Changing controller samples over 1.2 s NEVER freeze
    for (int i = 0; i < 80; i++) {
        t += 15000000ull;
        atomic_store(&g_test_now_ns, t);
        dm_motion_set_switch(0, phone_acc, phone_rot);
        float a_var[3] = {0.75f + (float)(i & 1) * 0.02f, 0.0f, -0.65f};
        dm_motion_set(0, a_var, ctrl_rot);
    }
    CHECK(get_states(&st, 1, &h) == 1 && st.acc[0] > 0.7f,
          "frozen IMU (gc): changing controller samples stay live past 1.2 s");

    // 3c. Direct HID (kind == 2) with live phone gyro: freezes at 500 ms -> falls back to phone -> restores on change
    dm_motion_clear(0);
    dm_motion_clear_hid(0);
    t += 400000000ull;   // clear any residual phone staleness
    atomic_store(&g_test_now_ns, t);
    dm_motion_set_switch(0, phone_acc, phone_rot);
    dm_motion_set_hid(0, ctrl_acc, ctrl_rot, t);
    CHECK(get_states(&st, 1, &h) == 1 && fabsf(st.acc[0] - 0.8f) < 0.05f,
          "frozen IMU (hid): fresh HID controller initially wins over phone gyro");

    for (int i = 0; i < 60; i++) {   // 900 ms identical
        t += 15000000ull;
        atomic_store(&g_test_now_ns, t);
        dm_motion_set_switch(0, phone_acc, phone_rot);
        dm_motion_set_hid(0, ctrl_acc, ctrl_rot, t);
    }
    CHECK(get_states(&st, 1, &h) == 1 && fabsf(st.acc[1] - (-1.0f)) < 0.05f && fabsf(st.acc[0]) < 0.05f,
          "frozen IMU (hid): frozen HID controller >= 500 ms falls back to live phone gyro");

    t += 15000000ull;
    atomic_store(&g_test_now_ns, t);
    dm_motion_set_switch(0, phone_acc, phone_rot);
    dm_motion_set_hid(0, ctrl_changed, ctrl_rot, t);
    CHECK(get_states(&st, 1, &h) == 1 && fabsf(st.acc[0] - 0.799f) < 0.05f,
          "frozen IMU (hid): changed HID sample immediately restores controller");

    // 3d. Phone gyro (kind == 1) NEVER freezes even when sending identical non-zero samples for 1.2 s
    dm_motion_clear(0);
    dm_motion_clear_hid(0);
    for (int i = 0; i < 80; i++) {
        t += 15000000ull;
        atomic_store(&g_test_now_ns, t);
        dm_motion_set_switch(0, phone_acc, phone_rot);
    }
    CHECK(get_states(&st, 1, &h) == 1 && fabsf(st.acc[1] - (-1.0f)) < 0.05f,
          "frozen IMU (phone): phone gyro kind == 1 never freezes on identical samples");

    puts("3. Frozen controller IMU 500 ms stale fallback vs changing samples: OK");
}

// =========================================================================
// 4. nn::ro::LookupSymbol forced override vs normal symbol vs missing probe
// =========================================================================
static void test_ro_lookup_symbol_forced(void) {
    Result (*ro_lookup)(uintptr_t *, const char *) =
        (Result (*)(uintptr_t *, const char *))swforce_fn("_ZN2nn2ro12LookupSymbolEPmPKc", NULL);
    void *forced_adj_user = swforce_fn("_ZN2nn4time25AdjustableUserSystemClock6AdjustEv", NULL);
    CHECK(ro_lookup != NULL && forced_adj_user != NULL, "ro::LookupSymbol and forced target resolved");
    if (!ro_lookup || !forced_adj_user) return;

    // Build a synthetic ELF dynsym/strtab/hash module exporting:
    //   - _ZN2nn4time25AdjustableUserSystemClock6AdjustEv (hooked via HLE_FORCE)
    //   - w63_custom_guest_sym (unhooked guest export)
    // and NOT exporting _ZN2nn4time28AdjustableNetworkSystemClock6AdjustEv (absent hooked symbol).
    static uint8_t fake_img[0x1000];
    memset(fake_img, 0, sizeof fake_img);
    const char *s1 = "_ZN2nn4time25AdjustableUserSystemClock6AdjustEv";
    const char *s2 = "w63_custom_guest_sym";
    char *strtab = (char *)(fake_img + 0x200);
    size_t off1 = 1;
    memcpy(strtab + off1, s1, strlen(s1) + 1);
    size_t off2 = off1 + strlen(s1) + 1;
    memcpy(strtab + off2, s2, strlen(s2) + 1);

    Elf64_Sym *syms = (Elf64_Sym *)(fake_img + 0x400);
    memset(syms, 0, 3 * sizeof *syms);
    // sym 1: hooked symbol at fake_img + 0x800
    syms[1].st_name  = (uint32_t)off1;
    syms[1].st_info  = (1u << 4) | 2u;   // STB_GLOBAL | STT_FUNC
    syms[1].st_shndx = 1;
    syms[1].st_value = 0x800;
    // sym 2: unhooked symbol at fake_img + 0x900
    syms[2].st_name  = (uint32_t)off2;
    syms[2].st_info  = (1u << 4) | 2u;
    syms[2].st_shndx = 1;
    syms[2].st_value = 0x900;

    allocate_modules(1, NULL);
    module_t *m = &g_mod[0];
    memset(m, 0, sizeof *m);
    strlcpy(m->name, "w63_synth", sizeof m->name);
    m->base = fake_img;
    m->size = sizeof fake_img;
    m->symtab = syms;
    m->nsym = 3;
    m->strtab = strtab;
    m->loaded = 1;
    g_loaded[0] = m;
    g_nloaded = 1;
    g_nmod = 1;

    uintptr_t guest_adj = (uintptr_t)(fake_img + 0x800);
    uintptr_t guest_custom = (uintptr_t)(fake_img + 0x900);

    // Direct guest_sym still returns the original guest definition
    CHECK((uintptr_t)guest_sym(s1) == guest_adj, "guest_sym preserves original guest definition");

    // nn::ro::LookupSymbol honors forced HLE takeover for exported hooked symbol
    uintptr_t out = 0;
    CHECK(ro_lookup(&out, s1) == 0 && out == (uintptr_t)forced_adj_user && out != guest_adj,
          "ro::LookupSymbol returns forced HLE replacement when loaded module exports hooked symbol");

    // nn::ro::LookupSymbol returns raw guest address for normal unhooked symbol
    out = 0;
    CHECK(ro_lookup(&out, s2) == 0 && out == guest_custom,
          "ro::LookupSymbol returns raw guest address for unhooked export");

    // nn::ro::LookupSymbol does NOT forge absent hooked symbols (optional probes stay absent)
    out = 0xdeadbeef;
    CHECK(ro_lookup(&out, "_ZN2nn4time28AdjustableNetworkSystemClock6AdjustEv") != 0 && out == 0xdeadbeef,
          "ro::LookupSymbol returns failure for absent hooked symbol");

    // Cleanup synthetic module
    g_nloaded = 0;
    g_nmod = 0;
    puts("4. nn::ro::LookupSymbol forced override vs missing probe: OK");
}

// =========================================================================
// 5. hle_fs: closed-stdin fd == 0 FileHandle & 512 MB / 256 MB save fallback
// =========================================================================
static void test_fs_fd0_and_save_fallback(void) {
    Result (*mount_save)(const char *, const void *) =
        (Result (*)(const char *, const void *))swforce_fn("_ZN2nn2fs13MountSaveDataEPKcRKNS_7account3UidE", NULL);
    Result (*save_size)(int64_t *, int64_t *, const void *) =
        (Result (*)(int64_t *, int64_t *, const void *))swforce_fn("_ZN2nn2fs15GetSaveDataSizeEPlS1_RKNS_7account3UidE", NULL);
    Result (*dev_save_size)(int64_t *, int64_t *) =
        (Result (*)(int64_t *, int64_t *))swforce_fn("_ZN2nn2fs21GetDeviceSaveDataSizeEPlS1_", NULL);
    Result (*save_size_max)(int64_t *, int64_t *) =
        (Result (*)(int64_t *, int64_t *))swforce_fn("_ZN2nn2fs18GetSaveDataSizeMaxEPlS1_", NULL);
    Result (*create_file)(const char *, int64_t) =
        (Result (*)(const char *, int64_t))swforce_fn("_ZN2nn2fs10CreateFileEPKcl", NULL);
    Result (*open_file)(uint64_t *, const char *, int) =
        (Result (*)(uint64_t *, const char *, int))swforce_fn("_ZN2nn2fs8OpenFileEPNS0_10FileHandleEPKci", NULL);
    Result (*write_file)(uint64_t, int64_t, const void *, size_t, const void *) =
        (Result (*)(uint64_t, int64_t, const void *, size_t, const void *))swforce_fn("_ZN2nn2fs9WriteFileENS0_10FileHandleElPKvmRKNS0_11WriteOptionE", NULL);
    Result (*read_file)(size_t *, uint64_t, int64_t, void *, size_t) =
        (Result (*)(size_t *, uint64_t, int64_t, void *, size_t))swforce_fn("_ZN2nn2fs8ReadFileEPmNS0_10FileHandleElPvm", NULL);
    Result (*flush_file)(uint64_t) =
        (Result (*)(uint64_t))swforce_fn("_ZN2nn2fs9FlushFileENS0_10FileHandleE", NULL);
    Result (*get_size)(int64_t *, uint64_t) =
        (Result (*)(int64_t *, uint64_t))swforce_fn("_ZN2nn2fs11GetFileSizeEPlNS0_10FileHandleE", NULL);
    Result (*set_size)(uint64_t, int64_t) =
        (Result (*)(uint64_t, int64_t))swforce_fn("_ZN2nn2fs11SetFileSizeENS0_10FileHandleEl", NULL);
    void (*close_file)(uint64_t) =
        (void (*)(uint64_t))swforce_fn("_ZN2nn2fs9CloseFileENS0_10FileHandleE", NULL);
    int (*get_mode)(uint64_t) =
        (int (*)(uint64_t))swforce_fn("_ZN2nn2fs15GetFileOpenModeENS0_10FileHandleE", NULL);

    CHECK(mount_save && save_size && dev_save_size && save_size_max && create_file && open_file &&
          write_file && read_file && flush_file && get_size && set_size && close_file && get_mode,
          "all hle_fs swforce hooks resolved");

    char dir[] = "/tmp/w63_fs_XXXXXX";
    CHECK(mkdtemp(dir) != NULL, "temp save dir created");
    setenv("DM_SAVE", dir, 1);
    unsetenv("DM_ROM");

    // 5a. 512 MB / 256 MB no-NACP save size fallback
    const uint64_t uid[2] = {1, 2};
    int64_t sz = 0, jrn = 0;
    const int64_t want_sz  = (int64_t)512 << 20;
    const int64_t want_jrn = (int64_t)256 << 20;
    CHECK(save_size(&sz, &jrn, uid) == RES_OK && sz == want_sz && jrn == want_jrn,
          "GetSaveDataSize no-NACP fallback returns 512 MB / 256 MB");
    sz = jrn = 0;
    CHECK(dev_save_size(&sz, &jrn) == RES_OK && sz == want_sz && jrn == want_jrn,
          "GetDeviceSaveDataSize no-NACP fallback returns 512 MB / 256 MB");
    sz = jrn = 0;
    CHECK(save_size_max(&sz, &jrn) == RES_OK && sz == want_sz && jrn == want_jrn,
          "GetSaveDataSizeMax no-NACP fallback returns 512 MB / 256 MB");

    // 5b. Closed-stdin fd == 0 FileHandle encoding (fd + 1 -> 0x10)
    CHECK(mount_save("w63save", uid) == RES_OK, "MountSaveData succeeded");
    CHECK(create_file("w63save:/fd0.bin", 0) == RES_OK, "CreateFile succeeded");

    int saved_stdin = dup(0);
    CHECK(saved_stdin >= 0, "dup(0) saved stdin");
    close(0);   // force next open(2) to return fd == 0

    uint64_t fh = 0;
    Result r = open_file(&fh, "w63save:/fd0.bin", 3);   // MODE_READ | MODE_WRITE
    CHECK(r == RES_OK && fh == 0x10ull, "OpenFile on fd == 0 returns valid non-zero handle 0x10");
    CHECK(get_mode(fh) == 3, "GetFileOpenMode(0x10) returns open mode 3");

    const char msg[] = "w63-fd0-ok";
    uint32_t wopt = 0;
    CHECK(write_file(fh, 0, msg, sizeof msg - 1, &wopt) == RES_OK, "WriteFile on fd == 0 succeeds");
    CHECK(flush_file(fh) == RES_OK, "FlushFile on fd == 0 succeeds");

    int64_t fsz = -1;
    CHECK(get_size(&fsz, fh) == RES_OK && fsz == (int64_t)(sizeof msg - 1), "GetFileSize on fd == 0 matches written bytes");

    char buf[32] = {0};
    size_t got = 0;
    CHECK(read_file(&got, fh, 0, buf, sizeof buf) == RES_OK && got == sizeof msg - 1 && !memcmp(buf, msg, got),
          "ReadFile on fd == 0 reads back exact payload");

    CHECK(set_size(fh, 4) == RES_OK, "SetFileSize on fd == 0 succeeds");
    CHECK(get_size(&fsz, fh) == RES_OK && fsz == 4, "GetFileSize after SetFileSize(4) == 4");

    // Null handle 0 must be rejected everywhere and CloseFile(0) must NOT close fd 0!
    CHECK(read_file(&got, 0, 0, buf, 4) != RES_OK, "ReadFile rejects null handle 0");
    CHECK(write_file(0, 0, msg, 4, &wopt) != RES_OK, "WriteFile rejects null handle 0");
    CHECK(flush_file(0) != RES_OK, "FlushFile rejects null handle 0");
    CHECK(get_size(&fsz, 0) != RES_OK, "GetFileSize rejects null handle 0");
    CHECK(set_size(0, 2) != RES_OK, "SetFileSize rejects null handle 0");
    CHECK(get_mode(0) == 0, "GetFileOpenMode(0) returns 0");
    close_file(0);   // must be a no-op, NOT close(0)!
    memset(buf, 0, sizeof buf);
    CHECK(read_file(&got, fh, 0, buf, 4) == RES_OK && got == 4 && !memcmp(buf, "w63-", 4),
          "CloseFile(0) did not close fd == 0");

    close_file(fh);
    // Restore stdin
    if (saved_stdin >= 0) { dup2(saved_stdin, 0); close(saved_stdin); }

    char fpath[256];
    snprintf(fpath, sizeof fpath, "%s.work/fd0.bin", dir); unlink(fpath);
    snprintf(fpath, sizeof fpath, "%s.work", dir); rmdir(fpath);
    snprintf(fpath, sizeof fpath, "%s/fd0.bin", dir); unlink(fpath);
    rmdir(dir);
    unsetenv("DM_SAVE");
    puts("5. hle_fs fd == 0 FileHandle & 512 MB / 256 MB save fallback: OK");
}

// =========================================================================
// 6. hle_svc: alias lazy-zero / exposure preservation on remap
// =========================================================================
static uint64_t svc_get_info(uint64_t id) {
    uint64_t regs[8] = {0, id, 0xffff8001ull, 0};
    uint64_t r = svc_dispatch(0x29, regs, 0x1000);
    CHECK(r == 0, "svcGetInfo succeeded");
    return regs[1];
}

static void test_svc_remap_preservation(void) {
    uint64_t alias_base = svc_get_info(2);   // AliasRegionAddress
    uint64_t stack_base = svc_get_info(14);  // StackRegionAddress
    CHECK(alias_base != 0 && stack_base != 0, "svcGetInfo returned alias and stack regions");

    // Map two adjacent 4 KiB alias pages within the same 16 KiB host page
    uint64_t a0 = alias_base + 0x40000;
    uint64_t a1 = a0 + 0x1000;
    uint64_t s0 = stack_base + 0x40000;
    uint64_t regs[8];

    memset(regs, 0, sizeof regs); regs[0] = a0; regs[1] = 0x2000;
    CHECK(svc_dispatch(0x2C, regs, 0x1000) == 0, "MapPhysicalMemory(a0, 8 KiB) succeeded");
    memset((void *)(uintptr_t)a0, 0x5A, 0x1000);
    memset((void *)(uintptr_t)a1, 0xA5, 0x1000);

    // MapMemory (0x04) a0 -> stack s0, mutate s0, UnmapMemory (0x05) back to a0
    memset(regs, 0, sizeof regs); regs[0] = s0; regs[1] = a0; regs[2] = 0x1000;
    CHECK(svc_dispatch(0x04, regs, 0x1000) == 0, "MapMemory(s0 <- a0, 4 KiB) succeeded");
    CHECK(((const uint8_t *)(uintptr_t)s0)[0] == 0x5A && ((const uint8_t *)(uintptr_t)s0)[0xfff] == 0x5A,
          "MapMemory preserved live alias bytes into stack mapping");
    memset((void *)(uintptr_t)s0, 0x3C, 0x1000);

    memset(regs, 0, sizeof regs); regs[0] = s0; regs[1] = a0; regs[2] = 0x1000;
    CHECK(svc_dispatch(0x05, regs, 0x1000) == 0, "UnmapMemory(s0 -> a0, 4 KiB) succeeded");
    CHECK(((const uint8_t *)(uintptr_t)a0)[0] == 0x3C && ((const uint8_t *)(uintptr_t)a0)[0xfff] == 0x3C,
          "UnmapMemory preserved mutated stack bytes back into alias");
    CHECK(((const uint8_t *)(uintptr_t)a1)[0] == 0xA5 && ((const uint8_t *)(uintptr_t)a1)[0xfff] == 0xA5,
          "Adjacent 4 KiB sibling alias page untouched after remap");

    // Partial unmap + remap of sibling a1 on the same 16 KiB host page: a1 must be zeroed, a0 preserved
    memset(regs, 0, sizeof regs); regs[0] = a1; regs[1] = 0x1000;
    CHECK(svc_dispatch(0x2D, regs, 0x1000) == 0, "UnmapPhysicalMemory(a1, 4 KiB) succeeded");
    memset(regs, 0, sizeof regs); regs[0] = a1; regs[1] = 0x1000;
    CHECK(svc_dispatch(0x2C, regs, 0x1000) == 0, "MapPhysicalMemory(a1, 4 KiB) remap succeeded");
    CHECK(((const uint8_t *)(uintptr_t)a1)[0] == 0x00 && ((const uint8_t *)(uintptr_t)a1)[0xfff] == 0x00,
          "Remapped sibling 4 KiB page cleanly zeroed (host page marked exposed)");
    CHECK(((const uint8_t *)(uintptr_t)a0)[0] == 0x3C && ((const uint8_t *)(uintptr_t)a0)[0xfff] == 0x3C,
          "Live sibling 4 KiB page preserved across sibling remap");

    // Cleanup
    memset(regs, 0, sizeof regs); regs[0] = a0; regs[1] = 0x2000;
    CHECK(svc_dispatch(0x2D, regs, 0x1000) == 0, "UnmapPhysicalMemory cleanup succeeded");
    puts("6. hle_svc alias lazy-zero / exposure preservation on remap: OK");
}

// =========================================================================
// 7. hle_bigstack active-stack teardown guard (NX2Apple 0050, MIT)
// =========================================================================
static uintptr_t g_bs_probe_fp;
HLE_FORCE_BIG("_ZN3w6312bs_exit_selfEm", "w63 bigstack self-exit test", uint64_t, bs_exit_self, uint64_t exit_now) {
    g_bs_probe_fp = (uintptr_t)__builtin_frame_address(0);
    if (exit_now) pthread_exit((void *)(uintptr_t)0x5150u);
    return 0x42u;
}

extern uint64_t w63_call_on(uint64_t arg, uintptr_t top, const void *fn);
__asm__(".text\n.p2align 2\n.globl _w63_call_on\n_w63_call_on:\n"
        "    stp x29, x30, [sp, #-16]!\n"
        "    mov x29, sp\n"
        "    cbz x1, 1f\n"
        "    mov sp, x1\n"
        "1:  blr x2\n"
        "    mov sp, x29\n"
        "    ldp x29, x30, [sp], #16\n"
        "    ret\n");

typedef struct {
    uintptr_t guest_top;
    uint64_t exit_inside;
    uint64_t ret_val;
} bs_thread_arg;

static void *bs_worker(void *p) {
    bs_thread_arg *a = (bs_thread_arg *)p;
    a->ret_val = w63_call_on(a->exit_inside, a->guest_top, bs_exit_self_bs);
    return (void *)(uintptr_t)a->ret_val;
}

static void test_bigstack_active_teardown_guard(void) {
    // Allocate a 32 KiB fake guest stack inside the real hle_svc alias region so dm_guest_as_contains() is true
    uint64_t alias_base = svc_get_info(2);
    uint64_t gst = alias_base + 0x80000;
    uint64_t regs[8] = {gst, 0x8000, 0};
    CHECK(svc_dispatch(0x2C, regs, 0x1000) == 0, "MapPhysicalMemory for guest test stack succeeded");
    uintptr_t guest_top = (uintptr_t)(gst + 0x8000);

    // 7a. Normal return off bigstack -> pthread exit frees inactive bigstack normally
    bs_thread_arg a1 = {.guest_top = guest_top, .exit_inside = 0, .ret_val = 0};
    pthread_t th1;
    CHECK(pthread_create(&th1, NULL, bs_worker, &a1) == 0, "created normal bigstack worker");
    void *r1 = NULL;
    CHECK(pthread_join(th1, &r1) == 0 && (uintptr_t)r1 == 0x42u, "normal bigstack call returned 0x42 and freed cleanly");

    // 7b. pthread_exit() called FROM INSIDE the bigstack -> bs_free runs while sp is inside [base, top); must NOT crash!
    bs_thread_arg a2 = {.guest_top = guest_top, .exit_inside = 1, .ret_val = 0};
    pthread_t th2;
    CHECK(pthread_create(&th2, NULL, bs_worker, &a2) == 0, "created self-exiting bigstack worker");
    void *r2 = NULL;
    CHECK(pthread_join(th2, &r2) == 0 && (uintptr_t)r2 == 0x5150u,
          "bs_free skipped unmapping active bigstack during pthread_exit on itself");

    memset(regs, 0, sizeof regs); regs[0] = gst; regs[1] = 0x8000;
    CHECK(svc_dispatch(0x2D, regs, 0x1000) == 0, "UnmapPhysicalMemory guest test stack cleanup succeeded");
    puts("7. hle_bigstack active-stack teardown guard: OK");
}

int main(void) {
    test_sdk5_adjustable_clock_adjust();
    test_sdk4_console_motion_handles();
    test_frozen_controller_imu();
    test_ro_lookup_symbol_forced();
    test_fs_fd0_and_save_fallback();
    test_svc_remap_preservation();
    test_bigstack_active_teardown_guard();

    printf("test_w63_upstream_compat: %d checks, %d failed\n", g_checks, g_fails);
    return g_fails ? 1 : 0;
}
