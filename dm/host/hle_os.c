// Host common miscellany: guest object side table, monotonic clock, C library imports that none of the modules define.
// (The former 136 HLE entries for nn::os/mem/lmem/C++ ABI have been deleted: the SDK brings its own nn::os, and at load time not one of these entries was resolved and used.)
#include <pthread.h>
#include "hle.h"
#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#if defined(__APPLE__)
#include <sys/sysctl.h>
#endif

// Lock-free 128 B cache-line-isolated global thermal level (0=Nominal, 1=Fair, 2=Serious, 3=Critical).
// Read via weak dm_thermal_level_line_ in dm_spin.h (dm_thermal_fast / dm_spin_scale_thermal).
typedef union { _Atomic int v; char pad[128]; } dm_thermal_line_t;
_Static_assert(sizeof(dm_thermal_line_t) == 128, "128B line");
_Alignas(128) dm_thermal_line_t dm_thermal_level_line_ = {0};

static int thermal_force_eval(const char *s, double t_s) {
    if (!s || !*s) return -2;
    if (s[0] >= '0' && s[0] <= '3' && !s[1]) return s[0] - '0';
    int st[16], n = 0;
    double from[16];
    while (*s) {
        if (n == 16) return -2;
        char *e = NULL;
        long v = strtol(s, &e, 10);
        if (e == s || *e != ':' || v < 0 || v > 3) return -2;
        s = e + 1;
        double t = strtod(s, &e);
        if (e == s || !isfinite(t) || !(t >= 0.0) || (n && t < from[n - 1])) return -2;
        st[n] = (int)v;
        from[n] = t;
        n++;
        s = e;
        if (*s == ',') s++;
        else if (*s) return -2;
    }
    int r = -2;
    for (int i = 0; i < n; i++) if (t_s >= from[i]) r = st[i];
    return r;
}

static uint64_t g_thermal_t0_ns;
static pthread_once_t g_thermal_t0_once = PTHREAD_ONCE_INIT;
static void thermal_t0_init(void) { g_thermal_t0_ns = now_ns(); }

void dm_thermal_set(int level) {
    const char *fo = getenv("DM_HEAT_FORCE");
    if (fo && *fo) {
        pthread_once(&g_thermal_t0_once, thermal_t0_init);
        uint64_t now = now_ns();
        double t_s = now > g_thermal_t0_ns ? (double)(now - g_thermal_t0_ns) / 1e9 : 0.0;
        int forced = thermal_force_eval(fo, t_s);
        if (forced >= 0) level = forced;
    }
    if (level < 0) level = 0;
    if (level > 3) level = 3;
    atomic_store_explicit(&dm_thermal_level_line_.v, level, memory_order_relaxed);
}

// ---------- Side table ----------
// Lock-free even/odd seqlock readers + PTHREAD_PRIO_INHERIT writer mutex on isolated 128 B cache lines.
// Fixed-size table (OM_SIZE) guarantees lock-free readers never dereference freed memory.
#define OM_SIZE (1u << 18)
static struct { _Atomic(const void *) k; _Atomic(void *) v; } g_om[OM_SIZE];
typedef union { pthread_mutex_t mu; char pad[128]; } om_mu_line_t;
_Static_assert(sizeof(om_mu_line_t) == 128, "om_mu_line_t 128B");
_Alignas(128) static om_mu_line_t g_om_mu_line_ __attribute__((aligned(128), used)) = { .mu = PTHREAD_MUTEX_INITIALIZER };
typedef union { _Atomic uint32_t seq; char pad[128]; } om_seq_line_t;
_Static_assert(sizeof(om_seq_line_t) == 128, "om_seq_line_t 128B");
_Alignas(128) static om_seq_line_t g_om_seq_line_ __attribute__((aligned(128), used)) = {0};
static pthread_once_t g_om_mu_once = PTHREAD_ONCE_INIT;
static void om_mu_init(void) {
    pthread_mutexattr_t attr;
    if (pthread_mutexattr_init(&attr) == 0) {
        (void)pthread_mutexattr_setprotocol(&attr, PTHREAD_PRIO_INHERIT);
        (void)pthread_mutex_init(&g_om_mu_line_.mu, &attr);
        pthread_mutexattr_destroy(&attr);
    }
}
static inline void om_lock(void) {
    pthread_once(&g_om_mu_once, om_mu_init);
    pthread_mutex_lock(&g_om_mu_line_.mu);
}
static inline void om_unlock(void) {
    pthread_mutex_unlock(&g_om_mu_line_.mu);
}
static unsigned om_h(const void *k) { uint64_t x = (uint64_t)(uintptr_t)k; x ^= x >> 29; x *= 0xbf58476d1ce4e5b9ull; return (unsigned)(x >> 40) & (OM_SIZE - 1); }
void *objmap_get(const void *k) {
    if (!k || k == (const void *)1) return NULL;
    unsigned h = om_h(k);
    for (int tries = 0; tries < 4; tries++) {
        uint32_t s1 = atomic_load_explicit(&g_om_seq_line_.seq, memory_order_acquire);
        if (s1 & 1u) break;
        void *r = NULL;
        for (unsigned step = 0, i = h; step < OM_SIZE; step++, i = (i + 1u) & (OM_SIZE - 1u)) {
            const void *ck = atomic_load_explicit(&g_om[i].k, memory_order_relaxed);
            if (ck == k) { r = atomic_load_explicit(&g_om[i].v, memory_order_relaxed); break; }
            if (!ck) break;
        }
        atomic_thread_fence(memory_order_acquire);
        uint32_t s2 = atomic_load_explicit(&g_om_seq_line_.seq, memory_order_relaxed);
        if (s1 == s2) return r;
    }
    om_lock();
    void *r = NULL;
    for (unsigned step = 0, i = h; step < OM_SIZE; step++, i = (i + 1u) & (OM_SIZE - 1u)) {
        const void *ck = atomic_load_explicit(&g_om[i].k, memory_order_relaxed);
        if (ck == k) { r = atomic_load_explicit(&g_om[i].v, memory_order_relaxed); break; }
        if (!ck) break;
    }
    om_unlock();
    return r;
}
void objmap_put(const void *k, void *v) {
    if (!k || k == (const void *)1) return;
    om_lock();
    intptr_t first_tomb = -1;
    unsigned dst = 0;
    int found = 0;
    for (unsigned step = 0, i = om_h(k); step < OM_SIZE; step++, i = (i + 1u) & (OM_SIZE - 1u)) {
        const void *ck = atomic_load_explicit(&g_om[i].k, memory_order_relaxed);
        if (ck == k) { dst = i; found = 1; break; }
        if (ck == (const void *)1) {
            if (first_tomb < 0) first_tomb = (intptr_t)i;
        } else if (!ck) {
            dst = first_tomb >= 0 ? (unsigned)first_tomb : i;
            found = 1;
            break;
        }
    }
    if (!found && first_tomb >= 0) { dst = (unsigned)first_tomb; found = 1; }
    if (found) {
        uint32_t s = atomic_load_explicit(&g_om_seq_line_.seq, memory_order_relaxed);
        atomic_store_explicit(&g_om_seq_line_.seq, s + 1u, memory_order_relaxed);
        atomic_thread_fence(memory_order_release);
        atomic_store_explicit(&g_om[dst].k, k, memory_order_relaxed);
        atomic_store_explicit(&g_om[dst].v, v, memory_order_relaxed);
        atomic_store_explicit(&g_om_seq_line_.seq, s + 2u, memory_order_release);
    }
    om_unlock();
}
void *objmap_del(const void *k) {
    if (!k || k == (const void *)1) return NULL;
    om_lock();
    void *r = NULL;
    for (unsigned step = 0, i = om_h(k); step < OM_SIZE; step++, i = (i + 1u) & (OM_SIZE - 1u)) {
        const void *ck = atomic_load_explicit(&g_om[i].k, memory_order_relaxed);
        if (ck == k) {
            r = atomic_load_explicit(&g_om[i].v, memory_order_relaxed);
            uint32_t s = atomic_load_explicit(&g_om_seq_line_.seq, memory_order_relaxed);
            atomic_store_explicit(&g_om_seq_line_.seq, s + 1u, memory_order_relaxed);
            atomic_thread_fence(memory_order_release);
            atomic_store_explicit(&g_om[i].k, (const void *)1, memory_order_relaxed);
            atomic_store_explicit(&g_om[i].v, NULL, memory_order_relaxed);
            // If this deletion sits at the end of a probe cluster, clear it and any immediately preceding
            // trailing tombstones back to NULL so deleted-only clusters never degrade future lookup probes.
            unsigned nxt = (i + 1u) & (OM_SIZE - 1u);
            if (!atomic_load_explicit(&g_om[nxt].k, memory_order_relaxed)) {
                unsigned cur = i;
                for (unsigned back = 0; back < OM_SIZE; back++) {
                    if (atomic_load_explicit(&g_om[cur].k, memory_order_relaxed) != (const void *)1) break;
                    atomic_store_explicit(&g_om[cur].k, NULL, memory_order_relaxed);
                    cur = (cur - 1u) & (OM_SIZE - 1u);
                }
            }
            atomic_store_explicit(&g_om_seq_line_.seq, s + 2u, memory_order_release);
            break;
        }
        if (!ck) break;
    }
    om_unlock();
    return r;
}
// Ticks to ns by a multiply that gives the divide's result bit for bit (dm_tbconv.h; DM_NOW_MUL=0: the divide on every read, as before). The table is filled at load (or by the
// first read, if another constructor reads the clock first: any racing fill writes the same values), and the switch is read again at host start (dm_now_ns_config, main.c), after the env files: the two fills differ only in mul, and
// either way the result is the same
#include "dm_tbconv.h"
static dm_tbconv_t g_tbc;
static void clock_fast_sync(int query_ounce);
static void tbc_fill(int mul) { mach_timebase_info_data_t tb; mach_timebase_info(&tb); dm_tbconv_t c; dm_tbconv_init(&c, tb.numer, tb.denom, mul); g_tbc = c; clock_fast_sync(0); }
__attribute__((constructor)) static void tbc_load(void) { const char *e = getenv("DM_NOW_MUL"); tbc_fill(!e || atoi(e) != 0); }
void dm_now_ns_config(void) { tbc_load(); }
uint64_t now_ns(void) {
    if (__builtin_expect(!g_tbc.numer, 0)) tbc_fill(1);
    return dm_tbconv(&g_tbc, mach_absolute_time());
}
// The same, counting the time the device sleeps too (mach_continuous_time; mach_absolute_time, now_ns, stops while it sleeps, as it does with the phone locked): for
// timers that must span a break, the heat hold's (hle_nvn.c thermal_capped). Frame times stay on now_ns
uint64_t now_cont_ns(void) {
    if (__builtin_expect(!g_tbc.numer, 0)) tbc_fill(1);
    return dm_tbconv(&g_tbc, mach_continuous_time());
}
// Guest clock: the system counters the guest can read (mrs cntpct gate, svc GetSystemTick) all go through here. Default = now_ns().
// Freeze (only for the test driver DM_TICK_HOLD): while frozen the guest clock does not advance ⇒ the game's next tick never comes due; after unfreezing the frozen duration is subtracted, the guest clock is continuous with no jump
// DM_DETCLOCK=<step ns> (for replay / test runs; product runs do not set it = wall clock): from the first present on the guest clock becomes "advance a fixed step per present", not following the wall clock --
// the client's per-frame dt and the server tick catch-up snapshots are both determined by the present count, so frame N in a run is byte-for-byte comparable between two passes of the same replay (the foundation of byte-for-byte picture proof).
// Before the first frame the wall clock is still used (the boot period has waits that poll by time, freezing would hang them); at the switch it continues from the guest clock value at that time, no jump. It does not advance while frozen.
static _Atomic uint64_t g_gfrozen, g_glag, g_gdet, g_guest_frame; static _Atomic int g_gfz, g_gdet_on; static uint64_t g_gdet_step = 1;
uint64_t dm_guest_frame(void) { return atomic_load_explicit(&g_guest_frame, memory_order_relaxed); }
static int detclock_cfg(void) {
    static int c = -1; if (c < 0) { const char *e = getenv("DM_DETCLOCK"); g_gdet_step = e ? strtoull(e, 0, 0) : 0; c = g_gdet_step > 0; }
    return c;
}
static uint64_t wall_guest_ns(void) {
    return atomic_load_explicit(&g_gfz, memory_order_acquire)
               ? atomic_load_explicit(&g_gfrozen, memory_order_relaxed)
               : now_ns() - atomic_load_explicit(&g_glag, memory_order_relaxed);
}
uint64_t guest_ns(void) {
    return atomic_load_explicit(&g_gdet_on, memory_order_acquire)
               ? atomic_load_explicit(&g_gdet, memory_order_relaxed)
               : wall_guest_ns();
}
int guest_clock_pinned(void) {
    return atomic_load_explicit(&g_gdet_on, memory_order_acquire) || atomic_load_explicit(&g_gfz, memory_order_acquire);
}
uint64_t guest_ns_at_host_time(uint64_t host_ns) {
    if (atomic_load_explicit(&g_gdet_on, memory_order_acquire)) return atomic_load_explicit(&g_gdet, memory_order_relaxed);
    if (atomic_load_explicit(&g_gfz, memory_order_acquire)) return atomic_load_explicit(&g_gfrozen, memory_order_relaxed);
    uint64_t lag = atomic_load_explicit(&g_glag, memory_order_relaxed);
    return host_ns >= lag ? host_ns - lag : 0;
}
// The system counter on that clock: 19.2 MHz on the Switch, 31.25 MHz (32 ns a tick) on the Switch 2, whose SDK reads cntpct_el0 and converts with that rate
// (nn::os::GetSystemTickFrequency answers 0x1dcd650, sdk 20.5.19 Ounce). Read at 19.2 MHz, every tick span a Switch 2 game measured came out 1.63 times too short, and the
// same clock's GPU timestamps 1.63 times too late: Donkey Kong Bananza's frame-rate controller took its frame for seconds long and held it at 20 fps (present interval 3)
uint64_t guest_ticks(void) {
    uint64_t t = dm_sdk_ounce() ? guest_ns() / 32 : guest_ns() * 12 / 625;
    dm_clock_ticks[dm_clock_reads & 3] = t;
    return t;
}
uint64_t guest_tick_hz(void) { return dm_sdk_ounce() ? 31250000 : 19200000; }   // that counter's rate
int dm_detclock_enabled(void) { return detclock_cfg() && atomic_load_explicit(&g_gdet_on, memory_order_acquire); }
void dm_guest_frame_tick(void) {
    crash_watch_frame();
    atomic_fetch_add_explicit(&g_guest_frame, 1, memory_order_relaxed);
    if (!detclock_cfg()) return;
    if (!atomic_load_explicit(&g_gdet_on, memory_order_relaxed)) {
        atomic_store_explicit(&g_gdet, wall_guest_ns(), memory_order_relaxed);
        atomic_store_explicit(&g_gdet_on, 1, memory_order_release);
        clock_fast_sync(0);
        LOG("DM_DETCLOCK: from the first present on, the guest clock advances by presents, step %llu ns", (unsigned long long)g_gdet_step); return;
    }
    if (!atomic_load_explicit(&g_gfz, memory_order_acquire)) atomic_fetch_add_explicit(&g_gdet, g_gdet_step, memory_order_relaxed);
}
static _Atomic uint64_t g_gfz_thawed;   // when the guest clock last started again after a freeze (now_ns), for the freeze detector
static void guest_clock_freeze_apply(int on) {
    if (on && !atomic_load_explicit(&g_gfz, memory_order_relaxed)) {
        atomic_store_explicit(&g_gfrozen, now_ns() - atomic_load_explicit(&g_glag, memory_order_relaxed), memory_order_relaxed);
        atomic_store_explicit(&g_gfz, 1, memory_order_release);
    } else if (!on && atomic_load_explicit(&g_gfz, memory_order_relaxed)) {
        uint64_t now = now_ns();
        atomic_store_explicit(&g_gfz_thawed, now, memory_order_relaxed);
        atomic_store_explicit(&g_glag, now - atomic_load_explicit(&g_gfrozen, memory_order_relaxed), memory_order_relaxed);
        atomic_store_explicit(&g_gfz, 0, memory_order_release);
    }
}
// The freeze detector (stall.c) holds off while the guest clock stands still for any reason: the game is held on purpose there. The inline keyboard's text box (hle_swkbd.c
// h_ikb_Calc, Monster Hunter Rise's hunter name) blocks the game's thread in front_text_input with the clock frozen (reason 2) but no library applet open, so the game still
// sees focus 1 and presents nothing while the player types. Returns whether it is frozen now; *thawed: when it last started again (0: never frozen)
int guest_clock_frozen(uint64_t *thawed) {
    int fz = atomic_load_explicit(&g_gfz, memory_order_acquire);
    *thawed = atomic_load_explicit(&g_gfz_thawed, memory_order_relaxed);
    return fz;
}
// Freezing has several unrelated reasons (0 freeze tick for testing / loading screen, 1 App in background, 2 system keyboard up, 3 NVN prepare step, 4 NVN pipeline archive init):
// freeze if any holds, release only when all are lifted -- otherwise "switch to background and back while the keyboard is up" or "archive init finishes inside the prepare step"
// would release the clock early
static pthread_mutex_t g_gfz_mu = PTHREAD_MUTEX_INITIALIZER; static unsigned g_gfz_reasons;
// A suspended application does not run: Horizon suspends the whole process out of focus, iOS suspends a background app. The host freezes the guest clock in the background but its
// guest threads go on until they block, so a guest reading the clock twice there saw no time pass. Super Mario Galaxy 2's frame pacing (main+0x5926a8) took the interval between two
// frames as its period, got 0, and the next frame's loop that steps by it (main+0x9abd0) never ended. The same stall on the render thread during the host's first-submission prepare
// step or pipeline archive open (reasons 3 and 4: seconds on a slow disk or cold prebuild) let Vanillaware's main thread skip hundreds of frames and advance into texture teardown
// before frame 1 finished (13 Sentinels: Aegis Rim, SIGSEGV at main+0x309128 / +0x309e28). Guest reads of the system counter (the cntpct gate, svc GetSystemTick) wait while any
// GFZ_WAIT_MASK reason holds; host work (dm_host_work: inside a submit or present, which the graphics suspend waits for) reads the frozen clock, as do the other reasons
enum { GFZ_WAIT_MASK = (1u << 1) | (1u << 3) | (1u << 4) };
static pthread_cond_t g_gfz_cv = PTHREAD_COND_INITIALIZER; static _Atomic int g_gfz_wait;
// Each read also counts on the reading thread: a run of yields whose passes read the clock is a wait for a time, which the yield back-off sleeps from its start (hle_thread.c thr_yield)
__thread uint64_t dm_clock_reads;
__thread uint64_t dm_clock_ticks[4];
uint64_t *dm_clock_reads_ptr(void) { return &dm_clock_reads; }

// 128-byte Apple Silicon cache-line-isolated fast clock state read by entry.S (_dm_fast_cntpct_impl & Lfast_svc_1e).
// slow_flag starts at 1 until the first guest counter read lazily queries dm_sdk_ounce() (after modules have loaded) and calibrates CNTVCTSS_EL0.
typedef struct {
    uint64_t tbc_hi;             // +0:  g_tbc.hi (or 1 when CNTVCTSS_EL0 is 1 GHz = 1 ns/tick)
    uint64_t tbc_lo;             // +8:  g_tbc.lo (or 0 when CNTVCTSS_EL0 is 1 GHz)
    uint64_t tbc_lim;            // +16: upper bound on calibrated counter value (1 s refresh horizon)
    uint64_t lag;                // +24: g_glag
    _Atomic uint32_t slow_flag;  // +32: 1 = slow path required, 0 = fast path valid
    uint32_t is_ounce;           // +36: dm_sdk_ounce()
    uint32_t init_done;          // +40: 1 once dm_sdk_ounce() has been latched
    uint32_t pad0;               // +44: alignment padding
    int64_t  cntvct_off;         // +48: signed offset from CNTVCTSS_EL0 to calibrated tick/ns space
    uint64_t mat_min;            // +56: lower bound on calibrated counter value (sleep/resume/underflow guard)
    uint64_t pad1[8];            // +64..+127: full 128-byte cache-line isolation
} dm_clock_fast_t;
_Static_assert(sizeof(dm_clock_fast_t) == 128 && offsetof(dm_clock_fast_t, tbc_hi) == 0 &&
               offsetof(dm_clock_fast_t, tbc_lo) == 8 && offsetof(dm_clock_fast_t, tbc_lim) == 16 &&
               offsetof(dm_clock_fast_t, lag) == 24 && offsetof(dm_clock_fast_t, slow_flag) == 32 &&
               offsetof(dm_clock_fast_t, is_ounce) == 36 && offsetof(dm_clock_fast_t, init_done) == 40 &&
               offsetof(dm_clock_fast_t, cntvct_off) == 48 && offsetof(dm_clock_fast_t, mat_min) == 56,
               "dm_clock_fast_t layout must match entry.S");
_Alignas(128) dm_clock_fast_t dm_clock_fast = { .slow_flag = 1 };

#if defined(__aarch64__)
static int clock_fast_has_ecv(void) {
    static _Atomic int ecv = -1;
    int v = atomic_load_explicit(&ecv, memory_order_relaxed);
    if (__builtin_expect(v >= 0, 1)) return v;
    int on = 0;
#if defined(__APPLE__)
    int f = 0; size_t n = sizeof f;
    if (!sysctlbyname("hw.optional.arm.FEAT_ECV", &f, &n, NULL, 0) && f) on = 1;
#endif
    atomic_store_explicit(&ecv, on, memory_order_relaxed);
    return on;
}
#endif

static void clock_fast_sync_locked(int ounce_val) {
    atomic_store_explicit(&dm_clock_fast.slow_flag, 1u, memory_order_release);
    if (ounce_val >= 0) {
        dm_clock_fast.is_ounce = (uint32_t)(ounce_val != 0);
        dm_clock_fast.init_done = 1u;
    }
    uint64_t lag = atomic_load_explicit(&g_glag, memory_order_relaxed);
    dm_clock_fast.tbc_hi = g_tbc.hi;
    dm_clock_fast.tbc_lo = g_tbc.lo;
    dm_clock_fast.tbc_lim = g_tbc.lim;
    dm_clock_fast.lag = lag;
    int fast_ok = dm_clock_fast.init_done && g_tbc.mul && g_tbc.numer &&
                  !atomic_load_explicit(&g_gfz, memory_order_acquire) &&
                  !atomic_load_explicit(&g_gdet_on, memory_order_acquire) &&
                  !atomic_load_explicit(&g_gfz_wait, memory_order_acquire);
#if defined(__aarch64__)
    if (fast_ok && clock_fast_has_ecv()) {
        static int cal_valid;
        uint64_t cntfrq = 0;
        __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(cntfrq));
        uint64_t mat_hz = g_tbc.numer ? (1000000000ull * (uint64_t)g_tbc.denom) / (uint64_t)g_tbc.numer : 0;
        uint64_t best_c0 = 0, best_c1 = 0, best_m = 0, best_span = UINT64_MAX;
        for (int tries = 0; tries < 4; tries++) {
            uint64_t c0, c1, m;
            __asm__ volatile("mrs %0, S3_3_C14_C0_6" : "=r"(c0) : : "memory");
            m = mach_absolute_time();
            __asm__ volatile("mrs %0, S3_3_C14_C0_6" : "=r"(c1) : : "memory");
            uint64_t span = c1 >= c0 ? c1 - c0 : UINT64_MAX;
            if (span < best_span) { best_span = span; best_c0 = c0; best_c1 = c1; best_m = m; }
            if (span == 0) break;
        }
        uint64_t mid = best_c0 + ((best_c1 - best_c0) >> 1);
        if (cntfrq && cntfrq == mat_hz) {
            dm_clock_fast.cntvct_off = (int64_t)(best_m - mid);
            dm_clock_fast.mat_min = best_m;
            uint64_t lim_1s = best_m <= UINT64_MAX - cntfrq ? best_m + cntfrq : UINT64_MAX;
            dm_clock_fast.tbc_lim = g_tbc.lim < lim_1s ? g_tbc.lim : lim_1s;
            cal_valid = 1;
        } else if (cntfrq == 1000000000ull) {
            // Apple M4/A20+ on Darwin 27: CNTVCTSS_EL0 ticks at 1 GHz (1 ns/tick) while mach_timebase_info is 24 MHz (125/3).
            // Set tbc_hi=1, tbc_lo=0 so entry.S computes host_ns directly from CNTVCTSS_EL0 + cntvct_off.
            uint64_t m_ns = dm_tbconv(&g_tbc, best_m);
            int64_t new_off = (int64_t)(m_ns - mid);
            int64_t old_off = dm_clock_fast.cntvct_off;
            uint64_t abs_d = (new_off >= old_off)
                                 ? ((uint64_t)new_off - (uint64_t)old_off)
                                 : ((uint64_t)old_off - (uint64_t)new_off);
            if (!cal_valid || abs_d > 1000ull) {
                dm_clock_fast.cntvct_off = new_off;
                cal_valid = 1;
            }
            dm_clock_fast.tbc_hi = 1;
            dm_clock_fast.tbc_lo = 0;
            uint64_t lo_floor = m_ns > 1000ull ? m_ns - 1000ull : 0;
            dm_clock_fast.mat_min = lo_floor > lag ? lo_floor : lag;
            dm_clock_fast.tbc_lim = m_ns <= UINT64_MAX - 1000000000ull ? m_ns + 1000000000ull : UINT64_MAX;
        } else {
            fast_ok = 0;
        }
    } else {
        fast_ok = 0;
    }
#endif
    atomic_store_explicit(&dm_clock_fast.slow_flag, fast_ok ? 0u : 1u, memory_order_release);
}
static void clock_fast_sync(int query_ounce) {
    int ounce_val = query_ounce ? (dm_sdk_ounce() ? 1 : 0) : -1;
    pthread_mutex_lock(&g_gfz_mu);
    clock_fast_sync_locked(ounce_val);
    pthread_mutex_unlock(&g_gfz_mu);
}
void dm_clock_fast_refresh(void) { clock_fast_sync(1); }

void guest_clock_read_wait(void) {
    dm_clock_reads++;
    if (__builtin_expect(!atomic_load_explicit(&g_gfz_wait, memory_order_acquire), 1) ||
        atomic_load_explicit(&dm_host_work, memory_order_relaxed)) return;
    pthread_mutex_lock(&g_gfz_mu);
    while (g_gfz_reasons & GFZ_WAIT_MASK) pthread_cond_wait(&g_gfz_cv, &g_gfz_mu);
    pthread_mutex_unlock(&g_gfz_mu);
}
uint64_t dm_cntpct_slow_full(void) {
    guest_clock_read_wait();
    if (__builtin_expect(!g_tbc.numer, 0)) tbc_fill(1);
    clock_fast_sync(1);
    return guest_ticks();
}
HLE_FORCE("_ZN2nn2os13GetSystemTickEv", "system counter tick at the guest rate without _dm_gate", uint64_t, h_os_GetSystemTick, void) {
    guest_clock_read_wait();
    return guest_ticks();
}
HLE_FORCE("_ZN2nn2os26GetSystemTickFrequencyEv", "system counter rate (31.25 MHz Switch 2 / 19.2 MHz Switch 1)", uint64_t, h_os_GetSystemTickFrequency, void) {
    return guest_tick_hz();
}
void guest_clock_freeze_for(int reason, int on) {
    pthread_mutex_lock(&g_gfz_mu);
    atomic_store_explicit(&dm_clock_fast.slow_flag, 1u, memory_order_release);
    if (on) g_gfz_reasons |= 1u << reason; else g_gfz_reasons &= ~(1u << reason);
    guest_clock_freeze_apply(g_gfz_reasons != 0);
    int wait = (g_gfz_reasons & GFZ_WAIT_MASK) != 0;
    atomic_store_explicit(&g_gfz_wait, wait, memory_order_release);
    clock_fast_sync_locked(-1);
    if (!wait) pthread_cond_broadcast(&g_gfz_cv);   // after the clock is running again: a released read sees it continue
    pthread_mutex_unlock(&g_gfz_mu);
}
void guest_clock_freeze(int on) { guest_clock_freeze_for(0, on); }
// Entropy source: true random by default (arc4random); with DM_DETCLOCK on it becomes a fixed-seed splitmix64 stream (so that replay pictures are byte-for-byte comparable, the camp blue fire particles differed between two passes).
// The two outlets (libc getentropy, svc GetInfo RandomEntropy) share one stream; the call count is reported in the log (first call and every 1000 calls)
static _Atomic uint64_t g_detrng = 0x5357444554524e47ull; static _Atomic uint64_t g_detrng_n;
uint64_t dm_entropy64(void) {
    if (!detclock_cfg()) return ((uint64_t)arc4random() << 32) | arc4random();
    uint64_t z = atomic_fetch_add(&g_detrng, 0x9E3779B97F4A7C15ull) + 0x9E3779B97F4A7C15ull;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull; z = (z ^ (z >> 27)) * 0x94D049BB133111EBull; z ^= z >> 31;
    uint64_t n = atomic_fetch_add(&g_detrng_n, 1) + 1; if (n == 1 || n % 1000 == 0) LOG("DM_DETCLOCK: deterministic entropy call %llu", (unsigned long long)n);
    return z;
}
HLE("getentropy", int, g_getentropy, void *p, size_t n) {
    if (!detclock_cfg()) { arc4random_buf(p, n); return 0; }
    for (size_t i = 0; i < n; i += 8) { uint64_t v = dm_entropy64(); memcpy((uint8_t *)p + i, &v, n - i < 8 ? n - i : 8); }
    return 0;
}
// The SDK's own getentropy (Unicorn Overlord, SDK 16.2.4: std::random_device at nnMain) fills through nn::crypto::GenerateCryptographicallyRandomBytes, which opens the csrng service;
// Pokémon Legends: Z-A (SDK 19) calls it first thing in nnMain (main+0x1734b4)
// (InitializeCsrng → sm::Initialize, the game aborted there). The call goes through the sdk's PLT, so the takeover gives it the same stream as getentropy above
HLE_FORCE("_ZN2nn6crypto36GenerateCryptographicallyRandomBytesEPvm", "csrng service; host entropy (the getentropy stream)", void, g_csrng_bytes, void *p, size_t n) {
    g_getentropy(p, n);
}

// ---------- getenv: the game profile's game_env ----------
// Horizon gives a program no environment, and the SDK's C library starts with an empty environ. Runtimes that take their settings from the environment then run on defaults sized for the
// Switch's 64 GB alias region: Absolum's .NET GC (NativeAOT) reserves 5 × its heap limit as its region range, 3.75 GB, unless DOTNET_GCRegionRange says otherwise.
// The profile's game_env (KEY=VALUE, separated by spaces; DM_GAME_ENV overrides it, also from Documents/env.txt) answers getenv for those names; any other name goes to the SDK's own getenv
static const char **g_env_kv;   // "KEY=VALUE" strings, NULL-terminated
static void game_env_init(void) {
    const char *e = getenv("DM_GAME_ENV"); if (!e) e = DM_GAME_ENV;
    int n = 0; for (const char *p = e; *p; p++) n += *p == '=';
    if (!(g_env_kv = calloc((size_t)n + 1, sizeof *g_env_kv))) die("game_env allocation failed");
    char *s = strdup(e); int k = 0;
    for (char *t = strtok(s, " "); t && k < n; t = strtok(NULL, " ")) if (strchr(t, '=')) g_env_kv[k++] = t;
    if (k) LOG("game environment (%s): %s", getenv("DM_GAME_ENV") ? "DM_GAME_ENV" : "game profile game_env", e);
    else free(s);   // no accepted entry points into the copy
}
static const char *const *game_env(void) { static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, game_env_init); return g_env_kv; }
HLE_FORCE("getenv", "the game profile's game_env answers its names; the SDK's own getenv (an empty environ on Horizon) the rest", char *, g_getenv, const char *name) {
    static char *(*orig)(const char *);
    size_t n = name ? strlen(name) : 0;
    for (const char *const *p = game_env(); n && *p; p++) if (!strncmp(*p, name, n) && (*p)[n] == '=') return (char *)*p + n + 1;
    if (!orig && !(orig = guest_sym("getenv"))) return NULL;
    return orig(name);
}

// ---------- nn::mem::StandardAllocator::Allocate(size): Vanillaware's large blocks aligned to 64 KB (profile key alloc_big_align) ----------
// 13 Sentinels 1.10's own malloc (main 4b632573…, main+0x310550) is StandardAllocator::Allocate(size). It gets the storage of a GPU memory pool from malloc rounded only to 4 KB (main+0x3073b8),
//   then cuts three ring heaps out of the pool at 64 KB alignment relative to the GPU address (main+0x30c118), and the pool size is exactly their sum (main+0x307adc). On the Switch a pool's GPU address is aligned to a big page;
//   the host's GPU address is the CPU address, which is only 4 KB aligned, so up to 60 KB is lost at the start, the third ring heap (16 MB, used by the main thread's allocations while a command buffer is recorded) does not fit and keeps base 0,
//   and the first allocation while recording writes through a null pointer (main+0x2fa9a0, when the prologue enters its first battle).
// Unicorn Overlord 1.05 (main c841ffe2…), the same engine: operator new (main+0x5a55d4) takes the calling thread's ring heap (bump allocator main+0x5b8504: cursor +0x20 starts at the base) and one kept base 0.
//   Past the title screen the first allocation from it returned 0, which operator new's null check skipped, and the next returned 0x200; its constructor (main+0x5a3224 via main+0x4c754) wrote to 0x268.
//   With the profile key, allocations of 64 KB or more are aligned to 64 KB (Allocate(size, 0x10000)), which puts the pool storage on a 64 KB boundary. Other games forward unchanged
static void *(*g_sa_alloc)(void *, size_t), *(*g_sa_alloc_al)(void *, size_t, size_t);
static int g_sa_big_align;
static _Atomic int g_sa_ready;
static pthread_once_t g_sa_once = PTHREAD_ONCE_INIT;
static void sa_init(void) {
    module_t *ms[16]; int nms = dm_sdk_modules(ms, 16);   // sdk, else the subsdk module that defines it
    for (int i = 0; i < nms && !(g_sa_alloc && g_sa_alloc_al); i++) {
        if (!g_sa_alloc) g_sa_alloc = module_sym(ms[i], "_ZN2nn3mem17StandardAllocator8AllocateEm");
        if (!g_sa_alloc_al) g_sa_alloc_al = module_sym(ms[i], "_ZN2nn3mem17StandardAllocator8AllocateEmm");
    }
    if (!g_sa_alloc || !g_sa_alloc_al) die("StandardAllocator::Allocate not found in the SDK");
    g_sa_big_align = DM_GAME_ALLOC_BIG_ALIGN;
    if (g_sa_big_align) LOG("StandardAllocator::Allocate: allocations ≥ 64 KB are 64 KB aligned (game profile alloc_big_align: memory pool storage, see hle_os.c)");
    atomic_store_explicit(&g_sa_ready, 1, memory_order_release);
}
HLE_FORCE("_ZN2nn3mem17StandardAllocator8AllocateEm", "passed straight to the SDK; with the profile's alloc_big_align (13 Sentinels, Unicorn Overlord) allocations ≥ 64 KB are 64 KB aligned (memory pool start)", void *, h_mem_SAAllocate, void *self, size_t size) {
    if (__builtin_expect(!atomic_load_explicit(&g_sa_ready, memory_order_acquire), 0))
        pthread_once(&g_sa_once, sa_init);
    return g_sa_big_align && size >= 0x10000 ? g_sa_alloc_al(self, size, 0x10000) : g_sa_alloc(self, size);
}
