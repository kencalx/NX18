// Exercise the public size -> caller allocation -> both SDK open routes -> close boundary.
// The service requirement must not be inflated by the local backend's different command representation.
// DM_AUDREN_WIRE: each open wires the pages of the buffer the SDK renders in and Close unwires the same range after the SDK's Close; =0 wires nothing; a refused wire touches the
// pages once and unwires nothing; one real mlock/munlock. DM_AUDREN_UPDATER_RT with real threads and the real kernel: while a time-constraint thread waits in the render thread's
// taking of the update lock (update_lock_lent) for an update inside the SDK's Update, the updating thread runs at a raised priority, and after the update at its own again with
// its QoS class unchanged; with =0 the render thread does not wait there and lends nothing
#include "../hle.h"
#include <assert.h>
#include <errno.h>

static void *backing;
static size_t backing_size;
static int allocations, frees, fail_alloc;
static int work_alloc(void **out, size_t align, size_t size) {
    if (fail_alloc) return ENOMEM;
    int r = posix_memalign(out, align, size);
    if (!r) { assert(!backing); backing = *out; backing_size = size; allocations++; }
    return r;
}
static void work_free(void *p) {
    if (p) { assert(p == backing); backing = NULL; backing_size = 0; frees++; }
    free(p);
}
#define posix_memalign work_alloc
#define free work_free
#include "../hle_audren.c"
#undef posix_memalign
#undef free
#include <pthread.h>

// DM_AUDREN_WIRE: the ranges wired and unwired (live: the real calls, counted)
static const void *wired_p, *unwired_p; static size_t wired_n, unwired_n; static int wires, unwires, wire_fail, wire_live;
static int t_mlock(const void *p, size_t n) {
    wires++; if (wire_fail) { errno = EAGAIN; return -1; }
    wired_p = p; wired_n = n;
    return wire_live ? mlock(p, n) : 0;
}
static int t_munlock(const void *p, size_t n) { unwires++; unwired_p = p; unwired_n = n; return wire_live ? munlock(p, n) : 0; }
// DM_AUDREN_UPDATER_RT: the SDK's Update (its updating thread U) and a real-time render thread R taking the update lock through update_lock_lent, both real pthreads
static uint8_t upd_sys[0x400];
static _Atomic int r_waiting, r_done;
static _Atomic int pri_before; static int pri_during, pri_after;
static int curpri(void) {
    thread_extended_info_data_t i; mach_msg_type_number_t n = THREAD_EXTENDED_INFO_COUNT;
    assert(thread_info(pthread_mach_thread_np(pthread_self()), THREAD_EXTENDED_INFO, (thread_info_t)&i, &n) == KERN_SUCCESS);
    return i.pth_curpri;
}
static Result sdk_update(void *sys, void *o, size_t on, void *p, size_t pn, const void *in, size_t inn) {   // U, inside the hook
    (void)sys; (void)o; (void)on; (void)p; (void)pn; (void)in; (void)inn;
    pri_before = curpri();
    while (!atomic_load(&r_waiting)) usleep(200);
    pri_during = pri_before;   // the highest seen in 1 s while R waits (or until R got through: nothing held it)
    for (int i = 0; i < 1000 && !atomic_load(&r_done); i++) { int c = curpri(); if (c > pri_during) pri_during = c; if (pri_during > pri_before) break; usleep(1000); }
    return RES_OK;
}
static void no_lock(void *m) { (void)m; }
static void *r_thread(void *unused) {   // R: the render thread of renderer 0, real time, taking the update lock
    (void)unused;
    mach_timebase_info_data_t tb; assert(mach_timebase_info(&tb) == KERN_SUCCESS);
    thread_time_constraint_policy_data_t p = {.period = (uint32_t)(5000000ull * tb.denom / tb.numer), .computation = (uint32_t)(1000000ull * tb.denom / tb.numer),
                                              .constraint = (uint32_t)(5000000ull * tb.denom / tb.numer), .preemptible = TRUE};
    assert(thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT) == KERN_SUCCESS);
    t_ar = &g_ar[0];
    while (!pri_before) usleep(200);   // U is inside the SDK's Update
    atomic_store(&r_waiting, 1);
    update_lock_lent(&g_ar[0], no_lock, NULL);
    atomic_store(&r_done, 1);
    return NULL;
}
static void *u_thread(void *unused) {
    (void)unused;
    assert(!pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0));
    assert(h_ars_Update(upd_sys, NULL, 0, NULL, 0, NULL, 0) == RES_OK);
    while (!atomic_load(&r_done)) usleep(200);
    pri_after = curpri();
    assert(qos_class_self() == QOS_CLASS_USER_INTERACTIVE);
    return NULL;
}
static void run_lend(void) {
    g_ar[0].updated = 0; pri_before = pri_during = pri_after = 0; atomic_store(&r_waiting, 0); atomic_store(&r_done, 0);
    pthread_t u, r; assert(!pthread_create(&u, NULL, u_thread, NULL) && !pthread_create(&r, NULL, r_thread, NULL));
    assert(!pthread_join(u, NULL) && !pthread_join(r, NULL));
}
enum { SDK_WORK = 0x760000, SERVICE_WORK = 0x61d000 };
static int opens, starts, joins, closes, fail_open, nested;
static int event_destroys, event_binds, attaches, event_in_handle;
static void *sdk_event, *game_event;
static void *sdk_work;
static int acquire_during_destroy;
static uint64_t notify_binding; static int notify_signals;
static char switch_event[64]; static uint64_t switch_binding; static int switch_signals;
static char notify_event[64];   // the output device notification's event (SDK 21+ names)
static int notify_binds, notify_destroys;
static void *map_key, *map_value;
static size_t sdk_size(const uint8_t *param) {
    assert(*(int32_t *)(param + P_DEVICE) == 1 && *(int32_t *)(param + P_MODE) == 1);
    assert((*(uint32_t *)(param + 0x34) & 0xffffff) == 0x564552 || (*(uint32_t *)(param + 0x38) & 0xffffff) == 0x564552);
    return SDK_WORK;
}
static Result sdk_open(void **handle, const uint8_t *param, void *work, size_t size) {
    opens++;
    size_t need = h_ar_WorkSize(param);   // SDK opens can query the already converted parameter through the PLT
    assert(need == SDK_WORK);
    if (!work || ((uintptr_t)work & (WORK_PAGE - 1)) || size < need) return RES_FAIL;
    if (fail_open) return RES_FAIL;
    assert(!backing || (work == backing && size == backing_size));
    sdk_work = work;
    memset(work, 0x5a, need);   // touch the entire area, not just the handle
    handle[0] = work; handle[1] = (uint8_t *)work + 0x80;
    return RES_OK;
}
static Result sdk_open_ev(void **handle, void *ev, const uint8_t *param, void *work, size_t size) {
    assert(ev && ev != game_event);   // the SDK's CPU / manual open keeps this object and signals it on every render: the renderer's, never the game's
    sdk_event = ev;
    Result r = nested ? h_ar_Open0(handle, param, work, size) : sdk_open(handle, param, work, size);
    if (!r && event_in_handle) handle[1] = ev;   // SDK 3 to 12 keep the event in the handle (SDK 3 sdk+0x17dffc, SDK 12 sdk+0x4d274); SDK 18 keeps it at *handle[1]
    return r;
}
static void sdk_destroy_event(void *ev) {
    if (ev == notify_event) {
        if (acquire_during_destroy) assert(h_ad_Notify21(notify_event) == 0x499);
        notify_destroys++; notify_binding = 0; return;
    }
    assert(ev == sdk_event); event_destroys++;
}
static uint32_t sdk_readable(const void *ev) { assert(ev == sdk_event && event_binds); return 0x1002; }
static void sdk_attach(void *ev, uint32_t h, int managed, int clear) {   // the game's object gets the copied read end, managed by the game, auto-clear: what the DSP open attaches
    assert(ev == game_event && h == 0x1003 && managed == 1 && clear == 1);
    attaches++;
}
static void sdk_close(void *obj, void *state) {
    assert(obj == sdk_work && state == (event_in_handle ? sdk_event : (uint8_t *)sdk_work + 0x80));
    assert(((uint8_t *)obj)[SDK_WORK - 1] == 0x5a);   // storage is alive through SDK teardown
    closes++;
}
void *guest_sym(const char *name) {
    if (!strcmp(name, hle_force_h_ar_WorkSize.name)) return sdk_size;
    if (!strcmp(name, hle_force_h_ar_Open.name)) return sdk_open_ev;
    if (!strcmp(name, hle_force_h_ar_Open0.name)) return sdk_open;
    if (!strcmp(name, hle_force_h_ar_Close.name)) return sdk_close;
    if (!strcmp(name, "_ZN2nn5audio29ExecuteAudioRendererRenderingENS0_19AudioRendererHandleE")) return sdk_close;   // an SDK with the renderer in the process (from SDK 3); never called here
    if (!strcmp(name, "_ZN2nn2os18DestroySystemEventEPNS0_15SystemEventTypeE")) return sdk_destroy_event;
    if (!strcmp(name, "_ZN2nn2os30GetReadableHandleOfSystemEventEPKNS0_15SystemEventTypeE")) return sdk_readable;
    if (!strcmp(name, "_ZN2nn2os33AttachReadableHandleToSystemEventEPNS0_15SystemEventTypeEjbNS0_14EventClearModeE")) return sdk_attach;
    if (!strcmp(name, "_ZN2nn5audio6server17AudioRenderSystem6UpdateEPvmS3_mPKvm")) return sdk_update;
    return NULL;
}
void *objmap_get(const void *key) { return key == map_key ? map_value : NULL; }
void objmap_put(const void *key, void *value) { assert(!map_key); map_key = (void *)key; map_value = value; }
void *objmap_del(const void *key) {
    if (key != map_key) return NULL;
    void *value = map_value; map_key = map_value = NULL; return value;
}
void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int prio, size_t stack) {
    (void)fn; (void)arg; (void)prio; (void)stack; starts++; return (void *)1;
}
void dm_guest_thread_join(void *tt) {
    assert(tt == (void *)1 && !atomic_load(&g_ar[0].open));
    assert(((uint8_t *)sdk_work)[SDK_WORK - 1] == 0x5a);   // storage also survives the render thread
    joins++;
}
uint64_t now_ns(void) { return 0; }
module_t *module_of(const void *p) { (void)p; return NULL; }
void *dm_pcmout_open_sink(void) { return NULL; }
int dm_audio_output_channels(void) { return 2; }   // the renderer tests here take the stereo route
int dm_audio_route(void) { return 2; }
void dm_pcmout_close(void *k) { (void)k; }
void dm_pcmout_start(void *k) { (void)k; }
int dm_pcmout_append(void *k, void *b) { (void)k; (void)b; return 0; }
void *dm_pcmout_released(void *k) { (void)k; return NULL; }
void dm_pcmout_wait(void *k, int ms) { (void)k; (void)ms; }
uint32_t dm_audio_io_frames(void) { return 0; }   // DM_AUDIO_IO_MS unset (audio_io.h): 4 blocks in flight
void hle_bind_system_event(void *ev, int ac) {
    if (ev == notify_event) { assert(ac == 0); notify_binds++; notify_binding = 0x7000 + (unsigned)notify_binds; return; }
    if (ev == switch_event) { assert(ac == 0); switch_binding++; return; }
    assert(ev == sdk_event && ac == 1 && event_destroys == 2 * event_binds + 1);   // after the open destroys the SDK's local event (each earlier Close destroyed one more)
    event_binds++;
}
uint32_t hle_dup_readable_handle(uint32_t h) { assert(h == 0x1002); return 0x1003; }

int main(void) {
    g_wire_lock = t_mlock; g_wire_unlock = t_munlock;
    uint8_t param[P_SIZE] = {0}, saved[P_SIZE];
    const uint32_t words[] = {48000, 240, 132, 19, 138, 1, 16, 0, 0, 85, 1800, 0, 0, 0x38564552};
    memcpy(param, words, sizeof words);
    memcpy(saved, param, sizeof param);
    // Expected results were obtained by executing Horizon audio build 3a75b4a6's sizing routine,
    // independently of this implementation. A changed count must change the service requirement.
    const struct { int revision, word, value; size_t expected; } cases[] = {
        {8, 4, 138, 0x61d000}, {8, 4, 137, 0x61b000}, {8, 3, 18, 0x5f7000},
        {8, 10, 1799, 0x61c000}, {8, 7, 2, 0x622000}, {9, 4, 138, 0x61e000},
        {12, 4, 138, 0x5f7000}, {14, 4, 138, 0x621000}, {15, 4, 138, 0x6a4000}
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
        memcpy(param, saved, sizeof param);
        *(uint32_t *)(param + 0x34) = 0x30564552 + ((uint32_t)cases[i].revision << 24);
        ((uint32_t *)param)[cases[i].word] = cases[i].value;
        size_t got = h_ar_WorkSize(param);
        if (got != cases[i].expected) { fprintf(stderr, "service size case %zu: expected %#zx got %#zx\n", i, cases[i].expected, got); return 1; }
    }
    memcpy(param, saved, sizeof param);
    *(uint32_t *)(param + 0x34) = 0x34564552;
    *(uint32_t *)(param + 0x24) = *(uint32_t *)(param + 0x28) = 0;
    assert(h_ar_WorkSize(param) == 0x308000);   // fixed command buffer and performance format 1
    // The longer SDK 8 public layout, padding bytes, and unknown future revisions.
    memcpy(param, saved, sizeof param);
    *(uint32_t *)(param + 0x34) = 0;
    *(uint32_t *)(param + 0x38) = 0x38564552;
    param[0x21] = param[0x22] = param[0x23] = 0xff;
    assert(h_ar_WorkSize(param) == SERVICE_WORK);
    memcpy(param, saved, sizeof param);
    *(uint32_t *)(param + 0x34) = 0x40564552;
    assert(h_ar_WorkSize(param) == SDK_WORK);
    memcpy(param, saved, sizeof param);
    assert(h_ar_WorkSize(param) == SERVICE_WORK);
    void *work; assert(!posix_memalign(&work, WORK_PAGE, SDK_WORK));
    memset(work, 0xa5, SDK_WORK);
    void *handle[2], *event[8]; game_event = event;
    for (int route = 0; route < 4; route++) {   // no event, event, nested open, event kept in the handle (SDK 3 to 12)
        nested = route == 2; event_in_handle = route == 3;
        int a = allocations, s = starts, c = closes;
        Result r = route ? h_ar_Open(handle, event, param, work, SERVICE_WORK) : h_ar_Open0(handle, param, work, SERVICE_WORK);
        assert(!r && allocations == a + 1 && starts == s + 1);
        assert(handle[0] != work && map_value == backing);
        assert(((uint8_t *)work)[0] == 0xa5 && ((uint8_t *)work)[SERVICE_WORK - 1] == 0xa5);
        assert(!memcmp(param, saved, sizeof param));
        if (route) {
            assert((uint8_t *)sdk_event >= (uint8_t *)g_rev && (uint8_t *)sdk_event < (uint8_t *)(g_rev + 4));
            assert(g_ar[0].handle[1] == (event_in_handle ? sdk_event : (uint8_t *)sdk_work + 0x80));
            memset(event, 0xee, sizeof event);   // the game may reuse its object at once (LEGO Star Wars: on its stack; Little Nightmares): nothing refers to it
        }
        // DM_AUDREN_WIRE: the pages of the buffer the SDK renders in (the host's own here), whole pages
        assert(wired_p == sdk_work && wired_n == SDK_WORK && !((uintptr_t)wired_p & (getpagesize() - 1)) && g_ar[0].wired == sdk_work);
        int d = event_destroys, uw = unwires;
        h_ar_Close(handle[0], handle[1]);
        assert(unwires == uw + 1 && unwired_p == wired_p && unwired_n == wired_n && !g_ar[0].wired);
        assert(!backing && !map_key && allocations == frees && closes == c + 1 && joins == starts);
        assert(event_destroys == d + !!route && !rev_find(handle[0]));   // Close destroys the renderer's event and frees its slot
    }
    event_in_handle = nested = 0;
    assert(event_destroys == 6 && event_binds == 3 && attaches == 3);   // each event open replaces the SDK's local event once, attaches the game's, and Close destroys it
    fail_open = 1;
    int s = starts;
    assert(h_ar_Open0(handle, param, work, SERVICE_WORK));
    assert(!backing && !map_key && allocations == frees && starts == s);
    fail_open = 0; fail_alloc = 1;
    int o = opens;
    assert(h_ar_Open0(handle, param, work, SERVICE_WORK));
    assert(opens == o && starts == s && !backing);
    fail_alloc = 0;
    // Invalid caller storage is still rejected, without giving it a host allocation.
    int a = allocations;
    assert(h_ar_Open0(handle, param, NULL, WORK_PAGE));
    assert(h_ar_Open0(handle, param, (uint8_t *)work + 1, WORK_PAGE));
    assert(h_ar_Open0(handle, param, work, WORK_PAGE - 1));
    assert(h_ar_Open0(handle, param, work, SERVICE_WORK - WORK_PAGE));
    assert(allocations == a && starts == s);
    // An existing full-size buffer and an explicitly CPU renderer retain caller ownership.
    for (int cpu = 0; cpu < 2; cpu++) {
        *(int32_t *)(param + P_DEVICE) = cpu;
        if (cpu) assert(h_ar_WorkSize(param) == SDK_WORK);
        assert(!h_ar_Open0(handle, param, work, SDK_WORK));
        assert(handle[0] == work && allocations == a && !map_key);
        h_ar_Close(handle[0], handle[1]);
    }
    // DM_AUDREN_WIRE: a caller buffer that is not page aligned (an explicitly CPU renderer) is wired by its whole pages; a refused wire touches them and unwires nothing at Close; =0
    // wires nothing; then one real mlock and munlock of the buffer
    {   *(int32_t *)(param + P_DEVICE) = 1;
        int w = wires, uw = unwires;
        const void *wp; size_t wn;   // Ocarina of Time's 0x2e7000 bytes, not page aligned
        assert(wire_range((uint8_t *)work + 0x10, 0x2e7000, &wp, &wn));
        size_t pg = (size_t)getpagesize(); uintptr_t lo = ((uintptr_t)work + 0x10) & ~(pg - 1), hi = ((uintptr_t)work + 0x10 + 0x2e7000 + pg - 1) & ~(pg - 1);
        assert(wires == w + 1 && wp == (const void *)lo && wn == hi - lo && wired_p == wp && wired_n == wn);
        wire_drop(wp, wn); assert(unwires == uw + 1 && unwired_p == wp && unwired_n == wn);
        wire_fail = 1; w = wires; uw = unwires;
        assert(!h_ar_Open0(handle, param, work, SDK_WORK)); assert(wires == w + 1 && !g_ar[0].wired);
        h_ar_Close(handle[0], handle[1]); assert(unwires == uw);
        wire_fail = 0;
        setenv("DM_AUDREN_WIRE", "0", 1); g_wire = -1; w = wires;
        assert(!h_ar_Open0(handle, param, work, SDK_WORK)); assert(wires == w && !g_ar[0].wired);
        h_ar_Close(handle[0], handle[1]); assert(unwires == uw);
        unsetenv("DM_AUDREN_WIRE"); g_wire = -1;
        wire_live = 1; w = wires;
        assert(!h_ar_Open0(handle, param, work, SDK_WORK)); assert(wires == w + 1 && g_ar[0].wired == work);   // the real call succeeded (no memory-lock limit here)
        h_ar_Close(handle[0], handle[1]); assert(unwires == uw + 1);
        printf("audren wire: a real mlock of the %#x-byte work buffer, munlock at Close\n", SDK_WORK);
        wire_live = 0;
        *(int32_t *)(param + P_DEVICE) = 0;
    }
    // DM_AUDREN_UPDATER_RT on real pthreads: the SDK's Update runs real time and the thread is time-sharing after; =0 and a thread already real time keep their policy
    {   assert(!h_ar_Open0(handle, param, work, SDK_WORK));
        run_lend();
        printf("audren updater: priority %d before, %d while the real-time render thread waits for the update lock, %d after (QoS class unchanged)\n", pri_before, pri_during, pri_after);
        assert(g_ar[0].sys == upd_sys && pri_during > pri_before && pri_after == pri_before);
        setenv("DM_AUDREN_UPDATER_RT", "0", 1); g_upd_rt = -1;
        run_lend();
        printf("audren updater, DM_AUDREN_UPDATER_RT=0: priority %d before, %d while the render thread takes the update lock, %d after\n", pri_before, pri_during, pri_after);
        assert(pri_during == pri_before && pri_after == pri_before);
        unsetenv("DM_AUDREN_UPDATER_RT"); g_upd_rt = -1;
        h_ar_Close(handle[0], handle[1]);
    }
    free(work);
    // The output device notification: a second acquire is refused until a release, which destroys the event as the SDK's does (Nintendo Switch Sports Resort, main+0x3af119c)
    h_ad_NotifyRelease21(notify_event);   // never acquired: nothing to destroy
    assert(notify_destroys == 0);
    assert(h_ad_Notify21(notify_event) == RES_OK);
    assert(h_ad_Notify21(notify_event) == 0x499 && notify_binds == 1);   // the second acquire, before a release, is refused
    dm_audio_device_changed(); assert(notify_signals == 1);
    acquire_during_destroy = 1;
    h_ad_NotifyRelease21(notify_event);
    acquire_during_destroy = 0;
    dm_audio_device_changed(); assert(notify_signals == 1);
    assert(notify_destroys == 1);
    assert(h_ad_Notify21(notify_event) == RES_OK && notify_binds == 2);
    dm_audio_device_changed(); assert(notify_signals == 2);
    h_ad_NotifyRelease21(notify_event);
    assert(notify_destroys == 2);
    switch_binding = 0x8000; h_ad_Notify7(switch_event);
    dm_audio_device_changed(); assert(switch_signals == 1);
    // Destroy/rebind the same storage as an unrelated event: the old audio subscriber cannot signal it.
    switch_binding++;
    dm_audio_device_changed(); assert(switch_signals == 1 && notify_signals == 2);
    h_ad_Notify7(switch_event);
    dm_audio_device_changed(); assert(switch_signals == 2);
    puts("audren work buffer: Horizon sizing fixtures, both opens, nested open, failures and close lifetime passed");
    return 0;
}

uint64_t hle_system_event_binding(void *ev) { assert(ev == notify_event || ev == switch_event); return ev == notify_event ? notify_binding : switch_binding; }
int hle_signal_system_event_binding(uint64_t binding) {
    if (!binding) return 0;
    if (binding == notify_binding) { notify_signals++; return 1; }
    if (binding == switch_binding) { switch_signals++; return 1; }
    return 0;
}
