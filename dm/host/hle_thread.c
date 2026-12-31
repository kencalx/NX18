#include "game_profile.h"
//          0x10 GetCurrentProcessorNumber 0x25 GetThreadId 0x19 CancelSynchronization
// Thread and synchronization SVCs of the Horizon kernel, implemented natively: each guest thread = one host pthread, running on the guest stack given by the SDK.
// The SDK's nn::os runs as is; only the "kernel" underneath it is replaced by the host:
//   Threads    0x08 CreateThread 0x09 StartThread 0x0A ExitThread 0x0B SleepThread 0x0C/0x0D priority 0x0E/0x0F core mask
//              0x10 GetCurrentProcessorNumber 0x25 GetThreadId 0x19 CancelSynchronization
//   Locks      0x1A ArbitrateLock 0x1B ArbitrateUnlock (tag word = owner handle | 0x40000000 has waiters)
//   Condition  0x1C WaitProcessWideKeyAtomic 0x1D SignalProcessWideKey
//   Address    0x34 WaitForAddress 0x35 SignalToAddress
//   Events     0x45 CreateEvent 0x11 SignalEvent 0x12 ClearEvent 0x17 ResetSignal 0x18 WaitSynchronization 0x16 CloseHandle
// Semantics follow the public Horizon kernel behavior (KConditionVariable / KAddressArbiter / KSynchronization of Atmosphère mesosphère).
// All waits hang on one global lock G, with one condition variable per thread; correctness first, performance to be measured later.
#include <unistd.h>
#include "dm.h"
#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif
#include <errno.h>
#include <ctype.h>
#include <sched.h>
#include <signal.h>
#include <sys/mman.h>
#include <time.h>
#include <mach/mach.h>
#include <pthread/qos.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <os/os_sync_wait_on_address.h>   // parked yields (park_yield)
#include "dm_spin.h"   // WFET for the short spins (hand_spin, thr_free; DM_HOST_SPIN)
#include "dm_gov.h"    // Safety-shielded ANE Hyper-Governor actuator readers (Wave 54)
#include "dm_line.h"   // DM_LINE: the hot shared words, each alone on its 128-byte line
#include "../gfx/nvn/nvn_rt.h"   // nvn_is_generic_job_worker_name
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
#include <arm_acle.h>
#endif

#define R_TIMEOUT     0xEA01u   // Kernel module 1, description 117
#define R_CANCELLED   0xEC01u   // 118
#define R_OUT_OF_RANGE 0xEE01u  // 119
#define R_BAD_ENUM    0xF001u   // 120
#define R_BUSY        0xF401u   // 122
#define R_BAD_HANDLE  0xE401u   // 114
#define R_BAD_STATE   0xFA01u   // 125
#define R_OUT_OF_RES  0xCE01u   // 103
#define R_BAD_ADDR    0xCC01u   // 102
#define BLOCK_MAX_REL_NS 50000000000000000ll   // 50M s (~1.58 yr), safely under Darwin's 100M s pthread_cond_timedwait limit
#define WAITERS_BIT   0x40000000u
#define H_CUR_THREAD  0xFFFF8000u

enum { O_FREE, O_THREAD, O_EVENT_R, O_EVENT_W };
enum { MAX_SYNC_OBJECTS = 64 };
typedef struct { void *obj; int type; } sync_ref_t;
// Service-layer SystemEvent bindings (see hle_bind_system_event): guest SystemEventType address → the write-end handle of its kernel event.
// An entry lives as long as that handle: CloseHandle on it removes the entry (se_unbind), so a SystemEvent destroyed and created again at the same address gets a new kernel event.
// Entries used to stay forever: the second bind returned early, the new event was never created and signals went to the closed handle (or to whatever event reused its number).
// Lock order: G, then g_se_lock (nothing takes G while holding g_se_lock)
static struct { void *ev; uint32_t wh; uint64_t id; } g_se[512];
static int g_nse;
static uint64_t g_next_se_id = 1;   // g_se_lock: binding identity survives neither address nor handle reuse
DM_LINE(pthread_mutex_t, g_se_lock, PTHREAD_MUTEX_INITIALIZER);
#define g_se_lock (g_se_lock_line_.g_se_lock)
static uint32_t se_find(void *ev) {   // caller holds g_se_lock
    for (int i = 0; i < g_nse; i++) if (g_se[i].ev == ev) return g_se[i].wh;
    return 0;
}
static void se_unbind(uint32_t wh) {   // caller holds G
    pthread_mutex_lock(&g_se_lock);
    for (int i = 0; i < g_nse; ) if (g_se[i].wh == wh) g_se[i] = g_se[--g_nse]; else i++;
    pthread_mutex_unlock(&g_se_lock);
}
typedef struct event { int signaled; int refs; } event_t;
// Compact fixed-offset per-thread fast state read/updated directly by entry.S _dm_fast_gate (zero NEON, pure GPR).
// Embedded via common-initial-sequence union at offset 0 of thr_t so every field is unified with thr_t and sits in one 128-byte line.
enum { FAST_SLOW_PAUSE = 1u, FAST_SLOW_QOS = 2u, FAST_SLOW_YIELD = 4u, FAST_SLOW_BR = 8u, FAST_SLOW_PARK_SELF = 16u };
enum { DM_FAST_SVC_SLOW_HLECOUNT = 1u << 16, DM_FAST_SVC_SLOW_PREEMPT = 1u << 17 };
typedef union { _Atomic uint32_t val; char pad_[128]; } dm_fast_svc_slow_thr_line_t;
_Static_assert(sizeof(dm_fast_svc_slow_thr_line_t) == 128 && offsetof(dm_fast_svc_slow_thr_line_t, val) == 0,
               "dm_fast_svc_slow must occupy a full 128-byte cache line");
__attribute__((weak, aligned(128), used)) dm_fast_svc_slow_thr_line_t dm_fast_svc_slow_slot_ __asm__("_dm_fast_svc_slow") = {0};
#define dm_fast_svc_slow (dm_fast_svc_slow_slot_.val)
__attribute__((weak)) void dm_gate_set_fast_thr(void *p) { (void)p; }
#ifndef DM_GATE_ORIG_FOR_RET_WEAK_DEFINED
#define DM_GATE_ORIG_FOR_RET_WEAK_DEFINED 1
__attribute__((weak)) uint64_t dm_gate_orig_for_ret(uint64_t ret_addr) { return ret_addr; }
#endif
#ifndef DM_SF_CLOSE_SESSION_DEFINED
#define DM_SF_CLOSE_SESSION_DEFINED 1
extern void sf_close_session(uint32_t h) __attribute__((weak));
__attribute__((weak)) void sf_close_session(uint32_t h) { (void)h; }
#endif
#define DM_HLE_CLOSE_HANDLE_DEFINED 1
void hle_close_handle(uint32_t h);
DM_LINE(pthread_mutex_t, g_se_bind_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_se_bind_mu (g_se_bind_mu_line_.g_se_bind_mu)
typedef union {
    struct {
        pthread_mutex_t mu;
        pthread_cond_t cv;
    } v;
    char pad[128];
} dm_enter_sync_line_t;
_Static_assert(sizeof(dm_enter_sync_line_t) == 128, "dm_enter_sync_line_t must fill a 128 B cache line");
_Alignas(128) static dm_enter_sync_line_t g_enter_sync_line_ __attribute__((aligned(128), used)) = {
    .v = { .mu = PTHREAD_MUTEX_INITIALIZER, .cv = PTHREAD_COND_INITIALIZER }
};
typedef struct {
    uint64_t nsvc_any;      // +0
    uint64_t nsvc;          // +8
    uint64_t id;            // +16
    uint64_t last_lr;       // +24
    uint32_t handle;        // +32
    int32_t  prio;          // +36
    uint32_t fast_core;     // +40
    int32_t  last_svc;      // +44
    _Atomic uint32_t slow;  // +48
    int32_t  core;          // +52
    uint64_t mask;          // +56
} dm_fast_thr_t;
_Static_assert(offsetof(dm_fast_thr_t, nsvc_any) == 0 && offsetof(dm_fast_thr_t, nsvc) == 8 &&
               offsetof(dm_fast_thr_t, id) == 16 && offsetof(dm_fast_thr_t, last_lr) == 24 &&
               offsetof(dm_fast_thr_t, handle) == 32 && offsetof(dm_fast_thr_t, prio) == 36 &&
               offsetof(dm_fast_thr_t, fast_core) == 40 && offsetof(dm_fast_thr_t, last_svc) == 44 &&
               offsetof(dm_fast_thr_t, slow) == 48 && offsetof(dm_fast_thr_t, core) == 52 &&
               offsetof(dm_fast_thr_t, mask) == 56 && sizeof(dm_fast_thr_t) == 64,
               "dm_fast_thr_t layout must match entry.S");
typedef struct thr {
    union {
        _Alignas(128) dm_fast_thr_t fast;
        struct {
            uint64_t nsvc_any;      // every SVC that entered through the gate (thr_svc_enter / _dm_fast_gate): "no other SVC between" for an event poll (dm_evpoll_note)
            uint64_t nsvc;          // SVC count (for the state dump)
            uint64_t id;
            uint64_t last_lr;
            uint32_t handle;
            int prio;
            uint32_t fast_core;     // effective core for GetCurrentProcessorNumber (0x10)
            int last_svc;
            _Atomic uint32_t fast_slow;
            int32_t core;
            uint64_t mask;
        };
    };
    _Alignas(128) uint64_t entry;
    uint64_t arg, stack_top;
    uint32_t init_fpcr, init_fpsr;   // the creator's FPU status at CreateThread (Horizon's KThreadContext::CloneFpuStatus), set in thread_main before dm_thread_enter
    uint64_t born_ns, exit_ns; uint32_t born_tick, exit_tick;   // Time of creation / exit and the game tick at that time (for the state dump: did the job worker exit before the stall)
    int started, entered, exited, cancel;   // entered: its pthread has been dispatched and goes on to guest code
    pthread_t pt; pthread_cond_t cv;
    // Current wait: kind 0=none 1=lock 2=condition 3=address 4=synchronization object
    int wkind, woke; uint64_t waddr, wkey; uint32_t wtag; int64_t wres;
    _Atomic int sleeping;      // inside SleepThread's timed sleep (not runnable; used by dm_yield_to_core_peers)
    int yield_pending;         // this caller woke a higher-priority thread pinned to its core: hand off before returning to guest code
    int hand_dirty;            // this thread published its current hand_epoch (note_runnable / StartThread) during the active SVC
    _Atomic uint64_t hand_epoch;   // this thread's current handoff: threads it makes runnable belong to it until its next thread SVC returns (svc_thread)
    struct thr *start_by; uint64_t start_epoch;   // the lower-priority thread on this core whose StartThread holds for this thread, and that handoff (dm_thread_service_request)
    struct { struct thr *by; uint64_t epoch; } hand[4]; int nhand;   // the handoffs this thread was made runnable for (its waker's, then those the waker belonged to), until it blocks (note_runnable / hand_leave)
    _Atomic int *host_work;    // points at the thread's dm_host_work (registered when the thread starts)
    int native_wait;          // nesting depth of a blocking native HLE wait (G held)
    int host_owned;            // a guest thread the host created itself (dm_guest_thread_spawn): it waits in host code and is not one of the game's threads
    uint64_t wseq;             // Sequence number of wait registration: at equal priority first come, first woken (same order as the Horizon kernel's KThread wait tree)
    struct thr *next;          // Wait chain
    struct thr **wprev;        // O(1) unlink from g_wait
    struct thr *bnext, **bprev;// O(1) unlink from g_wbkt[slot] (wkind 1..3) or g_wsync (wkind 4)
    uint64_t wbkt_gen;         // == g_wbkt_gen while indexed
    struct thr *all;           // All-threads chain (for the state dump)
    int closed, refs;           // Reclaim only after handle close, thread exit and the last reference: synchronization waits and a pause in progress (thr_put)
    volatile void *ep_word; uint64_t ep_val, ep_goal, ep_svc, ep_t; int ep_how, ep_kind;   // the last poll of this thread: nvnEventGetValue's word and the value it read (ep_kind 0, DM_NVN_EVPOLL_WAKE), or a zero-timeout
    volatile void *ep_word2; uint32_t ep_val2;   // prior event word polled in the same SVC epoch (2-event poll ring for dm_evpoll_note / evpoll_sleep)
                               // nvnSyncWait's unreached fence, the host's completed-fence word, its value then and the fence (ep_goal; ep_kind 1, DM_NVN_SYNCPOLL_WAKE), or a frame history that listed
                               // its newest frame queued, the present queue's handed-on count and that frame's ticket (ep_kind 2, DM_VI_HISTORY_WAKE); nsvc_any and the time then; how its last poll's sleep ended
    uint64_t nyield, nyield_seen, nbackoff, nbackoff_seen;   // Yields (SleepThread 0/-1/-2) and those the back-off turned into short sleeps, with both counts at the last power report (dm_yield_top)
    uint64_t nclkyield, nclkyield_seen;       // Yields of clock waits (thr_yield), and their count at the last power report
    uint64_t nspin, nspin_seen, spin_site; const char *spin_mod;   // Spin wait passes (dm_spin_wait; those that yield count in nyield too) and where the last one was
    uint64_t srun_svc, srun_t0, spin_ret; uint32_t srun_n;   // Current spin wait: nsvc at its passes, when it began, when the last pass returned, pass count
    uint64_t clk_site, clk_svc, clk_sig, clk_t0, clk_ret;   // Current tight clock poll (dm_clock_poll): site, nsvc, x19-x29 signature, run start, last return
    uint32_t clk_run;                         // Consecutive matching tight clock polls at clk_site
    uint64_t cpu_seen_us;                     // CPU time (µs) at the last power report (dm_thread_cpu)
    uint64_t nsleep, nsleep_seen;             // Timed SleepThread calls (over 20.1 µs; shorter ones are yields, case 0x0B), and their count at the last power report (dm_wake_stats)
    enum { YRUN_SIGS = 16, YRUN_TSIGS = 4 };
    uint64_t yrun_svc, yrun_yield, yrun_t0, yrun_sig, yrun_sig2, yrun_tsigs[YRUN_TSIGS], yrun_ysigs[YRUN_SIGS], poll_ret;   // Current run of yields: nsvc of the last step, (nsvc + 1) of the last yield (thr_yield; only consecutive yields enter clock_wait), when the run began, the last two distinct step signatures (shared with poll_wait_end), up to YRUN_TSIGS distinct tick-masked MRU signatures, and a ring of up to YRUN_SIGS distinct yield signatures (for period 3..16 cooperative barriers across yields and short poll sleeps); when the last yield or short timed-out wait returned (poll_wait_begin)
    uint64_t yrun_x[10], yrun_lr;   // previous yield's x19..x28 and lr (distinguish cooperative pointer-advancing job loops from spin counters)
    uint8_t yrun_ysign, yrun_ysigi, yrun_tsign, yrun_work_n;
    uint64_t yrun_clk;                        // dm_clock_reads at the last yield: a pass that read the clock since makes the yield a clock wait (thr_yield)
    uint64_t ys_svc, ys_t0, ys_ret, ys_d, ys_n; int ys_in; uint8_t ys_parked, ys_bridged;   // Current tight run of yields (ystorm_note): nsvc of the last yield, when the run began, when its last yield returned, that yield's host time when it did not sleep, the yields in the run; past the storm start; whether the last yield parked (post-park re-check grace) or bridged a brief scan/preemption gap
    uint64_t tight_ns, tight_ns_seen, nstorm, nstorm_seen, nstsleep, nstsleep_seen, nmoved, nmoved_seen, nsched, nsched_seen, nshort, nshort_seen;   // CPU time in tight runs, yield storms, their sleeps (sleep mode), yields that moved on (x19–x28 changed), sched_yield calls, SleepThread calls of 20.1 µs or less, with the counts at the last power report (dm_yield_top)
    uint64_t ys_hist[6], ys_hist_seen[6];     // Tight runs ended, by length (YS_HIST_EDGES), and at the last power report
    struct ysite *ysites; uint32_t ysite_tick;   // DM_YIELD_SITES: the sampled yield and short-sleep call sites (ysite_note), made at the thread's first sample
    uint64_t ntw[2], ntw_seen[2];             // DM_TIMED_WAIT_STATS: its timed waits of 20 µs or more that timed out [0] and that were signalled [1], and both at the last threads line (tw_count)
    struct ysite *ssites; uint32_t ssite_tick;   // DM_YIELD_SITES: the sampled call sites of its SleepThread calls of 1-5 ms (ysite_note, the threads line's top sleepers)
    uint64_t npark, npark_seen, npark_woke, npark_woke_seen, park_ns, park_ns_seen; uint32_t pk_v; int pk_reg; uint8_t pk_bg;   // Parked yields (DM_YIELD_PARK, park_yield): parks, those a progress bump ended, their time, with the counts at the last power report; the progress word when the thread last left a yield, whether it is counted in g_pk_reg/g_pk_bg_reg, and which channel (bg = prio >= 48)
    uint64_t cw_sig, cw_run, cw_last, cw_end, cw_per, cw_per2, cw_wake, ncwpred, ncwpred_seen;   // The clock wait followed (clock_wait): its x19–x28, the run it was last seen in, when its last yield returned,
    int cw_ok, cw_pred, cw_after, cw_trip;    // when its last wait ended, the last two periods between ends, when the predicted sleep ended, predicted sleeps (and at the last power report); periods in a row that matched, a predicted sleep in this run, yields after it, waits in a row that ended at the first poll after it
    mach_port_t mport;         // Host thread port (to get CPU time)
    _Atomic int qos_pending;   // SetThreadPriority from another thread changed prio: the thread applies the new class at its next SVC (only a thread can set its own QoS)
    _Atomic int display_qos;   // Set once by dm_thread_promote_display_qos: never demote below USER_INTERACTIVE under DM_QOS_MAP
    _Atomic int media_init_qos;   // Set once for dedicated video/movie decode threads: never demote below USER_INITIATED under DM_QOS_MAP
    _Atomic int submit_qos_seen;   // Last max_prio gate that found prio > max_prio (cleared on SetThreadPriority so repeated submits stay lock-free and TSan-clean)
    uint32_t qos;
    int qos_rel;               // Relative QoS priority within qos (0 or QOS_MIN_RELATIVE_PRIORITY for background UTILITY threads; protected by G)
    uint8_t ui_slot;           // 1 when this thread holds one of DM_QOS_UI_CAP's non-display USER_INTERACTIVE slots (protected by G)
    uint8_t acq_checked, acq_is_pool;   // Cached generic job-pool classification for dm_thread_acquire_mark (checked once under G)
    pthread_override_t wait_ov;   // Active QoS override lent while waiting on a mutex, condvar/address producer hint, or same-core handoff (protected by G, DM_LOCK_QOS_SYNC)
    struct thr *wait_ov_owner;    // Thread currently receiving wait_ov (cleared on wake/timeout/retarget/exit/free)
    uint32_t wait_ov_qos;         // QoS class lent by wait_ov
    int wait_ov_rel;              // Relative priority lent by wait_ov
    enum { BARRIER_RESCUE_MAX = 2 };
    pthread_override_t br_ov[BARRIER_RESCUE_MAX];   // Stall-triggered lockless barrier rescue overrides (DM_BARRIER_RESCUE; protected by G)
    struct thr *br_target[BARRIER_RESCUE_MAX];
    _Atomic int br_n;
    // Same-core handoffs (dm_yield_to_core_peers): hand_gen counts this thread's ends of its part in handoffs (it blocked, exited or was paused), which a waiter spinning on it reads
    // without G; isolated on its own 128-byte line so writes to adjacent fields (nheld, leave_ns, hwait) do not spuriously clear a waiter's WFET exclusive monitor.
    // hcv is the condition variable this thread waits on while it is held (hwait), created at its first such wait; the handoffs it waited in and held others in, with the
    // counts at the last threads line, the SVC of its last wait, and when it last left a handoff (dm_wake_stats)
    _Alignas(128) union { _Atomic uint64_t hand_gen; char hand_gen_pad_[128]; };
    int hwait, hcv_init; pthread_cond_t hcv;
    uint64_t nho, nho_seen, nheld, nheld_seen, leave_ns; int ho_svc;
    enum { HPEERS_MAX = 8 };
    struct thr *hpeers[HPEERS_MAX];   // O(1) peer hint list for same-core handoff (protected by G; falls back to g_all on overflow)
    uint64_t hpeers_epoch;
    uint8_t nhpeers, hpeers_ovf;
    // Pausing (SetThreadActivity, used by IL2CPP's garbage collector to stop the world): pause_req = requested, paused = stopped for the current request;
    // act_busy / act_waiters serialize SetThreadActivity and GetThreadContext3 on this thread (Horizon's KThread::m_activity_pause_lock) while a pause wait releases G;
    // when stopped inside an SVC the context comes from the gate frame svc_regs (registered on SVC entry),
    // when stopped in guest code the signal handler saves it into ctx_*; pcv lets the requester wait for "stopped", the paused thread wait for "resume",
    // and concurrent activity/context callers wait out an in-flight pause
    _Atomic int pause_req; int paused, act_busy, act_waiters;
    pthread_cond_t *host_cv;   // host hook CV waited on by dm_guest_cond_wait_ns (protected by g_host_cv_lock, never taken under G)
    uint64_t *_Atomic svc_regs; uint64_t svc_pc, svc_x18;   // svc_x18: the guest's x18 at SVC entry (its thread slot; the gate frame holds the Apple platform register)
    // SVC exit without G: bit 0 = inside an SVC, bit 1 = a pause was requested. The exit clears bit 0 with one compare-and-swap when bit 1 is clear, and takes G only otherwise;
    // the requester sets bit 1 and treats the thread as stopped only if bit 0 was set, so a thread it counts as stopped in an SVC cannot leave the SVC without G (svc_regs stays valid for GetThreadContext3)
    _Atomic int svc_state;
    sync_ref_t wobjs[MAX_SYNC_OBJECTS]; int wn, widx;   // WaitSynchronization's retained objects (the first wn) and the index the completing signal recorded, independent of handle reuse and guest memory (Horizon: KThread's sync object buffer)
    int ctx_ok; uint64_t ctx_x[29], ctx_fp, ctx_lr, ctx_sp, ctx_pc; uint32_t ctx_pstate, ctx_fpcr, ctx_fpsr; __uint128_t ctx_v[32];
    pthread_cond_t pcv;
    _Atomic int sig_pend;   // wakes of this thread signalled after G is let go and not signalled yet (g_unlock): thr_free waits for them
} thr_t;
_Static_assert(offsetof(thr_t, fast) == 0 && offsetof(thr_t, nsvc_any) == 0 &&
               offsetof(thr_t, nsvc) == 8 && offsetof(thr_t, id) == 16 &&
               offsetof(thr_t, last_lr) == 24 && offsetof(thr_t, handle) == 32 &&
               offsetof(thr_t, prio) == 36 && offsetof(thr_t, fast_core) == 40 &&
               offsetof(thr_t, last_svc) == 44 && offsetof(thr_t, fast_slow) == 48 &&
               offsetof(thr_t, core) == 52 && offsetof(thr_t, mask) == 56 &&
               offsetof(thr_t, entry) == 128,
               "thr_t fast-field union must match dm_fast_thr_t and occupy its own 128-byte line");
static thr_t *g_all;
static pthread_key_t g_keythr;
static __thread thr_t *t_cur_thr;
static inline void thr_tls_set(thr_t *t) { t_cur_thr = t; pthread_setspecific(g_keythr, t); }
static inline thr_t *thr_self(void) { return t_cur_thr; }
// Leaf lock protecting thr_t::host_cv between dm_guest_cond_wait_ns and SVC 0x32 (SetThreadActivity).
// NEVER acquired while holding G — zero lock-inversion risk with caller mutexes (e.g. hle_net.c g_efd_m).
DM_LINE(pthread_mutex_t, g_host_cv_lock, PTHREAD_MUTEX_INITIALIZER);
#define g_host_cv_lock (g_host_cv_lock_line_.g_host_cv_lock)
// Single-writer per-thread telemetry counters: owned by the guest thread and read periodically under G by dm_yield_top / dm_wake_stats.
// Relaxed load+store compiles to plain load/store (zero RMW overhead on AArch64/x86-64) while remaining free of C11 data races.
#define THR_STAT_LOAD(f)   __atomic_load_n(&(f), __ATOMIC_RELAXED)
#define THR_STAT_ADD(f, d) __atomic_store_n(&(f), __atomic_load_n(&(f), __ATOMIC_RELAXED) + (uint64_t)(d), __ATOMIC_RELAXED)
// Parked yields (DM_YIELD_PARK; park_yield below): split into foreground (prio <= 47, g_pk_word) and background (prio >= 48, g_pk_bg_word) channels so background loader SVCs
// do not storm-wake parked foreground / display threads while foreground progress still wakes both channels
DM_LINE(_Atomic int, g_pk_mode, -1);   // 0 off, 1 on (the default); -1 until the first yield reads DM_YIELD_PARK (no thread parks or registers before)
#define g_pk_mode (g_pk_mode_line_.g_pk_mode)
DM_LINE(_Atomic uint32_t, g_pk_word);
#define g_pk_word (g_pk_word_line_.g_pk_word)
DM_LINE(_Atomic int, g_pk_reg);
#define g_pk_reg (g_pk_reg_line_.g_pk_reg)
DM_LINE(_Atomic int, g_pk_sleep);
#define g_pk_sleep (g_pk_sleep_line_.g_pk_sleep)
DM_LINE(_Atomic uint32_t, g_pk_bg_word);
#define g_pk_bg_word (g_pk_bg_word_line_.g_pk_bg_word)
DM_LINE(_Atomic int, g_pk_bg_reg);
#define g_pk_bg_reg (g_pk_bg_reg_line_.g_pk_bg_reg)
DM_LINE(_Atomic int, g_pk_bg_sleep);
#define g_pk_bg_sleep (g_pk_bg_sleep_line_.g_pk_bg_sleep)
DM_LINE(_Atomic uint64_t, g_pk_wakes);   // wake calls made (os_sync_wake_by_address_all), for the test
#define g_pk_wakes (g_pk_wakes_line_.g_pk_wakes)
static inline int park_is_bg(const thr_t *t) { return t && __atomic_load_n(&t->prio, __ATOMIC_RELAXED) >= 48; }
// Another guest thread's progress: it made a thread SVC other than a yield, blocked in a host wait, or yielded after guest work. The fence orders the guest's stores before this
// point (the flag a parked loop polls) before the look at g_pk_reg: a thread that registers after it takes its snapshot of the word after registering, then reads the guest's state
static inline void park_progress(void) {
    if (atomic_load_explicit(&g_pk_mode, memory_order_relaxed) <= 0) return;
    if (__builtin_expect(atomic_load_explicit(&g_pk_reg, memory_order_acquire) +
                         atomic_load_explicit(&g_pk_bg_reg, memory_order_acquire) == 0, 1)) return;
    atomic_thread_fence(memory_order_seq_cst);
    thr_t *me = thr_self();
    if (!park_is_bg(me) && atomic_load_explicit(&g_pk_reg, memory_order_relaxed)) {
        atomic_fetch_add(&g_pk_word, 1);
        if (atomic_load(&g_pk_sleep)) { atomic_fetch_add_explicit(&g_pk_wakes, 1, memory_order_relaxed); os_sync_wake_by_address_all((void *)&g_pk_word, sizeof g_pk_word, OS_SYNC_WAKE_BY_ADDRESS_NONE); }
    }
    if (atomic_load_explicit(&g_pk_bg_reg, memory_order_relaxed)) {
        atomic_fetch_add(&g_pk_bg_word, 1);
        if (atomic_load(&g_pk_bg_sleep)) os_sync_wake_by_address_all((void *)&g_pk_bg_word, sizeof g_pk_bg_word, OS_SYNC_WAKE_BY_ADDRESS_NONE);
    }
}
static inline int park_reg(thr_t *me, int on) {
    if (on) {
        uint8_t bg = (uint8_t)park_is_bg(me);
        if (me->pk_reg) {
            if (me->pk_bg == bg) return 0;
            atomic_fetch_add(me->pk_bg ? &g_pk_bg_reg : &g_pk_reg, -1);
            me->pk_bg = bg;
            atomic_fetch_add(bg ? &g_pk_bg_reg : &g_pk_reg, 1);
            return 1;
        }
        me->pk_bg = bg;
        me->pk_reg = 1;
        atomic_fetch_add(bg ? &g_pk_bg_reg : &g_pk_reg, 1);
        atomic_fetch_or_explicit(&me->fast.slow, FAST_SLOW_PARK_SELF, memory_order_release);
        return 1;
    }
    if (!me->pk_reg) return 0;
    me->pk_reg = 0;
    atomic_fetch_add(me->pk_bg ? &g_pk_bg_reg : &g_pk_reg, -1);
    atomic_fetch_and_explicit(&me->fast.slow, ~FAST_SLOW_PARK_SELF, memory_order_release);
    return 1;
}
extern __thread _Atomic int dm_host_work;   // declared in hle.h too; defined in hle_nvn.c
DM_LINE(_Atomic uint64_t, g_preempt_n);   // same-core handoffs: count and total wait (svc_thread)
#define g_preempt_n (g_preempt_n_line_.g_preempt_n)
DM_LINE(_Atomic uint64_t, g_preempt_ns);
#define g_preempt_ns (g_preempt_ns_line_.g_preempt_ns)
// Wake sources for the threads line (dm_wake_stats, every 300 frames); none of them takes a lock. The polls and nanosleep steps are one host wakeup each, the sleep calls only calls
// (sleep_precise returns without a nanosleep within 20 µs of its deadline; under the deterministic clock SleepThread's 1 ms guest-clock steps are not counted). The 50 µs polls of a same-core
// handoff (dm_yield_to_core_peers) and of a service request's wait for its starter (dm_thread_service_request); sleep_precise calls and the nanosleep steps they take; timed
// SleepThread calls by length (< 1 ms, 1-5 ms, > 5 ms). Persona 5 Royal stays at about 4,000 wakeups a second on the iPhone where Super Mario Odyssey has 250-480: these say which
DM_LINE(_Atomic uint64_t, g_hpoll);
#define g_hpoll (g_hpoll_line_.g_hpoll)
DM_LINE(_Atomic uint64_t, g_srpoll);
#define g_srpoll (g_srpoll_line_.g_srpoll)
DM_LINE(_Atomic uint64_t, g_sp_calls);
#define g_sp_calls (g_sp_calls_line_.g_sp_calls)
DM_LINE(_Atomic uint64_t, g_sp_steps);
#define g_sp_steps (g_sp_steps_line_.g_sp_steps)
DM_LINE_ARR(_Atomic uint64_t, g_sleep_len, [3]);
#define g_sleep_len (g_sleep_len_line_.g_sleep_len)
// sleep_precise's ends: the calls that returned more than SP_LATE_NS after their deadline, the time past it summed over every call and its largest, and the calls and steps taken by
// DM_SLEEP_STEP's one-step sleep (sp_one), with the late wakes that sent a thread back to the loop
DM_LINE(struct { _Atomic uint64_t late; _Atomic uint64_t late_hi; _Atomic uint64_t late_ns; _Atomic uint64_t late_max; _Atomic uint64_t one_calls; _Atomic uint64_t one_steps; _Atomic uint64_t fallback; }, g_sp_stats);
#define g_sp_late      (g_sp_stats_line_.g_sp_stats.late)
#define g_sp_late_hi   (g_sp_stats_line_.g_sp_stats.late_hi)
#define g_sp_late_ns   (g_sp_stats_line_.g_sp_stats.late_ns)
#define g_sp_late_max  (g_sp_stats_line_.g_sp_stats.late_max)
#define g_sp_one_calls (g_sp_stats_line_.g_sp_stats.one_calls)
#define g_sp_one_steps (g_sp_stats_line_.g_sp_stats.one_steps)
#define g_sp_fallback  (g_sp_stats_line_.g_sp_stats.fallback)
// Event polls woken by their event (DM_NVN_EVPOLL_WAKE; evpoll_sleep below)
#define EP_GAP_NS 50000ull     // the longest gap from the read to the sleep that is still that read's poll
#define EP_MAX_NS 5000000ll    // the longest sleep taken as a poll (a frame limiter's sleep after a look at an event stays a sleep)
enum { EP_SLOTS = 8 };         // the words waited on at once (one a polling thread); a wait finding none free sleeps as before
DM_LINE(_Atomic int, g_ep_mode, -1);   // 1 on (the default), 0 off (DM_NVN_EVPOLL_WAKE=0); -1 until the first nvnEventGetValue reads the switch
#define g_ep_mode (g_ep_mode_line_.g_ep_mode)
DM_LINE_ARR(_Atomic uintptr_t, g_ep_slot, [EP_SLOTS]);
#define g_ep_slot (g_ep_slot_line_.g_ep_slot)
DM_LINE(_Atomic int, g_ep_nwait);
#define g_ep_nwait (g_ep_nwait_line_.g_ep_nwait)
// How a poll's sleep ended: the word changed before it waited (EP_READY), woken by its publish (EP_WOKEN), found changed at the end of a timer step (EP_TIMER: written with no
// publish, a plain store, or a wake that came late), or its whole time with the word unchanged (EP_SLEPT)
enum { EP_READY, EP_WOKEN, EP_TIMER, EP_SLEPT };
DM_LINE(struct { _Atomic uint64_t n[4]; _Atomic uint64_t nowait; }, g_ep_stats);   // the sleeps by how they ended; waits the kernel refused (slept as before)
#define g_ep_n      (g_ep_stats_line_.g_ep_stats.n)
#define g_ep_nowait (g_ep_stats_line_.g_ep_stats.nowait)
// GPU syncs polled with a zero timeout, then a sleep or a yield (DM_NVN_SYNCPOLL_WAKE; syncpoll_sleep below): the same waits on a word as the event polls', on the host's completed-fence word
#define SPW_MAX_NS 1000000ll   // the longest sleep taken as a sync poll's
DM_LINE(_Atomic int, g_vh_mode, -1);   // DM_VI_HISTORY_WAKE: 1 on (the default), 0 off; -1 until the first frame history note reads the switch
#define g_vh_mode (g_vh_mode_line_.g_vh_mode)
DM_LINE_ARR(_Atomic uint64_t, g_vh_n, [4]);   // the frame history sleeps by how they ended (EP_READY: the frame shown before the wait, EP_WOKEN by its hand-on, ...)
#define g_vh_n (g_vh_n_line_.g_vh_n)
#define VH_MIN_NS 5000000ll      // the shortest sleep taken as a frame history sleep (Luigi's Mansion 3 sleeps one vsync, 16.67 ms)
#define VH_MAX_NS 100000000ll    // and the longest
#define VH_GAP_NS 1000000ull     // the longest gap from the history read to the sleep (the game asks for its present interval between them, an NVN call, no SVC)
DM_LINE(_Atomic int, g_spw_mode, -1);   // 1 on (the default), 0 off (DM_NVN_SYNCPOLL_WAKE=0); -1 until the first poll reads the switch
#define g_spw_mode (g_spw_mode_line_.g_spw_mode)
DM_LINE_ARR(_Atomic uint64_t, g_spw_n, [2][4]);   // [0] the sleeps, [1] the yields after a poll, by how they ended (EP_READY: the fence reached before the wait, EP_WOKEN by the completion, ...)
#define g_spw_n (g_spw_n_line_.g_spw_n)
DM_LINE(_Atomic int, g_tw_mode, -1);   // timed waits by how they ended (DM_TIMED_WAIT_STATS, tw_count below): 1 on, 0 off; -1 until the first timed wait reads it
#define g_tw_mode (g_tw_mode_line_.g_tw_mode)
DM_LINE(int, g_core_preempt);   // also check already-runnable peers after every thread SVC (profile / DM_PREEMPT): read by every guest thread after every thread SVC, so on a line of its own
#define g_core_preempt (g_core_preempt_line_.g_core_preempt)

DM_LINE(pthread_mutex_t, G, PTHREAD_MUTEX_INITIALIZER);
#define G (G_line_.G)
// G is taken, let go and waited on only through g_lock, g_unlock and g_cond_wait. A wake is signalled with G let go: signalled while the waker held G, the woken thread woke
// into G still held and slept again on it (Breath of the Wild's main thread on the Mac: _pthread_mutex_firstfit_lock_slow under its cond_wait, 5-7% of its busy time).
// wake() queues the thread on its waker's short list (t_wdef; past WDEF it signals at once), g_unlock signals the list after the unlock, and g_cond_wait, which can only let
// G go inside the wait, first lets it go and returns as a spurious wakeup. thr_free waits out a signal still in flight to the thread it frees (sig_pend).
// DM_WAKE_UNLOCKED=0 signals under G, as before
enum { WDEF = 8 };
static __thread struct thr *t_wdef[WDEF]; static __thread int t_nwdef;
DM_LINE(int, g_wake_unlocked, 1);
#define g_wake_unlocked (g_wake_unlocked_line_.g_wake_unlocked)
static pthread_once_t g_mu_once = PTHREAD_ONCE_INIT;
static void g_mu_init(void) {
    pthread_mutexattr_t attr;
    if (pthread_mutexattr_init(&attr) == 0) {
        (void)pthread_mutexattr_setprotocol(&attr, PTHREAD_PRIO_INHERIT);
        (void)pthread_mutex_init(&G, &attr);
        pthread_mutexattr_destroy(&attr);
    }
}
static inline void wake_signal(struct thr *t) { pthread_cond_signal(&t->cv); atomic_fetch_sub_explicit(&t->sig_pend, 1, memory_order_release); }
static inline void g_lock(void) {
    pthread_once(&g_mu_once, g_mu_init);
    pthread_mutex_lock(&G);
    if (t_nwdef) die("thread lock: %d wakes still queued from an earlier hold (G let go without g_unlock)", t_nwdef);
}
static inline void g_unlock(void) {
    int n = t_nwdef; struct thr *d[WDEF];
    for (int i = 0; i < n; i++) d[i] = t_wdef[i];
    t_nwdef = 0;
    pthread_mutex_unlock(&G);
    for (int i = 0; i < n; i++) wake_signal(d[i]);
}
// Wait on cv holding G (dl: CLOCK_REALTIME deadline, NULL none); as pthread_cond_wait, it may return early, and every caller rechecks its condition in a loop
static inline int g_cond_wait(pthread_cond_t *cv, const struct timespec *dl) {
    if (t_nwdef) { g_unlock(); g_lock(); return 0; }   // this hold's wakes first, with G let go: a spurious wakeup to the caller
    return dl ? pthread_cond_timedwait(cv, &G, dl) : pthread_cond_wait(cv, &G);
}
// The same with a relative timeout (the same-core handoff's backstop, dm_yield_to_core_peers)
static inline int g_cond_wait_rel(pthread_cond_t *cv, const struct timespec *rel) {
    if (t_nwdef) { g_unlock(); g_lock(); return 0; }
    return pthread_cond_timedwait_relative_np(cv, &G, rel);
}
#define MAX_H 4096
static struct { int type; void *obj; } g_h[MAX_H];
static uint64_t g_next_id = 0x51;
static thr_t *g_wait;          // All waiting threads (lock / condition / address / synchronization)
enum { WBKT_N = 256, WBKT_MASK = 255 };
_Alignas(128) static thr_t *g_wbkt[WBKT_N];
static uint64_t g_wbkt_bmap[4];
static thr_t *g_wsync;
static uint64_t g_wbkt_gen = 1;
static uint32_t g_wbkt_cnt;
static inline unsigned wbkt_slot(int kind, uint64_t a) {
    uint64_t x = (a >> 2) ^ ((uint64_t)(unsigned)kind * 0x9e3779b97f4a7c15ull);
    return (unsigned)((x ^ (x >> 11)) & WBKT_MASK);
}
static void wbkt_clear_locked(void) {
    memset(g_wbkt, 0, sizeof g_wbkt);
    memset(g_wbkt_bmap, 0, sizeof g_wbkt_bmap);
    g_wsync = NULL;
    g_wbkt_cnt = 0;
    if (++g_wbkt_gen == 0) g_wbkt_gen = 1;
}
static inline void wbkt_link_node_locked(thr_t *t) {
    thr_t **head;
    if (t->wkind == 4) {
        head = &g_wsync;
    } else {
        unsigned slot = wbkt_slot(t->wkind, t->wkind == 2 ? t->wkey : t->waddr);
        head = &g_wbkt[slot];
        g_wbkt_bmap[slot >> 6] |= 1ull << (slot & 63u);
    }
    t->bnext = *head;
    if (*head) (*head)->bprev = &t->bnext;
    t->bprev = head;
    *head = t;
    t->wbkt_gen = g_wbkt_gen;
    g_wbkt_cnt++;
}
static inline void wbkt_unlink_node_locked(thr_t *t) {
    if (t->wbkt_gen == g_wbkt_gen && t->bprev) {
        thr_t **bp = t->bprev;
        thr_t *bn = t->bnext;
        *bp = bn;
        if (bn) bn->bprev = bp;
        else if ((uintptr_t)bp >= (uintptr_t)g_wbkt && (uintptr_t)bp < (uintptr_t)(g_wbkt + WBKT_N)) {
            unsigned slot = (unsigned)(bp - g_wbkt);
            g_wbkt_bmap[slot >> 6] &= ~(1ull << (slot & 63u));
        }
        t->bnext = NULL;
        t->bprev = NULL;
        t->wbkt_gen = 0;
        g_wbkt_cnt--;
    }
}
static void wbkt_rebuild_locked(void) {
    wbkt_clear_locked();
    for (thr_t **pp = &g_wait; *pp; pp = &(*pp)->next) {
        thr_t *u = *pp;
        u->wprev = pp;
        wbkt_link_node_locked(u);
    }
}
static inline void wbkt_sync_locked(void) {
    if (!g_wait) {
        if (g_wbkt_cnt) wbkt_clear_locked();
        return;
    }
    if (g_wait->wbkt_gen == g_wbkt_gen) return;
    if (g_wait->next && g_wait->next->wbkt_gen == g_wbkt_gen && g_wait->next->wprev == &g_wait) {
        g_wait->wprev = &g_wait;
        g_wait->next->wprev = &g_wait->next;
        wbkt_link_node_locked(g_wait);
        return;
    }
    wbkt_rebuild_locked();
}

static uint16_t g_hfree_stk[MAX_H];
static int g_hfree_top = 0;
static int g_hfree_hw = 1;
static uint32_t h_new(int type, void *obj) {     // Caller holds G
    int i;
    if (g_hfree_top > 0) {
        i = g_hfree_stk[--g_hfree_top];
    } else if (g_hfree_hw < MAX_H) {
        i = g_hfree_hw++;
    } else {
        die("handle table full");
    }
    g_h[i].type = type; g_h[i].obj = obj;
    return 0x1000u + (uint32_t)i;
}
static inline void h_free_slot(unsigned i) {     // Caller holds G
    g_h[i].type = O_FREE; g_h[i].obj = NULL;
    if (g_hfree_top < MAX_H) g_hfree_stk[g_hfree_top++] = (uint16_t)i;
}
static void *h_peek(uint32_t h, int type) {      // Lookup only, no report
    if (h == H_CUR_THREAD && type == O_THREAD) return thr_self();
    unsigned i = h - 0x1000;
    if (i == 0 || i >= MAX_H || g_h[i].type != type) return NULL;
    return g_h[i].obj;
}
static void *h_get(uint32_t h, int type) {       // Reports if not found (a wrong handle is a real error)
    void *o = h_peek(h, type);
    if (!o) LOG("invalid handle %#x (wanted type %d)", h, type);
    return o;
}
static thr_t *cur(void) {
    thr_t *t = thr_self();
    if (!t) die("thread SVC called from a non-guest thread");
    return t;
}
// Horizon's per-core priority ordering: a woken higher-priority thread pinned to
// the caller's core runs until it blocks before the signalling thread continues.
// See docs/reference/threads.md, "Same-core wake handoffs", for the movie lifetime failure this prevents.
// svc_thread calls it after waking such a thread. Wait for guest blocking, not a host dispatch snapshot or a wall-clock deadline: neither establishes that the work has finished.
void dm_thread_mark_host(void) { thr_t *t = thr_self(); if (t) { g_lock(); t->host_owned = 1; g_unlock(); } }
// Holding G. wake() clears wkind before the pthread resumes; it must already count as runnable in that window, even if Mach still reports WAITING / STOPPED.
// Explicit host GPU work and contended native codec locks do not occupy a guest core. Ordinary host dispatch delays and HLE calls do, until a guest wait / sleep / exit or a service request (dm_thread_service_request) says otherwise.
static int thr_runnable(const thr_t *t) {
    return !t->wkind && !t->sleeping && !t->native_wait && !t->pause_req && !(t->host_work && *t->host_work);
}
// Holding G. Whether t was made runnable for self's current handoff (by self, or by a thread that was) and has not blocked since
static int thr_in_handoff(const thr_t *t, const thr_t *self) {
    uint64_t ep = atomic_load_explicit(&self->hand_epoch, memory_order_acquire);
    for (int i = 0; i < t->nhand; i++) if (t->hand[i].by == self && t->hand[i].epoch == ep) return 1;
    return 0;
}
// Holding G. t stopped running guest code on its core (it blocked, exited or was paused): the threads waiting in a handoff it held look again (dm_yield_to_core_peers).
// g_hand_cv is for the waiters of the core_preempt mode (DM_PREEMPT), which wait for every runnable higher-priority peer of their core, not only for those they woke
static pthread_cond_t g_hand_cv = PTHREAD_COND_INITIALIZER; static int g_hand_waiters;
static void hand_signal(thr_t *t) {
    atomic_fetch_add_explicit(&t->hand_gen, 1, memory_order_release);
    // Only a waker still in the handoff t holds (upstream 631ceb39c): one whose handoff ended, and that waits in a later one, is not held by t and would only wake to scan again
    for (int i = 0; i < t->nhand; i++) { thr_t *by = t->hand[i].by; if (by->hwait && atomic_load_explicit(&by->hand_epoch, memory_order_acquire) == t->hand[i].epoch) pthread_cond_signal(&by->hcv); }
    if (g_hand_waiters) pthread_cond_broadcast(&g_hand_cv);
}
// Holding G. t blocked (a guest wait, a timed sleep, YieldToAnyThread): it gave its core back, so it no longer holds the threads whose handoff made it runnable
static void hand_leave(thr_t *t) {
    if (t->nhand) t->leave_ns = now_ns();
    hand_signal(t);
    __atomic_store_n(&t->nhand, 0, __ATOMIC_RELAXED); t->start_by = NULL;
}
// A file system call is a request to fsp-srv on Horizon: svcSendSyncRequest blocks the caller until the service replies, and a lower-priority thread of its core runs meanwhile.
// The host answers in the caller's own thread, so without this the caller never gives up its core and its waker stays held until it blocks or exits. Digimon Story Cyber Sleuth's
// save manager (main+0x16cdf0 and its neighbours) sets its busy flag after StartThread returns, and its priority-38 worker clears it last thing: on Horizon the worker's first request lets
// the priority-44 main thread set the flag long before the worker ends. Held until the worker exited, main set the flag afterwards, for good, and every later slot read was refused.
// The first request of a started thread also waits until its starter is back in guest code, then for about a service round trip; only that time gives this order on Horizon
// too. The wait is bounded: the starter may itself wait for a peer that needs this thread, and it is no error for this thread to go first
// Connecting to a service takes the caller a few round trips, and threads it started on other cores run meanwhile. Mario Tennis Fever's boot stub builds its last decoder thread's arguments on its stack
// (main+0x97c), starts that thread and calls nn::ro::Initialize, then reuses the same stack slots for a string (main+0xa04): on Horizon the thread has read them long before. The host's Initialize
// returns at once, and the pthread started too late and read null (main+0x1dc0, once in a dozen boots). So this waits until the threads started so far have been dispatched
// into guest code, then for a round trip. As in dm_thread_service_request, it models a time; the bound is for a thread the host cannot run
#define SERVICE_CONNECT_WAIT_NS 50000000
void dm_thread_service_connect(void) {
    uint64_t end = now_ns() + SERVICE_CONNECT_WAIT_NS;
    pthread_mutex_lock(&g_enter_sync_line_.v.mu);
    for (;;) {
        int waiting = 0;
        g_lock();
        for (thr_t *t = g_all; t; t = t->all) if (t->started && !t->entered && !t->exited && !t->host_owned) waiting = 1;
        g_unlock();
        if (!waiting) break;
        uint64_t now = now_ns();
        if (now >= end) break;
        uint64_t rem = end - now;
        struct timespec rel = { (time_t)(rem / 1000000000ull), (long)(rem % 1000000000ull) };
        pthread_cond_timedwait_relative_np(&g_enter_sync_line_.v.cv, &g_enter_sync_line_.v.mu, &rel);
    }
    pthread_mutex_unlock(&g_enter_sync_line_.v.mu);
    usleep(200);
}
#define SERVICE_START_WAIT_NS 5000000
#define SERVICE_ROUND_TRIP_NS 200000
// A request from a thread in no handoff returns without G (DM_FS_HAND_PEEK=0: it takes G to look, as before), as SleepThread's check does. It is the same answer as under G: while a
// thread runs guest or host code, only it raises its own nhand (note_runnable sets it for a thread being woken from a wait or started, which is not running then, and hand_leave
// clears it for itself); the others only lower it (thr_free drops entries of a freed waker, stored atomically for this load). A 0 seen here stays 0 until this thread waits again,
// and a stale non-zero only takes the old path, which looks again under G. (A second StartThread of a running thread, which Horizon refuses, would break that; SleepThread shares it.)
DM_LINE(int, g_fs_peek, 1);
#define g_fs_peek (g_fs_peek_line_.g_fs_peek)
static void thr_free(struct thr *t); static void thr_put(struct thr *t);
DM_LINE(_Atomic int, g_sr_nwait);
#define g_sr_nwait (g_sr_nwait_line_.g_sr_nwait)
void dm_thread_service_request(void) {
    thr_t *me = thr_self();
    if (!me) return;
    if (g_fs_peek && !__atomic_load_n(&me->nhand, __ATOMIC_RELAXED)) return;
    g_lock();
    if (!me->nhand) { g_unlock(); return; }
    thr_t *by = me->start_by; uint64_t epoch = me->start_epoch;
    hand_leave(me);
    me->start_by = by;   // thr_free clears it if the starter goes away during the wait
    me->native_wait++;   // not runnable meanwhile: with core_preempt the starter waits for every runnable peer of its core, not only for this handoff
    uint64_t t0 = by ? now_ns() : 0; int back = 0;
    if (by) {
        by->refs++;
        atomic_fetch_add_explicit(&g_sr_nwait, 1, memory_order_seq_cst);
    }
    while (me->start_by && !me->start_by->exited && now_ns() - t0 < SERVICE_START_WAIT_NS) {
        if (atomic_load_explicit(&me->start_by->hand_epoch, memory_order_seq_cst) != epoch) { back = 1; break; }
        thr_t *sb = me->start_by;
        g_unlock();
        int wrc = os_sync_wait_on_address_with_timeout((void *)&sb->hand_epoch, epoch, sizeof sb->hand_epoch,
                                                       OS_SYNC_WAIT_ON_ADDRESS_NONE, OS_CLOCK_MACH_ABSOLUTE_TIME, 50000);
        if (wrc < 0 && errno == ETIMEDOUT) atomic_fetch_add_explicit(&g_srpoll, 1, memory_order_relaxed);
        g_lock();
    }
    if (by) {
        atomic_fetch_sub_explicit(&g_sr_nwait, 1, memory_order_relaxed);
        thr_put(by);
    }
    me->start_by = NULL; me->native_wait--;
    g_unlock();
    if (back) { struct timespec ts = {0, SERVICE_ROUND_TRIP_NS}; nanosleep(&ts, 0); }
}
// A native HLE condition wait is a guest blocking boundary, like a kernel wait.
// Called with the HLE's condition mutex held: the waiter cannot miss a signal
// between publishing its blocked state and pthread_cond_wait releasing that
// mutex. On return it is runnable before it goes back to guest code.
void dm_thread_native_wait(int entering) {
    thr_t *t = thr_self();
    if (!t) return;
    g_lock();
    if (entering) { t->native_wait++; hand_leave(t); }
    else { if (!t->native_wait) die("unbalanced native HLE wait"); t->native_wait--; }
    g_unlock();
    if (entering) park_progress();   // the thread's work before the wait is done (parked yields)
}
// The window texture's acquire waits for the display (hle_nvn.c nvnWindowAcquireTexture: the display link's ticks or the host's own 60 Hz clock, a free snapshot slot, the
// present queue's return of the texture). On Horizon that is a kernel wait and the thread gives its core to lower-priority threads; on the host it was a host wait that still
// counted as runnable, so a same-core handoff whose wake made the acquiring thread runnable held its waker for the whole wait, with a 50 µs backstop poll after each condition
// wait (dm_yield_to_core_peers). Luigi's Mansion 3 on the iPhone 18 Pro Max: 'CommandQueue' (priority 30, core 1) acquires; 'worker core 1' (44, core 1) wakes it with
// SignalToAddress about 60 times a second and was held 941 ms of every second, at 17,690 polls a second. Now the wait is a native wait (blocked for thr_runnable, out of the
// handoff that made it runnable, its waiters signalled at once), as the movie decoder's lock wait is. The threads line counts the waits that ended a handoff in progress
// The game's own waits for the GPU are kernel waits on Horizon as well: nvnQueueFinish and nvnSyncWait block on the GPU's syncpoint (hle_nvn.c). On the host they wait for the
// queue's replay to encode the work, for the GPU's signal of its fence and, with present snapshots off, for the last present's ticket (the display link): 'CommandQueue' calls
// nvnQueueFinish before each present (Luigi's Mansion 3's render thread), so after ac1260cc it still held 'worker core 1' 871 ms of every second, at 16,581 polls a second, its
// acquires blocking for nothing (the finish had waited). dm_thread_gpu_wait is the same native wait, counted apart
DM_LINE(struct { _Atomic uint64_t dwait_held; _Atomic uint64_t gwait_held; }, g_wait_held);
#define g_dwait_held (g_wait_held_line_.g_wait_held.dwait_held)
#define g_gwait_held (g_wait_held_line_.g_wait_held.gwait_held)
static void host_block_wait(int entering, _Atomic uint64_t *held_n, const char *what) {
    thr_t *t = thr_self();
    if (!t) return;   // a host thread acquires or waits (graphics tests, a host-made present loop): no handoff to end
    g_lock();
    if (entering) {
        int held = 0;
        for (int i = 0; i < t->nhand && !held; i++) held = atomic_load_explicit(&t->hand[i].by->hand_epoch, memory_order_relaxed) == t->hand[i].epoch;   // thr_free drops entries of a freed waker
        if (held) atomic_fetch_add_explicit(held_n, 1, memory_order_relaxed);
        t->native_wait++; hand_leave(t);
    } else { if (!t->native_wait) die("unbalanced %s", what); t->native_wait--; }
    g_unlock();
    if (entering) park_progress();   // the thread's work before the wait is done (parked yields)
}
void dm_thread_display_wait(int entering) { host_block_wait(entering, &g_dwait_held, "display wait"); }
void dm_thread_gpu_wait(int entering) { host_block_wait(entering, &g_gwait_held, "GPU wait"); }

// The peers a handoff waits for are the ones it made runnable, not every runnable higher-priority thread of the core. The host runs a
// lower-priority thread beside busy higher-priority threads of its core all the time (it has no per-core scheduler; core_preempt aside),
// and waiting for those threads at a wake had no bound: Tears of the Kingdom's BootupBackgroundWorkThread (priority 58) waited at each
// wake for its core's busy loaders and workers (issue #247: black screen, no texture loaded), and Donkey Kong Country: Tropical Freeze's
// priority-58 job thread for threads that poll with short sleeps (issue #259). all = 1 (core_preempt): every runnable higher-priority peer
// A caller whose affinity mask allows another core does not wait: Horizon's scheduler moves a preempted thread to another core of its mask that runs nothing of higher
// priority (Mesosphere's KScheduler migrates suggested threads), and the host never counts peers the wake did not make runnable as busy. Batman: Arkham Knight's job workers
// (priority 43, mask 0x5) finish a job and signal the main thread (priority 29, core 0), which then spin-waits for the next two jobs it hands them; waiting for it to block
// left both workers in this loop for good, and the game stopped presenting as New Story loaded
// How the caller waits. The held thread usually blocks again within a few µs: Catherine: Full Body's main thread (priority 44, core 0) and job_update_0 (43, core 0) trade a
// lock 5,000-6,200 times a second in some scenes, and the worker blocks after 5-10 µs (about 60 %) or 10-20 µs (about 35 %). The wait was a loop of 50 µs nanosleeps, so each
// handoff took one timer wakeup and about 66 µs: on the iPhone 18 Pro Max wakeups went from about 2,300 to 6,300-6,700 a second (platform idle wakeups 2,500-4,300), and the CPU
// moved to the performance cores (0.03-0.05 → 0.47 W, 88 % on them, about 4.5 GHz) at an unchanged 30 fps. The owner saw it after closing NX 18's menu; the menu's focus pair
// had no part in it (the same jump shows in logs without one, and the focus path sets nothing this reads). Now the caller spins for up to HANDOFF_SPIN_US on the held thread's
// hand_gen and run state (no lock; pinned through refs so it cannot be freed meanwhile), then sleeps on its own condition variable, which hand_signal wakes. The sleep keeps
// the old 50 µs as a backstop, for the ways a thread stops running without hand_signal: a host sleep (sleeping), host GPU work (host_work), a priority or affinity change.
// DM_HANDOFF_WAIT=poll (the 50 µs nanosleeps) | cv (no spin) | spin:<µs> (the spin, then the condition variable), for a device A/B; the threads line counts the backstop's
// expiries (and poll's sleeps) as "polls of 50 µs", and the spins that ended the wait apart
#define HANDOFF_SPIN_US 20
#define HANDOFF_BACKSTOP_NS 50000
#define HANDOFF_BACKSTOP_MAX_NS 250000
static void wait_ov_set(thr_t *t, thr_t *owner);
static void wait_ov_retarget_lock(uint64_t addr, thr_t *owner);
static int g_hw_mode = -1, g_hw_spin_us = HANDOFF_SPIN_US;   // 0 poll, 1 condition variable (after the spin, if any)
static pthread_once_t g_hw_once = PTHREAD_ONCE_INIT;   // the first handoffs of several guest threads can come at once: each reads both values only after hw_init has stored them
DM_LINE(struct { _Atomic uint64_t hspin_ok; _Atomic uint64_t hcv_woken; _Atomic uint64_t hspin_ns; }, g_hspin_stats);   // waits a spin ended; condition variable waits a hand_signal ended; spin time
#define g_hspin_ok  (g_hspin_stats_line_.g_hspin_stats.hspin_ok)
#define g_hcv_woken (g_hspin_stats_line_.g_hspin_stats.hcv_woken)
#define g_hspin_ns  (g_hspin_stats_line_.g_hspin_stats.hspin_ns)
DM_LINE_ARR(_Atomic uint64_t, g_ho_hist, [7]);   // time from the start of a wait to the held thread's hand_leave: <5, <10, <20, <50, <100, <1000, >=1000 µs
#define g_ho_hist (g_ho_hist_line_.g_ho_hist)
static void hw_init(void) {
    const char *e = getenv("DM_HANDOFF_WAIT"); int mode = 1, us = HANDOFF_SPIN_US;
    if (e && !strcmp(e, "poll")) mode = 0;
    else if (e && !strcmp(e, "cv")) us = 0;
    else if (e && !strncmp(e, "spin:", 5)) { us = atoi(e + 5); if (us < 0) us = 0; if (us > 1000) us = 1000; }
    else if (e && *e) LOG("[RED] DM_HANDOFF_WAIT=%s: not poll, cv or spin:<µs>; spin %d µs, then the condition variable", e, us);
    g_hw_spin_us = us; g_hw_mode = mode;
    if (e && *e) LOG("same-core handoff wait: %s", mode == 0 ? "50 µs polls" : us ? "spin, then condition variable" : "condition variable");
}
// Spin without G until busy leaves the handoff or stops running, or until end (holding G on entry and return). Only a hint: the caller's scan decides.
// It reads only busy's thr_t, which the pin keeps: busy's host_work flag is in busy's own thread-local storage, which pthread_exit frees while G is not held here, so host GPU work
// ends the wait at the next scan instead (at most the spin's length later)
// The spin waits on WFET (dm_spin.h, DM_HOST_SPIN): the core stops until busy's hand_gen line is written, for 2 µs at most so that its run state is read again (the kernel's event stream
// wakes it about every 1.2 µs as well). Before, 16 `yield`s between looks kept the core running flat out for up to HANDOFF_SPIN_US; the iPhone's logs give 50-2,300 handoffs a second, a
// third to a half of them ending in the spin (Catherine: Full Body about 700 a second). The spin's length is unchanged: half the held threads block within 20 µs, and a blocked waiter's
// wake takes about 5.5 µs on the M4 Max (t_host_spin). t_handoff_wait's lock storm (the worker blocks after 8 µs): 9.8 µs a handoff with WFET, 10.1-10.7 µs with the yield
// spin (DM_HOST_SPIN=0). g_hspin_ns: the time spent in it, for the threads line
static thr_t *thr_alloc(void) {
    void *p = NULL;
    if (posix_memalign(&p, 128, sizeof(thr_t)) != 0 || !p) return NULL;
    memset(p, 0, sizeof(thr_t));
    ((thr_t *)p)->fast.handle = 0xffffffffu;
    return (thr_t *)p;
}
static _Thread_local uint32_t t_spin_waste_ns;
static inline void thr_note_spin_waste(uint64_t dt_ns) {
    if (!dt_ns) return;
    uint64_t acc = (uint64_t)t_spin_waste_ns + (dt_ns > 100000000ull ? 100000000ull : dt_ns);
    if (acc >= 65536ull) {
        dm_gov_note_spin_waste_us((uint32_t)(acc / 1000ull));
        t_spin_waste_ns = (uint32_t)(acc % 1000ull);
    } else {
        t_spin_waste_ns = (uint32_t)acc;
    }
}
static inline void thr_flush_spin_waste(void) {
    uint32_t rem = t_spin_waste_ns;
    if (rem >= 1000u) {
        dm_gov_note_spin_waste_us(rem / 1000u);
        t_spin_waste_ns = rem % 1000u;
    }
}
static void hand_spin(thr_t *busy, uint64_t end) {
    uint64_t gen = atomic_load_explicit(&busy->hand_gen, memory_order_acquire), t0 = now_ns();
    busy->refs++;   // pinned: thr_free waits for the last reference (thr_put)
    g_unlock();
    const int wfe = dm_spin_wfet();
#if defined(__aarch64__)
    if (wfe) {
        uint64_t rem = end > t0 ? end - t0 : 0;
        if (rem) {
            uint64_t now_c = dm_cntvctss(), dl = now_c + dm_cnt_ticks(rem), step = dm_cnt_ticks(2000);
            if (!step) step = 1;
            while (atomic_load_explicit(&busy->hand_gen, memory_order_acquire) == gen && !atomic_load_explicit(&busy->sleeping, memory_order_relaxed)
                   && !atomic_load_explicit(&busy->pause_req, memory_order_relaxed) && now_c < dl) {
                uint64_t cap = now_c + step;
                if (cap > dl) cap = dl;
                dm_wfe_once64(&busy->hand_gen, gen, cap);
                now_c = dm_cntvctss();
            }
        }
    } else
#endif
    {
        (void)wfe;
        while (atomic_load_explicit(&busy->hand_gen, memory_order_acquire) == gen && !atomic_load_explicit(&busy->sleeping, memory_order_relaxed)
               && !atomic_load_explicit(&busy->pause_req, memory_order_relaxed) && now_ns() < end) {
            for (int i = 0; i < 16; i++) __asm__ volatile("yield");
        }
    }
    uint64_t dt = now_ns() - t0;
    atomic_fetch_add_explicit(&g_hspin_ns, dt, memory_order_relaxed);
    if (atomic_load_explicit(&busy->hand_gen, memory_order_acquire) == gen)
        thr_note_spin_waste(dt);
    g_lock();
}
static int yield_to_core_peers_timed(int all, uint64_t *dt_ns) {
    thr_t *self = thr_self(); if (!self) return 0;
    uint64_t bit = 1ull << (__atomic_load_n(&self->core, __ATOMIC_RELAXED) & 63); int waited = 0;   // read without G, as GetCurrentProcessorNumber does
    if (__atomic_load_n(&self->mask, __ATOMIC_RELAXED) & ~bit) return 0;
    pthread_once(&g_hw_once, hw_init);
    uint64_t t0 = now_ns(), spin_end = t0 + dm_spin_scale_thermal((uint64_t)g_hw_spin_us * 1000); thr_t *held = NULL, *last_busy = NULL; int spun = 0;
    uint64_t backstop_ns = HANDOFF_BACKSTOP_NS;
    g_lock();
    for (;;) {
        thr_t *busy = NULL;
        if (!all) {
            uint64_t ep = atomic_load_explicit(&self->hand_epoch, memory_order_relaxed);
            if (self->hpeers_epoch == ep) {
                if (!self->hpeers_ovf) {
                    for (int i = 0; i < self->nhpeers && !busy; i++) {
                        thr_t *t = self->hpeers[i];
                        if (t != self && t->started && !t->exited && !t->host_owned && t->mask == bit && t->prio < self->prio && thr_runnable(t) && thr_in_handoff(t, self)) busy = t;
                    }
                } else {
                    for (thr_t *t = g_all; t && !busy; t = t->all)
                        if (t != self && t->started && !t->exited && !t->host_owned && t->mask == bit && t->prio < self->prio && thr_runnable(t) && thr_in_handoff(t, self)) busy = t;
                }
            }
        } else {
            for (thr_t *t = g_all; t && !busy; t = t->all)
                if (t != self && t->started && !t->exited && !t->host_owned && t->mask == bit && t->prio < self->prio && thr_runnable(t)) busy = t;
        }
        if (!busy) { wait_ov_set(self, NULL); if (spun) atomic_fetch_add_explicit(&g_hspin_ok, 1, memory_order_relaxed); break; }
        if (!waited) { busy->nheld++; held = busy; held->refs++; }   // held stays pinned for the histogram below
        if (busy != last_busy) { last_busy = busy; backstop_ns = HANDOFF_BACKSTOP_NS; }
        waited = 1; spun = 0;
        if (g_hw_mode == 0) {
            wait_ov_set(self, NULL);
            g_unlock();
            { struct timespec ts = {0, HANDOFF_BACKSTOP_NS}; nanosleep(&ts, 0); atomic_fetch_add_explicit(&g_hpoll, 1, memory_order_relaxed); }
            g_lock();
        } else if (now_ns() < spin_end) {
            wait_ov_set(self, busy);
            hand_spin(busy, spin_end); spun = 1;
            thr_put(busy);
        } else {
            wait_ov_set(self, busy);
            struct timespec ts = {0, (long)backstop_ns}; int rc;
            if (all) { g_hand_waiters++; rc = g_cond_wait_rel(&g_hand_cv, &ts); g_hand_waiters--; }
            else { if (!self->hcv_init) { pthread_cond_init(&self->hcv, NULL); self->hcv_init = 1; } self->hwait = 1; rc = g_cond_wait_rel(&self->hcv, &ts); self->hwait = 0; }
            if (rc == ETIMEDOUT) {
                atomic_fetch_add_explicit(&g_hpoll, 1, memory_order_relaxed);
                backstop_ns = backstop_ns * 2 > HANDOFF_BACKSTOP_MAX_NS ? HANDOFF_BACKSTOP_MAX_NS : backstop_ns * 2;
            } else {
                atomic_fetch_add_explicit(&g_hcv_woken, 1, memory_order_relaxed);
                backstop_ns = HANDOFF_BACKSTOP_NS;
            }
        }
    }
    wait_ov_set(self, NULL);
    if (held) {
        if (held->leave_ns >= t0) { uint64_t us = (held->leave_ns - t0) / 1000; int b = us < 5 ? 0 : us < 10 ? 1 : us < 20 ? 2 : us < 50 ? 3 : us < 100 ? 4 : us < 1000 ? 5 : 6; atomic_fetch_add_explicit(&g_ho_hist[b], 1, memory_order_relaxed); }   // NOLINT(clang-analyzer-unix.Malloc): held keeps its own reference (held->refs++ above), so the loop's thr_put(busy) never frees it
        thr_put(held);
    }
    g_unlock();
    if (waited && dt_ns) *dt_ns = now_ns() - t0;
    return waited;
}
int dm_yield_to_core_peers(int all) {
    return yield_to_core_peers_timed(all, NULL);
}
// Take a host lock that an HLE call holds while it runs guest code. A guest thread waiting for it is in a native HLE wait (dm_thread_native_wait), blocked as it would be
// on the guest-visible lock the SDK's own code uses there, so it does not hold a same-core handoff: Kirby and the Forgotten Land's guide movies froze the game when the movie decoder's decode lock was held across the
// "input available" SignalEvent, the signal woke the priority-44 movie threads of core 0, and the signaller (a priority-46 job worker) waited for its woken input thread,
// which was itself waiting for that lock (hle_movie.c md_pump)
void dm_host_lock(pthread_mutex_t *m) {
    if (!pthread_mutex_trylock(m)) return;
    dm_thread_native_wait(1);
    pthread_mutex_lock(m);
    dm_thread_native_wait(0);
}

// ---------- Wait primitives (called holding G) ----------
static void wait_unlink(thr_t *t) {
    wbkt_sync_locked();
    if (t->wprev) {
        *t->wprev = t->next;
        if (t->next) t->next->wprev = t->wprev;
        t->wprev = NULL;
    } else {
        for (thr_t **p = &g_wait; *p; p = &(*p)->next)
            if (*p == t) { *p = t->next; if (t->next) t->next->wprev = p; break; }
    }
    t->next = NULL;
    wbkt_unlink_node_locked(t);
}
// Pick a waiter in kernel order: numerically lower priority first, at equal priority the earlier registered first (holding G). kind 1 matches by lock address, 2 by condition key, 3 by address
static uint64_t g_wseq;
static thr_t *pick(int kind, uint64_t a) {
    thr_t *b = NULL;
    for (thr_t *t = g_wait; t; t = t->next) {
        if (t->wkind != kind || (kind == 2 ? t->wkey : t->waddr) != a) continue;
        if (!b || t->prio < b->prio || (t->prio == b->prio && t->wseq < b->wseq)) b = t;
    }
    return b;
}
// The same pick, also telling whether another waiter matches (*more), which the walk sees anyway: the callers' rescans of the whole list for one more waiter (lock_handoff's waiters
// bit, SignalProcessWideKey's key) and their last pick that finds none are not needed (DM_WAIT_TRIM, on by default; =0 the rescans, as before). The same waiters are woken in the
// same order: tests/t_wait_trim.c compares both modes over random wait lists
DM_LINE(int, g_wait_trim, 1);
#define g_wait_trim (g_wait_trim_line_.g_wait_trim)
static thr_t *pick_more(int kind, uint64_t a, int *more) {
    wbkt_sync_locked();
    unsigned slot = wbkt_slot(kind, a);
    if (!(g_wbkt_bmap[slot >> 6] & (1ull << (slot & 63)))) {
        if (more) *more = 0;
        return NULL;
    }
    thr_t *head = g_wbkt[slot];
    if (__builtin_expect(head && !head->bnext, 1)) {
        if (more) *more = 0;
        return (head->wkind == kind && (kind == 2 ? head->wkey : head->waddr) == a) ? head : NULL;
    }
    thr_t *b = NULL; int m = 0;
    for (thr_t *t = head; t; t = t->bnext) {
        if (t->wkind != kind || (kind == 2 ? t->wkey : t->waddr) != a) continue;
        m++;
        if (!b || t->prio < b->prio || (t->prio == b->prio && t->wseq < b->wseq)) b = t;
    }
    if (more) {
#ifndef DM_TEST_WAIT_TRIM_BAD
        *more = m > 1;
#else   // negative control for t_wait_trim only: a count off by one
        *more = m > 2;
#endif
    }
    return b;
}
// Holding G. Starting a thread makes it runnable just as waking a waiter does;
// neither operation promises that an equal-priority or other-core peer has run.
// t joins the waker's current handoff and those the waker is part of: Metroid Dread's main thread (priority 44) waits for its movie dispatcher (30),
// and for the worker (30) the dispatcher wakes in turn, though the dispatcher's wake of an equal-priority thread is no handoff of its own
static inline void hpeers_add(thr_t *waker, thr_t *peer, uint64_t epoch) {   // Holding G
    if (waker->hpeers_epoch != epoch) {
        waker->hpeers_epoch = epoch;
        waker->nhpeers = 0;
        waker->hpeers_ovf = 0;
    }
    if (waker->hpeers_ovf) return;
    for (int i = 0; i < waker->nhpeers; i++) if (waker->hpeers[i] == peer) return;
    if (waker->nhpeers < HPEERS_MAX) waker->hpeers[waker->nhpeers++] = peer;
    else waker->hpeers_ovf = 1;
}
static void note_runnable(thr_t *t) {
    thr_t *self = thr_self();
    int nh = 0;
    if (!self || self == t || t->host_owned) { __atomic_store_n(&t->nhand, 0, __ATOMIC_RELAXED); return; }
    uint64_t sep = atomic_load_explicit(&self->hand_epoch, memory_order_relaxed);
    t->hand[nh].by = self; t->hand[nh++].epoch = sep;
    self->hand_dirty = 1;
    for (int i = 0; i < self->nhand && nh < 4; i++)
        if (self->hand[i].by != t && atomic_load_explicit(&self->hand[i].by->hand_epoch, memory_order_acquire) == self->hand[i].epoch) t->hand[nh++] = self->hand[i];   // only handoffs still in progress
    __atomic_store_n(&t->nhand, nh, __ATOMIC_RELAXED);
    for (int i = 0; i < nh; i++) hpeers_add(t->hand[i].by, t, t->hand[i].epoch);
    if (t->prio < self->prio && t->mask == 1ull << (self->core & 63) && !(self->mask & ~t->mask)) {
        self->yield_pending = 1;   // a waker that can run on another core is not held (dm_yield_to_core_peers)
        atomic_fetch_or_explicit(&self->fast.slow, FAST_SLOW_YIELD, memory_order_release);
    }
}
// Holding G: signal t's condition once this hold of G ends (g_unlock / g_cond_wait), or now when the list is full
static void wake_queue(thr_t *t) {
    if (g_wake_unlocked && t_nwdef < WDEF) { atomic_fetch_add_explicit(&t->sig_pend, 1, memory_order_relaxed); t_wdef[t_nwdef++] = t; }
    else pthread_cond_signal(&t->cv);
}
#ifdef DM_TEST_WAKE_ORDER
extern void dm_test_woken(thr_t *t);   // t_wait_trim: the order of the wakes
#define WAKE_TEST_HOOK(t) dm_test_woken(t)
#else
#define WAKE_TEST_HOOK(t)
#endif
static void wake(thr_t *t, int64_t res) {
    WAKE_TEST_HOOK(t);
    wait_ov_set(t, NULL);
    wait_unlink(t); t->wkind = 0; t->woke = 1; t->wres = res; wake_queue(t);
    note_runnable(t);
}
// Suspend until woken or timed out (ns<0 infinite, 0 immediate timeout); returns wres or R_TIMEOUT.
// A relative timeout is on host time also under the deterministic clock (DM_DETCLOCK): that clock advances only at a present, which this wait may be holding up
// (Mario Kart World stopped at frame 2 with its workers in SleepThread; upstream PR #2027)
static int64_t block(thr_t *t, int kind, int64_t ns) {
    if (ns == 0) { wait_ov_set(t, NULL); return R_TIMEOUT; }
    wbkt_sync_locked();
    t->wkind = kind; t->woke = 0;
    t->next = g_wait;
    if (g_wait) g_wait->wprev = &t->next;
    t->wprev = &g_wait;
    g_wait = t;
    t->wseq = ++g_wseq;
    wbkt_link_node_locked(t);
    hand_leave(t);
    int timed = ns > 0 && ns < BLOCK_MAX_REL_NS;
    uint64_t mono_dl = 0;
    struct timespec rel = {0, 0};
    if (timed) {
        mono_dl = now_ns() + (uint64_t)ns;
        rel.tv_sec = (time_t)(ns / 1000000000);
        rel.tv_nsec = (long)(ns % 1000000000);
    }
    int first = 1;
    while (!t->woke) {
        int rc;
        if (!timed) rc = g_cond_wait(&t->cv, NULL);
        else {
            if (!first) {
                uint64_t now = now_ns();
                if (now >= mono_dl) { wait_unlink(t); t->wkind = 0; wait_ov_set(t, NULL); return R_TIMEOUT; }
                uint64_t rem = mono_dl - now;
                rel.tv_sec = (time_t)(rem / 1000000000ull);
                rel.tv_nsec = (long)(rem % 1000000000ull);
            }
            first = 0;
            rc = g_cond_wait_rel(&t->cv, &rel);
        }
        if (rc == ETIMEDOUT && !t->woke) { wait_unlink(t); t->wkind = 0; wait_ov_set(t, NULL); return R_TIMEOUT; }
        if (rc == EINVAL) timed = 0;
    }
    return t->wres;
}

// ---------- Locks ----------
static inline uint32_t ld32(uint64_t a) { return __atomic_load_n((uint32_t *)a, __ATOMIC_SEQ_CST); }
static inline uint64_t ld64(uint64_t a) { return __atomic_load_n((uint64_t *)a, __ATOMIC_SEQ_CST); }
static inline void st32(uint64_t a, uint32_t v) { __atomic_store_n((uint32_t *)a, v, __ATOMIC_SEQ_CST); }
static inline int cas32(uint64_t a, uint32_t *exp, uint32_t v) { return __atomic_compare_exchange_n((uint32_t *)a, exp, v, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); }

// Release the lock at addr: hand it to the first thread waiting on it, or clear it to zero (holding G)
static void lock_handoff(uint64_t addr) {
    int more = 0; thr_t *w = g_wait_trim ? pick_more(1, addr, &more) : pick(1, addr);
    if (!w) { st32(addr, 0); return; }
    if (!g_wait_trim) for (thr_t *t = g_wait; t; t = t->next) if (t != w && t->wkind == 1 && t->waddr == addr) { more = 1; break; }
    st32(addr, w->wtag | (more ? WAITERS_BIT : 0));
    wake(w, 0);
    if (more) wait_ov_retarget_lock(addr, w);
}
// Make t take the lock at addr: if free, it gets it directly and is woken, otherwise set the waiters bit and turn into a lock wait (holding G).
// Returns 0, or the word before the bit was set when its owner handle names no thread: Horizon (KConditionVariable::SignalImpl) sets the bit, then waits only behind
// the thread the old word names, and ends the wait with InvalidState when there is none. The host used to make t a lock waiter behind no thread
static uint32_t lock_acquire_for(thr_t *t, uint64_t addr, uint32_t tag) {
    uint32_t v = ld32(addr);
    for (;;) {
        if (v == 0) { if (cas32(addr, &v, tag)) { wake(t, 0); return 0; } continue; }
        if (cas32(addr, &v, v | WAITERS_BIT)) break;
    }
    thr_t *o = h_peek(v & ~WAITERS_BIT, O_THREAD);
    if (!o) { wake(t, R_BAD_STATE); return v; }   // v & ~WAITERS_BIT is never the pseudo handle, which has that bit
    wbkt_sync_locked();
    wbkt_unlink_node_locked(t);
    t->wkind = 1; t->waddr = addr; t->wtag = tag;      // Still in g_wait, changed to a lock wait
    t->wseq = ++g_wseq;                                  // The kernel inserts it anew into the lock owner's wait queue: at equal priority it goes after the existing lock waiters
    wbkt_link_node_locked(t);
    wait_ov_set(t, o);
    return 0;
}

// ---------- Threads ----------
extern void dm_thread_enter(uint64_t entry, uint64_t arg, uint64_t sp);   // entry.S
uint32_t (*dm_thread_tick_fn)(void);   // Gets the current game tick; registered when diag.c initializes (unit tests do not register it, the tick number is recorded as 0)
void crash_thread_init(void);
void guest_thread_init(void);   // thread.c: the single place that sets the per-thread TSD slots (x18, TLS, TLR)
void guest_thread_set_handle(uint32_t handle);   // thread.c: CurrentThreadHandle at TLR[0x110] (Horizon/SDK 22+)
void guest_gate_stack(int own_stack);   // thread.c: the thread's gate slot and the stack its SVCs run on
// Switch priority → QoS class (DM_QOS_MAP=1; off by default until a phone A/B shows it saves power without dropping frames). Otherwise every guest thread runs at user-interactive
// whatever its priority, and the performance controller keeps all of them on fast cores at high clocks. Bands: priority <= e1 (the main thread is 44) user-interactive, <= e2 user-initiated,
// above that utility; DM_QOS_EDGES=e1,e2 moves them (default 44,59). Read once in svc_thread_main_init, before any other guest thread exists
// Host helper threads (dm_host_helper_qos): a thread pthread_create makes with no attributes runs at the default class (0x15), whatever its creator's (macOS 27.3: a child of a
// user-interactive or a utility thread alike), not its creator's class. So by default each helper sets the class it names: the silent sink and the release notifier the
// audio renderer's real-time thread and the game's audio thread wait on, the vsync event the game paces frames on. DM_HELPER_QOS=0 leaves them the default class (set only
// under DM_QOS_MAP), as before. Read with DM_QOS_MAP; on until then
#if TARGET_OS_IPHONE
// On iOS (2 P-cores + 4 E-cores), default DM_QOS_MAP=1 with edges 43,43: audio/high-prio (<=43), main thread (0x1001, always display_qos=1),
// and display/submit/present threads (dm_thread_promote_display_qos_below(44)) stay USER_INTERACTIVE on P-cores; all other prio>=44 workers
// run at QOS_CLASS_UTILITY on the 4 E-cores (cutting P-core busy ~35% and ~1.2 W to avoid CLPC's 1.44 GHz floor), tiered by relative
// priority (prio 44-47 intra-frame workers at rel 0, prio 48-49 streaming/resource-control workers at QOS_MID_RELATIVE_PRIORITY = -7,
// and prio >= 50 deep background loaders at QOS_MIN_RELATIVE_PRIORITY = -15) so frame workers preempt streaming workers, and streaming
// workers preempt deep background loaders on E-cores without incurring QOS_CLASS_BACKGROUND disk I/O throttling.
#define QOS_MID_RELATIVE_PRIORITY (QOS_MIN_RELATIVE_PRIORITY / 2)
static int g_qos_map, g_qos_e1 = 43, g_qos_e2 = 43, g_helper_qos = 1;
#else
#define QOS_MID_RELATIVE_PRIORITY (QOS_MIN_RELATIVE_PRIORITY / 2)
static int g_qos_map, g_qos_e1 = 44, g_qos_e2 = 59, g_helper_qos = 1;
#endif
DM_LINE(_Atomic int, g_ui_p44_n);
#define g_ui_p44_n (g_ui_p44_n_line_.g_ui_p44_n)
static int g_qos_ui_cap;
static int g_lock_qos_sync = 1;
static int g_barrier_rescue = 1;
DM_LINE(_Atomic uint64_t, g_br_rescues);
#define g_br_rescues (g_br_rescues_line_.g_br_rescues)
#define BARRIER_RESCUE_NS 1500000ull      // 1.5 ms tight yield stall on a USER_INTERACTIVE thread triggers temporary USER_INITIATED rescue of up to 2 runnable equal-prio UTILITY peers
#define BARRIER_RESCUE_HOT_NS 4000000ull  // widened to 4.0 ms at Serious+ thermal state (dm_thermal_fast() >= 2) to avoid pulling E-core work onto hot P-cores
// 64-entry direct-mapped producer hint for WaitForAddress (0x34/0x35) and WaitProcessWideKeyAtomic (0x1C/0x1D), protected by G
enum { PROD_HINT_N = 64 };
static struct { uint64_t key; thr_t *sig; } g_prod_hint[PROD_HINT_N];
static inline unsigned prod_hint_slot(uint64_t key) { return (unsigned)(((key >> 2) * 2654435761u) & (PROD_HINT_N - 1)); }
static inline void prod_hint_record(uint64_t key, thr_t *sig) {   // Holding G
    if (!g_qos_map || !g_lock_qos_sync || !sig || sig->exited || sig->host_owned) return;
    unsigned i = prod_hint_slot(key);
    g_prod_hint[i].key = key;
    g_prod_hint[i].sig = sig;
}
static inline void prod_hint_drop(thr_t *dead) {   // Holding G
    for (int i = 0; i < PROD_HINT_N; i++) if (g_prod_hint[i].sig == dead) { g_prod_hint[i].sig = NULL; g_prod_hint[i].key = 0; }
}
static inline int qos_gt(uint32_t q1, int r1, uint32_t q2, int r2) { return q1 > q2 || (q1 == q2 && r1 > r2); }
static void wait_ov_set_q(thr_t *t, thr_t *owner, uint32_t q, int rel) {   // Holding G
    int need = g_qos_map && g_lock_qos_sync && owner && owner != t && owner->pt && !owner->exited
            && qos_gt(q, rel, owner->qos, owner->qos_rel);
    if (need && t->wait_ov && t->wait_ov_owner == owner && t->wait_ov_qos == q && t->wait_ov_rel == rel) return;
    if (t->wait_ov) {
        pthread_override_qos_class_end_np(t->wait_ov);
        t->wait_ov = NULL;
        t->wait_ov_owner = NULL;
        t->wait_ov_qos = 0;
        t->wait_ov_rel = 0;
    }
    if (need) {
        pthread_override_t ov = pthread_override_qos_class_start_np(owner->pt, (qos_class_t)q, rel);
        if (ov) {
            t->wait_ov = ov;
            t->wait_ov_owner = owner;
            t->wait_ov_qos = q;
            t->wait_ov_rel = rel;
            // Transitive mutex priority inheritance (up to depth 4): if owner is itself blocked on a mutex held by next, upgrade owner's override on next
            thr_t *cur = owner;
            for (int depth = 0; depth < 4 && cur->wkind == 1 && cur->wait_ov_owner; depth++) {
                thr_t *next = cur->wait_ov_owner;
                if (next == t || next == owner || next == cur || !next->pt || next->exited) break;
                if (!qos_gt(q, rel, next->qos, next->qos_rel)) break;
                if (cur->wait_ov && !qos_gt(q, rel, cur->wait_ov_qos, cur->wait_ov_rel)) break;
                pthread_override_t nov = pthread_override_qos_class_start_np(next->pt, (qos_class_t)q, rel);
                if (!nov) break;
                if (cur->wait_ov) pthread_override_qos_class_end_np(cur->wait_ov);
                cur->wait_ov = nov;
                cur->wait_ov_qos = q;
                cur->wait_ov_rel = rel;
                cur = next;
            }
        }
    }
}
static void wait_ov_set(thr_t *t, thr_t *owner) {   // Holding G
    wait_ov_set_q(t, owner, t->qos, t->qos_rel);
}
static void prod_hint_boost(thr_t *t, uint64_t key, int64_t wait_ns) {   // Holding G
    if (!g_qos_map || !g_lock_qos_sync || wait_ns == 0 || t->qos < (uint32_t)QOS_CLASS_USER_INTERACTIVE) return;
    if (dm_thermal_fast() >= 2 || dm_gov_is_precooling()) return;
    unsigned i = prod_hint_slot(key);
    thr_t *sig = g_prod_hint[i].key == key ? g_prod_hint[i].sig : NULL;
    if (sig && sig != t && !sig->exited && sig->pt && sig->qos < (uint32_t)QOS_CLASS_USER_INITIATED && thr_runnable(sig))
        wait_ov_set_q(t, sig, (uint32_t)QOS_CLASS_USER_INITIATED, 0);
}
static void barrier_rescue_clear_locked(thr_t *t) {   // Holding G
    int n = atomic_load_explicit(&t->br_n, memory_order_relaxed);
    for (int i = 0; i < n && i < BARRIER_RESCUE_MAX; i++) {
        if (t->br_ov[i]) { pthread_override_qos_class_end_np(t->br_ov[i]); t->br_ov[i] = NULL; }
        t->br_target[i] = NULL;
    }
    atomic_store_explicit(&t->br_n, 0, memory_order_relaxed);
    atomic_fetch_and_explicit(&t->fast.slow, ~FAST_SLOW_BR, memory_order_release);
}
static inline void barrier_rescue_end(thr_t *me) {
    if (!me || !atomic_load_explicit(&me->br_n, memory_order_relaxed)) return;
    g_lock(); barrier_rescue_clear_locked(me); g_unlock();
}
static void barrier_rescue_drop_target_locked(thr_t *dead) {   // Holding G
    for (thr_t *u = g_all; u; u = u->all) {
        int n = atomic_load_explicit(&u->br_n, memory_order_relaxed);
        for (int i = 0; i < n; ) {
            if (u->br_target[i] == dead) {
                if (u->br_ov[i]) pthread_override_qos_class_end_np(u->br_ov[i]);
                n--;
                u->br_ov[i] = u->br_ov[n]; u->br_target[i] = u->br_target[n];
                u->br_ov[n] = NULL; u->br_target[n] = NULL;
            } else i++;
        }
        atomic_store_explicit(&u->br_n, n, memory_order_relaxed);
        if (!n) atomic_fetch_and_explicit(&u->fast.slow, ~FAST_SLOW_BR, memory_order_release);
    }
}
static void barrier_rescue_try(thr_t *me, uint64_t now) {
    if (!g_qos_map || !g_barrier_rescue || !me || atomic_load_explicit(&me->br_n, memory_order_relaxed)
        || !me->ys_t0 || now <= me->ys_t0) return;
    if (__atomic_load_n(&me->qos, __ATOMIC_RELAXED) < (uint32_t)QOS_CLASS_USER_INTERACTIVE) return;
    int precool = dm_gov_is_precooling();
    if (precool && dm_thermal_fast() >= 2) return;
    uint64_t rescue_ns = dm_gov_rescue_ns(dm_thermal_fast(), BARRIER_RESCUE_NS, BARRIER_RESCUE_HOT_NS);
    if (precool && rescue_ns < 4000000ull) rescue_ns = 4000000ull;
    if (now - me->ys_t0 < rescue_ns) return;
    g_lock();
    if (me->qos >= (uint32_t)QOS_CLASS_USER_INTERACTIVE && !atomic_load_explicit(&me->br_n, memory_order_relaxed)) {
        int n = 0;
        for (thr_t *u = g_all; u && n < BARRIER_RESCUE_MAX; u = u->all) {
            if (u == me || !u->started || u->exited || u->host_owned || !u->pt) continue;
            if (u->prio != me->prio || u->qos != (uint32_t)QOS_CLASS_UTILITY || !thr_runnable(u)) continue;
            pthread_override_t ov = pthread_override_qos_class_start_np(u->pt, QOS_CLASS_USER_INITIATED, 0);
            if (ov) { me->br_ov[n] = ov; me->br_target[n] = u; n++; }
        }
        if (n > 0) {
            atomic_store_explicit(&me->br_n, n, memory_order_relaxed);
            atomic_fetch_or_explicit(&me->fast.slow, FAST_SLOW_BR, memory_order_release);
            atomic_fetch_add_explicit(&g_br_rescues, (uint64_t)n, memory_order_relaxed);
        }
    }
    g_unlock();
}
static void wait_ov_retarget_lock(uint64_t addr, thr_t *owner) {   // Holding G
    if (!g_qos_map || !g_lock_qos_sync) return;
    wbkt_sync_locked();
    for (thr_t *t = g_wbkt[wbkt_slot(1, addr)]; t; t = t->bnext)
        if (t->wkind == 1 && t->waddr == addr) wait_ov_set(t, owner);
}
static int qos_ui_cap_parse(const char *e) {
    if (!e || !*e) return 0;
    char *end = NULL;
    long v = strtol(e, &end, 10);
    if (end == e || *end != '\0' || v < 0 || v > 64) return 0;
    return (int)v;
}
static int qos_edges_parse(const char *d, int *e1, int *e2) {
    if (!d || !*d) return 0;
    char *p = NULL, *q = NULL;
    long a = strtol(d, &p, 10);
    if (p == d || *p != ',') return -1;
    long b = strtol(p + 1, &q, 10);
    if (q == p + 1) return -1;
    while (*q == ' ' || *q == '\t') q++;
    if (*q != '\0' || a < 0 || b > 63 || a > b) return -1;
    *e1 = (int)a; *e2 = (int)b; return 1;
}
static void qos_map_init(void) {
    const char *e = getenv("DM_QOS_MAP"), *d = getenv("DM_QOS_EDGES"), *h = getenv("DM_HELPER_QOS"), *u = getenv("DM_QOS_UI_CAP"), *l = getenv("DM_LOCK_QOS_SYNC"), *br = getenv("DM_BARRIER_RESCUE");
#if TARGET_OS_IPHONE
    g_qos_map = e && *e ? atoi(e) != 0 : 1;
#else
    g_qos_map = e && atoi(e);
#endif
    g_helper_qos = !(h && !strcmp(h, "0"));
    g_lock_qos_sync = !(l && !strcmp(l, "0"));
    g_barrier_rescue = !(br && !strcmp(br, "0"));
    if (!g_lock_qos_sync) LOG("DM_LOCK_QOS_SYNC=0: mutex handoffs and condition-variable lock waits do not propagate waiter QoS overrides");
    if (!g_barrier_rescue) LOG("DM_BARRIER_RESCUE=0: stalled USER_INTERACTIVE barrier waiters do not lend USER_INITIATED overrides to equal-priority UTILITY peers");
    if (!g_helper_qos) LOG("DM_HELPER_QOS=0: host helper threads keep the default class%s", g_qos_map ? " (DM_QOS_MAP sets theirs)" : "");
    if (d && *d) {
        int a = g_qos_e1, b = g_qos_e2;
        if (qos_edges_parse(d, &a, &b) > 0) { g_qos_e1 = a; g_qos_e2 = b; }
        else LOG("[RED] DM_QOS_EDGES=%s: expected e1,e2 with 0 <= e1 <= e2 <= 63; using %d,%d", d, g_qos_e1, g_qos_e2);
    }
    g_qos_ui_cap = qos_ui_cap_parse(u);
    if (g_qos_map) LOG("DM_QOS_MAP=1: guest threads get QoS by priority (<=%d interactive, <=%d user-initiated, the rest utility; monotonic utility rel 44->0 .. >=52->%d; barrier rescue %s)", g_qos_e1, g_qos_e2, QOS_MIN_RELATIVE_PRIORITY, g_barrier_rescue ? "on" : "off");
    if (g_qos_map && g_qos_ui_cap > 0) LOG("DM_QOS_UI_CAP=%d: cap concurrent non-display priority-%d USER_INTERACTIVE workers (overflow -> UTILITY)", g_qos_ui_cap, g_qos_e1 >= 44 ? g_qos_e1 : 44);
}
int dm_qos_map_on(void) { return g_qos_map; }
static qos_class_t prio_qos(int prio) {
    if (!g_qos_map) return QOS_CLASS_USER_INTERACTIVE;
    return prio <= g_qos_e1 ? QOS_CLASS_USER_INTERACTIVE : prio <= g_qos_e2 ? QOS_CLASS_USER_INITIATED : QOS_CLASS_UTILITY;
}
static int prio_qos_rel(int prio, qos_class_t q) {
    if (q != QOS_CLASS_UTILITY || prio <= 44) return 0;
    int rel = -2 * (prio - 44);
    return rel < QOS_MIN_RELATIVE_PRIORITY ? QOS_MIN_RELATIVE_PRIORITY : rel;
}
static inline void qos_ui_slot_release(thr_t *t) {
    if (t->ui_slot) {
        t->ui_slot = 0;
        atomic_fetch_sub_explicit(&g_ui_p44_n, 1, memory_order_relaxed);
    }
}
static void qos_apply(thr_t *t) {   // on the thread itself, holding G (prio, qos, qos_rel, and ui_slot are shared with scheduler readers / exit)
    qos_class_t q;
    int cap_prio = g_qos_e1 >= 44 ? g_qos_e1 : 44;
    if (!g_qos_map) {
        qos_ui_slot_release(t);
        q = QOS_CLASS_USER_INTERACTIVE;
    } else if (atomic_load_explicit(&t->display_qos, memory_order_relaxed)) {
        qos_ui_slot_release(t);
        q = QOS_CLASS_USER_INTERACTIVE;
    } else if (atomic_load_explicit(&t->media_init_qos, memory_order_relaxed)) {
        qos_ui_slot_release(t);
        qos_class_t pq = prio_qos(t->prio);
        q = (pq == QOS_CLASS_USER_INTERACTIVE) ? QOS_CLASS_USER_INTERACTIVE : QOS_CLASS_USER_INITIATED;
    } else if (g_qos_ui_cap > 0 && t->prio == cap_prio) {
        if (t->ui_slot) {
            q = QOS_CLASS_USER_INTERACTIVE;
        } else {
            int cur = atomic_load_explicit(&g_ui_p44_n, memory_order_relaxed);
            while (cur < g_qos_ui_cap) {
                if (atomic_compare_exchange_weak_explicit(&g_ui_p44_n, &cur, cur + 1, memory_order_relaxed, memory_order_relaxed)) {
                    t->ui_slot = 1;
                    break;
                }
            }
            q = t->ui_slot ? QOS_CLASS_USER_INTERACTIVE : QOS_CLASS_UTILITY;
        }
    } else {
        qos_ui_slot_release(t);
        q = prio_qos(t->prio);
    }
    int rel = prio_qos_rel(t->prio, q);
    if (((uint32_t)q != t->qos || rel != t->qos_rel) && !pthread_set_qos_class_self_np(q, rel)) {
        __atomic_store_n(&t->qos, (uint32_t)q, __ATOMIC_RELAXED);
        __atomic_store_n(&t->qos_rel, rel, __ATOMIC_RELAXED);
    }
}
static const char *thr_name(thr_t *t, char *buf, size_t n);
// Promote a guest thread on the display path (nvnWindowAcquireTexture / nvnQueuePresentTexture, or nvnQueueSubmitCommands with prio <= 45) to USER_INTERACTIVE under DM_QOS_MAP
// so a presentation/render thread above g_qos_e1 (e.g. Ocarina of Time 'Presentation Thread' at priority 45) never drops to lower QoS, while low-priority background submitters (e.g. 'SceneLowPriority' at priority 56) stay off P-cores.
void dm_thread_promote_display_qos_below(int max_prio) {
    if (!g_qos_map) return;
    thr_t *me = thr_self();
    if (!me || atomic_load_explicit(&me->display_qos, memory_order_relaxed)) return;
    int seen = atomic_load_explicit(&me->submit_qos_seen, memory_order_relaxed);
    if (seen == 64 || (max_prio < 63 && seen == max_prio)) return;
    char nb[48]; const char *nm = "?";
    g_lock();
    if (atomic_load_explicit(&me->display_qos, memory_order_relaxed)) { g_unlock(); return; }
    if (me->prio > max_prio) { atomic_store_explicit(&me->submit_qos_seen, max_prio, memory_order_relaxed); g_unlock(); return; }
    nm = thr_name(me, nb, sizeof nb);
    if (nvn_is_generic_job_worker_name(nm)) {
        atomic_store_explicit(&me->submit_qos_seen, 64, memory_order_relaxed);
        g_unlock();
        return;
    }
    atomic_store_explicit(&me->display_qos, 1, memory_order_relaxed);
    uint32_t old = me->qos;
    qos_apply(me);
    uint32_t cur_q = me->qos; int prio = me->prio; uint32_t h = me->handle;
    g_unlock();
    if (cur_q != old) LOG("DM_QOS_MAP: %#x '%s' (priority %d) QoS %#x -> %#x (display path)", h, nm, prio, old, cur_q);
}
// Promote a dedicated OutputStream audio feeder thread (prio <= max_prio) to USER_INTERACTIVE under DM_QOS_MAP,
// skipping generic job-pool worker threads (e.g. 'Wwise Job Worker 0/1/2' in Star Fox) so they cannot starve 2 P-cores.
int dm_thread_promote_audio_qos_below(int max_prio) {
    if (!g_qos_map) return 0;
    thr_t *me = thr_self();
    if (!me) return 0;
    if (atomic_load_explicit(&me->display_qos, memory_order_relaxed)) return 1;
    int seen = atomic_load_explicit(&me->submit_qos_seen, memory_order_relaxed);
    if (seen == 64 || (max_prio < 63 && seen == max_prio)) return 0;
    char nb[48]; const char *nm = "?";
    g_lock();
    if (atomic_load_explicit(&me->display_qos, memory_order_relaxed)) { g_unlock(); return 1; }
    if (me->prio > max_prio) { atomic_store_explicit(&me->submit_qos_seen, max_prio, memory_order_relaxed); g_unlock(); return 0; }
    nm = thr_name(me, nb, sizeof nb);
    if (nvn_is_generic_job_worker_name(nm)) {
        atomic_store_explicit(&me->submit_qos_seen, 64, memory_order_relaxed);
        g_unlock();
        return 0;
    }
    atomic_store_explicit(&me->display_qos, 1, memory_order_relaxed);
    uint32_t old = me->qos;
    qos_apply(me);
    uint32_t cur_q = me->qos; int prio = me->prio; uint32_t h = me->handle;
    g_unlock();
    if (cur_q != old) LOG("DM_QOS_MAP: %#x '%s' (priority %d) QoS %#x -> %#x (audio feeder)", h, nm, prio, old, cur_q);
    return 1;
}
void dm_thread_promote_display_qos(void) { dm_thread_promote_display_qos_below(63); }
static int thr_classify_named_media_qos(const char *nm, int prio) {
    if (!nm || !*nm || nm[0] == '?' || prio > 59 || nvn_is_generic_job_worker_name(nm)) return 0;
    static const char *const k_audio[] = {
        "AudioThread", "AudioOut", "Audio-Decoder", "AudioDecoder",
        "Bink Snd", "SoundThread", "FMOD mixer", "FMOD stream",
        "AkAudio", "CriAtom", "CRI Atom", "SQEX::Sd", "nn.audio", NULL
    };
    for (int i = 0; k_audio[i]; i++) if (strcasestr(nm, k_audio[i])) return prio <= 52 ? 2 : 1;
    static const char *const k_media[] = {
        "Video-Decoder", "VideoDecoder", "BinkAsy", "Bink IO",
        "CriMana", "ManaDecoder", "MovieDecoder", "Sofdec", NULL
    };
    for (int i = 0; k_media[i]; i++) if (strcasestr(nm, k_media[i])) return 1;
    return 0;
}
static void thr_apply_named_media_qos(thr_t *t, const char *nm) {
    if (!g_qos_map || !t) return;
    int kind = thr_classify_named_media_qos(nm, __atomic_load_n(&t->prio, __ATOMIC_RELAXED));
    if (!kind) return;
    g_lock();
    kind = thr_classify_named_media_qos(nm, t->prio);
    if (!kind) { g_unlock(); return; }
    uint32_t old = t->qos;
    if (kind == 2) atomic_store_explicit(&t->display_qos, 1, memory_order_relaxed);
    else atomic_store_explicit(&t->media_init_qos, 1, memory_order_relaxed);
    qos_apply(t);
    uint32_t cur_q = t->qos; int prio = t->prio; uint32_t h = t->handle;
    g_unlock();
    if (cur_q != old) LOG("DM_QOS_MAP: %#x '%s' (priority %d) QoS %#x -> %#x (%s)", h, nm, prio, old, cur_q, kind == 2 ? "audio thread" : "audio/media thread");
}
// A host helper thread (audio notify / silent sink, vsync, movie decode) sets the class it names, on its own thread: it would otherwise run at the default class whoever created it
// (g_helper_qos above). DM_HELPER_QOS=0: only under DM_QOS_MAP, as before
void dm_host_helper_qos(qos_class_t q) { if (g_qos_map || g_helper_qos) pthread_set_qos_class_self_np(q, 0); }
static void thread_exit(thr_t *t);
static void *thread_main(void *p) {
    thr_t *t = p;
    thr_tls_set(t);
    // CreateThread may already have linked t into g_all: readers and SetThreadPriority hold G.
    g_lock();
    qos_apply(t);
    qos_class_t qc = QOS_CLASS_UNSPECIFIED; int rp = 0;
    pthread_get_qos_class_np(pthread_self(), &qc, &rp); __atomic_store_n(&t->qos, (uint32_t)qc, __ATOMIC_RELAXED); __atomic_store_n(&t->qos_rel, rp, __ATOMIC_RELAXED);
    t->mport = pthread_mach_thread_np(pthread_self()); t->host_work = &dm_host_work;
    g_unlock();
    crash_thread_init();
    guest_thread_init(); guest_thread_set_handle(t->handle);
    guest_gate_stack(1);   // the guest runs on its own stack from dm_thread_enter on: this pthread's stack below this frame is where its SVCs run
    dm_gate_set_fast_thr(&t->fast);
    // CloseHandle before StartThread ends the thread here (closed_unstarted): as on Horizon, closing the last handle of a thread that never ran destroys it.
    // Without this the pthread and its 1 MB stack waited for ever, and the object kept a slot of the thread limit (thr_limit_used counts it as not exited)
    g_lock(); while (!t->started && !t->closed) g_cond_wait(&t->cv, NULL);
    int run = t->started; if (run) t->entered = 1; g_unlock();
    pthread_mutex_lock(&g_enter_sync_line_.v.mu);
    pthread_cond_broadcast(&g_enter_sync_line_.v.cv);
    pthread_mutex_unlock(&g_enter_sync_line_.v.mu);
    if (!run) thread_exit(t);   // never reaches guest code; StartThread before the close still runs it
    { char nb[48], hn[64]; const char *nm = thr_name(t, nb, sizeof nb); snprintf(hn, sizeof hn, "%#x %s", t->handle, nm); pthread_setname_np(hn); thr_apply_named_media_qos(t, nm); }   // the guest's name (set before StartThread) for sample / Instruments and media QoS
#if defined(__aarch64__)
    __asm__ volatile("msr fpcr, %0\n\tmsr fpsr, %1" :: "r"((uint64_t)t->init_fpcr), "r"((uint64_t)t->init_fpsr) : "memory");   // the creator's, captured in CreateThread
#endif
    dm_thread_enter(t->entry, t->arg, t->stack_top);   // Does not return: the guest must exit through ExitThread
    die("guest thread entry returned");
}
DM_LINE(_Atomic(thr_t *), g_ys_acq);
#define g_ys_acq (g_ys_acq_line_.g_ys_acq)
// Wait out wakes of t signalled after their waker let G go (sig_pend; wake_signal: a pthread_cond_signal, then the count drops). The wait is that call's length (one pthread_cond_signal) and
// comes only when a thread is freed while another wakes it (no host test reaches it; the threads line counts it): WFET on the count (DM_HOST_SPIN, dm_spin.h) for 20 µs, then sched_yield as before (a waker taken off its core).
// g_sigpend_waits / _ns: the waits and their time, for the threads line (only when there were some)
DM_LINE(struct { _Atomic uint64_t waits; _Atomic uint64_t ns; }, g_sigpend_stats);
#define g_sigpend_waits (g_sigpend_stats_line_.g_sigpend_stats.waits)
#define g_sigpend_ns    (g_sigpend_stats_line_.g_sigpend_stats.ns)
static void thr_sig_wait(thr_t *t) {
    if (!atomic_load_explicit(&t->sig_pend, memory_order_acquire)) return;
    uint64_t t0 = now_ns();
#if defined(__aarch64__)
    if (dm_spin_wfet()) {
        uint64_t dl = dm_cntvct() + dm_cnt_ticks(20000); uint32_t v;
        while ((v = (uint32_t)atomic_load_explicit(&t->sig_pend, memory_order_acquire)) && dm_cntvct() < dl) dm_wfe_once32((_Atomic uint32_t *)(void *)&t->sig_pend, v, dl);
    }
#endif
    while (atomic_load_explicit(&t->sig_pend, memory_order_acquire)) sched_yield();
    atomic_fetch_add_explicit(&g_sigpend_waits, 1, memory_order_relaxed); atomic_fetch_add_explicit(&g_sigpend_ns, now_ns() - t0, memory_order_relaxed);
}
static void thr_free(thr_t *t) {   // Holding G; unlink from the all-threads chain and free
    for (int i = 0; i < t_nwdef; ) if (t_wdef[i] == t) { atomic_fetch_sub_explicit(&t->sig_pend, 1, memory_order_relaxed); t_wdef[i] = t_wdef[--t_nwdef]; } else i++;   // its own list: nothing left to wake
    thr_sig_wait(t);   // another waker's signal after its unlock (it needs no G)
    wait_ov_set(t, NULL);
    barrier_rescue_clear_locked(t);
    prod_hint_drop(t);
    for (thr_t **p = &g_all; *p; p = &(*p)->all) if (*p == t) { *p = t->all; break; }
    barrier_rescue_drop_target_locked(t);
    { thr_t *e = t; atomic_compare_exchange_strong(&g_ys_acq, &e, NULL); }   // the acquire mark (dm_thread_acquire_mark) never outlives its thread: a new thread at this address is a worker
    for (thr_t *u = g_all; u; u = u->all)   // no handoff entry may point at the freed object (note_runnable reads the waker's epoch)
    {
        for (int i = 0; i < u->nhand; ) if (u->hand[i].by == t) { u->hand[i] = u->hand[u->nhand - 1]; __atomic_store_n(&u->nhand, u->nhand - 1, __ATOMIC_RELAXED); } else i++;   // u may be running: dm_thread_service_request reads it without G
        for (int i = 0; i < u->nhpeers; ) if (u->hpeers[i] == t) u->hpeers[i] = u->hpeers[--u->nhpeers]; else i++;
        if (u->start_by == t) u->start_by = NULL;
        if (u->wait_ov_owner == t) wait_ov_set(u, NULL);
    }
    pthread_cond_destroy(&t->cv); pthread_cond_destroy(&t->pcv); if (t->hcv_init) pthread_cond_destroy(&t->hcv); free(t->ysites); free(t->ssites); free(t);
}
static void thr_put(thr_t *t) {   // Holding G; drop a reference taken with t->refs++ (a wait, a pause, a handoff pin): the last holder of a closed, exited thread frees it
    if (!--t->refs && t->closed && t->exited) thr_free(t);
}
static void act_wait(thr_t *t) {   // Holding G, caller holds a reference on t: wait out an in-flight SetThreadActivity pause on t (Horizon's KThread::m_activity_pause_lock)
    if (!t->act_busy) return;
    t->act_waiters++;
    while (t->act_busy) g_cond_wait(&t->pcv, NULL);
    t->act_waiters--;
}
static void wake_sync_waiters(const void *obj);
static void thread_exit(thr_t *t) {
    thr_flush_spin_waste();
    t->exit_ns = now_ns(); t->exit_tick = dm_thread_tick_fn ? dm_thread_tick_fn() : 0;
    // No logging here: the exit happens on the guest thread's own stack (some are only a dozen or so KiB), and a printf with floating point would blow the stack (real-device smoke test: SIGBUS when LibcurlResolver exits, backtrace fprintf → __dtoa). Only the time is recorded, and it is printed later in the state dump
    park_reg(t, 0);         // out of the parked yields' count (DM_YIELD_PARK), on its own thread
    park_progress();        // its exit is progress for a thread that waits for it
    g_lock();
    qos_ui_slot_release(t);
    t->exited = 1;
    wait_ov_set(t, NULL);
    barrier_rescue_clear_locked(t);
    prod_hint_drop(t);
    for (thr_t *u = g_all; u; u = u->all) if (u->wait_ov_owner == t) wait_ov_set(u, NULL);
    barrier_rescue_drop_target_locked(t);
    atomic_store(&t->svc_regs, NULL); t->ctx_ok = 0;   // dead thread's pthread stack is about to be reclaimed
    if (atomic_load(&t->pause_req)) pthread_cond_broadcast(&t->pcv);   // wake an in-flight SetThreadActivity wait at once
    hand_signal(t);         // a handoff it held ends here
    if (atomic_load_explicit(&g_sr_nwait, memory_order_seq_cst) > 0)
        os_sync_wake_by_address_all((void *)&t->hand_epoch, sizeof t->hand_epoch, OS_SYNC_WAKE_BY_ADDRESS_NONE);
    wake_sync_waiters(t);   // Complete synchronization waits on this thread
    dm_gate_set_fast_thr(NULL);
    thr_tls_set(NULL);
    if (t->closed && !t->refs) thr_free(t);
    g_unlock();
    pthread_exit(NULL);
}
void dm_thread_returned(void) { die("guest thread entry function returned (Horizon requires ExitThread)"); }

// IL2CPP's Boehm garbage collector stops the world: SetThreadActivity(handle, paused) on each thread, GetThreadContext3 to read registers for roots, scan the stack, then resume. Both used to be placeholders that reported success:
// threads kept running and the context was empty, so the collector missed pointers held only in registers and freed objects still in use (finalizers releasing native resources with them). They now really stop, as on Horizon:
//   · inside an SVC (the gate frame holds every register): stopped at once, context = the gate frame; if still paused when the SVC returns, the thread waits at the exit for the resume;
//   · running guest code: send SIGUSR2; the handler saves the ucontext and waits there for the resume (guest code holds no host locks, so the handler may take G);
//   · inside host code (HLE functions etc.): the handler does not stop it; the requester resends every 100 µs until the thread is back in guest code or enters an SVC.
//   · `paused` acknowledges the current request only: the resume clears it, and whoever waits for the resume (the signal handler, the SVC exit) sets it again on every wakeup, because a new pause can arrive before that thread has retaken G.
//     A thread stopped inside an SVC leaves by the lock-free exit once resumed; with the flag left set, the next pause returned at once while the thread ran guest code, with an empty context
//     (Aokana: FMOD's stream thread decoded while IL2CPP's liveness pass had set bit 0 of the class words of the objects it used, and jumped through one).
module_t *module_of(const void *p);
static void on_pause_sig(int sig, siginfo_t *si, void *uc_) {
    (void)sig; (void)si;
    thr_t *t = t_cur_thr;
    if (!t) t = pthread_getspecific(g_keythr);
    if (!t || !atomic_load(&t->pause_req) || atomic_load(&t->svc_regs)) return;
    ucontext_t *uc = uc_; const struct __darwin_arm_thread_state64 *ss = &uc->uc_mcontext->__ss;
    if (!module_of((void *)__darwin_arm_thread_state64_get_pc(*ss))) return;   // in host code: do not stop; the requester resends
    g_lock();
    if (t->pause_req) {
        for (int i = 0; i < 29; i++) t->ctx_x[i] = ss->__x[i];
        // x18 is the Apple platform register: the rewriter keeps the guest's x18 in its thread slot (patch_nso.py K18), and compiled game code may hold an object pointer there,
        // which a collector scanning this context (IL2CPP's, through GetThreadContext3) would otherwise not see. The rewriter's x18 sequences also park two registers up to 24 bytes
        // below sp for a few instructions, so the reported sp is 32 bytes lower: the collector scans the stack upward from it, and a few extra words cost a conservative scan nothing
        t->ctx_x[18] = (uint64_t)(uintptr_t)pthread_getspecific(g_key18);
        t->ctx_fp = __darwin_arm_thread_state64_get_fp(*ss); t->ctx_lr = __darwin_arm_thread_state64_get_lr(*ss);
        t->ctx_sp = __darwin_arm_thread_state64_get_sp(*ss) - 32; t->ctx_pc = __darwin_arm_thread_state64_get_pc(*ss); t->ctx_pstate = ss->__cpsr;
        memcpy(t->ctx_v, uc->uc_mcontext->__ns.__v, sizeof t->ctx_v); t->ctx_fpcr = uc->uc_mcontext->__ns.__fpcr; t->ctx_fpsr = uc->uc_mcontext->__ns.__fpsr;
        t->ctx_ok = 1;
        while (t->pause_req) { t->paused = 1; pthread_cond_broadcast(&t->pcv); g_cond_wait(&t->pcv, NULL); }
        t->paused = 0; t->ctx_ok = 0;
    }
    g_unlock();
}
// called by the gate on SVC entry / exit (gate_dispatch in hle.c)
void thr_svc_enter(uint64_t *regs, uint64_t pc) {
    thr_t *t = thr_self(); if (!t) return;
    t->nsvc_any++;
    t->svc_pc = pc; t->svc_x18 = (uint64_t)(uintptr_t)pthread_getspecific(g_key18);
    atomic_store_explicit(&t->svc_regs, regs, memory_order_release);
    atomic_fetch_or(&t->svc_state, 1);
    if (atomic_load_explicit(&t->qos_pending, memory_order_relaxed) && atomic_exchange(&t->qos_pending, 0)) {
        g_lock(); qos_apply(t);
        if (!atomic_load_explicit(&t->qos_pending, memory_order_relaxed))
            atomic_fetch_and_explicit(&t->fast.slow, ~FAST_SLOW_QOS, memory_order_release);
        g_unlock();
    }
    if (atomic_load_explicit(&t->pause_req, memory_order_acquire)) { g_lock(); if (t->pause_req && !t->paused) { t->paused = 1; pthread_cond_broadcast(&t->pcv); } g_unlock(); }
}
void thr_svc_leave(void) {
    thr_t *t = thr_self(); if (!t) return;
    int in = 1; if (atomic_compare_exchange_strong(&t->svc_state, &in, 0)) { atomic_store_explicit(&t->svc_regs, NULL, memory_order_relaxed); return; }   // no pause requested: G is not needed (every other thread's SVC takes it)
    g_lock();
    while (t->pause_req) { t->paused = 1; pthread_cond_broadcast(&t->pcv); g_cond_wait(&t->pcv, NULL); }
    t->paused = 0; atomic_fetch_and(&t->svc_state, ~1); atomic_store_explicit(&t->svc_regs, NULL, memory_order_relaxed);
    g_unlock();
}
static void pause_install(void) {
    struct sigaction sa = {.sa_sigaction = on_pause_sig, .sa_flags = SA_SIGINFO | SA_ONSTACK | SA_RESTART};
    sigemptyset(&sa.sa_mask);
    sigaction(SIGUSR2, &sa, NULL);
}
// Horizon svc::ThreadContext (arm64, 0x320 bytes)
typedef struct { uint64_t r[29], fp, lr, sp, pc; uint32_t pstate, pad; __uint128_t v[32]; uint32_t fpcr, fpsr; uint64_t tpidr; } hz_ctx_t;
_Static_assert(sizeof(hz_ctx_t) == 0x320, "ThreadContext");
static void ctx_fill(const thr_t *t, hz_ctx_t *o) {   // holding G, t is stopped
    memset(o, 0, sizeof *o);
    const uint64_t *r = atomic_load_explicit(&t->svc_regs, memory_order_acquire);
    if (r) {   // gate frame: x0..x30 at +0, q0..q31 at +256, nzcv / fpsr / fpcr at +768 / +776 / +784, the gate block's sp at +792 (the guest's sp before the gate block's push less 16)
        for (int i = 0; i < 29; i++) o->r[i] = r[i];
        o->r[18] = t->svc_x18;   // the gate frame's x18 is the host's (see on_pause_sig)
        o->fp = r[29]; o->lr = r[30]; o->sp = r[99]; o->pc = dm_gate_orig_for_ret(t->svc_pc); o->pstate = (uint32_t)r[96];
        memcpy(o->v, r + 32, sizeof o->v); o->fpsr = (uint32_t)r[97]; o->fpcr = (uint32_t)r[98];
    } else if (t->ctx_ok) {
        memcpy(o->r, t->ctx_x, sizeof o->r); o->fp = t->ctx_fp; o->lr = t->ctx_lr; o->sp = t->ctx_sp; o->pc = t->ctx_pc; o->pstate = t->ctx_pstate;
        memcpy(o->v, t->ctx_v, sizeof o->v); o->fpcr = t->ctx_fpcr; o->fpsr = t->ctx_fpsr;
    }
}

// DM_HITCH_DUMP=<ms>[:<s>] (diagnostic): when no frame has been presented for <ms>, from <s> seconds after the start on, log every guest thread once per stall: priority, core and
// mask, what it waits on, its last SVC and call site, and where it is (pc, lr and the frame-pointer chain: up to 8 guest frames, the host frames above them; x0-x2 and x19-x25
// when it runs guest code), read with the thread suspended for a moment. At most 24 stalls per run. It found Breath of the Wild's job queue poll (patch_nso.py "Spin waits")
typedef union { _Atomic uint64_t val; char pad_[128]; } dm_present_ns_line_t;
_Static_assert(sizeof(dm_present_ns_line_t) == 128 && offsetof(dm_present_ns_line_t, val) == 0,
               "dm_present_ns must occupy a full 128-byte cache line");
__attribute__((aligned(128), used)) dm_present_ns_line_t dm_present_ns_slot_ __asm__("_dm_present_ns") = {0};
#define dm_present_ns (dm_present_ns_slot_.val)   // nvn_mtl.m present_enqueue (every graphics API): when the last present was made (host monotonic ns)
typedef struct {   // what one dump line needs, copied under G so that a thread that exits meanwhile is not read
    uint32_t handle, svc; int prio, core, rs, sleeping, host_work, wkind;
    uint64_t mask, waddr, wkey, lr;
    char name[48];
    int have, npc, guest;   // have: the registers were read; guest: pc is in a guest module
    uint64_t x[10], pc[24];   // x0-x2, x19-x25; the pc, the lr and the frame-pointer chain
} hitch_t;
// Holding G (thr_free and the exit flag need it, so no thread in the list is freed or leaves meanwhile). Between the suspend and the resume only mach calls and memory reads
// run: no malloc, no stdio, no dladdr (the suspended thread may hold their locks). The symbols are looked up after every thread runs again
static void hitch_grab(thr_t *t, hitch_t *h) {
    memset(h, 0, sizeof *h);
    h->handle = t->handle; h->svc = t->last_svc; h->prio = t->prio; h->core = t->core; h->mask = t->mask; h->wkind = t->wkind & 7; h->waddr = t->waddr; h->wkey = t->wkey;
    h->lr = t->last_lr; h->sleeping = t->sleeping; h->host_work = t->host_work && *t->host_work; h->rs = -1;
    char nb[48]; snprintf(h->name, sizeof h->name, "%s", thr_name(t, nb, sizeof nb));
    if (!t->mport) return;
    thread_basic_info_data_t bi; mach_msg_type_number_t c = THREAD_BASIC_INFO_COUNT;
    if (thread_info(t->mport, THREAD_BASIC_INFO, (thread_info_t)&bi, &c) == KERN_SUCCESS) h->rs = bi.run_state;
    if (thread_suspend(t->mport) != KERN_SUCCESS) return;
    arm_thread_state64_t st; c = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(t->mport, ARM_THREAD_STATE64, (thread_state_t)&st, &c) == KERN_SUCCESS) {
        uint64_t pc = __darwin_arm_thread_state64_get_pc(st), fp = __darwin_arm_thread_state64_get_fp(st);
        h->have = 1; h->guest = module_of((void *)pc) != NULL;
        h->x[0] = st.__x[0]; h->x[1] = st.__x[1]; h->x[2] = st.__x[2]; for (int i = 19; i <= 25; i++) h->x[3 + i - 19] = st.__x[i];
        h->pc[h->npc++] = pc; h->pc[h->npc++] = __darwin_arm_thread_state64_get_lr(st);
        while (h->npc < 24) {
            uint64_t fr[2]; vm_size_t got = 0; if (!fp || vm_read_overwrite(mach_task_self(), fp, 16, (vm_address_t)fr, &got) || got != 16) break;
            h->pc[h->npc++] = fr[1]; fp = fr[0];
        }
    }
    thread_resume(t->mport);
}
static inline size_t sn_adv(size_t pos, size_t cap, int w) {
    if (!cap) return 0;
    if (pos >= cap - 1) return cap - 1;
    if (w <= 0) return pos;
    size_t rem = cap - 1 - pos;
    return pos + ((size_t)w < rem ? (size_t)w : rem);
}
static void hitch_log(const hitch_t *h) {
    static const char *kinds[] = {"run", "mutex", "condvar", "address", "sync"};
    char w[900]; size_t q = 0, n = sizeof w; w[0] = 0;
    if (h->have) {
        if (h->guest) { q = sn_adv(q, n, snprintf(w + q, n - q, " [x0=%#llx x1=%#llx x2=%#llx", (unsigned long long)h->x[0], (unsigned long long)h->x[1], (unsigned long long)h->x[2]));
            for (int i = 0; i < 7; i++) q = sn_adv(q, n, snprintf(w + q, n - q, " x%d=%#llx", 19 + i, (unsigned long long)h->x[3 + i]));
            q = sn_adv(q, n, snprintf(w + q, n - q, "]")); }
        for (int k = 0, g = 0; k < h->npc && g < 8 && q < n - 80; k++) {
            uint64_t a = h->pc[k]; module_t *m = module_of((void *)a); Dl_info di;
            if (m) { q = sn_adv(q, n, snprintf(w + q, n - q, " %s+%#llx", m->name, (unsigned long long)(a - (uint64_t)m->base))); g++; }
            else if (k > 5) continue;
            else if (dladdr((void *)(k && a ? a - 1 : a), &di) && di.dli_sname) q = sn_adv(q, n, snprintf(w + q, n - q, " %s", di.dli_sname));   // pc[1..] are return addresses: a - 1 keeps a noreturn call's frame in its caller
            else q = sn_adv(q, n, snprintf(w + q, n - q, " %#llx", (unsigned long long)a));
        }
    }
    module_t *m = module_of((void *)h->lr);
    LOG("  %#x '%s' prio %d core %d mask %#llx %s %#llx/%#llx%s%s state %d svc %#x lr=%s+%#llx at:%s", h->handle, h->name, h->prio, h->core, (unsigned long long)h->mask,
        kinds[h->wkind], (unsigned long long)h->waddr, (unsigned long long)h->wkey, h->sleeping ? " sleeping" : "", h->host_work ? " host-work" : "", h->rs, h->svc, m ? m->name : "?",
        (unsigned long long)(m ? h->lr - (uint64_t)m->base : h->lr), w);
}
static void *hitch_main(void *arg) {
    pthread_setname_np("dm hitch dump");
    const char *e = arg; uint64_t lim = (uint64_t)atoi(e) * 1000000ull, seen = 0, skip = 0; int n = 0;
    if (strchr(e, ':')) skip = (uint64_t)atoi(strchr(e, ':') + 1) * 1000000000ull;
    extern uint64_t g_t0_ns;
    static hitch_t hs[256];
    // 24 dumps, then one stall in 10 up to 120 dumps in all: all 24 went in the first 100 s of a 9-minute run (Ocarina of Time's all-data run), and the later area loads had none
    uint64_t stalls = 0;
    while (n < 120) {
        { struct timespec ts = {0, 2000000}; nanosleep(&ts, 0); }
        uint64_t p = atomic_load(&dm_present_ns), now = now_ns();
        if (!p || p == seen || now - p < lim || now - g_t0_ns < skip) continue;
        seen = p; stalls++;
        if (n >= 24 && stalls % 10) continue;
        n++;
        LOG("hitch dump %d: no present for %.1f ms", n, (now - p) / 1e6);
        int nt = 0;
        g_lock(); for (thr_t *t = g_all; t && nt < 256; t = t->all) if (t->started && !t->exited) hitch_grab(t, &hs[nt++]); g_unlock();
        for (int k = 0; k < nt; k++) hitch_log(&hs[k]);
    }
    return NULL;
}
static void hitch_init(void) {
    const char *e = getenv("DM_HITCH_DUMP"); if (!e || atoi(e) <= 0) return;
    pthread_t th; pthread_create(&th, NULL, hitch_main, (void *)e); pthread_detach(th);
    LOG("DM_HITCH_DUMP=%s: the guest threads are logged when no frame is presented for that many ms", e);
}
static void yield_spin_init(void);
// Register the main thread and return its handle (passed to nnosInitialize as the main thread handle)
uint32_t svc_thread_main_init(void) {
    pthread_key_create(&g_keythr, NULL);
    qos_map_init();
    yield_spin_init();
    { const char *e = getenv("DM_PREEMPT"); g_core_preempt = e ? atoi(e) != 0 : DM_GAME_CORE_PREEMPT; }
    if (g_core_preempt) atomic_fetch_or_explicit(&dm_fast_svc_slow, DM_FAST_SVC_SLOW_PREEMPT, memory_order_release);
    else atomic_fetch_and_explicit(&dm_fast_svc_slow, ~DM_FAST_SVC_SLOW_PREEMPT, memory_order_release);
    { const char *e = getenv("DM_WAKE_UNLOCKED"); if (e) g_wake_unlocked = atoi(e) != 0; }
    { const char *e = getenv("DM_FS_HAND_PEEK"); if (e) g_fs_peek = atoi(e) != 0; }
    { const char *e = getenv("DM_WAIT_TRIM"); if (e) g_wait_trim = atoi(e) != 0; }
    pause_install();
    hitch_init();
    thr_t *t = thr_alloc();
    if (!t) die("main thread alloc");
    pthread_cond_init(&t->cv, NULL); pthread_cond_init(&t->pcv, NULL);
    // Its affinity is its ideal core alone, as Horizon creates every thread (Mesosphere KThread::Initialize); it was 7, which a same-core handoff now takes for a thread that can run elsewhere (dm_yield_to_core_peers)
    t->started = t->entered = 1; t->prio = 44; t->core = 0; t->fast_core = 0; t->mask = 1; t->pt = pthread_self(); t->mport = pthread_mach_thread_np(t->pt); t->host_work = &dm_host_work;
    // Always keep 0x1001 main thread at USER_INTERACTIVE under DM_QOS_MAP (even with e1=43): protects boot/load and split-render titles where another thread acquires/presents.
    atomic_store_explicit(&t->display_qos, 1, memory_order_relaxed);
    // The iOS boot pthread inherits default QoS. Apply the guest policy before
    // publishing the main thread, just as workers do before running guest code.
    qos_apply(t);
    qos_class_t qc = QOS_CLASS_UNSPECIFIED; int rp = 0;
    pthread_get_qos_class_np(pthread_self(), &qc, &rp); __atomic_store_n(&t->qos, (uint32_t)qc, __ATOMIC_RELAXED); __atomic_store_n(&t->qos_rel, rp, __ATOMIC_RELAXED);
    g_lock(); t->handle = h_new(O_THREAD, t); t->id = g_next_id++; t->all = g_all; g_all = t; g_unlock();
    thr_tls_set(t);
    guest_thread_set_handle(t->handle);   // main.c ran guest_thread_init before this, and no guest code has run yet
    dm_gate_set_fast_thr(&t->fast);
    pthread_setname_np("0x1001 main thread");
    LOG("main guest thread QoS %#x (priority %d)", t->qos, t->prio);
    return t->handle;
}

// The guest main thread's yields: count and host time (thr_yield). Written only by the main thread; read without a lock by the diagnostic line, which runs on the thread that
// presents (hle_nvn.c tsummary, from nvnQueuePresentTexture), not necessarily the main thread: relaxed atomics, one writer. On a line of their own: the main thread writes them on
// every yield (up to about 26,000 a frame in Ocarina of Time), and they shared a line with g_core_preempt, which every guest thread reads after every thread SVC, and the head of g_h
DM_LINE(struct { _Atomic uint64_t n; _Atomic uint64_t ns; }, g_main_yield);
#define g_main_yield (g_main_yield_line_.g_main_yield)
static inline void main_yield_add(_Atomic uint64_t *p, uint64_t d) { atomic_store_explicit(p, atomic_load_explicit(p, memory_order_relaxed) + d, memory_order_relaxed); }   // one writer
void dm_main_yield_stats(uint64_t *n, uint64_t *ns) { *n = atomic_load_explicit(&g_main_yield.n, memory_order_relaxed); *ns = atomic_load_explicit(&g_main_yield.ns, memory_order_relaxed); }
uint32_t dm_guest_work_qos(unsigned *count) {
    uint32_t qos = QOS_CLASS_UNSPECIFIED; unsigned n = 0;
    g_lock();
    for (thr_t *t = g_all; t; t = t->all) {
        if (t->handle == 0x1001) continue;
        if (!n) qos = t->qos; else if (qos != t->qos) qos = UINT32_MAX;
        n++;
    }
    g_unlock();
    if (count) *count = n;
    return qos;
}
void dm_guest_work_qos_counts(unsigned *ui, unsigned *in, unsigned *ut, unsigned *other) {
    unsigned c_ui = 0, c_in = 0, c_ut = 0, c_oth = 0;
    g_lock();
    for (thr_t *t = g_all; t; t = t->all) {
        if (t->handle == 0x1001) continue;
        if (t->qos == (uint32_t)QOS_CLASS_USER_INTERACTIVE) c_ui++;
        else if (t->qos == (uint32_t)QOS_CLASS_USER_INITIATED) c_in++;
        else if (t->qos == (uint32_t)QOS_CLASS_UTILITY) c_ut++;
        else c_oth++;
    }
    g_unlock();
    if (ui) *ui = c_ui;
    if (in) *in = c_in;
    if (ut) *ut = c_ut;
    if (other) *other = c_oth;
}

// ---------- Synchronization objects ----------
// Resolve and retain the whole list before checking readiness. A handle close
// cannot destroy an object or redirect an existing wait to a reused slot.
static int sync_open(uint32_t h, sync_ref_t *ref) {   // holding G; no pseudo-handles
    unsigned i = h - 0x1000;
    if (i == 0 || i >= MAX_H) return 0;
    if (g_h[i].type == O_THREAD) ((thr_t *)g_h[i].obj)->refs++;
    else if (g_h[i].type == O_EVENT_R) ((event_t *)g_h[i].obj)->refs++;
    else return 0;
    *ref = (sync_ref_t){g_h[i].obj, g_h[i].type};
    return 1;
}
static void sync_close(sync_ref_t ref) {   // holding G
    if (ref.type == O_THREAD) thr_put(ref.obj);
    else {
        event_t *e = ref.obj;
        if (!--e->refs) free(e);
    }
}
static int sync_signaled(sync_ref_t ref) {   // holding G
    return ref.type == O_THREAD ? ((thr_t *)ref.obj)->exited : ((event_t *)ref.obj)->signaled;
}
// Complete each registered wait under G: a clear before the waiter resumes
// must not erase the notification that already made it runnable.
static void wake_sync_waiters(const void *obj) {
    wbkt_sync_locked();
    for (thr_t *w = g_wsync; w; ) { thr_t *n = w->bnext;
        if (w->wkind == 4)
            for (int i = 0; i < w->wn; i++) if (w->wobjs[i].obj == obj) {
                w->widx = i; wake(w, 0); break;
            }
        w = n; }
}

// Handle thread / synchronization SVCs; returns 1 = handled
static const char *thr_name(thr_t *t, char *nb, size_t n) {   // SDK ThreadType+0x1a0 = name pointer
    if (!t->arg) return t->handle == 0x1001 ? "main thread" : "?";
    uint64_t np = 0; vm_size_t got = 0;
    if (vm_read_overwrite(mach_task_self(), t->arg + 0x1a0, 8, (vm_address_t)&np, &got) || !np ||
        vm_read_overwrite(mach_task_self(), np, n - 1, (vm_address_t)nb, &got)) return "?";
    nb[got] = 0; return nb;
}
// All live guest threads (used by the sampler DM_SAMPLE=ms:*): fill the pthreads into out, return the count
int thr_list(pthread_t *out, int max) {
    int n = 0;
    g_lock();
    for (thr_t *t = g_all; t && n < max; t = t->all) if (!t->exited && t->started) out[n++] = t->pt;
    g_unlock();
    return n;
}
// Soak readings (DM_SOAK): handle table usage, live guest threads, total thread objects (including exited but not yet freed)
void thr_counts(int *handles, int *live, int *objs) {
    int nh = 0, nl = 0, no = 0;
    g_lock();
    for (int i = 1; i < MAX_H; i++) nh += g_h[i].type != O_FREE;
    for (thr_t *t = g_all; t; t = t->all) { no++; nl += t->started && !t->exited; }
    g_unlock();
    *handles = nh; *live = nl; *objs = no;
}
// The game's threads that hold a slot of the process's thread resource limit, as Horizon counts them: created (started or not) and not yet exited (GetInfo FreeThreadCount, hle_svc.c).
// Guest threads the host spawns for itself are not the game's
int thr_limit_used(void) {
    int n = 0;
    g_lock();
    for (thr_t *t = g_all; t; t = t->all) n += !t->exited && !t->host_owned;
    g_unlock();
    return n;
}
// Get the guest thread name by pthread (used by per-thread CPU sampling DM_THRCPU, memstat.m): returns 0 if not a guest thread
int thr_name_of(pthread_t pt, char *out, size_t n) {
    int ok = 0; char nb[64];
    g_lock();
    for (thr_t *t = g_all; t; t = t->all) if (t->pt == pt && !t->exited) { snprintf(out, n, "%#x %s", t->handle, thr_name(t, nb, sizeof nb)); ok = 1; break; }
    g_unlock();
    return ok;
}
uint32_t thr_cur_handle(void) { thr_t *t = t_cur_thr; if (!t) t = pthread_getspecific(g_keythr); return t ? t->handle : 0; }   // Only reads TLS/TSD, usable in a signal handler
int thr_cur_prio(void) { thr_t *t = t_cur_thr; if (!t) t = pthread_getspecific(g_keythr); return t ? __atomic_load_n(&t->prio, __ATOMIC_RELAXED) : -1; }   // Only reads TLS/TSD, lock-free
// Find a live guest thread by thread name (used by the sampler); returns 0 if not found
int thr_find_by_name(const char *name, pthread_t *out) {
    char nb[32]; int ok = 0;
    g_lock();
    for (thr_t *t = g_all; t; t = t->all) if (!t->exited && !strcmp(thr_name(t, nb, sizeof nb), name)) { *out = t->pt; ok = 1; break; }
    g_unlock();
    return ok;
}
// State dump (called from crash.c on watchdog / crash; read-only, takes no lock): what each guest thread is waiting on and where its most recent SVC was issued from
// During a state dump, take the backtrace of other guest threads: suspend → read registers → walk the frame pointer chain (both guest code and gate blocks keep the x29 chain) → resume; only main / sdk frames are printed
static void thr_bt(thr_t *t) {
    if (!t->mport || t->exited || t->mport == mach_thread_self()) return;
    if (thread_suspend(t->mport) != KERN_SUCCESS) return;
    arm_thread_state64_t st; mach_msg_type_number_t n = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(t->mport, ARM_THREAD_STATE64, (thread_state_t)&st, &n) == KERN_SUCCESS) {
        // Threads not waiting in a system call (running guest code, possibly spinning on a condition): print the callee-saved registers x19–x28, plus 128 bytes of the memory pointed to by each of x19 / x20.
        // A thread spinning on a condition is told apart by its callee-saved registers (often the object it waits on) and the memory they point to
        if (t->wkind == 0) { char rl[400]; size_t q = sn_adv(0, sizeof rl, snprintf(rl, sizeof rl, "[dm]   %#x registers pc=", t->handle)); uint64_t pc = __darwin_arm_thread_state64_get_pc(st); module_t *pm = module_of((void *)pc);
            q = sn_adv(q, sizeof rl, pm ? snprintf(rl + q, sizeof rl - q, "%s+%#llx", pm->name, pc - (uint64_t)pm->base) : snprintf(rl + q, sizeof rl - q, "%#llx", pc));
            for (int i = 19; i <= 28; i++) q = sn_adv(q, sizeof rl, snprintf(rl + q, sizeof rl - q, " x%d=%#llx", i, st.__x[i]));
            fprintf(stderr, "%s\n", rl);
            for (int i = 19; i <= 20; i++) { uint8_t raw[128]; vm_size_t g = 0; uint64_t a = st.__x[i];
                if (a < 0x100000000ull || vm_read_overwrite(mach_task_self(), a, sizeof raw, (vm_address_t)raw, &g) || g != sizeof raw) continue;
                char hx[420]; size_t h = 0; for (int k = 0; k < 128; k += 4) { uint32_t v; memcpy(&v, raw + k, 4); h = sn_adv(h, sizeof hx, snprintf(hx + h, sizeof hx - h, "%08x ", v)); }
                uint64_t vt; memcpy(&vt, raw, 8); module_t *vm_ = module_of((void *)vt); char vs[64] = ""; if (vm_) snprintf(vs, sizeof vs, " (first 8 bytes = %s+%#llx)", vm_->name, vt - (uint64_t)vm_->base);
                fprintf(stderr, "[dm]   %#x x%d → 128 bytes from %#llx%s: %s\n", t->handle, i, a, vs, hx); } }
        uint64_t fp = __darwin_arm_thread_state64_get_fp(st), lr = __darwin_arm_thread_state64_get_lr(st);
        // Threads running guest code: print the 1 KiB above the stack top as is (the registers saved by the outer frames are in there, so the wait object and resource address can be recovered afterwards)
        if (t->wkind == 0 && module_of((void *)__darwin_arm_thread_state64_get_pc(st))) { uint64_t sp = __darwin_arm_thread_state64_get_sp(st), stk[128]; vm_size_t g = 0;   // Printed only if pc is inside a guest module: a thread in sleep / yield has its pc in a system library, and the stack is not worth looking at
            if (sp > 0x100000000ull && !vm_read_overwrite(mach_task_self(), sp, sizeof stk, (vm_address_t)stk, &g) && g == sizeof stk)
                for (int r = 0; r < 128; r += 8) fprintf(stderr, "[dm]   %#x stack sp+%#05x: %016llx %016llx %016llx %016llx %016llx %016llx %016llx %016llx\n", t->handle, r * 8,
                        stk[r], stk[r + 1], stk[r + 2], stk[r + 3], stk[r + 4], stk[r + 5], stk[r + 6], stk[r + 7]); }
        char line[1024]; size_t p = sn_adv(0, sizeof line, snprintf(line, sizeof line, "[dm]   %#x backtrace:", t->handle)); int nf = 0;
        for (int k = 0; k < 64 && fp && nf < 20 && p < sizeof line - 40; k++) {
            module_t *m = module_of((void *)lr);
            if (m) { p = sn_adv(p, sizeof line, snprintf(line + p, sizeof line - p, " %s+%#llx", m->name, lr - (uint64_t)m->base)); nf++; }
            uint64_t fr[2]; vm_size_t g2 = 0;
            if (vm_read_overwrite(mach_task_self(), fp, 16, (vm_address_t)fr, &g2) || g2 != 16 || fr[0] <= fp) break;
            fp = fr[0]; lr = fr[1];
        }
        fprintf(stderr, "%s\n", line);
    }
    thread_resume(t->mport);
}
void svc_thread_dump(void) {
    static const char *kinds[] = {"running/not waiting", "mutex", "condvar", "address", "sync object"};
    int nh = 0; for (int i = 1; i < MAX_H; i++) nh += g_h[i].type != O_FREE;
    fprintf(stderr, "[dm] handle table use %d / %d, threads created so far %llu\n", nh, MAX_H, g_next_id - 0x51);
    fprintf(stderr, "[dm] same-core handoffs %llu, total %.1f ms\n", (unsigned long long)g_preempt_n, g_preempt_ns / 1e6);
    for (thr_t *t = g_all; t; t = t->all) {
        module_t *m = module_of((void *)t->last_lr);
        // Thread name: SDK ThreadType+0x1a0 is the name pointer (ThreadManager::SetInitialThreadNameUnsafe 0x34a2a4); x2 of CreateThread = ThreadType*
        char nb[32]; const char *nm = thr_name(t, nb, sizeof nb);
        double cpu = -1;
        if (t->mport && !t->exited) { thread_basic_info_data_t bi; mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT;
            if (thread_info(t->mport, THREAD_BASIC_INFO, (thread_info_t)&bi, &n) == KERN_SUCCESS)
                cpu = bi.user_time.seconds + bi.user_time.microseconds / 1e6 + bi.system_time.seconds + bi.system_time.microseconds / 1e6; }
        char own[96] = ""; if (t->wkind == 1 && t->waddr) { uint32_t w = 0; vm_size_t g2 = 0;   // 0x40000000 | Lock wait: lock word = owner handle | 0x40000000
            if (!vm_read_overwrite(mach_task_self(), t->waddr, 4, (vm_address_t)&w, &g2)) snprintf(own, sizeof own, " owner %#x", w & ~WAITERS_BIT); }
        if (t->wkind == 2 && t->waddr) { uint32_t w = 0, k = 0; vm_size_t g2 = 0;              // Condition wait: current values of the associated lock word and the condition key (the deadlock dump lacked this item)
            vm_read_overwrite(mach_task_self(), t->waddr, 4, (vm_address_t)&w, &g2); vm_read_overwrite(mach_task_self(), t->wkey, 4, (vm_address_t)&k, &g2);
            snprintf(own, sizeof own, " lock word %#x condvar key %#llx=%#x wait #%llu", w, t->wkey, k, (unsigned long long)t->wseq); }   // wait #: the order the waiters arrived in, which SignalProcessWideKey wakes them in at equal priority
        uint8_t raw[64]; vm_size_t g3 = 0;                                                   // Raw 64 bytes of the object being waited on (the structure holding the read-write lock / condition variable): to see the counts and the owner
        int have_raw = (t->wkind == 1 || t->wkind == 2 || t->wkind == 3) && t->waddr && !vm_read_overwrite(mach_task_self(), t->waddr & ~0xfull, 64, (vm_address_t)raw, &g3) && g3 == 64;
        char life[96]; uint64_t nowns = now_ns();
        if (t->exited) snprintf(life, sizeof life, " created at tick %u, exited at tick %u (%.1f s ago)", t->born_tick, t->exit_tick, (nowns - t->exit_ns) / 1e9); else if (!t->born_ns) snprintf(life, sizeof life, " present since process start"); else snprintf(life, sizeof life, " created at tick %u (%.1f s ago)", t->born_tick, (nowns - t->born_ns) / 1e9);
        fprintf(stderr, "[dm] thread %#x '%s' priority %d core %d mask %#llx CPU %.2fs svc %llu %s%s%s waits:%s addr=%#llx%s last svc %#x lr=%s+%#llx\n", t->handle, nm, t->prio, t->core, (unsigned long long)t->mask,
                cpu, t->nsvc, t->exited ? "exited" : "", t->started ? "" : "not started", life, kinds[t->wkind & 7], t->waddr, own, t->last_svc,
                m ? m->name : "?", m ? t->last_lr - (uint64_t)m->base : t->last_lr);
        if (have_raw) { char hx[200]; int q = 0; for (int i = 0; i < 64; i += 4) q += snprintf(hx + q, sizeof hx - q, "%08x ", *(uint32_t *)(raw + i));
                        fprintf(stderr, "[dm]   %#x waited-for object, 64 bytes from %#llx: %s\n", t->handle, t->waddr & ~0xfull, hx); }
        // A thread in an SVC: the guest code that called it, from its stack. Engines built without frame pointers (Batman: Arkham Knight's Unreal Engine 3) leave the frame-pointer backtrace
        // at the SVC wrapper, so the words of its stack that point into a module are listed, nearest first, with x19-x28. The gate block's sp (regs[99]) holds the x29 / x30 the block
        // pushed (x30 = the return address into the wrapper's caller, which the backtrace skips: the wrappers are leaf functions), the guest stack at the SVC follows at +16.
        // Read page by page up to the first unreadable one: a thread waiting near its stack top (a shallow worker) has PROT_NONE stack region above it, and one read would fail whole
        uint64_t *sr = atomic_load(&t->svc_regs);
        if (sr && t->wkind) { uint64_t stk[160]; size_t got = 0; vm_address_t sa = (vm_address_t)sr[99];
            while (got < sizeof stk) { vm_size_t n = sizeof stk - got, g4 = 0, room = vm_page_size - ((sa + got) & (vm_page_size - 1)); if (n > room) n = room;
                if (vm_read_overwrite(mach_task_self(), sa + got, n, (vm_address_t)((uint8_t *)stk + got), &g4) || g4 != n) break;
                got += n; }
            if (got >= 16 && atomic_load(&t->svc_regs) == sr) {   // still in that SVC: the words are its stack, not a later frame's
                char sl[1100]; size_t q = sn_adv(0, sizeof sl, snprintf(sl, sizeof sl, "[dm]   %#x guest stack:", t->handle)); int nfr = 0;
                for (int i = 0; i < (int)(got / 8) && nfr < 16 && q < sizeof sl - 40; i++) { module_t *m2 = module_of((void *)stk[i]);
                    if (m2 && stk[i] - (uint64_t)m2->base < m2->text_end) { q = sn_adv(q, sizeof sl, snprintf(sl + q, sizeof sl - q, " [%d]%s+%#llx", i * 8, m2->name, stk[i] - (uint64_t)m2->base)); nfr++; } }
                q = sn_adv(q, sizeof sl, snprintf(sl + q, sizeof sl - q, " | x19=%#llx x20=%#llx x21=%#llx x22=%#llx x23=%#llx x24=%#llx x25=%#llx x26=%#llx x27=%#llx x28=%#llx", sr[19], sr[20], sr[21], sr[22], sr[23], sr[24], sr[25], sr[26], sr[27], sr[28]));
                fprintf(stderr, "%s\n", sl); } }
        thr_bt(t);
    }
    // Threads created by the host itself (graphics present, audio, movie decoding, etc.): not in the guest thread table, enumerated as mach threads, the first 12 frames symbolized with dladdr
    thread_act_array_t ths; mach_msg_type_number_t nth = 0;
    if (task_threads(mach_task_self(), &ths, &nth) == KERN_SUCCESS) {
        for (mach_msg_type_number_t i = 0; i < nth; i++) {
            int guest = 0; for (thr_t *t = g_all; t; t = t->all) if (t->mport == ths[i]) { guest = 1; break; }
            // The frames are read while the thread is suspended and named once it runs again: dladdr takes dyld's lock, which the suspended thread may hold (a dump from a running
            // process, the freeze detector's, would then wait on it with that thread never resumed)
            if (!guest && ths[i] != mach_thread_self() && thread_suspend(ths[i]) == KERN_SUCCESS) {
                arm_thread_state64_t st; mach_msg_type_number_t n = ARM_THREAD_STATE64_COUNT; uint64_t pcs[12]; int npc = 0;
                if (thread_get_state(ths[i], ARM_THREAD_STATE64, (thread_state_t)&st, &n) == KERN_SUCCESS) {
                    uint64_t fp = __darwin_arm_thread_state64_get_fp(st), pc = __darwin_arm_thread_state64_get_pc(st);
                    for (; npc < 12;) {
                        pcs[npc++] = pc;
                        uint64_t fr[2]; vm_size_t g2 = 0;
                        if (!fp || vm_read_overwrite(mach_task_self(), fp, 16, (vm_address_t)fr, &g2) || g2 != 16 || fr[0] <= fp) break;
                        fp = fr[0]; pc = fr[1];
                    }
                }
                thread_resume(ths[i]);
                if (npc) {
                    char line[1200]; int p = snprintf(line, sizeof line, "[dm] host thread %#x:", ths[i]);
                    if (p < 0) p = 0; else if (p >= (int)sizeof line) p = (int)sizeof line - 1;
                    for (int k = 0; k < npc && p < (int)sizeof line - 80; k++) {
                        uint64_t pc = pcs[k]; Dl_info di; module_t *m = module_of((void *)pc);
                        int w;
                        if (m) w = snprintf(line + p, sizeof line - (size_t)p, " %s+%#llx", m->name, pc - (uint64_t)m->base);
                        else if (dladdr((void *)(k && pc ? pc - 1 : pc), &di) && di.dli_sname) w = snprintf(line + p, sizeof line - (size_t)p, " %s+%#lx", di.dli_sname, (unsigned long)(pc - (uint64_t)di.dli_saddr));   // frames past the first are return addresses (see crash_off_to)
                        else w = snprintf(line + p, sizeof line - (size_t)p, " %#llx", pc);
                        if (w > 0) p += (w < (int)sizeof line - p) ? w : ((int)sizeof line - p - 1);
                    }
                    fprintf(stderr, "%s\n", line);
                }
            }
            mach_port_deallocate(mach_task_self(), ths[i]);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)ths, nth * sizeof *ths);
    }
}

// svc_thread_dump from a process that is still running (the freeze detector, stall.c): under the guest thread lock G, so no thread in the list is freed or leaves meanwhile, and
// under the stderr lock, so no thread it suspends can hold the lock its lines are written under (thr_bt writes while the thread is stopped). Each lock is tried for up to
// wait_ms, never waited on: the freeze being dumped may be a thread that holds one. Returns 0 when either stayed held (nothing dumped; the caller says "busy")
static int try_for(int (*take)(void *), void *what, unsigned wait_ms) {
    for (unsigned waited = 0; take(what); waited += 10) { if (waited >= wait_ms) return 0; usleep(10000); }
    return 1;
}
static int take_g(void *m) { return pthread_mutex_trylock(m); }
static int take_stderr(void *f) { return ftrylockfile(f); }
int svc_thread_dump_try(unsigned wait_ms) {
    if (!try_for(take_stderr, stderr, wait_ms)) return 0;
    if (!try_for(take_g, &G, wait_ms)) { funlockfile(stderr); return 0; }
    svc_thread_dump();
    g_unlock();
    funlockfile(stderr);
    return 1;
}
// Same-core wake handoffs apply to every game. core_preempt additionally checks
// already-runnable peers after every thread SVC; DM_PREEMPT overrides that option.
// These are cooperative boundaries, not an asynchronous guest-core scheduler.
static int svc_thread_impl(int num, uint64_t *regs, thr_t *me);
// Yield back-off: on the Switch a yield with nothing else runnable costs nothing, but a guest loop that polls the tick and yields (Three Houses' frame limiter main+0x5be430 waited out each 33 ms frame this way:
// 228,105 yields per frame on an iPhone, a P-core at full clock) becomes a host busy spin. A run of yields with no other SVC between them (and no progress, thr_yield) is let through as plain sched_yield for its first 2 ms
// (a run that reads the clock between its yields sleeps from its start, thr_yield);
// after that each yield sleeps an eighth of the run so far, between 10 and 250 µs (a 23 ms limiter wait: about 90 sleeps instead of 200k yields, ending at most 250 µs late; idle workers polling for jobs the same).
// The back-off used to start after 200 µs: that also caught Tears of the Kingdom's main thread waiting for its ModuleSystem workers (about 350 yields a frame, runs of a few hundred µs on the
// frame's critical path). A sleep that overran the moment the workers finished pushed frames past 33 ms, and the game then drops itself to present interval 3 (20 fps) for a while:
// Mac frame p95 34.5 → 41 ms with 7 drops per 300 frames; on the iPhone the threads also looked idle to the performance controller, which kept them on efficiency cores at 1.5 GHz.
// Waits under 2 ms are handoffs between threads that do work; waits beyond it are limiters and idle polls. Returns the sleep for a yield whose run started `run_ns` ago (0 = plain yield);
// a clock wait (`clock`, thr_yield) has no start: it waits for a time, not for another thread, and sleeps from its first yield on.
// DM_YIELD_BACKOFF=0 turns it off; DM_YIELD_BACKOFF=<cap µs>[:<start µs>] sets the cap and the run length after which it starts (default 250:2000; a malformed value takes the whole default)
// Read once in svc_thread_main_init (yield_spin_init), before any other guest thread exists, with DM_YIELD_CLOCK, DM_SPIN and DM_SPIN_POLL: read lazily on the yield and spin paths, with
// no lock, the first yields of threads starting together raced on them (TSan), and backoff_init published its default cap before the environment's cap and start were parsed.
// The defaults hold if it is never called (the host tests that do not start the main thread)
// Tighter A20 Pro iOS spin/park defaults (macOS Nominal defaults preserved for host tests; thermal scaling applies on all platforms).
#if (defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE && (!defined(TARGET_OS_MACCATALYST) || !TARGET_OS_MACCATALYST)) || defined(NX_TEST_A20_SPIN_DEFAULTS)
#define NX_DEF_BO_START_NS    250000
#define NX_DEF_SPIN_POLL_US   60u
#define NX_DEF_PK_START_NS    15000ull
#else
#define NX_DEF_BO_START_NS    2000000
#define NX_DEF_SPIN_POLL_US   2000u
#define NX_DEF_PK_START_NS    50000ull
#endif
static int64_t g_bo_cap = 250000, g_bo_start = NX_DEF_BO_START_NS;
static int g_yield_clock = 2;   // DM_YIELD_CLOCK: 0 = clock waits are yields as any other, 1 = they back off from their start but sleep to no predicted end, 2 (the default) = both
static int g_spin_on = 1;   // DM_SPIN=0: spin waits do not yield or sleep
static uint64_t g_spin_poll_ns = (uint64_t)NX_DEF_SPIN_POLL_US * 1000ull;   // DM_SPIN_POLL (µs): how long a spin wait polls before it yields (scaled by dm_spin_scale_thermal)
static inline int ystorm_mode(void); static inline int park_mode(void);
// Nonnegative microseconds, as nanoseconds that cannot overflow (upstream NXNative dbfe1d814): atoll(...) * 1000 took a negative cap (which yield_backoff_cap made a huge one, so a
// long SleepThread counted as a poll), trailing junk, and overflowed. Whitespace around it is allowed; the caller checks the separator and the end
static int backoff_us(const char *text, const char **end, int64_t *ns) {
    const char *p = text;
    while (isspace((unsigned char)*p)) p++;
    if (*p == '-') return 0;
    char *tail; int saved_errno = errno; errno = 0;
    long long us = strtoll(p, &tail, 10); int err = errno; errno = saved_errno;
    if (tail == p || err || us < 0 || us > INT64_MAX / 1000) return 0;
    while (isspace((unsigned char)*tail)) tail++;
    *end = tail; *ns = (int64_t)us * 1000; return 1;
}
static void yield_spin_init(void) {
    const char *e = getenv("DM_YIELD_BACKOFF"); g_bo_cap = 250000; g_bo_start = NX_DEF_BO_START_NS; int bo_custom = 0;
    if (e && *e) {   // <cap>[:<start>] whole, else the whole default
        int64_t cap, start = NX_DEF_BO_START_NS; const char *end;
        int valid = backoff_us(e, &end, &cap);
        if (valid && *end == ':') valid = backoff_us(end + 1, &end, &start);
        if (valid && !*end) { g_bo_cap = cap; g_bo_start = start; bo_custom = 1; }
        else LOG("DM_YIELD_BACKOFF: invalid value; using default 250:%d microseconds", (int)(NX_DEF_BO_START_NS / 1000));
    }
    if (!g_bo_cap) LOG("DM_YIELD_BACKOFF=0: no back-off on repeated yields (plain sched_yield spin)");
    else if (bo_custom) LOG("DM_YIELD_BACKOFF: back off after %lld µs of repeated yields, sleeping at most %lld µs at a time", (long long)(g_bo_start / 1000), (long long)(g_bo_cap / 1000));
    e = getenv("DM_YIELD_CLOCK"); g_yield_clock = e && *e ? atoi(e) : 2;
    if (g_yield_clock != 2) LOG("DM_YIELD_CLOCK=%d: yield loops that read the clock %s", g_yield_clock, g_yield_clock ? "back off from their start, with no sleep to a predicted end" : "back off after the start, as other yields");
    e = getenv("DM_SPIN"); const char *p = getenv("DM_SPIN_POLL");
    g_spin_poll_ns = (p && *p ? strtoull(p, 0, 10) : (uint64_t)NX_DEF_SPIN_POLL_US) * 1000; g_spin_on = !(e && *e && atoi(e) == 0);
    if (!g_spin_on) LOG("DM_SPIN=0: spin waits do not yield or sleep");
    else if (p && *p) LOG("DM_SPIN_POLL: spin waits poll for %llu µs, then yield", (unsigned long long)(g_spin_poll_ns / 1000));
    // NX 18's own yield settings, DM_YIELD_STORM and DM_YIELD_PARK, are read here too, before any other thread: their lazy reads (ystorm_mode, park_mode) stay for the host tests that
    // reset them, but the first yields of 8 threads at once each parsed them and wrote g_ys_start / g_ys_cap and g_pk_start / g_pk_cap together (TSan, t_scheduler_config)
    ystorm_mode(); park_mode();
}
// The back-off's longest sleep (0: off)
static inline uint64_t yield_backoff_cap(void) { return (uint64_t)g_bo_cap; }
static uint64_t yield_backoff_ns(uint64_t run_ns, int clock) {
    uint64_t bo_start = dm_spin_scale_thermal((uint64_t)g_bo_start);
    if (!g_bo_cap || (!clock && run_ns < bo_start)) return 0;
    uint64_t s = run_ns / 8; if (s < 10000) s = 10000;
    return s < (uint64_t)g_bo_cap ? s : (uint64_t)g_bo_cap;
}
static void sleep_precise(uint64_t dl);
#define SP_NEAR_NS 20000   // sleep_precise returns without a nanosleep this near its deadline (SleepThread's yield boundary follows it, case 0x0B)
#define SP_LATE_NS 100000   // a sleep_precise that ends more than this past its deadline is late (the threads line; DM_SLEEP_STEP=one's fallback)
#define SP_ONE_MIN_NS 100000   // DM_SLEEP_STEP=one plans no step for less (the loop sleeps all of it at once anyway)
#define SP_FALLBACK 256   // sleeps a thread takes with the loop alone after a late one-step wake
// DM_SLEEP_STEP (docs/env_switches.tsv): 0 the loop (unset, loop or 0: the default), 1 the one-step sleep (one or 1), or an A/B mode of the graphics layer's DM_AB phases (ab, ab:<k>/<n>)
int mtl_sw_mode(const char *name, const char *value, int dflt);   // nvn_mtl.m: sw_mode_of; weak defaults below for a host without the graphics layer (the unit tests)
int mtl_sw_on(int m);
__attribute__((weak)) int mtl_sw_mode(const char *name, const char *value, int dflt) { LOG("[RED] %s=%s needs the graphics layer's DM_AB phases: off", name, value); return dflt; }
__attribute__((weak)) int mtl_sw_on(int m) { return m == 1; }
static int g_sp_mode;
static int g_sp_forced_loop;
__attribute__((weak)) int dm_low_power_now(void) { return 0; }
__attribute__((weak)) int front_env_copy(const char *name, char *out, size_t cap) {
    if (!out || !cap) return 0;
    const char *v = name ? getenv(name) : NULL;
    if (!v) { out[0] = 0; return 0; }
    snprintf(out, cap, "%s", v);
    return 1;
}
static void sp_mode_init(void) {
    const char *e = getenv("DM_SLEEP_STEP");
    g_sp_forced_loop = 0;
    if (!e || !*e) g_sp_mode = 0;
    else if (!strcmp(e, "loop") || !strcmp(e, "0")) { g_sp_mode = 0; g_sp_forced_loop = 1; }
    else if (!strcmp(e, "one") || !strcmp(e, "1")) g_sp_mode = 1;
    else if (!strncmp(e, "ab", 2)) g_sp_mode = mtl_sw_mode("DM_SLEEP_STEP", e, 0);
    else { g_sp_mode = 0; LOG("[RED] DM_SLEEP_STEP=%s: not loop, one or ab; the loop", e); }
    if (g_sp_mode) LOG("DM_SLEEP_STEP=%s: precise sleeps take one step planned for each thread's overshoot, then the loop for what is left; a wake over %d µs late sends the thread back to the loop for %d sleeps",
                       e, SP_LATE_NS / 1000, SP_FALLBACK);
}
static int sp_mode(void) { static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, sp_mode_init); return g_sp_mode; }
static int sp_on(void) { return g_sp_mode == 1 || mtl_sw_on(g_sp_mode); }
static int sp_battery_or_lpm_now(void) {
    static _Atomic uint64_t s_last_ns;
    static _Atomic int s_bat;
    if (dm_low_power_now()) return 1;
    uint64_t now = now_ns();
    uint64_t last = atomic_load_explicit(&s_last_ns, memory_order_relaxed);
    if (!last || now < last || now - last >= 1000000000ull) {
        atomic_store_explicit(&s_last_ns, now ? now : 1ull, memory_order_relaxed);
        char pbuf[32];
        int bat = front_env_copy("DM_PRESET", pbuf, sizeof pbuf) && !strcasecmp(pbuf, "battery");
        atomic_store_explicit(&s_bat, bat, memory_order_relaxed);
        return bat;
    }
    return atomic_load_explicit(&s_bat, memory_order_relaxed);
}
#define DM_SLEEP_ONE_ACTIVE_FOR_HELPER_DEFINED 1
int dm_sleep_one_active_for_helper(void) {
    int mode = sp_mode();
    if (mode) return sp_on();
    if (g_sp_forced_loop) return 0;
    return sp_battery_or_lpm_now() || dm_gov_is_precooling() || dm_thermal_fast() >= 1;
}
// One back-off sleep of bo ns, counted for the power line
static void backoff_sleep(thr_t *me, uint64_t bo) { if (me->pk_reg) park_reg(me, 0); THR_STAT_ADD(me->nbackoff, 1); me->sleeping = 1; struct timespec ts = {(time_t)(bo / 1000000000ull), (long)(bo % 1000000000ull)}; nanosleep(&ts, 0); me->sleeping = 0; }
// sched_yield, or a short sleep once the wait has lasted run_ns past the back-off's start
static void yield_for(thr_t *me, uint64_t run_ns, int clock) {
    uint64_t bo = yield_backoff_ns(run_ns, clock);
    if (bo) backoff_sleep(me, bo); else { THR_STAT_ADD(me->nsched, 1); sched_yield(); }
}
// One yield SVC of the calling thread (me may be NULL); regs = the guest registers at the SVC.
// A run of yields is a wait only while the loop makes no progress: it also starts again when the caller's callee-saved registers x19–x28 differ from the last yield's. The SDK's
// YieldThread reaches the SVC through tail branches only (SDK 20: nn::os::YieldThread → ThreadManagerImplByHorizon::YieldThread, mov x0,#-1 → the svc stub), so they are the loop's own:
// a poll keeps its pointers and deadline there (Three Houses' limiter: x19 points at the last frame end, x23 is the target, the time passed is in x8; Galaxy 2's Hagi sleep poll keeps
// its state behind x19), while a loop that yields between steps of work moves its counters, and such a yield returns at once, with no host call, as one with no other thread of its
// priority to run does on the Switch. Animal Crossing: New Horizons' SaveProc builds a new island in grid walks that yield once per cell (main+0x157d020, cell x and y in w21 / w20):
// with the back-off each yield slept 250 µs, about 2,600 cells a second, and the screen stayed black with the loading icon for 77 s after the opening movie (now about 10 s).
// Breath of the Wild's PlacementMgr and RadarMgr yield once per item of their batches too (a list pointer and a count move; RadarMgr's batch is 94,263 items, which the back-off
// stretched to about 30 s): standing outdoors on the Mac, CPU energy 0.35–0.74 → 0.21–0.34 W at 60 fps, CPU 76–83% → 96–106% of a core, frame interval p99 19 → 20–21 ms.
// With sched_yield on each such yield (about 200,000 a second) it was 108–121% of a core and 0.38–0.70 W.
// A loop that waits at two yields comes back to the registers of the yield before last: Hades' NetworkPollThread (main+0x27aaa0) yields between its passes (w23 = 0) and once
// in each pass's wait for the nifm request (w23 = 2,000, its retry count), and spun a host core as one that moved on at every yield.
// A wait whose pass reads the system clock (dm_clock_reads moved since the last yield of the run) waits for a time, not for another thread's handoff: a clock wait (clock_wait).
static inline uint64_t fnv_mix(uint64_t sig, uint64_t v) {
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
    uint32_t lo = __crc32cd((uint32_t)sig, v);
    uint32_t hi = __crc32cd((uint32_t)(sig >> 32), v ^ 0x9e3779b97f4a7c15ull);
    return ((uint64_t)hi << 32) | lo;
#else
    return (sig ^ v) * 0x100000001b3ull;
#endif
}
static uint64_t yield_sig(const uint64_t *regs) {
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
    uint32_t c0 = 0x84222325u, c1 = 0xcbf29ce4u;
    c0 = __crc32cd(c0, regs[19]); c1 = __crc32cd(c1, regs[20]);
    c0 = __crc32cd(c0, regs[21]); c1 = __crc32cd(c1, regs[22]);
    c0 = __crc32cd(c0, regs[23]); c1 = __crc32cd(c1, regs[24]);
    c0 = __crc32cd(c0, regs[25]); c1 = __crc32cd(c1, regs[26]);
    c0 = __crc32cd(c0, regs[27]); c1 = __crc32cd(c1, regs[28]);
    return ((uint64_t)c1 << 32) | c0;
#else
    uint64_t sig = 0xcbf29ce484222325ull;
    for (int i = 19; i <= 28; i++) sig = fnv_mix(sig, regs[i]);
    return sig;
#endif
}
// Same signature with callee-saved registers holding recent guest_ticks() values replaced by a fixed sentinel. A poll loop that times its own yields
// (UE4 FNvnGPUProfiler: t0 = GetSystemTick(); SleepThread(0); stat += GetSystemTick() - t0) keeps those ticks live in x19–x28 across the SVC, which
// otherwise looks like progress on every iteration and defeats the yield back-off (FFVII Remake RHIThread: 21M yields / 300 frames, +3.2 W CPU).
static uint64_t yield_sig_ticks(const uint64_t *regs, int *masked) {
    uint64_t sig = 0xcbf29ce484222325ull;
    int m = 0;
    for (int i = 19; i <= 28; i++) {
        uint64_t v = regs[i];
        if (v && (v == dm_clock_ticks[0] || v == dm_clock_ticks[1] || v == dm_clock_ticks[2] || v == dm_clock_ticks[3])) {
            v = 0x5449434b5449434bull;
            m = 1;
        }
        sig = fnv_mix(sig, v);
    }
    if (masked) *masked = m;
    return sig;
}
// 1 when consecutive moved yields at the same call site (lr) advance a user-space pointer by >64 B alongside
// at least one other callee-saved state register (e.g. a job queue cursor + distinct heap job object pointer),
// never repeating within YRUN_SIGS. Single-register spin counters (x19++), repeating barriers (!moved),
// and multi-site barrier loops (changing lr) return 0 and keep full parking/storm behavior.
static inline int yield_work_step(const thr_t *me, const uint64_t *regs) {
    if (regs[30] != me->yrun_lr) return 0;
    int nchg = 0, ptr_jump = 0;
    for (int i = 0; i < 10; i++) {
        uint64_t a = me->yrun_x[i], b = regs[19 + i];
        if (a == b) continue;
        nchg++;
        uint64_t d = b > a ? b - a : a - b;
        if (d > 64 && a >= 0x100000ull && b >= 0x100000ull) ptr_jump = 1;
    }
    return nchg >= 2 && ptr_jump;
}
static void clock_wait(thr_t *me, uint64_t sig, uint64_t now, int predict);
// Tight runs and yield storms (DM_YIELD_STORM; the profile's yield_storm). A tight run: yields with no other SVC and under YS_GAP_NS of guest work between two. A yield storm: a tight
// run past g_ys_start (500 µs). The back-off above cannot see such a run: it sleeps only after 2 ms of one run, and a run starts again at every other SVC and at every yield whose x19–x28
// differ from the last two yields' (that yield returns at once, with no host call and no sched_yield). Ocarina of Time's main thread and ModuleSystem workers yield 5-6 million times per
// 300 frames each with no back-off sleep in any window; the main thread about 20,000 times a frame at 104 ns of host time per yield, on cores at about 1.5 GHz, where a sched_yield alone
// takes longer (115 ns on a Mac's performance core at full clock): so most of those yields return at once, their loops moving a callee-saved register at each pass. The "moved on" count
// checks that on the device. On an iPhone they kept two to three cores busy with no idle, and the performance controller moved the work to the efficiency cores. YS_GAP_NS is 2 µs: those
// passes take under about 1 µs (20,000 yields in the 14-16 ms a 45 fps frame leaves after the main thread's work), while loops that work between yields take 5 µs and more
// (Breath of the Wild's PlacementMgr, Animal Crossing's SaveProc), which stay out of tight runs. A yield count means less at 4 GHz than at 1.5 GHz, so the power line's headline per
// thread is the CPU time its tight runs took: the guest work between their yields and each yield's host time up to YS_GAP_NS (the rest is time off a busy core), less any sleep in it (g_main_yield.ns is the host time inside the main
// thread's yields alone). Plain per-thread counters, on fields each yield already touches: this runs millions of times a second in every game.
// count (the default): counts, per thread for the power line (dm_yield_top), that CPU time, the storms, the yields that moved on, the sched_yield calls, the SleepThread calls of 20.1 µs
// or less (yields to the host, case 0x0B, counted apart from the 0 / -1 / -2 yields), and the tight runs ended by length (YS_HIST_EDGES); it changes nothing else.
// sleep (DM_YIELD_STORM=sleep or 1; =<cap µs>:<start µs> sets both, in DM_YIELD_BACKOFF's order): once a storm is past its start, each further yield of a worker sleeps an eighth of the
// run so far, at least 10 µs and at most g_ys_cap (50 µs), until the thread does other work. The thread that acquires the window texture each frame (g_ys_acq, from hle_nvn.c through
// dm_thread_acquire_mark), the frame's critical path, keeps spinning: on Tears of the Kingdom, whose main thread waits on its workers as Ocarina of Time's does, a main thread that slept
// looked idle and stayed on the efficiency cores at 1.5 GHz (the back-off above). With the default start and cap every such sleep is the cap (an eighth of 500 µs is already over 50 µs);
// the eighth only shows with a start under 8 caps. A sleep over SP_NEAR_NS is on time (sleep_precise); a shorter one, which sleep_precise would skip, is one nanosleep. A yield the
// back-off already sleeps keeps its sleep, and clock waits keep theirs. 0 / off: neither, the yield path as before
#define YS_GAP_NS 2000
#define YS_BRIDGE_NS 20000   // max gap bridged across a single scan/preemption spike in an active tight run or a post-park wakeup re-check (matches SPIN_GAP_NS); also the same-SVC threshold for park_progress()
static const uint64_t YS_HIST_EDGES[5] = {10000, 100000, 500000, 2000000, 10000000};   // tight run lengths: < 10 µs, < 100 µs, < 500 µs, < 2 ms, < 10 ms, longer
DM_LINE(struct { _Atomic int mode; _Atomic uint64_t start; _Atomic uint64_t cap; pthread_mutex_t init_mu; }, g_ys_cfg, { .mode = -1, .start = 500000, .cap = 50000, .init_mu = PTHREAD_MUTEX_INITIALIZER });   // 0 off, 1 count, 2 sleep; published after g_ys_start and g_ys_cap
#define g_ys_mode    (g_ys_cfg_line_.g_ys_cfg.mode)
#define g_ys_start   (g_ys_cfg_line_.g_ys_cfg.start)
#define g_ys_cap     (g_ys_cfg_line_.g_ys_cfg.cap)
#define g_ys_init_mu (g_ys_cfg_line_.g_ys_cfg.init_mu)
// g_ys_acq (declared before thr_free, which clears it): the thread that last acquired the window texture (dm_thread_acquire_mark): it never takes a storm sleep
// Serialized under g_ys_init_mu and published with release so concurrent first yields (or tests resetting g_ys_mode to -1) never race on g_ys_start / g_ys_cap
static void ystorm_init(void) {
    pthread_mutex_lock(&g_ys_init_mu);
    if (atomic_load_explicit(&g_ys_mode, memory_order_acquire) >= 0) { pthread_mutex_unlock(&g_ys_init_mu); return; }
    const char *e = getenv("DM_YIELD_STORM");
    int mode = DM_GAME_YIELD_STORM ? 2 : 1; uint64_t start = 500000, cap = 50000;
    if (!e || !*e) { if (mode == 2) LOG("yield storms: the game profile's yield_storm sleep: after %llu µs of yields with no other work, each yield of a worker (not the thread that acquires the window texture) sleeps up to %llu µs", (unsigned long long)(start / 1000), (unsigned long long)(cap / 1000)); e = NULL; }
    else if (!strcmp(e, "count")) mode = 1;
    else if (!strcmp(e, "0") || !strcmp(e, "off")) mode = 0;
    else if (!strcmp(e, "sleep") || !strcmp(e, "1")) mode = 2;
    else if (strchr(e, ':') && atoll(e) > 0 && atoll(strchr(e, ':') + 1) > 0) { mode = 2; cap = (uint64_t)atoll(e) * 1000; start = (uint64_t)atoll(strchr(e, ':') + 1) * 1000; }
    else { LOG("DM_YIELD_STORM=%s: not count, sleep, 1, 0, off or <cap µs>:<start µs>; counting", e); e = NULL; mode = 1; }
    if (e && mode == 2) LOG("DM_YIELD_STORM: after %llu µs of yields with no other work, each yield of a worker (not the thread that acquires the window texture) sleeps up to %llu µs", (unsigned long long)(start / 1000), (unsigned long long)(cap / 1000));
    else if (e) LOG("DM_YIELD_STORM=%s: tight runs of yields %s", e, mode ? "counted" : "neither counted nor slept (the yield path as before)");
    atomic_store_explicit(&g_ys_start, start, memory_order_relaxed); atomic_store_explicit(&g_ys_cap, cap, memory_order_relaxed);
    atomic_store_explicit(&g_ys_mode, mode, memory_order_release);
    pthread_mutex_unlock(&g_ys_init_mu);
}
static inline int ystorm_mode(void) {
    int m = atomic_load_explicit(&g_ys_mode, memory_order_acquire);
    if (__builtin_expect(m >= 0, 1)) return m;
    ystorm_init();
    return atomic_load_explicit(&g_ys_mode, memory_order_acquire);
}
// The calling thread acquires the window texture (hle_nvn.c nvnWindowAcquireTexture, at every acquire): its storms keep spinning,
// except generic job-pool workers which return immediately to the pool and must still sleep/park when idle.
void dm_thread_acquire_mark(void) {
    thr_t *me = thr_self();
    if (!me) return;
    if (!me->acq_checked) {
        char nb[48];
        g_lock();
        const char *nm = thr_name(me, nb, sizeof nb);
        me->acq_is_pool = nvn_is_generic_job_worker_name(nm) ? 1u : 0u;
        me->acq_checked = 1u;
        g_unlock();
    }
    thr_t *want = me->acq_is_pool ? NULL : me;
    if (atomic_load_explicit(&g_ys_acq, memory_order_relaxed) != want) atomic_store_explicit(&g_ys_acq, want, memory_order_relaxed);
}
// The thread's tight run ended (its last yield returned at ys_ret): its last yield's host time, and the run by length when it had two yields or more. Counted when the thread's next
// yield finds the run over, so a run is in the power window of that yield, and the last run of a thread that blocks for long or exits is never in the lengths
static void ystorm_close(thr_t *me) {
    barrier_rescue_end(me);
    if (me->pk_reg) park_reg(me, 0);
    if (me->ys_n < 2) return;
    THR_STAT_ADD(me->tight_ns, me->ys_d);
    uint64_t len = me->ys_ret - me->ys_t0; int b = 0;
    while (b < 5 && len >= YS_HIST_EDGES[b]) b++;
    THR_STAT_ADD(me->ys_hist[b], 1);
}
// One yield starting at y0, counted into the thread's tight run; → the sleep it takes in sleep mode (0: none)
static uint64_t ystorm_note(thr_t *me, uint64_t y0, int moved) {
    int mode = ystorm_mode();
    if (!mode) return 0;
    uint64_t gap = (me->ys_svc + 1 == me->nsvc && me->ys_ret && y0 >= me->ys_ret) ? y0 - me->ys_ret : UINT64_MAX;
    int fast = gap < YS_GAP_NS;   // no other SVC and next to no guest work since the last yield
    // Repeating-signature waits (!moved) may bridge every post-park re-check under YS_BRIDGE_NS.
    // Moving-register runs (moved) bridge at most one slow pass in a row (!me->ys_bridged), preventing ys_parked
    // from trapping a worker draining real 2-20 µs jobs in a park-after-every-job loop.
    int bridge = !fast && gap < YS_BRIDGE_NS && ((!moved && me->ys_parked) || ((me->ys_parked || me->ys_n >= 2) && !me->ys_bridged));
    int cont = fast || bridge;
    me->ys_svc = me->nsvc;
    if (!cont) { ystorm_close(me); me->ys_t0 = y0; me->ys_in = 0; me->ys_n = 1; me->ys_bridged = 0; me->ys_parked = 0; return 0; }
    me->ys_bridged = (uint8_t)bridge;
    me->ys_n++; THR_STAT_ADD(me->tight_ns, (fast ? gap : YS_GAP_NS) + me->ys_d);   // the guest work since the last yield (clamped to YS_GAP_NS on a bridged wakeup/preemption gap) and that yield's host time (none when it slept)
    if (!me->ys_in && y0 - me->ys_t0 >= atomic_load_explicit(&g_ys_start, memory_order_relaxed)) { me->ys_in = 1; THR_STAT_ADD(me->nstorm, 1); }
    if (mode != 2 || !me->ys_in || atomic_load_explicit(&g_ys_acq, memory_order_relaxed) == me) return 0;
    uint64_t s = (y0 - me->ys_t0) / 8, cap = atomic_load_explicit(&g_ys_cap, memory_order_relaxed); if (s < 10000) s = 10000;
    return s < cap ? s : cap;
}
static void ystorm_sleep(thr_t *me, uint64_t ns) {
    THR_STAT_ADD(me->nstsleep, 1); me->sleeping = 1;
    int ut = g_qos_map && __atomic_load_n(&me->qos, __ATOMIC_RELAXED) <= (uint32_t)QOS_CLASS_UTILITY;
    if (ns > SP_NEAR_NS && !ut) sleep_precise(now_ns() + ns);
    else { struct timespec ts = {(time_t)(ns / 1000000000ull), (long)(ns % 1000000000ull)}; nanosleep(&ts, 0); }   // sleep_precise takes no nanosleep this near its deadline, and UTILITY threads suffer timer coalescing on multi-step loops
    me->sleeping = 0;
}
// Parked yields (DM_YIELD_PARK; on by default since Ocarina of Time's phone A/B, =0 restores the old path). A tight run whose x19–x28 move at each pass (a spin counter) makes no host call at all: each such yield returns at
// once, as one with no other thread to run does on the Switch, so the thread keeps its host core for the whole wait. Ocarina of Time's main thread does this for 0.3-0.6 ms a
// frame on a cool iPhone 18 Pro Max and 2-4 ms a frame (up to 26,000 yields and short SleepThread calls, 150 ns a pass) once the phone warms to 1.5 GHz with 5.6-5.8 of its
// 6 cores busy and the process's threads waiting 3-4.4 s a second for a core: the threads it waits for are among those waiting, and the main thread holds a core at the replay
// threads' real-time priority. Its wait grows with their delay, not with its own work. A yield storm's sleep (DM_YIELD_STORM=sleep) cannot be used there: it sleeps a fixed
// 50 µs whatever happens and leaves the thread that acquires the window texture spinning, as that thread is the frame's critical path. A park sleeps on a progress word
// instead (os_sync_wait_on_address) and wakes as soon as another guest thread makes progress the waiter could be polling for: a thread SVC other than a yield (a signal, a
// wait that blocks, a lock release, a sleep or exit), a host wait that blocks (a native HLE wait, the acquire's wait for the display, a queue finish's wait for the GPU), or
// a yield that continues no tight run (a worker that finished its item and polls again, also one back from a blocking wait that ran its job with no SVC); thread SVCs bump at
// their entry and again at their return, after the guest words they write themselves (SignalToAddress, ArbitrateUnlock, ...). Its guest stores come before that point, so the waiter's next pass sees them. A wake is
// ordered by the word: the waiter takes its snapshot when it leaves each yield, before its loop looks at its condition again, so a bump between that look and the park makes
// the park return at once (Dekker's order on g_pk_reg / the word and g_pk_sleep / the word, all sequentially consistent). Progress the bumps miss (another thread that sets
// the flag and goes on without an SVC, a host thread's write) ends the park at its cap, g_pk_cap. A thread parks from g_pk_start into its tight run (it spins until then:
// most handoffs between workers are shorter, and those keep their latency) and from its second yield past it (the first registers it, g_pk_reg, so the bumps start before
// the snapshot it parks on); the registration ends with the run (any other SVC, a yield after work, a clock wait). A pass that read the clock never parks, its registers moved
// or not: it waits for a time, which a park could end up to its cap late. A park is a blocking wait, so a thread of the same
// priority waiting for a core gets it, as a yield on the Switch lets it run. The acquiring thread parks too: unlike a sleep, a park ends when the work it waits for is done.
// A poll that keeps its registers parks from the start too, until the yield back-off's start (2 ms), which then sleeps as before; clock waits keep their own sleeps.
// Needs the tight-run tracking (DM_YIELD_STORM count or sleep, the default count; =0 turns parks off as well). Counted per thread for the power line's top yielders
// ("parks P, woken W, T ms"). DM_YIELD_PARK unset, empty, 1 or on: from 50 µs into a tight run, up to 50 µs a park; =<cap µs>:<start µs> sets both; 0 / off: the yield path as before
DM_LINE(struct { _Atomic uint64_t start; _Atomic uint64_t cap; pthread_mutex_t init_mu; }, g_pk_cfg, { .start = NX_DEF_PK_START_NS, .cap = 50000, .init_mu = PTHREAD_MUTEX_INITIALIZER });
#define g_pk_start   (g_pk_cfg_line_.g_pk_cfg.start)
#define g_pk_cap     (g_pk_cfg_line_.g_pk_cfg.cap)
#define g_pk_init_mu (g_pk_cfg_line_.g_pk_cfg.init_mu)
DM_LINE(_Atomic int, g_pk_cap_custom);
#define g_pk_cap_custom (g_pk_cap_custom_line_.g_pk_cap_custom)
static void park_init(void) {
    pthread_mutex_lock(&g_pk_init_mu);
    if (atomic_load_explicit(&g_pk_mode, memory_order_acquire) >= 0) { pthread_mutex_unlock(&g_pk_init_mu); return; }
    const char *e = getenv("DM_YIELD_PARK"); int mode = 1, cap_custom = 0; uint64_t start = NX_DEF_PK_START_NS, cap = 50000;
    if (!e || !*e || !strcmp(e, "1") || !strcmp(e, "on")) mode = 1;
    else if (!strcmp(e, "0") || !strcmp(e, "off")) mode = 0;
    else if (strchr(e, ':') && atoll(e) > 0 && strchr(e, ':')[1] >= '0' && strchr(e, ':')[1] <= '9') { mode = 1; cap = (uint64_t)atoll(e) * 1000; start = (uint64_t)atoll(strchr(e, ':') + 1) * 1000; cap_custom = 1; }
    else LOG("[RED] DM_YIELD_PARK=%s: not 0, 1, on, off or <cap µs>:<start µs>; on, as the default", e);
    if (mode) LOG("DM_YIELD_PARK: from %llu µs into a tight run of yields, each yield parks until another guest thread makes progress, at most %llu µs", (unsigned long long)(start / 1000), (unsigned long long)(cap / 1000));
    atomic_store_explicit(&g_pk_start, start, memory_order_relaxed); atomic_store_explicit(&g_pk_cap, cap, memory_order_relaxed);
    atomic_store_explicit(&g_pk_cap_custom, cap_custom, memory_order_relaxed);
    atomic_store_explicit(&g_pk_mode, mode, memory_order_release);
    pthread_mutex_unlock(&g_pk_init_mu);
}
static inline int park_mode(void) {
    int m = atomic_load_explicit(&g_pk_mode, memory_order_acquire);
    if (__builtin_expect(m >= 0, 1)) return m;
    park_init();
    return atomic_load_explicit(&g_pk_mode, memory_order_acquire);
}
// Whether the yield starting at y0 parks: a tight run (ystorm_note continued it) past the park start, not a clock wait; the first such yield only registers the thread
static int park_check(thr_t *me, uint64_t y0, int clock) {
    int in_run = park_mode() && !clock && ystorm_mode() && me->ys_n > 1;
    if (!in_run) { if (me->pk_reg) park_reg(me, 0); return 0; }
    uint64_t pk_start = dm_spin_scale_thermal(atomic_load_explicit(&g_pk_start, memory_order_relaxed));
    if (y0 - me->ys_t0 < pk_start) return 0;
    if (park_reg(me, 1)) return 0;
    return 1;
}
static int park_wait(_Atomic uint32_t *w, uint32_t v, uint64_t ns) { return os_sync_wait_on_address_with_timeout((void *)w, v, sizeof *w, OS_SYNC_WAIT_ON_ADDRESS_NONE, OS_CLOCK_MACH_ABSOLUTE_TIME, ns); }
static inline uint64_t park_cap_ns_for(const thr_t *me) {
    uint64_t cap_ns = atomic_load_explicit(&g_pk_cap, memory_order_relaxed);
    if (me && me->pk_bg && dm_gov_is_active() && !atomic_load_explicit(&g_pk_cap_custom, memory_order_relaxed)) {
        int th = dm_thermal_fast();
        int32_t q8 = atomic_load_explicit(&dm_gov_ctrl_line_.spin_q8, memory_order_relaxed);
        if (q8 < 0) q8 = 0;
        if (q8 > 256) q8 = 256;
        if (th >= 2) q8 = 0;
        else if (th == 1 && q8 > 64) q8 = 64;
        uint64_t cap_us = 50ull + ((uint64_t)(256 - q8) * 100ull) / 256ull;
        cap_ns = cap_us * 1000ull;
    }
    return cap_ns;
}
static void park_yield(thr_t *me) {
    uint64_t t0 = now_ns();
    barrier_rescue_try(me, t0);
    _Atomic uint32_t *pw = me->pk_bg ? &g_pk_bg_word : &g_pk_word;
    _Atomic int *ps = me->pk_bg ? &g_pk_bg_sleep : &g_pk_sleep;
    THR_STAT_ADD(me->npark, 1); me->sleeping = 1;
    atomic_fetch_add(ps, 1);
    atomic_fetch_add_explicit(&dm_fast_svc_slow, 1u, memory_order_seq_cst);
    park_wait(pw, me->pk_v, park_cap_ns_for(me));   // returns at once if the word moved since the snapshot; EINTR and a spurious return are a shorter park
    atomic_fetch_sub_explicit(&dm_fast_svc_slow, 1u, memory_order_release);
    atomic_fetch_sub(ps, 1);
    me->sleeping = 0;
    if (atomic_load_explicit(pw, memory_order_relaxed) != me->pk_v) THR_STAT_ADD(me->npark_woke, 1);
    THR_STAT_ADD(me->park_ns, now_ns() - t0);
}
// The yield and short-sleep call sites (DM_YIELD_SITES=1, a diagnostic, off by default; NX18-X2.0 s2-ghidra-2026-11-28.md, E5): which game code makes a thread's yields, the
// SleepThread calls of 20.1 µs or less the host takes as yields, and the short sleeps under the back-off's longest (poll_sleep's), each priced in one log. One call in YS_SAMPLE of
// a thread's is sampled: its site is the first return address that is not in the SDK's module (x30 at the SVC, which the SDK's tail branches leave in the game, else up the guest's
// frame chain from x29, at most 4 frames), and the return address one frame further up (its caller), since a site may be a wrapper that many places call (Donkey Kong Bananza's
// sleep wrapper main+0x31cea8, 251 call sites; its yield wrapper main+0x158b698). A thread keeps YS_SITES of them by count (the least counted gives way), and the power line's top
// yielders show each row's 4 most sampled sites, as module+offset and the estimated calls (samples x YS_SAMPLE), then start again
// The SleepThread calls of 1-5 ms (NX18-X2.0 s1-ghidra-2026-11-29.md E12: Luigi's Mansion 3's worker core 1 makes 843-969 a second, Mario Kart 8 Deluxe's three sleepers 60-196 each,
// through a sead wrapper with about 85 call sites) are sampled the same way, one in YS_SLEEP_SAMPLE (they are rarer), into a table of their own, which the threads line's top sleepers
// print (`SleepThread < 1 ms … (top: …)`, dm_wake_stats)
enum { YS_SAMPLE = 64, YS_SITES = 32, YS_SLEEP_SAMPLE = 8 };
struct ysite { uint64_t site, up; uint32_t n; uint8_t kind; };   // kind: 0 a yield (0 / -1 / -2), 1 a SleepThread of 20.1 µs or less, 2 a short sleep (poll_sleep's), 3 a SleepThread of 1-5 ms
DM_LINE(_Atomic int, g_ysites, -1);   // 1 on (DM_YIELD_SITES=1), 0 off; -1 until the first sample reads it
#define g_ysites (g_ysites_line_.g_ysites)
static int ysites_on(void) {
    int v = atomic_load_explicit(&g_ysites, memory_order_relaxed);
    if (v >= 0) return v;
    const char *e = getenv("DM_YIELD_SITES"); v = e && *e && strcmp(e, "0") != 0;
    int was = -1; if (atomic_compare_exchange_strong(&g_ysites, &was, v) && v) LOG("DM_YIELD_SITES: one yield or short sleep in %d, and one SleepThread of 1-5 ms in %d, sampled for its call site and caller; the top yielders and the threads line's top sleepers show each thread's 4 most sampled", YS_SAMPLE, YS_SLEEP_SAMPLE);
    return atomic_load_explicit(&g_ysites, memory_order_relaxed);
}
static __thread uint64_t t_ys_lo, t_ys_hi;   // a readable region of this thread's guest stack (ys_readable)
static int ys_readable(uint64_t f) {
    if (f >= t_ys_lo && f + 16 <= t_ys_hi) return 1;
    vm_address_t a = (vm_address_t)f; vm_size_t sz = 0; vm_region_basic_info_data_64_t info; mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t obj = MACH_PORT_NULL;
    if (vm_region_64(mach_task_self(), &a, &sz, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &obj) != KERN_SUCCESS) return 0;   // vm_region_64: iOS has no mach_vm.h
    if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
    if (a > f || !(info.protection & VM_PROT_READ)) return 0;
    t_ys_lo = a; t_ys_hi = a + sz; return f + 16 <= t_ys_hi;
}
static int ys_sdk(uint64_t ra) { const module_t *m = module_of((void *)(uintptr_t)ra); return !m || !strcmp(m->name, "sdk"); }   // in the SDK's module, or in none
// A call's site: the first return address that is not in the SDK's module (x30 at the SVC, which the SDK's tail branches leave in the game, else up the guest's frame chain from
// x29, at most 4 frames), and in *up the return address one frame further up (0: none); 0 when the chain holds no game address
static uint64_t guest_site(const uint64_t *regs, uint64_t *up) {
    uint64_t c[6]; int n = 0; c[n++] = regs[30] & 0x00007fffffffffffull;
    for (uint64_t f = regs[29], below = 0; n < 6 && !(f & 15) && f > below && (!below || f - below <= 1048576u) && ys_readable(f); below = f, f = ((const uint64_t *)(uintptr_t)f)[0])
        c[n++] = ((const uint64_t *)(uintptr_t)f)[1] & 0x00007fffffffffffull;
    int k = 0; while (k < n - 1 && k < 4 && ys_sdk(c[k])) k++;
    *up = 0;
    if (ys_sdk(c[k])) return 0;   // no game address on the chain
    *up = k + 1 < n && module_of((void *)(uintptr_t)c[k + 1]) ? c[k + 1] : 0;
    return c[k];
}
static void ysite_note(thr_t *me, const uint64_t *regs, int kind) {
    struct ysite **tab = kind == 3 ? &me->ssites : &me->ysites;
    if (kind == 3 ? ++me->ssite_tick % YS_SLEEP_SAMPLE : ++me->ysite_tick % YS_SAMPLE) return;
    uint64_t up, site = guest_site(regs, &up);
    if (!site) return;
    if (!*tab && !(*tab = calloc(YS_SITES, sizeof **tab))) return;
    struct ysite *t = *tab, *low = &t[0];
    for (int i = 0; i < YS_SITES; i++) {
        if (t[i].n && t[i].site == site && t[i].up == up && t[i].kind == kind) { t[i].n++; return; }
        if (t[i].n < low->n) low = &t[i];
    }
    *low = (struct ysite){site, up, low->n + 1, (uint8_t)kind};   // the least counted gives way, its count kept as the newcomer's floor (space-saving)
}
// A thread's 4 most sampled sites since the last call, for the top yielders line (its 1-5 ms sleeps' for the threads line's top sleepers: ssite_text), and its table emptied
static size_t ysite_tab_text(struct ysite *s, int sample, const char *lead, char *out, size_t n) {
    if (!s || !n) return 0;
    static const char *const kinds[] = {"yields", "sleeps <=20.1 us", "short sleeps", "sleeps of 1-5 ms"};
    size_t o = 0;
    for (int r = 0; r < 4 && o < n; r++) {
        int b = -1; for (int i = 0; i < YS_SITES; i++) if (s[i].n && (b < 0 || s[i].n > s[b].n)) b = i;
        if (b < 0) break;
        const module_t *m = module_of((void *)(uintptr_t)s[b].site), *mu = s[b].up ? module_of((void *)(uintptr_t)s[b].up) : NULL;
        char up[64] = ""; if (mu) snprintf(up, sizeof up, " from %s+%#llx", mu->name, (unsigned long long)(s[b].up - (uint64_t)(uintptr_t)mu->base));
        o += (size_t)snprintf(out + o, n - o, "%s%s+%#llx%s ~%llu %s", r ? ", " : lead, m ? m->name : "?", m ? (unsigned long long)(s[b].site - (uint64_t)(uintptr_t)m->base) : (unsigned long long)s[b].site, up,
                              (unsigned long long)s[b].n * (unsigned)sample, kinds[s[b].kind < 4 ? s[b].kind : 0]);
        s[b].n = 0;
    }
    memset(s, 0, YS_SITES * sizeof *s);
    return o < n ? o : n;
}
static size_t ysite_text(thr_t *t, char *out, size_t n) { return ysite_tab_text(t->ysites, YS_SAMPLE, "; sites ", out, n); }
static size_t ssite_text(thr_t *t, char *out, size_t n) { return ysite_tab_text(t->ssites, YS_SLEEP_SAMPLE, " [1-5 ms sleep sites ", out, n); }
// A game's allocator retrying a full heap (profile keys alloc_retry_lr / alloc_wait_lr, game.py; NX18-X2.0 s1-ghidra-2026-11-29.md C4). Several engines answer a failed allocation
// by sleeping 1 ms and trying again, thousands of times (Monster Hunter Rise's allocator main+0x6c20b88, up to 9,984 tries; Xenoblade Chronicles 3's page commit main+0x12435a0;
// Pokémon Pokopia's six front-ends main+0x13c240..+0x13c600, up to 5,000), so a full heap shows as a freeze of seconds with nothing in the log, then often a crash on the null
// pointer. The profile names each retry's SleepThread by its site (guest_site: the first return address outside the SDK, so a call through a wrapper that tail-branches to
// SleepThread is named by the wrapper's caller) in one main build. Such a sleep (100 µs to 10 ms) is counted, and a red line at most once a second names the heap: "[RED] heap
// full: …", the retries since the last line, the site and its caller, the heap and alias-region memory the game holds and the application pool, so the log says whether
// mem_used / app_pool need raising before the crash. alloc_wait_lr names sleeps on an allocator's own lock word instead (Xenoblade Chronicles 3's new / delete entry points
// sleep 1 ms while main+0x234d7c0 or +0x234d7c4 is set): counted only, on the threads line. DM_ALLOC_RETRY_LOG=0 turns both off (on by default: it is a red line). Only sleeps
// are looked at, and only in a game whose profile names some: the walk is a few loads on the sleeping thread
#ifdef DM_GAME_DYNAMIC
static const uint32_t *g_ar_lr = NULL, *g_aw_lr = NULL;   // t_alloc_retry sets its own
static int g_ar_nlr = -1, g_aw_nlr = -1; static const char *g_ar_build = NULL;
#else
static const uint32_t g_ar_lr_profile[] = DM_GAME_ALLOC_RETRY, g_aw_lr_profile[] = DM_GAME_ALLOC_WAIT;
static const uint32_t *g_ar_lr = g_ar_lr_profile, *g_aw_lr = g_aw_lr_profile;   // t_alloc_retry sets its own
static int g_ar_nlr = DM_GAME_ALLOC_RETRY_N, g_aw_nlr = DM_GAME_ALLOC_WAIT_N; static const char *g_ar_build = DM_GAME_ALLOC_LR_BUILD;
#endif
DM_LINE(struct { _Atomic int on; _Atomic uint64_t n; _Atomic uint64_t logged; _Atomic uint64_t last_ns; _Atomic uint64_t aw_n; }, g_ar_cfg, { .on = -1 });   // 1: named sites on this main build and DM_ALLOC_RETRY_LOG not 0; 0: off; -1 until a sleep names a site in main
#define g_ar_on      (g_ar_cfg_line_.g_ar_cfg.on)
#define g_ar_n       (g_ar_cfg_line_.g_ar_cfg.n)
#define g_ar_logged  (g_ar_cfg_line_.g_ar_cfg.logged)
#define g_ar_last_ns (g_ar_cfg_line_.g_ar_cfg.last_ns)
#define g_aw_n       (g_ar_cfg_line_.g_ar_cfg.aw_n)
static int alloc_lr_on(const module_t *mainm) {   // mainm: main's module once a sleep named a site in it (NULL before: -1 until then, unless off anyway)
    int v = atomic_load_explicit(&g_ar_on, memory_order_relaxed);
    if (v >= 0) return v;
#ifdef DM_GAME_DYNAMIC
    static _Atomic int g_ar_inited;
    if (!atomic_load_explicit(&g_ar_inited, memory_order_acquire)) {
        static pthread_mutex_t ar_mu = PTHREAD_MUTEX_INITIALIZER;
        pthread_mutex_lock(&ar_mu);
        if (!atomic_load_explicit(&g_ar_inited, memory_order_relaxed)) {
            const dm_runtime_profile_t *rp = dm_runtime_profile();
            if (!g_ar_lr) g_ar_lr = rp->alloc_retry;
            if (!g_aw_lr) g_aw_lr = rp->alloc_wait;
            if (g_ar_nlr < 0) g_ar_nlr = rp->alloc_retry_n;
            if (g_aw_nlr < 0) g_aw_nlr = rp->alloc_wait_n;
            if (!g_ar_build) g_ar_build = rp->alloc_lr_build;
            atomic_store_explicit(&g_ar_inited, 1, memory_order_release);
        }
        pthread_mutex_unlock(&ar_mu);
    }
#endif
    const char *e = getenv("DM_ALLOC_RETRY_LOG"); int off = !(g_ar_nlr || g_aw_nlr) || (e && *e && !strcmp(e, "0"));
    if (!off && !mainm) return -1;
    v = !off && !strcmp(mainm->build_id, g_ar_build);
    int was = -1;
    if (atomic_compare_exchange_strong(&g_ar_on, &was, v) && (g_ar_nlr || g_aw_nlr)) {
        if (v) LOG("DM_ALLOC_RETRY_LOG: %d allocator retry sleeps of main a red line at most once a second when they run, %d lock-word sleeps counted on the threads line", g_ar_nlr, g_aw_nlr);
        else if (!off) LOG("[RED] alloc_retry_lr: main's build %s is not the build its sites were found in (%s): allocator retries are not logged", mainm->build_id, g_ar_build);
    }
    return atomic_load_explicit(&g_ar_on, memory_order_relaxed);
}
#ifndef DM_TEST_MEM_HELD   // t_alloc_retry.c gives its own
__attribute__((weak)) void svc_mem_held(uint64_t *heap, uint64_t *alias, uint64_t *pool) { *heap = *alias = *pool = 0; }   // hle_svc.c provides the strong definition (tests that link hle_thread.c alone have none)
#endif
static void alloc_retry_note(const uint64_t *regs, int64_t ns) {
    if (!alloc_lr_on(NULL)) return;
    uint64_t up, site = guest_site(regs, &up);
    const module_t *m = site ? module_of((void *)(uintptr_t)site) : NULL;
    if (!m || strcmp(m->name, "main") || alloc_lr_on(m) != 1) return;
    uint64_t o = site - (uint64_t)(uintptr_t)m->base;
    for (int i = 0; i < g_aw_nlr; i++) if (o == g_aw_lr[i]) { atomic_fetch_add_explicit(&g_aw_n, 1, memory_order_relaxed); return; }
    int hit = 0; for (int i = 0; i < g_ar_nlr && !hit; i++) hit = o == g_ar_lr[i];
    if (!hit) return;
    uint64_t n = atomic_fetch_add_explicit(&g_ar_n, 1, memory_order_relaxed) + 1, now = now_ns(), last = atomic_load_explicit(&g_ar_last_ns, memory_order_relaxed);
    if (last && now - last < 1000000000ull) return;
    if (!atomic_compare_exchange_strong(&g_ar_last_ns, &last, now)) return;   // another thread's line
    uint64_t since = n - atomic_exchange_explicit(&g_ar_logged, n, memory_order_relaxed);
    uint64_t heap, alias, pool; svc_mem_held(&heap, &alias, &pool);
    const module_t *mu = up ? module_of((void *)(uintptr_t)up) : NULL; char from[48] = "";
    if (mu) snprintf(from, sizeof from, " from %s+%#llx", mu->name, (unsigned long long)(up - (uint64_t)(uintptr_t)mu->base));
    LOG("[RED] heap full: the game's allocator sleeps %.1f ms and retries (main+%#llx%s): %llu retries %s, %llu in all; it holds a %llu MB heap and %llu MB in its alias region of the %llu MB "
        "application pool. A full heap freezes the game and may then crash it (mem_used / app_pool; DM_ALLOC_RETRY_LOG)", ns / 1e6, (unsigned long long)o, from, (unsigned long long)since,
        last ? "since the last line" : "so far", (unsigned long long)n, (unsigned long long)(heap >> 20), (unsigned long long)(alias >> 20), (unsigned long long)(pool >> 20));
}
static volatile void *syncpoll_take(thr_t *me, uint64_t *v, uint64_t *goal, uint64_t now);   // DM_NVN_SYNCPOLL_WAKE (below): a yield right after a zero-timeout nvnSyncWait
static int syncpoll_yield(thr_t *me, uint64_t len, int park, volatile void *w, uint64_t v, uint64_t goal);
// Bounded WFET pause for short SleepThread(1..20.1 us) calls in active tight runs on FEAT_WFxT CPUs (Apple M4/A18+).
// Avoids turning explicit micro-sleeps into 200x faster userspace spin loops before DM_YIELD_PARK starts, while waking
// immediately (~42 ns) on any park_progress() write to g_pk_word. DM_YIELD_WFET=0 disables for A/B.
enum { SHORT_WFET_MIN_NS = 1000, SHORT_WFET_CAP_NS = 10000, BARRIER_WFET_NS = 1500 };
DM_LINE(struct { _Atomic int on; _Atomic uint64_t short_n; _Atomic uint64_t barrier_n; }, g_wfet_cfg, { .on = -1 });
#define g_yield_wfet     (g_wfet_cfg_line_.g_wfet_cfg.on)
#define g_short_wfet_n   (g_wfet_cfg_line_.g_wfet_cfg.short_n)
#define g_barrier_wfet_n (g_wfet_cfg_line_.g_wfet_cfg.barrier_n)
static int yield_wfet_on(void) {
    int v = atomic_load_explicit(&g_yield_wfet, memory_order_relaxed);
    if (v >= 0) return v;
    const char *e = getenv("DM_YIELD_WFET");
    v = !(e && *e && (!strcmp(e, "0") || !strcmp(e, "off")));
    int was = -1;
    if (atomic_compare_exchange_strong(&g_yield_wfet, &was, v) && !v)
        LOG("DM_YIELD_WFET=0: short SleepThread (<=20.1 us) and pre-park barrier spins run without WFET");
    return atomic_load_explicit(&g_yield_wfet, memory_order_relaxed);
}
// Progress-armed bounded WFET wait on the caller's foreground (g_pk_word) or background (g_pk_bg_word) channel.
// Uses sticky registration via park_reg(me, 1) (without touching g_pk_sleep / g_pk_bg_sleep) so repeated
// short_sleep_wfet / barrier_spin_wfet calls in a tight run avoid per-call global seq_cst RMWs and wake in < 80 ns
// on matching park_progress() without issuing os_sync_wake_by_address_all syscalls.
static inline int wfet_wait_progress_ns(thr_t *me, uint64_t wait_ns) {
#if defined(__aarch64__)
    if (!dm_spin_wfet() || !park_mode()) return 0;
    uint64_t ticks = dm_cnt_ticks(wait_ns);
    if (!ticks) return 0;
    int bg = me ? park_is_bg(me) : 0;
    int fresh = 1;
    if (me) {
        fresh = park_reg(me, 1);
        bg = me->pk_reg ? (int)me->pk_bg : bg;
    } else {
        atomic_fetch_add_explicit(&g_pk_reg, 1, memory_order_seq_cst);
        atomic_fetch_add_explicit(&dm_fast_svc_slow, 1u, memory_order_seq_cst);
    }
    _Atomic uint32_t *pword = bg ? &g_pk_bg_word : &g_pk_word;
    uint32_t snap = atomic_load_explicit(pword, memory_order_acquire);
    if (me && !fresh && snap != me->pk_v) {
        me->pk_v = snap;
        return 1;
    }
    uint64_t dl = dm_cntvctss() + ticks;
    int timed_out = 0;
    for (;;) {
        uint32_t wcur = dm_wfe_once32(pword, snap, dl);
        if (wcur != snap) {
            if (me) me->pk_v = wcur;
            break;
        }
        if (dm_cntvctss() >= dl) {
            if (me) me->pk_v = wcur;
            timed_out = 1;
            break;
        }
    }
    if (!me) {
        atomic_fetch_sub_explicit(&g_pk_reg, 1, memory_order_relaxed);
        atomic_fetch_sub_explicit(&dm_fast_svc_slow, 1u, memory_order_release);
    }
    if (timed_out) thr_note_spin_waste(wait_ns);
    return 1;
#else
    (void)me;
    (void)wait_ns;
    return 0;
#endif
}
static inline int short_sleep_wfet(thr_t *me, int64_t short_ns) {
    if (short_ns < SHORT_WFET_MIN_NS || !me || me->ys_n < 2 || !yield_wfet_on()) return 0;
    uint64_t cap_ns = dm_spin_scale_thermal(SHORT_WFET_CAP_NS);
    if (!cap_ns) return 0;
    uint64_t wait_ns = (uint64_t)short_ns < cap_ns ? (uint64_t)short_ns : cap_ns;
    if (!wfet_wait_progress_ns(me, wait_ns)) return 0;
    atomic_fetch_add_explicit(&g_short_wfet_n, 1, memory_order_relaxed);
    return 1;
}
static inline int barrier_spin_wfet(thr_t *me) {
    if (!me || !ystorm_mode() || me->ys_n < 3 || !yield_wfet_on()) return 0;
    uint64_t wait_ns = dm_spin_scale_thermal(BARRIER_WFET_NS);
    if (!wait_ns) return 0;
    if (!wfet_wait_progress_ns(me, wait_ns)) return 0;
    atomic_fetch_add_explicit(&g_barrier_wfet_n, 1, memory_order_relaxed);
    return 1;
}
// Track up to cap distinct signatures in MRU order without duplicate eviction (upstream 7ce52bbc0).
static inline int yrun_sig_match(uint64_t *arr, uint8_t *cnt, int cap, int same, uint64_t sig) {
    if (!same) { arr[0] = sig; *cnt = 1; return 0; }
    int n = *cnt < cap ? *cnt : cap;
    for (int i = 0; i < n; i++) {
        if (arr[i] == sig) {
            for (int j = i; j > 0; j--) arr[j] = arr[j - 1];
            arr[0] = sig;
            return 1;
        }
    }
    if (n < cap) n++;
    *cnt = (uint8_t)n;
    for (int j = n - 1; j > 0; j--) arr[j] = arr[j - 1];
    arr[0] = sig;
    return 0;
}
static void thr_yield_ns(thr_t *me, const uint64_t *regs, int64_t short_ns) {
    if (!me) { sched_yield(); return; }
    uint64_t y0 = now_ns(), sig = yield_sig(regs);
    int clk_read = dm_clock_reads != me->yrun_clk;
    int masked = 0;
    uint64_t tsig = clk_read ? yield_sig_ticks(regs, &masked) : sig;
    uint64_t spv = 0, spg = 0; volatile void *spw = me->ep_word && me->ep_kind == 1 ? syncpoll_take(me, &spv, &spg, y0) : NULL;   // the GPU sync it just polled: a back-off or park waits for its fence
    int same = me->yrun_svc + 1 == me->nsvc;   // no other SVC since the thread's last step
    int consec_yield = same && me->yrun_yield && me->yrun_yield == me->nsvc;   // previous step was also a yield (not poll_wait_end)
    int seen_sig = same && (me->yrun_sig == sig || me->yrun_sig2 == sig);
    if (!seen_sig && same) {
        for (int i = 0; i < me->yrun_ysign; i++) if (me->yrun_ysigs[i] == sig) { seen_sig = 1; break; }
    }
    int tsig_hit = 0;
    if (!same) {
        me->yrun_tsign = 0;
        if (clk_read && masked) tsig_hit = yrun_sig_match(me->yrun_tsigs, &me->yrun_tsign, YRUN_TSIGS, 0, tsig);
    } else if (clk_read && masked) {
        tsig_hit = yrun_sig_match(me->yrun_tsigs, &me->yrun_tsign, YRUN_TSIGS, me->yrun_tsign > 0, tsig);
    }
    int moved = same && !seen_sig;   // the loop moved on since its recent yield signatures (period 1..YRUN_SIGS repeating barriers stay !moved)
    int tick_poll = 0;
    if (moved && clk_read && masked && tsig_hit) { moved = 0; tick_poll = 1; }
    int work_stream = 0;
    if (consec_yield && moved && yield_work_step(me, regs)) {
        if (me->yrun_work_n < 255) me->yrun_work_n++;
        work_stream = me->yrun_work_n >= 4;
    } else {
        me->yrun_work_n = 0;
    }
    me->yrun_lr = regs[30];
    memcpy(me->yrun_x, &regs[19], sizeof me->yrun_x);
    int clock = g_yield_clock && consec_yield && !moved && clk_read && !tick_poll;   // consecutive yields whose pass read the clock
    int clkread = same && clk_read;   // the pass read the clock, its registers moved or not: a wait for a time, never parked (DM_YIELD_PARK)
    THR_STAT_ADD(me->nyield, 1); if (!same || moved) me->yrun_t0 = y0; me->yrun_svc = me->nsvc; me->yrun_yield = me->nsvc + 1;
    if (!same) { me->yrun_sig = sig; me->yrun_sig2 = 0; }
    else if (me->yrun_sig != sig) { me->yrun_sig2 = me->yrun_sig; me->yrun_sig = sig; }
    me->yrun_clk = dm_clock_reads;
    if (!same) { me->yrun_ysigs[0] = sig; me->yrun_ysign = 1; me->yrun_ysigi = 1; }
    else if (!seen_sig) { me->yrun_ysigs[me->yrun_ysigi++ & (YRUN_SIGS - 1)] = sig; if (me->yrun_ysign < YRUN_SIGS) me->yrun_ysign++; }
    // A yield that follows another SVC (!same) or real guest work (>= YS_BRIDGE_NS) is progress for a parked thread: a worker back from a blocking wait or a real job with no SVC
    // wakes waiters immediately, while a brief 2-20 µs barrier scan, post-park wakeup latency, or OS preemption on consecutive yields does not cause a thundering-herd wake storm
    uint64_t ygap = (same && me->ys_ret && y0 >= me->ys_ret) ? y0 - me->ys_ret : UINT64_MAX;
    if (!same || ygap >= YS_BRIDGE_NS) park_progress();
    uint64_t st = 0, sl0 = THR_STAT_LOAD(me->nbackoff) + THR_STAT_LOAD(me->nstsleep) + THR_STAT_LOAD(me->npark), pk0 = THR_STAT_LOAD(me->npark);   // st: 0 unless DM_YIELD_STORM sleeps; sl0: whether this yield sleeps (a back-off, clock wait, storm sleep or park)
    int pk = 0;
    if (work_stream) {
        ystorm_close(me);
        me->ys_svc = me->nsvc; me->ys_t0 = y0; me->ys_in = 0; me->ys_n = 1; me->ys_bridged = 0; me->ys_parked = 0;
        park_reg(me, 0);
    } else {
        st = ystorm_note(me, y0, moved);
        pk = park_check(me, y0, clkread);   // DM_YIELD_PARK: park instead of a storm sleep, a sched_yield or returning at once
    }
    int wfet_halted = 0;
    if (clock) { THR_STAT_ADD(me->nclkyield, 1); clock_wait(me, sig, y0, g_yield_clock == 2 && !dm_detclock_enabled()); }
    else if (!moved) { uint64_t bo = yield_backoff_ns(y0 - me->yrun_t0, tick_poll && g_yield_clock != 0); if (pk) { if (!syncpoll_yield(me, park_cap_ns_for(me), 1, spw, spv, spg)) park_yield(me); } else if (bo) { if (!syncpoll_yield(me, bo, 0, spw, spv, spg)) backoff_sleep(me, bo); } else if (st) ystorm_sleep(me, st); else if (barrier_spin_wfet(me)) wfet_halted = 1; else { THR_STAT_ADD(me->nsched, 1); sched_yield(); } }   // prefer DM_YIELD_PARK over nanosleep back-off when spin_q8 drops, else back-off, storm sleep, or bounded barrier WFET before sched_yield
    else { THR_STAT_ADD(me->nmoved, 1); if (pk) { if (!syncpoll_yield(me, park_cap_ns_for(me), 1, spw, spv, spg)) park_yield(me); } else if (st) ystorm_sleep(me, st); else if (short_ns > 0) wfet_halted = short_sleep_wfet(me, short_ns); else if (!short_ns && me->ys_n >= 4 && !work_stream) wfet_halted = barrier_spin_wfet(me); }
    me->ys_parked = (THR_STAT_LOAD(me->npark) != pk0);
    if (me->pk_reg) me->pk_v = atomic_load(me->pk_bg ? &g_pk_bg_word : &g_pk_word);   // the snapshot the next park waits on, taken before the loop looks at its condition again
    me->poll_ret = me->ys_ret = now_ns();
    me->ys_d = (wfet_halted || THR_STAT_LOAD(me->nbackoff) + THR_STAT_LOAD(me->nstsleep) + THR_STAT_LOAD(me->npark) != sl0) ? 0 : me->poll_ret - y0;   // the yield's host time, for the tight run's CPU time; none of a yield that slept or halted in WFET
    if (me->ys_d > YS_GAP_NS) me->ys_d = YS_GAP_NS;   // at most 2 µs: a sched_yield returns in about 0.1 µs on its core, so the rest is time off the core (busy cores), not CPU time
    if (clock && sig == me->cw_sig) me->cw_last = me->poll_ret;
    if (me->handle == 0x1001) { main_yield_add(&g_main_yield.ns, me->poll_ret - y0); main_yield_add(&g_main_yield.n, 1); }
}
static void thr_yield(thr_t *me, const uint64_t *regs) { thr_yield_ns(me, regs, 0); }
// Clock waits: a run of yields whose passes read the system clock waits for a time, not for another thread's handoff, so it has no 2 ms start of plain yields (yield_backoff_ns).
// Three Houses' frame limiter (main+0x5be430: yield, read the tick, until 60/fps ticks of 1/59.94 s have passed since the last frame end) made about 9,700 plain yields a frame on a
// performance core with the start. Backing off from the first yield alone took its CPU energy on the Mac from 0.3-0.8 to 0.2-0.35 W, but its frames still took 16.8 ms instead of 16.68
// (59.5 fps): the back-off cannot know the deadline, so each wait ended up to 250 µs late (nanosleep's slack adds a quarter); a 100 µs cap made it 16.73 ms at 0.6-1.0 W.
// A wait that ends at a steady period knows its deadline, though: its last end plus the period. The loop followed (one per thread, by its x19–x28) learns the period from the times its
// waits end (after their last yield); after three periods in a row within CW_TOL of each other, a wait sleeps on time (sleep_precise) from its first clock yield to CW_MARGIN before the
// predicted end, polls with plain yields from there for 2 CW_MARGIN, and then backs off from that point. A wait that ends at the first poll after such a sleep may have ended late.
// The first time, the period is taken 2 CW_MARGIN shorter: one learned from waits the back-off ended carries their lateness, which is more than CW_MARGIN; the second time in a row
// the period changed (a game going from 30 to 60) and is learned again, so such a change costs two late waits. A prediction that comes too early (the period got longer) only costs
// the polls and back-off sleeps until the end, and that wait's end teaches the new period. The loop followed changes once it has not ended a wait for a second while another clock
// wait runs; until then the other wait backs off from its own start and leaves what is known of the followed one as it is. Three Houses without its old per-build cut (its limiter
// made to sleep) on the Mac: 59.8-60.0 fps, frame p50 16.67-16.81 ms, 0.09-0.16 W of CPU (with the cut 16.68 ms, 0.11-0.49 W). make -C dm/host/tests build/t_clockwait
// checks the cases on a test clock
#define CW_MARGIN 150000   // ns before the predicted end where the sleep stops (sleep_precise ends within 20 µs)
#define CW_TOL 250000      // two periods within this are the same
static void clock_wait(thr_t *me, uint64_t sig, uint64_t now, int predict) {
    if (me->cw_run != me->yrun_t0) {   // the run's first clock yield (its second yield: the first follows another SVC)
        if (sig != me->cw_sig) {
            if (me->cw_sig && now - me->cw_last < 1000000000ull) { yield_for(me, now - me->yrun_t0, 1); return; }   // another clock wait: the followed loop is still in use
            me->cw_sig = sig; me->cw_end = me->cw_per = me->cw_per2 = 0; me->cw_ok = me->cw_pred = me->cw_trip = 0;
        } else {
            if (me->cw_pred && !me->cw_after) {   // the last wait ended at the first poll after its predicted sleep: maybe late
                // once: the period learned from waits the back-off ended carries their lateness (up to 250 µs, and nanosleep's quarter): predict it shorter;
                // twice in a row: the period changed, learn it again
                if (me->cw_trip++ || me->cw_per < 4 * CW_MARGIN) { me->cw_ok = 0; me->cw_trip = 0; }
                else { me->cw_per -= 2 * CW_MARGIN; me->cw_per2 = 0; }
            } else if (me->cw_end) {
                me->cw_trip = 0;
                uint64_t per = me->cw_last - me->cw_end;
                me->cw_ok = me->cw_per && per + CW_TOL > me->cw_per && per < me->cw_per + CW_TOL ? me->cw_ok + (me->cw_ok < 3) : 0;
                me->cw_per2 = me->cw_per; me->cw_per = per;
            }
            me->cw_end = me->cw_last;
        }
        me->cw_run = me->yrun_t0;
        me->cw_pred = me->cw_after = 0;
        if (predict && me->cw_ok >= 3) {
            uint64_t per = me->cw_per2 && me->cw_per2 < me->cw_per ? me->cw_per2 : me->cw_per, dl = me->cw_end + per;   // the shorter of the last two periods
            if (dl > now + 2 * CW_MARGIN) {
                THR_STAT_ADD(me->nbackoff, 1); THR_STAT_ADD(me->ncwpred, 1); me->sleeping = 1; sleep_precise(dl - CW_MARGIN); me->sleeping = 0;
                me->cw_pred = 1; me->cw_wake = now_ns(); return;
            }
        }
    } else if (me->cw_pred) {   // polling after the predicted sleep
        me->cw_after++;
        uint64_t past = now > me->cw_wake ? now - me->cw_wake : 0;
        if (past < 2 * CW_MARGIN) { THR_STAT_ADD(me->nsched, 1); sched_yield(); } else yield_for(me, past - 2 * CW_MARGIN, 1);
        return;
    }
    yield_for(me, now - me->yrun_t0, 1);
}
// Spin waits (patch_nso.py "Spin waits"): a guest loop that polls memory with no SVC, which the rewriter has made go through a spin gate on every pass after the first. On the Switch
// such a poll costs nothing while another thread of its core has work (a higher-priority one preempts it); here it takes a host core from the threads doing the work: Paper Mario:
// The Thousand-Year Door's three job workers (main+0xa8e680) spun at 94% of a core each in Rogueport on an iPhone, which ran at 24 fps. The gate alone slows the poll down, and on the
// Mac that was the whole gain (the workers' CPU fell about tenfold, see docs/development.md): most waits are short handoffs between workers. A wait (passes with no SVC between them
// and at most SPIN_GAP_NS of guest work between two) therefore polls on for its first DM_SPIN_POLL µs (2000, the yield back-off's start), and then sleeps as a run of yields does
// (yield_backoff_ns, DM_YIELD_BACKOFF), which leaves the core to the threads doing the work. A sched_yield on every pass instead (DM_SPIN_POLL=0) raised the Mac's frame p95 by 2-5 ms,
// as a yield there hands the core to other processes. DM_SPIN=0: no sleeps either. gate = the gate's address, site = the loop head (module offset)
#define SPIN_GAP_NS 20000
// Pure clock-polling spin loops (cntpct_el0 / svc GetSystemTick with no YieldThread or spin-wait gate):
// a guest loop that polls the system counter without yielding burns a host core and, on fast Apple Silicon, can read
// delta_ticks == 0 or 1 (~52 ns at 19.2 MHz) so integer conversions to coarser units (e.g. Transistor's MonoGame Game.Tick
// at main+0x3cf138 converting delta_ticks to 10 MHz C# TimeSpan ticks via trunc(dt * 10 / 19.2) and unconditionally advancing
// prev_ticks) discard almost every tick and stretch a 16.67 ms wait to ~833 ms.
// Fast path: checking site, nsvc and gap <= CLK_POLL_GAP_NS keeps ordinary clock reads off any register hashing or sleep.
// Once CLK_POLL_MIN consecutive polls at the same site keep identical x19-x29 (with live dm_clock_ticks masked), the thread
// backs off with yield_for(..., clock=1), respecting DM_YIELD_CLOCK and DM_YIELD_BACKOFF, eliminating tick truncation and idle CPU burn.
#define CLK_POLL_GAP_NS 10000
#define CLK_POLL_MIN 16
#define DM_CLOCK_POLL_DEFINED 1
void dm_clock_poll(uint64_t site, const uint64_t *regs) {
    if (!g_yield_clock || !g_bo_cap) return;
#ifndef DM_GAME_CLOCK_POLL
#define DM_GAME_CLOCK_POLL 0
#endif
    static int g_cp_en = -1;
    if (g_cp_en < 0) { const char *e = getenv("DM_CLOCK_POLL"); g_cp_en = e ? atoi(e) != 0 : DM_GAME_CLOCK_POLL; }
    if (!g_cp_en) return;
    thr_t *me = pthread_getspecific(g_keythr);
    if (!me) return;
    uint64_t now = now_ns();
    if (site != me->clk_site || me->clk_svc != me->nsvc || now < me->clk_ret || now - me->clk_ret > CLK_POLL_GAP_NS) {
        me->clk_site = site; me->clk_svc = me->nsvc; me->clk_run = 0; me->clk_ret = now;
        return;
    }
    uint64_t sig = fnv_mix(yield_sig_ticks(regs, NULL), regs[29]);
    if (!me->clk_run || sig != me->clk_sig) {
        me->clk_sig = sig; me->clk_t0 = now; me->clk_run = 1; me->clk_ret = now;
        return;
    }
    if (me->clk_run < CLK_POLL_MIN) me->clk_run++;
    if (me->clk_run >= CLK_POLL_MIN && !dm_detclock_enabled()) {
        THR_STAT_ADD(me->nyield, 1); THR_STAT_ADD(me->nclkyield, 1);
        yield_for(me, now - me->clk_t0, 1);
        me->clk_ret = now_ns();
    } else {
        me->clk_ret = now;
    }
}
void dm_spin_wait(uint64_t gate, uint64_t site) {
    thr_t *me = thr_self();
    if (!me) return;
    uint64_t now = now_ns();
    if (me->srun_svc != me->nsvc || now - me->spin_ret > SPIN_GAP_NS) { if (me->pk_reg) park_reg(me, 0); me->srun_t0 = now; me->srun_n = 0; }   // a new wait
    me->srun_svc = me->nsvc; me->srun_n++; THR_STAT_ADD(me->nspin, 1);
    if (site != THR_STAT_LOAD(me->spin_site) || !__atomic_load_n(&me->spin_mod, __ATOMIC_RELAXED)) { const module_t *m = module_of((void *)gate); __atomic_store_n(&me->spin_mod, m ? m->name : "?", __ATOMIC_RELAXED); __atomic_store_n(&me->spin_site, site, __ATOMIC_RELAXED); }
    if (g_spin_on) {
        uint64_t el = now >= me->srun_t0 ? now - me->srun_t0 : 0;
        uint64_t poll_ns = dm_spin_scale_thermal(g_spin_poll_ns);
        if (el >= poll_ns) {
            THR_STAT_ADD(me->nyield, 1);
            uint64_t pk_start = dm_spin_scale_thermal(atomic_load_explicit(&g_pk_start, memory_order_relaxed));
            if (park_mode() && (dm_thermal_fast() >= 2 || el >= pk_start || !yield_backoff_ns(el, 0))) {
                if (park_reg(me, 1)) me->pk_v = atomic_load(me->pk_bg ? &g_pk_bg_word : &g_pk_word);
                park_yield(me);
                if (me->pk_reg) me->pk_v = atomic_load(me->pk_bg ? &g_pk_bg_word : &g_pk_word);
            } else {
                yield_for(me, el, 0);
            }
        } else if (me->srun_n >= 4 && el >= 4000) {
            if (!wfet_wait_progress_ns(me, 2000)) {
                uint64_t gap = (me->spin_ret && now > me->spin_ret) ? (now - me->spin_ret) : 0ull;
                if (gap && gap <= SPIN_GAP_NS) thr_note_spin_waste(gap);
            }
        }
    }
    me->spin_ret = now_ns();
}
// Short timed waits as polls. A wait with a timeout under 20 µs (a condition variable, WaitSynchronization or WaitForAddress) that times out is a poll, as a SleepThread that short is
// (case 0x0B): Hyrule Warriors: Definitive Edition (KTGL, SDK 3.5.1) waits out its frames in two such loops, its main thread with TimedWaitEvent(30 ns) and SleepThread(1 µs) in turn
// (main+0x2acdc0; 3,400 passes a frame at 60 fps), its update thread with TimedWaitEvent(500 ns) alone (main+0x2ad224). The waits were SVCs between the yields, so every yield began a new run
// and the back-off never started: 4.6 W of CPU on the Mac in its first battle. Such a wait is now a step of the run of yields: it continues the run when the SVC before it was one of the
// run's steps and under SPIN_GAP_NS of guest work came after it (as for spin waits; a loop that works between its waits starts a new run each time), and once the run has lasted the
// back-off's start its timeout becomes the back-off's sleep (yield_backoff_ns), which, unlike the sleep, ends at once when the wait is signalled. The yields' register test does not
// apply: at the SVC the SDK's own frames hold the time left (SDK 3.5.1 InternalConditionVariableImplByHorizon::TimedWait, x21). → the timeout to wait with
static int64_t poll_wait_begin(thr_t *me, int64_t ns) {
    if (ns <= 0 || ns >= 20000 || !me) return ns;
    uint64_t now = now_ns();
    if (me->yrun_svc + 1 != me->nsvc || now - me->poll_ret > SPIN_GAP_NS) {
        me->yrun_t0 = now; me->yrun_sig = 0; me->yrun_sig2 = 0;
        me->yrun_ysign = 0; me->yrun_ysigi = 0; me->yrun_tsign = 0;
    }   // a new run
    me->yrun_svc = me->nsvc;
    uint64_t bo = yield_backoff_ns(now - me->yrun_t0, 0);
    if (bo <= (uint64_t)ns) return ns;
    THR_STAT_ADD(me->nyield, 1); THR_STAT_ADD(me->nbackoff, 1);   // counted as a yield that backed off (the power line)
    return (int64_t)bo;
}
// After the wait (ns: the guest's timeout; regs: the guest registers at the SVC; target_sig: the wait's target and caller lr): a signalled wait ends the run, the loop moves on.
// Zero-timeout waits as polls too. Horizon answers a wait with a timeout of 0 at once, TimedOut while the condition holds (mesosphere's WaitIfEqual / WaitIfLessThan,
// WaitSynchronization and the condition variable's wait, which still releases the lock), and so does the host. A loop of them that makes no progress waits for another thread:
// an audio thread of 01007ED02424E000 made 4.7 million WaitForAddress(wait if equal, timeout 0) calls a second, a whole host core at 4 W of CPU (issue #1768), and LucaSystem's
// PreLoad thread calls TimedWaitLightEvent(ev, 0) → WaitForAddress(wait if equal, timeout 0) ~6.5 million times a second (PR #3336). A zero-timeout poll that times out is a
// step of the run of yields, by the yields' rules (thr_yield): it continues the run when the SVC before it was one of the run's steps, under SPIN_GAP_NS of guest work came
// after it, and the caller's signature matches one of the last two steps'. Unlike tail-branch YieldThread, non-tail-call SDK wrappers (TryWaitSystemEvent, TryWaitInterProcessEvent,
// TryWaitThread, TimedWaitLightEvent) save and overwrite x19–x21+ with constants (0xea01, 1, 0xec01), hiding moving caller indices and targets; mixing target_sig (SVC,
// address/type/value or handle list, and lr) distinguishes polling distinct objects even when x19–x28 look identical. poll_wait_end does not set yrun_yield so a zero-timeout wait
// cannot leak a stale yrun_clk into clock_wait on a subsequent yield. Once the run has lasted the back-off's start (2 ms), the thread sleeps the back-off after the poll
// (backoff_sleep), then answers TimedOut. A sleep, not a longer wait as poll_wait_begin makes: the thread is never a waiter, so it takes no wake that a signal with a count means
// for a real waiter, never inflates SignalToAddress type 2's waiter count, never consumes CancelSynchronization, and the answer stays Horizon's. A poll that does not time out ends the run
static void poll_wait_end(thr_t *me, int64_t ns, int64_t r, const uint64_t *regs, uint64_t target_sig) {
    if (ns < 0 || ns >= 20000 || !me) return;
    if (r != R_TIMEOUT) { me->yrun_svc = 0; return; }
    if (ns) { me->poll_ret = now_ns(); return; }
    uint64_t now = now_ns(), sig = fnv_mix(yield_sig(regs), target_sig);
    int same = me->yrun_svc && me->yrun_svc + 1 == me->nsvc && now >= me->poll_ret && now - me->poll_ret <= SPIN_GAP_NS;
    int hit = same && (me->yrun_sig == sig || me->yrun_sig2 == sig);
    if (!same || !hit) me->yrun_t0 = now;   // a new run: another SVC or guest work came between, or the loop moved on
    me->yrun_svc = me->nsvc;
    if (!same) { me->yrun_sig = sig; me->yrun_sig2 = 0; }
    else if (me->yrun_sig != sig) { me->yrun_sig2 = me->yrun_sig; me->yrun_sig = sig; }
    uint64_t bo = yield_backoff_ns(now - me->yrun_t0, 0);
    if (bo) { THR_STAT_ADD(me->nyield, 1); backoff_sleep(me, bo); }   // counted as a yield that backed off (the power line)
    me->poll_ret = now_ns();
}
// Short sleeps as polls. A loop that sleeps a few tens of microseconds between checks of a flag polls: on the Switch such a sleep costs little, here each one wakes a host
// core. Unity 6's job workers do it while idle (Hollow Knight: Silksong, main+0xbd99e0: SleepThread of a global 25 µs between looks at the job queue, or a yield, by another global),
// about 25,000 times a second from one worker, which kept a performance core awake (CPU 22% of a core, 29,000 wakeups a second on the Mac). A sleep shorter than the back-off's
// longest sleep (yield_backoff_cap, 250 µs; DM_YIELD_BACKOFF sets both) is a step of the run of yields, as a short timed wait is (poll_wait_begin): it continues the run when the SVC
// before it was one of the run's steps and under SPIN_GAP_NS of guest work came after it, and once the run has lasted the back-off's start (2 ms) it sleeps the back-off's length
// when that is longer (one nanosleep). A loop that does work between its sleeps starts a new run each time, and the first 2 ms of a wait (a handoff between threads) keep the
// guest's own sleep. Not a clock wait (clock_wait): a loop that sleeps until a time it reads is lengthened the same way, up to the cap late (no such game is known)
void dm_guest_sleep_ns(int64_t ns);
static void poll_sleep(thr_t *me, int64_t ns) {
    if (me->pk_reg) park_reg(me, 0);
    uint64_t now = now_ns();
    if (me->yrun_svc + 1 != me->nsvc || now - me->poll_ret > SPIN_GAP_NS) {
        me->yrun_t0 = now; me->yrun_sig = 0; me->yrun_sig2 = 0;
        me->yrun_ysign = 0; me->yrun_ysigi = 0; me->yrun_tsign = 0;
    }   // a new run
    me->yrun_svc = me->nsvc;
    uint64_t bo = yield_backoff_ns(now - me->yrun_t0, 0);
    if (bo > (uint64_t)ns) { THR_STAT_ADD(me->nyield, 1); backoff_sleep(me, bo); }
    else dm_guest_sleep_ns(ns);
    me->poll_ret = now_ns();
}
// The threads that yielded or passed through spin waits most since the last call (the power line every 300 frames, hle_nvn.c): at most two, and with DM_YIELD_STORM on a third.
// DM_YIELD_STORM=0: "handle name N times (back-off sleeps M)", ranked by N, the yields (spin wait passes that yielded among them), with the clock waits' yields among them
// ("; clock waits C"), the spin wait passes and the last one's site ("; spin passes K, last at main+0x…").
// Otherwise (count, the default, or sleep) two ranked by the headline, the CPU time in tight runs of yields (ystorm_note), and the thread with the most yields, spin passes and short
// SleepThread calls when it is not one of them (spin passes and back-off yields are in no tight run, and Paper Mario TTYD's spinning job workers would drop out): "handle name T ms in tight runs (N yields: moved on Y,
// sched_yield Q; SleepThread ≤20.1 µs S; back-off sleeps M; yield storms R", in sleep mode "; storm sleeps Z", then the clock waits and spin passes as above; N counts the 0 / -1 / -2
// yields, spin wait passes that yielded and short timed waits or sleeps the back-off stretched (poll_wait_begin, poll_sleep), S the short SleepThread calls apart; Q every sched_yield
// of the thread's yields and spin waits. The line ends with every thread's tight runs that ended, by length, and their CPU time in all
void dm_yield_top(char *out, size_t n) {
    typedef struct { thr_t *t; uint64_t y, bo, ck, pr, sp, k, mv, ns, sl, tn, sq, sh, pk, pw, pn; } row;
    row top[3] = {{0}};   // [2]: the most yields (k), shown when not among the first two
    int mode = ystorm_mode(), park = mode && park_mode(); uint64_t hist[6] = {0}, tight = 0;
    g_lock();
    for (thr_t *t = g_all; t; t = t->all) {
        uint64_t ny = THR_STAT_LOAD(t->nyield), nb_ = THR_STAT_LOAD(t->nbackoff), nck = THR_STAT_LOAD(t->nclkyield),
                 npr = THR_STAT_LOAD(t->ncwpred), nsp = THR_STAT_LOAD(t->nspin), nmv = THR_STAT_LOAD(t->nmoved),
                 nst = THR_STAT_LOAD(t->nstorm), nsl = THR_STAT_LOAD(t->nstsleep), tns = THR_STAT_LOAD(t->tight_ns),
                 nsq = THR_STAT_LOAD(t->nsched), nsh = THR_STAT_LOAD(t->nshort), npk = THR_STAT_LOAD(t->npark),
                 npw = THR_STAT_LOAD(t->npark_woke), pns = THR_STAT_LOAD(t->park_ns);
        row r = {t, ny - t->nyield_seen, nb_ - t->nbackoff_seen, nck - t->nclkyield_seen, npr - t->ncwpred_seen, nsp - t->nspin_seen, 0,
                 nmv - t->nmoved_seen, nst - t->nstorm_seen, nsl - t->nstsleep_seen, tns - t->tight_ns_seen, nsq - t->nsched_seen, nsh - t->nshort_seen,
                 npk - t->npark_seen, npw - t->npark_woke_seen, pns - t->park_ns_seen};
        t->npark_seen = npk; t->npark_woke_seen = npw; t->park_ns_seen = pns;
        r.y -= r.sh < r.y ? r.sh : r.y;   // the short SleepThread calls apart from the yields
        r.k = r.y + r.sp + r.sh; tight += r.tn;
        t->nyield_seen = ny; t->nbackoff_seen = nb_; t->nclkyield_seen = nck; t->ncwpred_seen = npr; t->nspin_seen = nsp;
        t->nmoved_seen = nmv; t->nstorm_seen = nst; t->tight_ns_seen = tns; t->nstsleep_seen = nsl; t->nsched_seen = nsq; t->nshort_seen = nsh;
        for (int i = 0; i < 6; i++) { uint64_t hv = THR_STAT_LOAD(t->ys_hist[i]); hist[i] += hv - t->ys_hist_seen[i]; t->ys_hist_seen[i] = hv; }
        // ranked by the CPU time in tight runs (then the yields) unless DM_YIELD_STORM=0
        #define YT_GT(a, b) (mode ? (a).tn > (b).tn || ((a).tn == (b).tn && (a).k > (b).k) : (a).k > (b).k)
        if (YT_GT(r, top[0])) { top[1] = top[0]; top[0] = r; }
        else if (YT_GT(r, top[1])) top[1] = r;
        #undef YT_GT
        if (mode && r.k > top[2].k) top[2] = r;
    }
    if (top[2].t == top[0].t || top[2].t == top[1].t) top[2].t = NULL;
    size_t o = 0; char nb[32];
    for (int i = 0; i < 3 && o < n; i++) {
        const row *r = &top[i];
        if (!r->t || !(r->k || r->tn)) continue;
        if (!mode) o += snprintf(out + o, n - o, "%s%#x '%s' %llu times (back-off sleeps %llu", o ? ", " : "", r->t->handle, thr_name(r->t, nb, sizeof nb), (unsigned long long)(r->y + r->sh), (unsigned long long)r->bo);
        else o += snprintf(out + o, n - o, "%s%#x '%s' %.1f ms in tight runs (%llu yields: moved on %llu, sched_yield %llu; SleepThread ≤20.1 µs %llu; back-off sleeps %llu; yield storms %llu",
                           o ? ", " : "", r->t->handle, thr_name(r->t, nb, sizeof nb), r->tn / 1e6, (unsigned long long)r->y, (unsigned long long)r->mv, (unsigned long long)r->sq,
                           (unsigned long long)r->sh, (unsigned long long)r->bo, (unsigned long long)r->ns);
        if (o < n && mode == 2) o += snprintf(out + o, n - o, "; storm sleeps %llu", (unsigned long long)r->sl);
        if (o < n && park) o += snprintf(out + o, n - o, "; parks %llu, woken %llu, %.1f ms", (unsigned long long)r->pk, (unsigned long long)r->pw, r->pn / 1e6);
        if (o < n && r->ck) o += snprintf(out + o, n - o, "; clock waits %llu, %llu of them slept to a predicted end", (unsigned long long)r->ck, (unsigned long long)r->pr);
        if (o < n && r->sp) { const char *sm = __atomic_load_n(&r->t->spin_mod, __ATOMIC_RELAXED); o += snprintf(out + o, n - o, "; spin passes %llu, last at %s+%#llx", (unsigned long long)r->sp, sm ? sm : "?", (unsigned long long)THR_STAT_LOAD(r->t->spin_site)); }
        if (o < n) o += ysite_text(r->t, out + o, n - o);   // DM_YIELD_SITES: its most sampled yield and short-sleep sites
        if (o < n) o += snprintf(out + o, n - o, ")");
    }
    if (atomic_load_explicit(&g_ysites, memory_order_relaxed) > 0) for (thr_t *t = g_all; t; t = t->all) if (t->ysites) memset(t->ysites, 0, YS_SITES * sizeof *t->ysites);   // every thread's window starts again
    g_unlock();
    if (!o && n) o = (size_t)snprintf(out, n, "none");
    if (mode && o < n) snprintf(out + o, n - o, "; tight runs ended, all threads: <10 µs %llu / <100 µs %llu / <500 µs %llu / <2 ms %llu / <10 ms %llu / longer %llu, %.1f ms of CPU in tight runs",
                                (unsigned long long)hist[0], (unsigned long long)hist[1], (unsigned long long)hist[2], (unsigned long long)hist[3], (unsigned long long)hist[4], (unsigned long long)hist[5], tight / 1e6);
}
// CPU time of the guest threads since the last call, by Switch priority band (<= 44: the main thread's level and above; 45-59; >= 60) and the three busiest threads with their priority.
// For the power line (hle_nvn.c power_line): it shows which threads a priority-to-QoS mapping would move and how much CPU they use. secs = the window length
void dm_thread_cpu(char *out, size_t n, double secs) {
    thr_t *top[3] = {0}; double d[3] = {0}, band[3] = {0};
    int e1 = g_qos_map ? g_qos_e1 : 44, e2 = g_qos_map ? g_qos_e2 : 59;
    int b2 = (e1 == e2 && e1 < 47) ? 47 : e2;   // when e1==e2 (e.g. iOS 43,43), split E-core utility into 44-47 (rel 0) and >=48 (rel -15)
    g_lock();
    for (thr_t *t = g_all; t; t = t->all) {
        if (!t->mport || t->exited) continue;
        thread_basic_info_data_t bi; mach_msg_type_number_t c = THREAD_BASIC_INFO_COUNT;
        if (thread_info(t->mport, THREAD_BASIC_INFO, (thread_info_t)&bi, &c) != KERN_SUCCESS) continue;
        uint64_t us = (uint64_t)(bi.user_time.seconds + bi.system_time.seconds) * 1000000u + (uint64_t)(bi.user_time.microseconds + bi.system_time.microseconds);
        double ms = t->cpu_seen_us && us > t->cpu_seen_us ? (us - t->cpu_seen_us) / 1e3 / secs : 0; t->cpu_seen_us = us;   // ms per second; a thread's first report only takes its baseline
        band[t->prio <= e1 ? 0 : t->prio <= b2 ? 1 : 2] += ms;
        for (int i = 0; i < 3; i++) if (ms > d[i]) { for (int j = 2; j > i; j--) { top[j] = top[j - 1]; d[j] = d[j - 1]; } top[i] = t; d[i] = ms; break; }
    }
    size_t o = (size_t)snprintf(out, n, "by guest priority ≤%d %.0f / %d–%d %.0f / ≥%d %.0f ms/s; top: ", e1, band[0], e1 + 1, b2, band[1], b2 + 1, band[2]); char nb[32];
    for (int i = 0; i < 3 && top[i] && o < n; i++)
        o += (size_t)snprintf(out + o, n - o, "%s%#x '%s' priority %d %.0f ms/s%s", i ? ", " : "", top[i]->handle, thr_name(top[i], nb, sizeof nb), top[i]->prio, d[i], top[i]->host_owned ? " (host-created)" : "");
    if (!top[0] && o < n) snprintf(out + o, n - o, "none");
    g_unlock();
}
// The host's wake sources since the last call, per second (the threads line every 300 frames, hle_nvn.c power_line): timed SleepThread calls by length with the three threads that
// slept most, sleep_precise calls and their nanosleep steps (SleepThread's, the host hooks' and the clock waits' predicted sleeps), same-core handoffs with their wait, how their waits
// ended (a spin, a wake by the held thread, or a 50 µs timer: the backstop's expiries, or DM_HANDOFF_WAIT=poll's sleeps; only the timers are wakeups), the three threads that waited
// most with the SVC of their last wait, how long the held thread ran before it blocked, the three threads that held others most, and the polls of service requests waiting for
// their starter. Only counts: what drives a process's wakeups (the power line) when no thread yields much. secs = the window length
void dm_wake_stats(char *out, size_t n, double secs) {
    static uint64_t pl[3], psc, pss, pho, phn, phs, psr, phsp, phcv;
    uint64_t hsp = atomic_load_explicit(&g_hspin_ok, memory_order_relaxed), hcv = atomic_load_explicit(&g_hcv_woken, memory_order_relaxed);
    uint64_t l[3], sc = atomic_load_explicit(&g_sp_calls, memory_order_relaxed), ss = atomic_load_explicit(&g_sp_steps, memory_order_relaxed), ho = atomic_load_explicit(&g_hpoll, memory_order_relaxed),
             hn = atomic_load_explicit(&g_preempt_n, memory_order_relaxed), hs = atomic_load_explicit(&g_preempt_ns, memory_order_relaxed), sr = atomic_load_explicit(&g_srpoll, memory_order_relaxed);
    for (int i = 0; i < 3; i++) l[i] = atomic_load_explicit(&g_sleep_len[i], memory_order_relaxed);
    if (!(secs > 0)) secs = 1;
    size_t o = (size_t)snprintf(out, n, "SleepThread < 1 ms %.0f / 1–5 ms %.0f / > 5 ms %.0f (top: ", (l[0] - pl[0]) / secs, (l[1] - pl[1]) / secs, (l[2] - pl[2]) / secs);
    thr_t *top[3] = {0}; uint64_t d[3] = {0}; char nb[32];
    g_lock();
    for (thr_t *t = g_all; t; t = t->all) {
        uint64_t nsl = THR_STAT_LOAD(t->nsleep), k = nsl - t->nsleep_seen; t->nsleep_seen = nsl;
        for (int i = 0; i < 3; i++) if (k > d[i]) { for (int j = 2; j > i; j--) { top[j] = top[j - 1]; d[j] = d[j - 1]; } top[i] = t; d[i] = k; break; }
    }
    for (int i = 0; i < 3 && top[i] && o < n; i++) {
        o += (size_t)snprintf(out + o, n - o, "%s%#x '%s' %.0f", i ? ", " : "", top[i]->handle, thr_name(top[i], nb, sizeof nb), d[i] / secs);
        if (top[i]->ssites && o < n) { size_t k = ssite_text(top[i], out + o, n - o); o += k; if (k && o < n) o += (size_t)snprintf(out + o, n - o, "]"); }   // DM_YIELD_SITES: its 1-5 ms sleeps' sites
    }
    if (atomic_load_explicit(&g_ysites, memory_order_relaxed) > 0) for (thr_t *t = g_all; t; t = t->all) if (t->ssites) memset(t->ssites, 0, YS_SITES * sizeof *t->ssites);   // every thread's window starts again
    g_unlock();
    if (!top[0] && o < n) o += (size_t)snprintf(out + o, n - o, "none");
    if (o < n) o += (size_t)snprintf(out + o, n - o, "); precise sleeps %.0f in %.0f nanosleep steps", (sc - psc) / secs, (ss - pss) / secs);
    {   // how late they ended (all calls, plus UI/IN split when DM_QOS_MAP is on), and the one-step sleep's share under DM_SLEEP_STEP
        static uint64_t plt, plth, pltn, poc, pos, pfb, pbr;
        uint64_t lt = atomic_load_explicit(&g_sp_late, memory_order_relaxed), lth = atomic_load_explicit(&g_sp_late_hi, memory_order_relaxed),
                 ltn = atomic_load_explicit(&g_sp_late_ns, memory_order_relaxed), mx = atomic_exchange_explicit(&g_sp_late_max, 0, memory_order_relaxed),
                 oc = atomic_load_explicit(&g_sp_one_calls, memory_order_relaxed), os_ = atomic_load_explicit(&g_sp_one_steps, memory_order_relaxed),
                 fb = atomic_load_explicit(&g_sp_fallback, memory_order_relaxed), br = atomic_load_explicit(&g_br_rescues, memory_order_relaxed);
        if (o < n) o += (size_t)snprintf(out + o, n - o, ", %.0f late by over %d µs, %.1f µs past the deadline on average, at most %.0f µs", (lt - plt) / secs, SP_LATE_NS / 1000,
                                         sc > psc ? (ltn - pltn) / 1e3 / (double)(sc - psc) : 0.0, mx / 1e3);
        if (g_qos_map && o < n) o += (size_t)snprintf(out + o, n - o, " (UI/IN %.0f)", (lth - plth) / secs);
        if (br != pbr && o < n) o += (size_t)snprintf(out + o, n - o, "; barrier rescues %.0f", (double)(br - pbr));
        if (sp_mode() && o < n) o += (size_t)snprintf(out + o, n - o, " (DM_SLEEP_STEP=%s: one-step %.0f in %.0f steps, %.0f late wakes sent a thread back to the loop)", sp_mode() == 1 ? "one" : "ab",
                                                      (oc - poc) / secs, (os_ - pos) / secs, (fb - pfb) / secs);
        plt = lt; plth = lth; pltn = ltn; poc = oc; pos = os_; pfb = fb; pbr = br;
    }
    {   // the acquire's display waits and the game's GPU waits that ended a handoff in progress (dm_thread_display_wait, dm_thread_gpu_wait)
        static uint64_t pdw, pgw; uint64_t dw = atomic_load_explicit(&g_dwait_held, memory_order_relaxed), gw = atomic_load_explicit(&g_gwait_held, memory_order_relaxed);
        static uint64_t phsn, psgw, psgn; uint64_t hsn = atomic_load_explicit(&g_hspin_ns, memory_order_relaxed), sgw = atomic_load_explicit(&g_sigpend_waits, memory_order_relaxed), sgn = atomic_load_explicit(&g_sigpend_ns, memory_order_relaxed);
        char sg[96] = ""; if (sgw != psgw) snprintf(sg, sizeof sg, "; thread frees that waited for a wake in flight %.1f (%.1f µs each)", (sgw - psgw) / secs, (sgn - psgn) / 1e3 / (double)(sgw - psgw));
        if (o < n) snprintf(out + o, n - o, "; same-core handoffs %.0f (%.1f ms/s): %.0f ended in a spin, %.0f woken, %.0f polls of 50 µs, %.0f ended by a display wait, %.0f by a GPU wait; spinning %.2f ms/s (%s); service-request polls %.0f%s",
                            (hn - phn) / secs, (hs - phs) / 1e6 / secs, (hsp - phsp) / secs, (hcv - phcv) / secs, (ho - pho) / secs, (dw - pdw) / secs, (gw - pgw) / secs, (hsn - phsn) / 1e6 / secs, dm_spin_wfet() ? "WFET" : "yield", (sr - psr) / secs, sg);
        pdw = dw; pgw = gw; phsn = hsn; psgw = sgw; psgn = sgn;
    }
    memcpy(pl, l, sizeof pl); psc = sc; pss = ss; pho = ho; phn = hn; phs = hs; psr = sr; phsp = hsp; phcv = hcv;
    {   // the event polls' sleeps (DM_NVN_EVPOLL_WAKE, evpoll_sleep), per second, once there were some: woken early by the event's publish, the event already written, found written at a
        // timer step (a plain store into the pool, which nothing publishes), timed out
        static uint64_t pe[5]; uint64_t ev[5]; for (int i = 0; i < 4; i++) ev[i] = atomic_load_explicit(&g_ep_n[i], memory_order_relaxed); ev[4] = atomic_load_explicit(&g_ep_nowait, memory_order_relaxed);
        size_t o3 = strlen(out);
        if (memcmp(ev, pe, sizeof pe) && o3 < n) snprintf(out + o3, n - o3, "; event polls (SleepThread after nvnEventGetValue) woken early %.0f, the event already written %.0f, found written at a timer %.0f, timed out %.0f%s",
                                                        (ev[EP_WOKEN] - pe[EP_WOKEN]) / secs, (ev[EP_READY] - pe[EP_READY]) / secs, (ev[EP_TIMER] - pe[EP_TIMER]) / secs, (ev[EP_SLEPT] - pe[EP_SLEPT]) / secs,
                                                        ev[4] != pe[4] ? " (some words the kernel would not wait on: slept)" : "");
        memcpy(pe, ev, sizeof pe); }
    {   // the sync polls' sleeps and yields (DM_NVN_SYNCPOLL_WAKE, syncpoll_sleep, syncpoll_yield), per second, once there were some: woken by the fence's completion, the fence already
        // reached, found reached at a timer step, timed out
        static uint64_t pq[2][4]; uint64_t q[2][4]; for (int k = 0; k < 2; k++) for (int i = 0; i < 4; i++) q[k][i] = atomic_load_explicit(&g_spw_n[k][i], memory_order_relaxed);
        size_t o3 = strlen(out);
        if (memcmp(q, pq, sizeof pq) && o3 < n) snprintf(out + o3, n - o3, "; GPU sync polls (a zero-timeout nvnSyncWait, then) sleeps woken by the fence %.0f, fence already reached %.0f, reached at a timer %.0f, timed out %.0f; yields woken %.0f, already %.0f, at a timer %.0f, timed out %.0f",
                                                        (q[0][EP_WOKEN] - pq[0][EP_WOKEN]) / secs, (q[0][EP_READY] - pq[0][EP_READY]) / secs, (q[0][EP_TIMER] - pq[0][EP_TIMER]) / secs, (q[0][EP_SLEPT] - pq[0][EP_SLEPT]) / secs,
                                                        (q[1][EP_WOKEN] - pq[1][EP_WOKEN]) / secs, (q[1][EP_READY] - pq[1][EP_READY]) / secs, (q[1][EP_TIMER] - pq[1][EP_TIMER]) / secs, (q[1][EP_SLEPT] - pq[1][EP_SLEPT]) / secs);
        memcpy(pq, q, sizeof pq); }
    {   // the allocator's retries and lock-word sleeps the profile names (alloc_retry_lr / alloc_wait_lr, alloc_retry_note), per second, once there were some
        static uint64_t par, paw; uint64_t ar = atomic_load_explicit(&g_ar_n, memory_order_relaxed), aw = atomic_load_explicit(&g_aw_n, memory_order_relaxed);
        size_t o3 = strlen(out);
        if ((ar != par || aw != paw) && o3 < n) snprintf(out + o3, n - o3, "; allocator retry sleeps %.0f (heap full), lock-word sleeps %.0f", (ar - par) / secs, (aw - paw) / secs);
        par = ar; paw = aw; }
    {   // the frame history sleeps (DM_VI_HISTORY_WAKE, vihist_sleep), per second, once there were some: woken by the frame's hand-on, already handed on, found at a timer step, slept out
        static uint64_t pv[4]; uint64_t v[4]; for (int i = 0; i < 4; i++) v[i] = atomic_load_explicit(&g_vh_n[i], memory_order_relaxed);
        size_t o3 = strlen(out);
        if (memcmp(v, pv, sizeof pv) && o3 < n) snprintf(out + o3, n - o3, "; frame history sleeps (SleepThread after a queued newest frame) woken by its hand-on %.0f, already handed on %.0f, at a timer %.0f, slept out %.0f",
                                                        (v[EP_WOKEN] - pv[EP_WOKEN]) / secs, (v[EP_READY] - pv[EP_READY]) / secs, (v[EP_TIMER] - pv[EP_TIMER]) / secs, (v[EP_SLEPT] - pv[EP_SLEPT]) / secs);
        memcpy(pv, v, sizeof pv); }
    { size_t o2 = strlen(out); thr_t *tw[3] = {0}, *th[3] = {0}; uint64_t dw[3] = {0}, dh[3] = {0};
      g_lock();
      for (thr_t *t = g_all; t; t = t->all) {
          uint64_t ho = THR_STAT_LOAD(t->nho), k = ho - t->nho_seen; t->nho_seen = ho;
          for (int i = 0; i < 3; i++) if (k > dw[i]) { for (int j = 2; j > i; j--) { tw[j] = tw[j - 1]; dw[j] = dw[j - 1]; } tw[i] = t; dw[i] = k; break; }
          k = t->nheld - t->nheld_seen; t->nheld_seen = t->nheld;
          for (int i = 0; i < 3; i++) if (k > dh[i]) { for (int j = 2; j > i; j--) { th[j] = th[j - 1]; dh[j] = dh[j - 1]; } th[i] = t; dh[i] = k; break; }
      }
      if (o2 < n) o2 += (size_t)snprintf(out + o2, n - o2, "; handoff waiters:");
      for (int i = 0; i < 3 && tw[i] && o2 < n; i++) o2 += (size_t)snprintf(out + o2, n - o2, " %#x '%s' p%d c%d m%#llx svc %#x %.0f/s", tw[i]->handle, thr_name(tw[i], nb, sizeof nb), tw[i]->prio, tw[i]->core, (unsigned long long)tw[i]->mask, __atomic_load_n(&tw[i]->ho_svc, __ATOMIC_RELAXED), dw[i] / secs);
      { static uint64_t ph[7]; uint64_t h[7]; for (int i = 0; i < 7; i++) h[i] = atomic_load(&g_ho_hist[i]);
        if (o2 < n) o2 += (size_t)snprintf(out + o2, n - o2, "; held thread blocked after <5 %.0f / <10 %.0f / <20 %.0f / <50 %.0f / <100 %.0f / <1000 %.0f / more %.0f µs per s",
            (h[0]-ph[0])/secs, (h[1]-ph[1])/secs, (h[2]-ph[2])/secs, (h[3]-ph[3])/secs, (h[4]-ph[4])/secs, (h[5]-ph[5])/secs, (h[6]-ph[6])/secs);
        memcpy(ph, h, sizeof ph); }   // every call, whether or not the text had room
      if (o2 < n) o2 += (size_t)snprintf(out + o2, n - o2, "; held for:");
      for (int i = 0; i < 3 && th[i] && o2 < n; i++) o2 += (size_t)snprintf(out + o2, n - o2, " %#x '%s' p%d c%d %.0f/s", th[i]->handle, thr_name(th[i], nb, sizeof nb), th[i]->prio, th[i]->core, dh[i] / secs);
      if (atomic_load_explicit(&g_tw_mode, memory_order_relaxed) > 0) {   // DM_TIMED_WAIT_STATS: the three threads with the most timed waits, by how they ended
          thr_t *tt[3] = {0}; uint64_t dt[3][2] = {{0}}, dn[3] = {0};
          for (thr_t *t = g_all; t; t = t->all) {
              uint64_t t0 = THR_STAT_LOAD(t->ntw[0]), t1 = THR_STAT_LOAD(t->ntw[1]), a = t0 - t->ntw_seen[0], b = t1 - t->ntw_seen[1], k = a + b; t->ntw_seen[0] = t0; t->ntw_seen[1] = t1;
              for (int i = 0; i < 3; i++) if (k > dn[i]) { for (int j = 2; j > i; j--) { tt[j] = tt[j - 1]; dn[j] = dn[j - 1]; dt[j][0] = dt[j - 1][0]; dt[j][1] = dt[j - 1][1]; } tt[i] = t; dn[i] = k; dt[i][0] = a; dt[i][1] = b; break; }
          }
          if (o2 < n) o2 += (size_t)snprintf(out + o2, n - o2, "; timed waits (20 µs or more):");
          for (int i = 0; i < 3 && tt[i] && o2 < n; i++) o2 += (size_t)snprintf(out + o2, n - o2, "%s %#x '%s' timed out %.0f / signalled %.0f a second", i ? "," : "", tt[i]->handle, thr_name(tt[i], nb, sizeof nb), dt[i][0] / secs, dt[i][1] / secs);
          if (!tt[0] && o2 < n) o2 += (size_t)snprintf(out + o2, n - o2, " none");
      }
      g_unlock(); }
}
// Sleep until dl (host monotonic ns) on time: macOS nanosleep / mach_wait_until carry timer slack; measured, 33 ms sleeps take about 36.4 ms, 5 ms take 6.1 ms, 1 ms take 1.26 ms (the same at any QoS).
// Metroid Dread's sound thread sleeps "33 ms minus this round's work" (main+0xf95b0), and on the host its period became 36.9 ms; cutscenes render a frame whenever the audio play position that thread updates moves, so they ran at about 27 fps (30 on the Switch).
// Each step sleeps only 3/4 of the remaining time (the slack is at most about 25%, so it never oversleeps), looping until within 20 µs: a 33 ms sleep takes about 4 system calls with an error of tens of microseconds, and nothing spins.
// The round's iPhone logs: 1 ms sleeps take about 2.4 steps, and these steps are 25-64 % of all host wakeups in 12 of 13 games (Xenoblade has none).
// DM_SLEEP_STEP=one (a diagnostic for a battery A/B; unset or loop: the loop alone, the default; ab: alternates with DM_AB's phases) first takes one step sized by what this thread's
// sleeps overshot so far (sp_one), then the loop for what is left, which is usually nothing, so most sleeps take one wakeup. A wake more than SP_LATE_NS past the deadline sends the
// thread back to the loop alone for its next SP_FALLBACK sleeps (only a sleep that took a one-step counts as one or falls back: under SP_ONE_MIN_NS the loop sleeps it all): Metroid Dread's sound thread and 27 fps cutscenes came from oversleeping, and the short sleepers are sound threads
// (Smash's nopus decode, Fortune's Weave's AS_Build). The threads line counts the late ends either way
static void sp_step(uint64_t s) {
    struct timespec ts = {(time_t)(s / 1000000000u), (long)(s % 1000000000u)}; nanosleep(&ts, 0);
    atomic_fetch_add_explicit(&g_sp_steps, 1, memory_order_relaxed);
}
// The one-step sleep's state, per thread: the overshoot ratio it plans for (woken after / asked, in 1/1024: up at once to a larger one, down slowly), by the sleep's length in
// powers of two from 131 µs (the slack's share falls with the length: 26 % at 1 ms, 10 % at 33 ms, so one ratio for a thread's 1 ms and 33 ms sleeps would oversleep the short ones),
// and the loop-only sleeps left. 0 is 4/3, the loop's own 3/4 step, before a length's first sleep
enum { SP_BUCKETS = 12 };
static __thread uint16_t t_sp_q[SP_BUCKETS];
static __thread uint32_t t_sp_loop;
static int sp_bucket(uint64_t rem) { uint64_t u = rem >> 17; int b = u ? 64 - __builtin_clzll(u) : 0; return b < SP_BUCKETS ? b : SP_BUCKETS - 1; }
// One step to just before dl, planned for this thread's overshoot so far at this length; 1 when it took one. A first step under SP_ONE_MIN_NS takes none: the loop's last step (the
// whole rest) is the same
static int sp_one(uint64_t dl, uint64_t now) {
    uint64_t rem = dl - now; if (rem < SP_ONE_MIN_NS) return 0;
    uint16_t *qb = &t_sp_q[sp_bucket(rem)]; uint32_t qp = *qb ? *qb : 1365;
    uint64_t s = rem <= UINT64_MAX / 1024 ? (rem * 1024) / qp : (rem / qp) * 1024;
    if (s + SP_NEAR_NS / 2 > rem) s = rem - SP_NEAR_NS / 2;   // a ratio under 1 never plans past the deadline
    sp_step(s); atomic_fetch_add_explicit(&g_sp_one_steps, 1, memory_order_relaxed);
    uint64_t took = now_ns() - now, q = s ? (took <= UINT64_MAX / 1024 ? took * 1024 / s : 4096) : 1024; if (q < 1024) q = 1024; if (q > 4096) q = 4096;
    *qb = (uint16_t)(q > qp ? q : qp - (qp - q) / 16);
    return 1;
}
static void sleep_precise(uint64_t dl) {
    atomic_fetch_add_explicit(&g_sp_calls, 1, memory_order_relaxed);
    thr_t *me = thr_self();
    int hi_qos = !me || !g_qos_map || __atomic_load_n(&me->qos, __ATOMIC_RELAXED) > (uint32_t)QOS_CLASS_UTILITY;
    int low_ut = !hi_qos && __atomic_load_n(&me->qos_rel, __ATOMIC_RELAXED) < 0;
    int one = 0;
    if (low_ut) {
        // Low-priority background UTILITY threads get XNU Utility timer coalescing (10-25 ms leeway); a single nanosleep avoids spinning through multi-step loops
        uint64_t now = now_ns();
        if (now + SP_NEAR_NS < dl) sp_step(dl - now);
    } else {
        int mode = sp_mode();
        int th = dm_thermal_fast();
        int use_one = (mode && sp_on()) ||
                      (mode == 0 && !hi_qos && (dm_gov_is_precooling() || (dm_thermal_fast() >= 1 && dm_gov_is_active()))) ||
                      (mode == 0 && !g_sp_forced_loop && (sp_battery_or_lpm_now() || th >= 2 || (!hi_qos && th >= 1)));
        if (use_one) {
            if (t_sp_loop) t_sp_loop--;
            else { uint64_t now = now_ns(); if (now + SP_NEAR_NS < dl && (one = sp_one(dl, now))) atomic_fetch_add_explicit(&g_sp_one_calls, 1, memory_order_relaxed); }
        }
        for (int i = 0; i < 16; i++) {
            uint64_t now = now_ns(); if (now + SP_NEAR_NS >= dl) break;
            uint64_t rem = dl - now;
#if defined(__aarch64__) && !defined(now_ns)
            uint64_t wfit_cap = dm_spin_scale_thermal(15000ull);
            uint64_t margin = SP_NEAR_NS - 2000ull;
            if ((i > 0 || one) && wfit_cap > 0 && rem <= margin + wfit_cap && dm_spin_wfet()) {
                uint64_t ticks = dm_cnt_ticks(rem - margin);
                if (ticks) dm_wfit_until(dm_cntvctss() + ticks);
                break;
            }
#endif
            uint64_t s = rem < 100000 ? rem : rem - rem / 4;
            sp_step(s);
        }
    }
    uint64_t end = now_ns();
    if (end > dl) {
        uint64_t late = end - dl, mx = atomic_load_explicit(&g_sp_late_max, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_sp_late_ns, late, memory_order_relaxed);
        while (late > mx && !atomic_compare_exchange_weak_explicit(&g_sp_late_max, &mx, late, memory_order_relaxed, memory_order_relaxed)) {}
        if (late > SP_LATE_NS) {
            atomic_fetch_add_explicit(&g_sp_late, 1, memory_order_relaxed);
            if (hi_qos) atomic_fetch_add_explicit(&g_sp_late_hi, 1, memory_order_relaxed);
            if (one) { t_sp_loop = SP_FALLBACK; atomic_fetch_add_explicit(&g_sp_fallback, 1, memory_order_relaxed); }
        }
    }
}
// A guest thread sleeps ns nanoseconds the way SleepThread does, on host time (sleep_precise), also under the deterministic clock: the thread's work may be what the next present,
// which advances that clock, waits for. Also for host hooks that stand for a call which blocks on hardware (hle_net.c: Poll / Select with nothing to wait on)
void dm_guest_sleep_ns(int64_t ns) {
    if (ns <= 0) return;
    thr_t *me = thr_self(); if (me) { if (me->pk_reg) park_reg(me, 0); me->sleeping = 1; }
    if (ns <= SP_NEAR_NS) {
        sp_step((uint64_t)ns);
    } else {
        uint64_t now = now_ns(), dl = (uint64_t)ns > UINT64_MAX - now ? UINT64_MAX : now + (uint64_t)ns;
        sleep_precise(dl);
    }
    if (me) me->sleeping = 0;
}
// A host hook's bounded wait on a host condition variable (m held), a sleep to a garbage collector's pause like dm_guest_sleep_ns;
// returns 1 if a SetThreadActivity pause was requested so the hook can return promptly to guest code, 0 otherwise
int dm_guest_cond_wait_ns(pthread_cond_t *c, pthread_mutex_t *m, int64_t ns) {
    thr_t *me = thr_self();
    if (me && atomic_load_explicit(&me->pause_req, memory_order_acquire)) return 1;
    if (ns <= 0) return 0;
    if (ns > BLOCK_MAX_REL_NS) ns = BLOCK_MAX_REL_NS;
    if (me) {
        if (me->pk_reg) park_reg(me, 0);
        me->sleeping = 1;
        __atomic_store_n(&me->host_cv, c, __ATOMIC_SEQ_CST);
    }
    int paused = me && atomic_load_explicit(&me->pause_req, memory_order_seq_cst);
    if (!paused) {
        struct timespec ts = {(time_t)(ns / 1000000000), (long)(ns % 1000000000)};
        pthread_cond_timedwait_relative_np(c, m, &ts);
        paused = me && atomic_load_explicit(&me->pause_req, memory_order_acquire);
    }
    if (me) {
        pthread_mutex_lock(&g_host_cv_lock);
        __atomic_store_n(&me->host_cv, NULL, __ATOMIC_RELAXED);
        pthread_mutex_unlock(&g_host_cv_lock);
        me->sleeping = 0;
    }
    return paused;
}
// Event polls woken by the event (DM_NVN_EVPOLL_WAKE; docs/reference/threads.md "A thread polling an NVN event slept out each poll"). Ocarina of Time's Presentation Thread waits for
// its frame's GPU work by polling the frame's event: nvnEventGetValue, then nn::os::SleepThread(1 ms), again until the value is 1 (main+0x570500..0x570538, build e0f3ccfa): 5 to 6.5
// polls a frame, each ending up to 1 ms after the GPU finished, and the main thread's next frame waits for that present. nvnEventGetValue tells the thread which word it read and
// the value (dm_evpoll_note). The thread's next SleepThread, when no other SVC came between and it begins within EP_GAP_NS of the read, and asks for EP_MAX_NS or less, waits on that
// word (os_sync_wait_on_address) instead of a timer alone: nq_event_publish, the one place the host writes an event word (nvnEventSignal and the GPU's signals), wakes it
// (dm_evpoll_publish). It returns once the word differs from the value read, or when its own time is out, so it never ends later than the sleep would have; a word already
// changed returns at once. The game polls again after the sleep either way, so an early return only moves its next look forward. A word the guest writes itself (a plain store
// into the pool) wakes nothing: the sleep finds it at its next step's timer, never later than before. No lost wakeup: the waiter puts the word in a slot and counts itself (both sequentially consistent) before
// it compares the word, and the kernel compares it again as it queues the waiter; the publisher stores the word, fences, then looks at the count and the slots, so either it sees
// the waiter and wakes it, or the waiter sees the new value. Counted on the threads line (dm_wake_stats) by how each ended (EP_READY ...); =0 sleeps as before
static int ep_mode(void) {
    int m = atomic_load_explicit(&g_ep_mode, memory_order_acquire);
    if (m >= 0) return m;
    const char *e = getenv("DM_NVN_EVPOLL_WAKE"); int v = !(e && !strcmp(e, "0")), was = -1;
    if (atomic_compare_exchange_strong(&g_ep_mode, &was, v)) {
        if (v) LOG("DM_NVN_EVPOLL_WAKE: a SleepThread of up to %lld ms right after an nvnEventGetValue ends when that event is written, its own time the most (=0: the sleep alone)", EP_MAX_NS / 1000000);
        else LOG("DM_NVN_EVPOLL_WAKE=0: a SleepThread after an nvnEventGetValue sleeps its whole time, as before"); }
    return atomic_load_explicit(&g_ep_mode, memory_order_acquire);
}
// nvnEventGetValue's read on the calling guest thread (hle_nvn.c): word and the value it returned
void dm_evpoll_note(volatile uint32_t *word, uint32_t v) {
    if (atomic_load_explicit(&g_ep_mode, memory_order_relaxed) == 0 || ep_mode() <= 0) return;
    thr_t *me = thr_self(); if (!me) return;
    if (me->ep_word && me->ep_kind == 0 && me->ep_svc == me->nsvc_any && me->ep_word != (volatile void *)word) {
        me->ep_word2 = me->ep_word; me->ep_val2 = (uint32_t)me->ep_val;
    } else {
        me->ep_word2 = NULL;
    }
    me->ep_word = word; me->ep_val = v; me->ep_goal = 0; me->ep_kind = 0; me->ep_svc = me->nsvc_any; me->ep_t = now_ns();
}
// An event word was just written (nvn_queue.inc nq_event_publish, after its store): wake a poll's sleep on it. With nobody waiting, a fence and one load
void dm_evpoll_publish(volatile uint32_t *word) {
    if (atomic_load_explicit(&g_ep_mode, memory_order_relaxed) <= 0) return;
    atomic_thread_fence(memory_order_seq_cst);
    if (!atomic_load_explicit(&g_ep_nwait, memory_order_acquire)) return;
    for (int i = 0; i < EP_SLOTS; i++) if (atomic_load_explicit(&g_ep_slot[i], memory_order_relaxed) == (uintptr_t)word) { os_sync_wake_by_address_all((void *)word, sizeof(uint32_t), OS_SYNC_WAKE_BY_ADDRESS_NONE); return; }
}
// GPU syncs polled with a zero timeout (DM_NVN_SYNCPOLL_WAKE; docs/reference/threads.md "A thread polling a GPU sync slept out each poll"). Koei Tecmo's KTGL backend waits for its GPU
// work by polling: nvnSyncWait(sync, 0), and while the fence is not reached SleepThread(100 µs) or a yield (Pokémon Pokopia, build 76a489f3: the fence ring's retire main+0x17aad60, then
// the sleep at 18 sites, among them the frame throttle main+0x17bb8f4 and the acquired-image wait main+0x17c17fc; the yields at the command buffer's begin, main+0x179048c), and past
// 2 ms of such polls the yield back-off stretches each sleep to up to 250 µs. A zero-timeout nvnSyncWait that finds a GPU fence unreached (hle_nvn.c sync_wait_plain: a fence, or a queue
// receipt the replay has published; the acquire syncs, fenced 2 and 4, keep their own paths) tells the thread the host's completed-fence word (nvn_mtl.m g_done), the value it saw
// and the fence (dm_syncpoll_note). The thread's next SleepThread, when no other SVC came between, it begins within EP_GAP_NS of the poll and asks for SPW_MAX_NS or less, waits on
// that word as an event poll's does (word_wait), as long as it would have slept (poll_sleep's back-off length when that is longer, as before), and ends once the word reaches the
// fence: post_complete, the one place the word moves, wakes it (dm_syncpoll_publish). A yield right after such a poll that would back off or park waits the same way for the same
// length (thr_yield). So the wait never lasts longer than before, and a game that polls again finds its fence reached. The word moving to a fence short of the goal is a look
// again on its new value. Counted on the threads line by how each ended; =0 sleeps and yields as before
static int spw_mode(void) {
    int m = atomic_load_explicit(&g_spw_mode, memory_order_acquire);
    if (m >= 0) return m;
    const char *e = getenv("DM_NVN_SYNCPOLL_WAKE"); int v = !(e && !strcmp(e, "0")), was = -1;
    if (atomic_compare_exchange_strong(&g_spw_mode, &was, v)) {
        if (v) LOG("DM_NVN_SYNCPOLL_WAKE: a SleepThread of up to %lld ms or a backed-off yield right after a zero-timeout nvnSyncWait ends when that fence completes, its own time the most (=0: as before)", SPW_MAX_NS / 1000000);
        else LOG("DM_NVN_SYNCPOLL_WAKE=0: a SleepThread or yield after a zero-timeout nvnSyncWait sleeps its whole time, as before"); }
    return atomic_load_explicit(&g_spw_mode, memory_order_acquire);
}
// A zero-timeout nvnSyncWait on the calling guest thread found fence unreached (hle_nvn.c): the completed-fence word it waits on
void dm_syncpoll_note(const volatile uint64_t *done, uint64_t fence) {
    if (atomic_load_explicit(&g_spw_mode, memory_order_relaxed) == 0 || spw_mode() <= 0 || ((uintptr_t)done & 7)) return;
    thr_t *me = thr_self(); if (!me) return;
    uint64_t seen = atomic_load((const _Atomic uint64_t *)done); if (seen >= fence) return;
    me->ep_word = (volatile void *)done; me->ep_word2 = NULL; me->ep_val = seen; me->ep_goal = fence; me->ep_kind = 1; me->ep_svc = me->nsvc_any; me->ep_t = now_ns();
}
// The calling guest thread's SVC count (nsvc_any), for hle_nvn.c's bare poll loops (DM_NVN_SYNCSPIN_WAKE): two polls with the same count had no SVC between them. 0 on a host thread
uint64_t dm_thread_svc_seq(void) { thr_t *me = thr_self(); return me ? me->nsvc_any : 0; }
// The completed-fence word moved (nvn_mtl.m post_complete, after its store): wake the sync polls' waits on it. With nobody waiting, a fence and one load
void dm_syncpoll_publish(const volatile uint64_t *done) {
    if (atomic_load_explicit(&g_spw_mode, memory_order_relaxed) <= 0) return;
    atomic_thread_fence(memory_order_seq_cst);
    if (!atomic_load_explicit(&g_ep_nwait, memory_order_acquire)) return;
    for (int i = 0; i < EP_SLOTS; i++) if (atomic_load_explicit(&g_ep_slot[i], memory_order_relaxed) == (uintptr_t)done) { os_sync_wake_by_address_all((void *)(uintptr_t)done, sizeof(uint64_t), OS_SYNC_WAKE_BY_ADDRESS_NONE); return; }
}
// Frame history sleeps woken by the frame's hand-on (DM_VI_HISTORY_WAKE; NX18-X2.0 s1-ghidra-2026-11-29.md E4; docs/reference/threads.md "A render thread slept a whole vsync for a
// frame being handed on"). Luigi's Mansion 3's render thread ('CommandQueue') asks vi::ListFrameHistory for the newest frame before each present (main+0xb7a4f0, build 79e5950f) and,
// while that frame reads queued (status 1), sleeps one vsync, SleepThread(16,666,667 ns) at main+0xb7a534, relists (main+0xb7a544) and at interval 1 presents anyway: one such sleep
// turns a 16.7 ms frame into a 33 ms one. hle_vi.c's history lists a frame shown once the present queue has handed its present on (nvn_mtl.m g_pq_done reaching the frame's ticket), so
// when the newest entry is queued with a known ticket it notes the handed-on count's word, its value and the ticket for the thread (dm_vihist_note). The thread's next SleepThread, when
// no other SVC came between, it begins within VH_GAP_NS of the read and asks for VH_MIN_NS..VH_MAX_NS, waits on that word (word_wait, as the event and sync polls' sleeps do, with their
// lost-wakeup order) until it reaches the ticket, its own time the most: every write of the count is followed by dm_vihist_publish. The game relists after the sleep either way, so
// an early end only moves its present to the moment the frame it waits for is shown. Counted on the threads line by how each ended; =0 sleeps as before
static int vh_mode(void) {
    int m = atomic_load_explicit(&g_vh_mode, memory_order_acquire);
    if (m >= 0) return m;
    const char *e = getenv("DM_VI_HISTORY_WAKE"); int v = !(e && !strcmp(e, "0")), was = -1;
    if (atomic_compare_exchange_strong(&g_vh_mode, &was, v)) {
        if (v) LOG("DM_VI_HISTORY_WAKE: a SleepThread of %lld-%lld ms right after vi::ListFrameHistory listed its newest frame queued ends when that frame is handed on, its own time the most (=0: the sleep alone)", VH_MIN_NS / 1000000, VH_MAX_NS / 1000000);
        else LOG("DM_VI_HISTORY_WAKE=0: a SleepThread after vi::ListFrameHistory listed its newest frame queued sleeps its whole time, as before"); }
    return atomic_load_explicit(&g_vh_mode, memory_order_acquire);
}
// vi::ListFrameHistory on the calling guest thread listed its newest frame queued (hle_vi.c): the present queue's handed-on count and the frame's ticket in that queue
void dm_vihist_note(const volatile uint64_t *done, uint64_t ticket) {
    if (atomic_load_explicit(&g_vh_mode, memory_order_relaxed) == 0 || vh_mode() <= 0 || ((uintptr_t)done & 7)) return;
    thr_t *me = thr_self(); if (!me) return;
    uint64_t seen = atomic_load((const _Atomic uint64_t *)done); if (seen >= ticket) return;
    me->ep_word = (volatile void *)done; me->ep_word2 = NULL; me->ep_val = seen; me->ep_goal = ticket; me->ep_kind = 2; me->ep_svc = me->nsvc_any; me->ep_t = now_ns();
}
// The handed-on count moved (nvn_mtl.m, after each write, with g_pq_cv's broadcast): wake the frame history sleeps on it. With nobody waiting, a fence and one load
void dm_vihist_publish(const volatile uint64_t *done) {
    if (atomic_load_explicit(&g_vh_mode, memory_order_relaxed) <= 0) return;
    atomic_thread_fence(memory_order_seq_cst);
    if (!atomic_load_explicit(&g_ep_nwait, memory_order_acquire)) return;
    for (int i = 0; i < EP_SLOTS; i++) if (atomic_load_explicit(&g_ep_slot[i], memory_order_relaxed) == (uintptr_t)done) { os_sync_wake_by_address_all((void *)(uintptr_t)done, sizeof(uint64_t), OS_SYNC_WAKE_BY_ADDRESS_NONE); return; }
}
#ifndef EP_TEST_WAIT
#define EP_TEST_WAIT(start, step) ((void)0)   // t_evpoll_wake, t_syncpoll_wake: each wait's start and timer, to tell a lost wake from a waiter that ran late
#endif
static uint64_t ep_load(volatile void *w, int wide) { return wide ? atomic_load((_Atomic uint64_t *)w) : atomic_load((_Atomic uint32_t *)w); }
// A wait of up to ns from t0 on word w (wide: 8 bytes, else 4) that ends once it no longer holds v (goal 0: an event poll's word) or has reached goal (a sync poll's fence; a value short
// of it is waited on in turn): 1 with *how (EP_READY ...) when it waited, 0 when no slot was free (the caller sleeps as before). one: a back-off's or a park's length, which waits at
// least once however short (a nanosleep of 10 µs sleeps; sleep_precise returns within SP_NEAR_NS of its deadline, a step it would not take, so a sleep's own length need not). No lost wakeup: the waiter puts the word in a slot and
// counts itself (both sequentially consistent) before it compares the word, and the kernel compares it again as it queues the waiter; the publisher stores the word, fences, then
// looks at the count and the slots, so either it sees the waiter and wakes it, or the waiter sees the new value
static _Thread_local uint32_t g_ep_over_ns = 60000;
static int word_wait(thr_t *me, volatile void *w, int wide, uint64_t v, uint64_t goal, uint64_t t0, uint64_t ns, int one, int *how_out) {
    int slot = -1;
    // Test-and-test-and-set avoids exclusive cache-line invalidation on already-occupied g_ep_slot[i] lines.
    for (int i = 0; i < EP_SLOTS && slot < 0; i++) {
        if (atomic_load_explicit(&g_ep_slot[i], memory_order_relaxed) != 0) continue;
        uintptr_t z = 0;
        if (atomic_compare_exchange_strong(&g_ep_slot[i], &z, (uintptr_t)w)) slot = i;
    }
    if (slot < 0) return 0;
    atomic_fetch_add(&g_ep_nwait, 1);
    me->sleeping = 1;
    // Calibrated single-shot step using a per-thread timer-overshoot EMA (g_ep_over_ns, clamped to [10, 250] us) plus
    // a <= 25 us WFET tail for 32-bit and 64-bit event/sync/history words on FEAT_WFxT CPUs: cuts timed-out 1 ms polls from 3-4 kernel timer
    // syscalls down to ~1 while preserving deadline accuracy and exact EP_READY/EP_WOKEN/EP_TIMER/EP_SLEPT classification.
    uint64_t dl = t0 + ns; int how = EP_SLEPT, timer = 0; uint64_t cached_now = t0;
    for (int i = 0;; i++) {
        uint64_t c = ep_load(w, wide);
        if (goal ? c >= goal : c != v) { how = i == 0 ? EP_READY : timer ? EP_TIMER : EP_WOKEN; break; }
        v = c;   // a fence short of the goal: wait on the word's new value (an event's word is unchanged here)
        uint64_t now = cached_now ? cached_now : now_ns();
        cached_now = 0;
        if (now + SP_NEAR_NS >= dl && (i || !one || now >= dl)) break;
        if (i == 64) { sleep_precise(dl); break; }   // 64 looks with the goal not met (a publish of the same value, or fences short of the goal, wake it too): the rest as a plain sleep
        uint64_t rem = dl - now, step;
        if (rem <= 80000) {
            step = rem;
        } else {
            uint64_t margin = (uint64_t)g_ep_over_ns + 15000;
            step = rem > margin + 40000 ? rem - margin : rem - rem / 4;
            if (step > rem) step = rem;
            if (step < rem / 2) step = rem / 2;
        }
        // returns at once if the word no longer holds v; EINTR or a wake that finds it unchanged is a look again
        timer = 0; EP_TEST_WAIT(now, step);
        if (os_sync_wait_on_address_with_timeout((void *)w, v, wide ? sizeof(uint64_t) : sizeof(uint32_t), OS_SYNC_WAIT_ON_ADDRESS_NONE, OS_CLOCK_MACH_ABSOLUTE_TIME, step) < 0) {
            if (errno == ETIMEDOUT) {
                timer = 1;
                uint64_t after = now_ns();
                cached_now = after;
                uint64_t took = after > now ? after - now : step;
                uint64_t ov = took > step ? took - step : 0;
                if (ov < 500000) {
                    uint32_t ema = (g_ep_over_ns * 3u + (uint32_t)ov) / 4u;
                    g_ep_over_ns = ema < 10000u ? 10000u : ema > 250000u ? 250000u : ema;
                }
#if defined(__aarch64__)
                uint64_t ww_tail = dm_spin_scale_thermal(25000ull);
                if (ww_tail > 0 && after + SP_NEAR_NS < dl && dl - after <= ww_tail && dm_spin_wfet()) {
                    uint64_t c = ep_load(w, wide);
                    if (goal ? c >= goal : c != v) { how = EP_TIMER; break; }
                    v = c;
                    uint64_t ticks = dm_cnt_ticks(dl - after);
                    if (ticks) {
                        uint64_t wdl = dm_cntvctss() + ticks;
                        int wfet_woken = 0;
                        for (;;) {
                            if (wide) {
                                uint64_t wcur = dm_wfe_once64((_Atomic uint64_t *)(uintptr_t)w, v, wdl);
                                if (goal ? wcur >= goal : wcur != v) { wfet_woken = 1; break; }
                                v = wcur;
                            } else {
                                uint32_t wcur = dm_wfe_once32((_Atomic uint32_t *)(uintptr_t)w, (uint32_t)v, wdl);
                                if (goal ? (uint64_t)wcur >= goal : wcur != (uint32_t)v) { wfet_woken = 1; break; }
                                v = wcur;
                            }
                            if (dm_cntvctss() >= wdl) break;
                        }
                        if (wfet_woken) { how = EP_WOKEN; break; }
                    }
                }
#endif
            } else if (errno != EINTR) { atomic_fetch_add_explicit(&g_ep_nowait, 1, memory_order_relaxed); sleep_precise(dl); break; }
        }   // a word the kernel will not wait on: the rest as a plain sleep
    }
    atomic_fetch_sub(&g_ep_nwait, 1); atomic_store(&g_ep_slot[slot], 0);
    me->sleeping = 0; me->ep_how = how; *how_out = how;
    return 1;
}
// SleepThread(ns) as a poll of the thread's last event read: 1 when it slept here (on the word), 0 when it is no such poll (the caller sleeps as before). The note is used once.
// A sleep shorter than the back-off's longest (yield_backoff_cap, 250 µs) stays poll_sleep's: past 2 ms of polling the back-off stretches it to up to 250 µs, which a wait on
// the word cut to the guest's own length (a 100 µs poll of a GPU frame woke 2.5 times as often); its early wake would gain at most 250 µs
static int evpoll_sleep(thr_t *me, int64_t ns) {
    volatile void *w = me->ep_word, *w2 = me->ep_word2;
    uint64_t v = me->ep_val; uint32_t v2 = me->ep_val2;
    me->ep_word = NULL; me->ep_word2 = NULL;
    if (!w || me->ep_svc + 1 != me->nsvc_any || ns > EP_MAX_NS || (uint64_t)ns < yield_backoff_cap() || ((uintptr_t)w & 3)) return 0;   // another SVC came between (this SleepThread is the one after the note)
    uint64_t t0 = now_ns(); if (t0 - me->ep_t > EP_GAP_NS) return 0;
    if (me->pk_reg) park_reg(me, 0);
    if (w2 && !((uintptr_t)w2 & 3) && ep_load(w2, 0) != v2) {
        me->ep_how = EP_READY;
        atomic_fetch_add_explicit(&g_ep_n[EP_READY], 1, memory_order_relaxed);
        return 1;
    }
    int how; if (!word_wait(me, w, 0, v, 0, t0, (uint64_t)ns, 0, &how)) return 0;
    atomic_fetch_add_explicit(&g_ep_n[how], 1, memory_order_relaxed);
    return 1;
}
// The thread's last poll was a sync poll this SVC follows (no other SVC between, within EP_GAP_NS): its word, value and fence, the note used up. 0 when it is none
static volatile void *syncpoll_take(thr_t *me, uint64_t *v, uint64_t *goal, uint64_t now) {
    volatile void *w = me->ep_word;
    if (!w || me->ep_kind != 1) return NULL;
    me->ep_word = NULL; me->ep_word2 = NULL;
    if (me->ep_svc + 1 != me->nsvc_any || now - me->ep_t > EP_GAP_NS) return NULL;
    *v = me->ep_val; *goal = me->ep_goal; return w;
}
// SleepThread(ns) after a sync poll (DM_NVN_SYNCPOLL_WAKE): 1 when it slept here, on the completed-fence word, for as long as it would have slept; 0 when it is no such poll (the
// caller sleeps as before). A sleep under the back-off's longest sleep keeps poll_sleep's bookkeeping and length (its back-off when that is longer)
static int syncpoll_sleep(thr_t *me, int64_t ns) {
    uint64_t t0 = now_ns(), v, goal; volatile void *w = syncpoll_take(me, &v, &goal, t0);
    if (!w || ns > SPW_MAX_NS) return 0;
    if (me->pk_reg) park_reg(me, 0);
    uint64_t len = (uint64_t)ns; int poll = len < yield_backoff_cap(), bo = 0;
    if (poll) {   // poll_sleep's run of yields: its back-off once the run has lasted 2 ms
        if (me->yrun_svc + 1 != me->nsvc || t0 - me->poll_ret > SPIN_GAP_NS) me->yrun_t0 = t0;
        me->yrun_svc = me->nsvc;
        uint64_t b = yield_backoff_ns(t0 - me->yrun_t0, 0);
        if (b > len) { len = b; bo = 1; THR_STAT_ADD(me->nyield, 1); THR_STAT_ADD(me->nbackoff, 1); }
    }
    int how;
    if (word_wait(me, w, 1, v, goal, t0, len, bo, &how)) atomic_fetch_add_explicit(&g_spw_n[0][how], 1, memory_order_relaxed);
    else if (bo) { me->sleeping = 1; struct timespec ts = {(time_t)(len / 1000000000ull), (long)(len % 1000000000ull)}; nanosleep(&ts, 0); me->sleeping = 0; }   // no slot free: as before
    else dm_guest_sleep_ns(ns);
    if (poll) me->poll_ret = now_ns();
    return 1;
}
// SleepThread(ns) after a frame history read that listed its newest frame queued (DM_VI_HISTORY_WAKE): 1 when it slept here, on the handed-on count, until the frame was handed on or
// its own time was out; 0 when it is no such sleep (the caller sleeps as before). The note is used once
static int vihist_sleep(thr_t *me, int64_t ns) {
    volatile void *w = me->ep_word; uint64_t v = me->ep_val, goal = me->ep_goal; me->ep_word = NULL; me->ep_word2 = NULL;
    if (!w || me->ep_kind != 2 || me->ep_svc + 1 != me->nsvc_any || ns < VH_MIN_NS || ns > VH_MAX_NS) return 0;   // another SVC came between, or not a vsync's sleep
    uint64_t t0 = now_ns(); if (t0 - me->ep_t > VH_GAP_NS) return 0;
    if (me->pk_reg) park_reg(me, 0);
    int how; if (!word_wait(me, w, 1, v, goal, t0, (uint64_t)ns, 0, &how)) return 0;
    atomic_fetch_add_explicit(&g_vh_n[how], 1, memory_order_relaxed);
    return 1;
}
// A yield after a sync poll that backs off or parks (thr_yield; len: that sleep's or park's longest): 1 when it waited on the completed-fence word instead, 0 when it is no such
// yield or no slot was free (the caller backs off or parks as before)
static int syncpoll_yield(thr_t *me, uint64_t len, int park, volatile void *w, uint64_t v, uint64_t goal) {
    if (!w) return 0;
    uint64_t t0 = now_ns(); int how;
    if (!word_wait(me, w, 1, v, goal, t0, len, 1, &how)) return 0;
    if (park) { THR_STAT_ADD(me->npark, 1); THR_STAT_ADD(me->park_ns, now_ns() - t0); if (how != EP_SLEPT) THR_STAT_ADD(me->npark_woke, 1); } else THR_STAT_ADD(me->nbackoff, 1);
    atomic_fetch_add_explicit(&g_spw_n[1][how], 1, memory_order_relaxed);
    return 1;
}
// Timed waits by how they ended (DM_TIMED_WAIT_STATS=1, a diagnostic, off by default; NX18-X2.0 s1-ghidra-2026-11-29.md E9, E12): a thread's condition waits, address waits and
// synchronization waits with a timeout of 20 µs or more (not the polls, not a wait without one: nn::os::TimedWaitEvent, TimedWaitLightEvent, TimedWaitSystemEvent, a timed
// condition variable), counted as timed out or signalled. FINAL FANTASY RESONANCE's game thread waits for its render fence in passes of g.TimeToBlockOnRenderFence (1 ms) through
// FEvent::Wait, nn::os::TimedWaitEvent (main+0x1714c, main+0x17108): about 10-14 timed wakes a frame, which the wake sources do not count. The threads line ends with the three
// threads that made most: "; timed waits (20 µs or more) 'name' timed out N / signalled M a second, …"
static int tw_mode(void) {
    int v = atomic_load_explicit(&g_tw_mode, memory_order_relaxed);
    if (v >= 0) return v;
    const char *e = getenv("DM_TIMED_WAIT_STATS"); v = e && *e && strcmp(e, "0") != 0;
    int was = -1; if (atomic_compare_exchange_strong(&g_tw_mode, &was, v) && v) LOG("DM_TIMED_WAIT_STATS: timed waits of 20 µs or more counted per thread as timed out or signalled, on the threads line");
    return atomic_load_explicit(&g_tw_mode, memory_order_relaxed);
}
static inline void tw_count(int64_t timeout, int64_t r) {
    if (timeout < 20000 || !atomic_load_explicit(&g_tw_mode, memory_order_relaxed) || !tw_mode()) return;
    thr_t *me = thr_self(); if (me) THR_STAT_ADD(me->ntw[r != R_TIMEOUT], 1);
}
int svc_thread(int num, uint64_t *regs) {
    int yield = num == 0x0B && (int64_t)regs[0] <= SP_NEAR_NS + 100;   // read before the call: regs[0] is the result after it
    thr_t *me = thr_self();
    int r = svc_thread_impl(num, regs, me);
    // Parked yields (DM_YIELD_PARK): a second bump once the SVC is done. The entry's bump comes before the guest words the SVC itself writes (SignalToAddress 1 / 2, WaitForAddress 1,
    // ArbitrateUnlock's handoff, SignalProcessWideKey's key), under G and later; a waiter it woke could read the old word, take the new snapshot and park to its cap
    if (!yield) park_progress();
    // The default path hands off only after a wake. The optional broader mode
    // also checks peers that were already runnable, without serializing every
    // game's SVCs behind unrelated busy workers by default.
    if (me && (g_core_preempt || me->yield_pending)) {
        uint64_t dt = 0; int w = yield_to_core_peers_timed(g_core_preempt, &dt);
        if (w) {
            atomic_fetch_add_explicit(&g_preempt_n, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&g_preempt_ns, dt, memory_order_relaxed);
            THR_STAT_ADD(me->nho, 1); __atomic_store_n(&me->ho_svc, num, __ATOMIC_RELAXED);
        }
    }
    if (me) {
        if (me->yield_pending) {
            me->yield_pending = 0;
            atomic_fetch_and_explicit(&me->fast.slow, ~FAST_SLOW_YIELD, memory_order_release);
        }
        if (me->hand_dirty) {
            me->hand_dirty = 0;
            atomic_fetch_add_explicit(&me->hand_epoch, 1, memory_order_seq_cst);
            if (atomic_load_explicit(&g_sr_nwait, memory_order_seq_cst) > 0)
                os_sync_wake_by_address_all((void *)&me->hand_epoch, sizeof me->hand_epoch, OS_SYNC_WAKE_BY_ADDRESS_NONE);
        }
    }   // the handoff is complete: threads this one made runnable no longer hold it
    return r;
}
// A lock word whose owner handle names no thread, seen by ArbitrateLock or SignalProcessWideKey: log the first eight
// with the address, the word, the thread that waited and the return address of the SVC that met it (called without G)
static void lock_owner_red(const char *svc, uint64_t addr, uint32_t word, uint32_t owner, const char *role, uint32_t thread, const char *from, uint64_t lr, const char *answer) {
    static _Atomic int n;
    if (atomic_load_explicit(&n, memory_order_relaxed) >= 8) return;   // checked first, so a caller that keeps hitting it does not count on until the counter wraps
    int k = atomic_fetch_add_explicit(&n, 1, memory_order_relaxed);
    if (k >= 8) return;
    module_t *m = module_of((void *)lr); char at[48];
    if (m) snprintf(at, sizeof at, "%s+%#llx", m->name, (unsigned long long)(lr - (uint64_t)m->base)); else snprintf(at, sizeof at, "%#llx", (unsigned long long)lr);
    LOG("[RED] %s: the lock word %#x at %#llx names no thread (owner handle %#x, %s %#x): answered %s, as Horizon does; %s %s%s",
        svc, word, (unsigned long long)addr, owner, role, thread, answer, from, at, k == 7 ? " (no more of these lines are logged)" : "");
}
static int svc_thread_impl(int num, uint64_t *regs, thr_t *me) {
    { if (me) { me->last_svc = num; me->last_lr = regs[30]; me->nsvc++; }
      // any thread SVC but a yield (SleepThread up to 20.1 µs, case 0x0B) ends the caller's tight run and is progress for a parked thread (DM_YIELD_PARK)
      if (num != 0x0B || (int64_t)regs[0] > SP_NEAR_NS + 100) {
          if (me) { if (me->pk_reg) park_reg(me, 0); if (atomic_load_explicit(&me->br_n, memory_order_relaxed)) barrier_rescue_end(me); me->ys_parked = 0; me->ys_bridged = 0; }
          if (num != 0x12 && num != 0x17 && num != 0x1B && num != 0x1D && num != 0x35 && num != 0x37) park_progress();
      } }
    if (g_flag.thr && num != 0x0B) LOG("[%#x] svc %#x x0=%#llx x1=%#llx x2=%#llx x3=%#llx", me ? me->handle : 0, num, regs[0], regs[1], regs[2], regs[3]);
    switch (num) {
    case 0x08: {  // CreateThread(→w1 handle; x1 entry, x2 argument, x3 stack top, w4 priority, w5 core)
        int prio = (int)regs[4], core_in = (int)regs[5];
        if (prio < 0 || prio > 63 || (core_in != -2 && (core_in < 0 || core_in >= 64))) {
            regs[0] = R_OUT_OF_RANGE; regs[1] = 0; return 1;
        }
        thr_t *t = thr_alloc();
        if (!t) { regs[0] = R_OUT_OF_RES; regs[1] = 0; return 1; }
        pthread_cond_init(&t->cv, NULL); pthread_cond_init(&t->pcv, NULL);
        t->entry = regs[1]; t->arg = regs[2]; t->stack_top = regs[3] & ~0xFull;
#if defined(__aarch64__)
        // Horizon's svcCreateThread clones the creator's FPCR and FPSR onto the new thread (KThreadContext::CloneFpuStatus); Darwin's pthread_create starts every thread
        //   with FPCR = 0, which dropped flush-to-zero (FPCR.FZ) on workers spawned after the main thread set it. The SVC gate leaves both as the guest had them, so they are read here
        { uint64_t fpcr, fpsr; __asm__ volatile("mrs %0, fpcr\n\tmrs %1, fpsr" : "=r"(fpcr), "=r"(fpsr)); t->init_fpcr = (uint32_t)fpcr; t->init_fpsr = (uint32_t)fpsr; }
#endif
        // Core -2 (IdealCoreUseProcessValue) = the process's default ideal core (0 for this game), with an affinity mask of just that core - as in the Horizon kernel. It used to be recorded as -2 and GetCurrentProcessorNumber answered -2;
        //   SMBW's font engine picks its per-core engine slot by the current core number and crashed indexing with -2 (main +0x107dbc0, SequenceBackgroundWorker thread)
        t->prio = prio; t->core = core_in >= 0 ? core_in : 0; t->fast_core = (uint32_t)t->core; t->mask = 1ull << t->core;
        t->born_ns = now_ns(); t->born_tick = dm_thread_tick_fn ? dm_thread_tick_fn() : 0;
        g_lock(); uint32_t handle = t->handle = h_new(O_THREAD, t); t->id = g_next_id++; t->refs++; g_unlock();   // pin t across pthread_create against a racing CloseHandle
        pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 1 << 20);
        pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);   // Host resources are reclaimed on exit (the guest waits through the handle, no join)
        pthread_t pt; int rc = pthread_create(&pt, &a, thread_main, t); if (rc) die("pthread_create for guest thread %#x: %s", handle, strerror(rc));   // EAGAIN: no room for its 1 MB stack or a thread limit (the crash's address space line)
        pthread_attr_destroy(&a);
        // pthread_create writes its output without G; publish that value and the registry link together, then drop our pin.
        g_lock(); t->pt = pt; t->all = g_all; g_all = t;
        if (g_flag.thr) LOG("CreateThread h=%#x entry=%#llx arg=%#llx sp=%#llx prio=%d core=%d", handle, t->entry, t->arg, t->stack_top, t->prio, t->core);
        thr_put(t);
        g_unlock();
        regs[0] = 0; regs[1] = handle; return 1;
    }
    case 0x09: {  // StartThread(w0)
        g_lock();
        thr_t *t = h_get((uint32_t)regs[0], O_THREAD); int64_t r = 0;
        if (!t) r = R_BAD_HANDLE;
        else if (t->started || t->exited) r = R_BAD_STATE;
        else {
            t->started = 1; wake_queue(t); note_runnable(t);
            if (me && me->yield_pending) { t->start_by = me; t->start_epoch = atomic_load_explicit(&me->hand_epoch, memory_order_relaxed); me->hand_dirty = 1; }   // this start holds its caller: dm_thread_service_request
        }
        g_unlock();
        regs[0] = (uint64_t)r; return 1;
    }
    case 0x0A: thread_exit(me ? me : cur()); return 1;
    case 0x0B: {  // SleepThread(x0 ns); 0/-1/-2 = the various kinds of yield
        int64_t ns = (int64_t)regs[0];
        if (me && (uint64_t)(ns < 0 ? 0 : ns) < yield_backoff_cap() && atomic_load_explicit(&g_ysites, memory_order_relaxed) != 0 && ysites_on())   // DM_YIELD_SITES: a yield or short sleep's site
            ysite_note(me, regs, ns <= 0 ? 0 : ns <= SP_NEAR_NS + 100 ? 1 : 2);
        // A sleep, and YieldToAnyThread (-2), which takes the thread off its core so that lower-priority threads run there, end its part in a handoff;
        // the other yields (0, -1) pass the core only to threads of its own priority or higher
        if ((ns > 0 || ns == -2) && me && __atomic_load_n(&me->nhand, __ATOMIC_RELAXED)) { g_lock(); hand_leave(me); g_unlock(); }
        if ((g_ar_nlr || g_aw_nlr) && ns >= 100000 && ns <= 10000000 && atomic_load_explicit(&g_ar_on, memory_order_relaxed) != 0) alloc_retry_note(regs, ns);   // alloc_retry_lr / alloc_wait_lr
        // The yield boundary is sleep_precise's own: a sleep it would return from at once is a yield. It used to be ns >= 20000, so a sleep of exactly 20 µs (or a few ns more: the
        // 100 ns allow for the tens of nanoseconds from dm_guest_sleep_ns's clock read to sleep_precise's; with a whole microsecond, sleeps of 20.1-21 µs, which sleep_precise does
        // sleep, were taken as yields too) took the sleep path, slept nothing, and as an SVC between two yields began a new run of yields each time, so the yields around it never backed off. Ocarina of Time's main thread on an iPhone at 30 fps: about 99,000 such sleeps a second (131,568 precise sleeps in
        // 447 nanosleep steps across the process); in a 60 fps run its yields reached 2,300,000 per 300 frames, none of them backed off.
        // Past the boundary and short of the back-off's longest sleep (yield_backoff_cap, 250 µs), a sleep is a poll (poll_sleep): it continues the run of yields and, once the run has
        // lasted 2 ms, sleeps the back-off's length when that is longer. Longer sleeps keep their own length, on host time also under the deterministic clock (dm_guest_sleep_ns).
        if (ns > SP_NEAR_NS + 100) {
            if (me) THR_STAT_ADD(me->nsleep, 1);   // by length for the threads line (dm_wake_stats)
            atomic_fetch_add_explicit(&g_sleep_len[ns < 1000000 ? 0 : ns <= 5000000 ? 1 : 2], 1, memory_order_relaxed);
            if (me && ns >= 1000000 && ns <= 5000000 && atomic_load_explicit(&g_ysites, memory_order_relaxed) != 0 && ysites_on()) ysite_note(me, regs, 3);   // DM_YIELD_SITES: a 1-5 ms sleep's site
            if (me && me->ep_word && (me->ep_kind == 2 ? vihist_sleep(me, ns) : me->ep_kind ? syncpoll_sleep(me, ns) : evpoll_sleep(me, ns))) { }   // a poll of the event word it just read: woken when the word is written (DM_NVN_EVPOLL_WAKE); of a GPU sync, when its fence completes (DM_NVN_SYNCPOLL_WAKE)
            else if (me && (uint64_t)ns < yield_backoff_cap()) poll_sleep(me, ns);   // a short sleep: a poll
            else dm_guest_sleep_ns(ns);
        }
        // Yield (0 / -1 / -2), and sleeps of up to 20.1 µs, which sleep_precise would return from at once: Super Mario Galaxy's Hagi polls with SleepThread(100 ns) (main+0x517c),
        // which kept a core at 100% (1.4 billion calls in 200 s); as yields they get the back-off below.
        // Count and time of the main thread's yields are recorded: a render task graph's "wait for everything to finish" is often pure polling + yield; measure how much of a frame it takes
        else { if (me && ns > 0) THR_STAT_ADD(me->nshort, 1); thr_yield_ns(me, regs, ns > 0 ? ns : 0); }   // the short sleeps counted apart from the 0 / -1 / -2 yields (dm_yield_top)
        return 1;
    }
    case 0x0C: { g_lock(); thr_t *t = h_get((uint32_t)regs[1], O_THREAD);
        regs[0] = t ? 0 : R_BAD_HANDLE; regs[1] = t ? (uint64_t)t->prio : 0; g_unlock(); return 1; }
    case 0x0D: { g_lock(); thr_t *t = h_get((uint32_t)regs[0], O_THREAD);   // SetThreadPriority; under DM_QOS_MAP the class follows (now on the calling thread, else at the target's next SVC)
        if (t) { __atomic_store_n(&t->prio, (int)regs[1], __ATOMIC_RELAXED); atomic_store_explicit(&t->submit_qos_seen, 0, memory_order_relaxed); if (g_qos_map) { if (t == (me ? me : cur())) qos_apply(t); else { atomic_store(&t->qos_pending, 1); atomic_fetch_or_explicit(&t->fast.slow, FAST_SLOW_QOS, memory_order_release); } } }
        regs[0] = t ? 0 : R_BAD_HANDLE; g_unlock(); return 1; }
    // The handle queries below hold G across lookup and read, as every other thread SVC does: CloseHandle frees an exited thread under G, and a lookup without it could read a freed object
    case 0x0E: { g_lock(); thr_t *t = h_get((uint32_t)regs[2], O_THREAD);
                 regs[0] = t ? 0 : R_BAD_HANDLE;
                 regs[1] = t ? (uint64_t)(uint32_t)__atomic_load_n(&t->core, __ATOMIC_RELAXED) : 0;
                 regs[2] = t ? __atomic_load_n(&t->mask, __ATOMIC_RELAXED) : 0;
                 g_unlock(); return 1; }
    case 0x0F: {  // SetThreadCoreMask(w0, w1 ideal core, x2 mask): -2 = use the process default (ideal core 0, mask of just that core), -1 = don't care, -3 = leave the ideal core unchanged (as in the Horizon kernel); the host only keeps the bookkeeping
        int c = (int)regs[1];
        if (c < -3 || c >= 64) { regs[0] = R_OUT_OF_RANGE; return 1; }
        g_lock();
        thr_t *t = h_get((uint32_t)regs[0], O_THREAD);
        if (t) { int core = __atomic_load_n(&t->core, __ATOMIC_RELAXED); uint64_t mask = __atomic_load_n(&t->mask, __ATOMIC_RELAXED);
            if (c >= 0) core = c; if (c == -2) { core = 0; mask = 1; } else if (regs[2]) mask = regs[2];
            // The ideal core is not in the new mask (-2/-3 keep the ideal core but pin the thread to other cores): as in Horizon, move the ideal core to the lowest core in the mask.
            // Otherwise GetCurrentProcessorNumber reports core 0 even for threads pinned to cores 1 / 2, and a job system with per-core queues (SMBW's BaseProcExecutor) takes core 0's work while nobody drains the queues of cores 1 / 2
            if (mask && (core < 0 || core >= 64 || !(mask >> core & 1))) core = __builtin_ctzll(mask);
            // The final values only, each in one store: GetCurrentProcessorNumber and fast-gate GetThreadCoreMask on the target read them without G
            __atomic_store_n(&t->mask, mask, __ATOMIC_RELAXED); __atomic_store_n(&t->core, core, __ATOMIC_RELAXED);
            __atomic_store_n(&t->fast_core, (uint32_t)(core >= 0 ? core : mask ? __builtin_ctzll(mask) : 0), __ATOMIC_RELAXED); }
        g_unlock();
        regs[0] = t ? 0 : R_BAD_HANDLE; return 1;
    }
    case 0x10: { thr_t *t = me ? me : cur(); int c = __atomic_load_n(&t->core, __ATOMIC_RELAXED); uint64_t m = __atomic_load_n(&t->mask, __ATOMIC_RELAXED);   // A thread with no ideal core reports the lowest core its mask allows.
                 // Without G: games ask often (Pokémon Scarlet ~7,400 times a second), and SetThreadCoreMask from another thread stores each field once (relaxed atomics, no torn or intermediate value)
                 regs[0] = (uint64_t)(uint32_t)(c >= 0 ? c : m ? __builtin_ctzll(m) : 0); return 1; }
    case 0x32: {  // SetThreadActivity(w0 thread, w1 0 runnable / 1 paused): see "Pausing threads" above
        thr_t *self = me ? me : cur(); int act = (int)regs[1];
        if (act != 0 && act != 1) { regs[0] = R_BAD_ENUM; return 1; }
        g_lock();
        thr_t *t = h_get((uint32_t)regs[0], O_THREAD); int64_t r = 0;
        if (!t) r = R_BAD_HANDLE;
        else if (t == self) r = R_BUSY;
        else {
            // Hold a reference across any wait (act_wait or the pause loop below) so an exit and a CloseHandle meanwhile cannot free t.
            // Horizon's KThread::SetActivity serializes on m_activity_pause_lock, takes a thread that is Waiting or Runnable with no request of the same kind pending, and answers InvalidState
            // otherwise: a thread not yet started or already exited, a second pause, a resume of a thread that is not paused. The host used to answer success to all of them and, for a pause
            // before StartThread, set `paused` at once: the thread then ran guest code once started (thread_main waits only for `started`) while the requester believed it stopped (issue #1855)
            t->refs++;
            act_wait(t);
            if (!t->started || t->exited) r = R_BAD_STATE;
            else if (act == 1) {
                if (atomic_load(&t->pause_req)) r = R_BAD_STATE;
                else {
                    atomic_store(&t->pause_req, 1); atomic_fetch_or_explicit(&t->fast.slow, FAST_SLOW_PAUSE, memory_order_release); hand_signal(t);   // a paused thread holds no handoff
                    int st = atomic_fetch_or(&t->svc_state, 2);
                    if (st & 1) t->paused = 1;
                    t->act_busy = 1;
                    uint64_t t0 = now_ns(); int warned = 0;
                    while (!t->paused && !t->exited) {
                        g_unlock();
                        pthread_kill(t->pt, SIGUSR2);
                        pthread_mutex_lock(&g_host_cv_lock);
                        pthread_cond_t *hcv = __atomic_load_n(&t->host_cv, __ATOMIC_RELAXED);
                        if (hcv) pthread_cond_broadcast(hcv);
                        pthread_mutex_unlock(&g_host_cv_lock);
                        g_lock();
                        if (t->paused || t->exited) break;
                        struct timespec rel = {0, 100000};
                        g_cond_wait_rel(&t->pcv, &rel);
                        if (!warned && now_ns() - t0 > 1000000000ull) { warned = 1; LOG("[RED] thread %#x still not suspended after more than 1 second (stuck in host code?)", t->handle); }
                    }
                    t->act_busy = 0;
                    if (t->act_waiters) pthread_cond_broadcast(&t->pcv);
                }
            } else if (!atomic_load(&t->pause_req)) r = R_BAD_STATE;
            else { atomic_store(&t->pause_req, 0); atomic_fetch_and_explicit(&t->fast.slow, ~FAST_SLOW_PAUSE, memory_order_release); atomic_fetch_and(&t->svc_state, ~2); t->paused = 0; pthread_cond_broadcast(&t->pcv); }
            thr_put(t);
        }
        g_unlock();
        { static _Atomic int n; if (atomic_fetch_add_explicit(&n, 1, memory_order_relaxed) < 4) LOG("SetThreadActivity %#x → %s (%s)", (uint32_t)regs[0], act ? "pause" : "resume", r ? "failed" : "ok"); }
        regs[0] = (uint64_t)r; return 1;
    }
    case 0x33: {  // GetThreadContext3(x0 out ThreadContext*, w1 thread): only for stopped threads
        if (!regs[0]) { regs[0] = R_BAD_ADDR; return 1; }
        thr_t *self = me ? me : cur();
        g_lock();
        thr_t *t = h_get((uint32_t)regs[1], O_THREAD); int64_t r = 0;
        if (!t) r = R_BAD_HANDLE;
        else if (t == self) r = R_BUSY;
        else {
            t->refs++;
            act_wait(t);
            // Horizon's KThread::GetThreadContext3 serializes on m_activity_pause_lock, requires SuspendType_Thread, and zeroes out without failing if the thread has since exited
            if (!atomic_load(&t->pause_req)) r = R_BAD_STATE;
            else if (t->exited) memset((hz_ctx_t *)regs[0], 0, sizeof(hz_ctx_t));
            else if (!t->paused) r = R_BAD_STATE;
            else ctx_fill(t, (hz_ctx_t *)regs[0]);
            thr_put(t);
        }
        g_unlock();
        regs[0] = (uint64_t)r; return 1;
    }
    case 0x25: { g_lock(); thr_t *t = h_get((uint32_t)regs[1], O_THREAD); regs[0] = t ? 0 : R_BAD_HANDLE; regs[1] = t ? t->id : 0; g_unlock(); return 1; }   // under G: see 0x0E

    case 0x1A: {  // ArbitrateLock(w0 owner handle, x1 address, w2 this thread's tag)
        thr_t *t = me ? me : cur(); uint64_t addr = regs[1]; uint32_t owner = (uint32_t)regs[0];
        if (!addr || (addr & 3)) { regs[0] = R_BAD_ADDR; return 1; }
        if (ld32(addr) != (owner | WAITERS_BIT)) { regs[0] = 0; return 1; }
        g_lock();
        int64_t r = 0; int no_owner = 0;
        if (ld32(addr) == (owner | WAITERS_BIT)) {
            // Horizon (KConditionVariable::WaitForAddress) waits only behind the thread the owner handle names, looked up without the current-thread pseudo handle: a handle that names
            // no thread (0, a closed handle, another object's) answers InvalidHandle at once, with no wait; what the caller does next is its own code's choice. The host used to block
            // on the tag match alone, so a lock word whose owner handle named no thread held its caller until some thread released that address
            thr_t *o = owner == H_CUR_THREAD ? NULL : h_peek(owner, O_THREAD);
            if (!o) { r = R_BAD_HANDLE; no_owner = 1; }
            else { t->waddr = addr; t->wtag = (uint32_t)regs[2];
                // Under DM_QOS_MAP the owner runs at least at this thread's class and relative priority until the lock is handed over (the Horizon kernel lends the waiter's priority the same way):
                // a user-interactive waiter is never held up by a utility-class owner on a slow core, and a rel-0 E-core frame worker boosts a rel-(-15) background owner.
                if (g_lock_qos_sync) {
                    wait_ov_set(t, o);
                    r = block(t, 1, -1);
                    wait_ov_set(t, NULL);
                } else {
                    int boost = g_qos_map && o->pt && !o->exited && (t->qos > o->qos || (t->qos == o->qos && t->qos_rel > o->qos_rel));
                    pthread_override_t ov = boost ? pthread_override_qos_class_start_np(o->pt, (qos_class_t)t->qos, t->qos_rel) : NULL;
                    r = block(t, 1, -1);
                    if (ov) pthread_override_qos_class_end_np(ov);
                } }
        }
        g_unlock();
        if (no_owner) lock_owner_red("ArbitrateLock", addr, owner | WAITERS_BIT, owner, "thread", t->handle, "called from", regs[30], "InvalidHandle");
        regs[0] = (uint64_t)r; return 1;
    }
    case 0x1B: {
        if (!regs[0] || (regs[0] & 3)) { regs[0] = R_BAD_ADDR; return 1; }
        g_lock(); lock_handoff(regs[0]); g_unlock(); regs[0] = 0; return 1;
    }
    case 0x1C: {  // WaitProcessWideKeyAtomic(x0 lock address, x1 condition key, w2 tag, x3 timeout)
        thr_t *t = me ? me : cur(); uint64_t addr = regs[0], key = regs[1];
        if (!addr || (addr & 3) || !key || (key & 3)) { regs[0] = R_BAD_ADDR; return 1; }
        g_lock();
        // The order matters: first set the condition key = 1, then release the mutex. The SDK's InternalConditionVariable::Signal first reads the condition key in user mode, and does not issue svc 0x1D if it is 0;
        // grabbing the mutex in user mode does not go through G either. It used to do lock_handoff first and set the key after: after the release and before the key was set, another thread could grab the lock in user mode, change the condition, read key 0 and not wake anyone,
        // and this thread would then link itself in and wait forever (under parallel load the resource table read-write lock main+0x320e5e0 deadlocked: reader count 0, lock free, writer condition key 1, writer still waiting).
        // Linking into the wait chain happens inside block, still holding G: svc 0x1D has to take G, so it cannot land before this
#ifdef DM_TEST_HOOKS
#define CV_TEST_HOOK() { extern void (*dm_test_cv_after_release)(void); if (dm_test_cv_after_release) dm_test_cv_after_release(); }   // Unit test: right after releasing the lock, before linking into the wait chain
#else
#define CV_TEST_HOOK()
#endif
#ifndef DM_TEST_CV_OLD_ORDER
        st32(key, 1);
        t->wkey = key; t->waddr = addr; t->wtag = (uint32_t)regs[2];
        lock_handoff(addr); CV_TEST_HOOK();
#else   // Negative control for the unit test t_condvar only: restores the pre-fix order "release the lock first, set the key after"
        lock_handoff(addr); CV_TEST_HOOK();
        st32(key, 1);
        t->wkey = key; t->waddr = addr; t->wtag = (uint32_t)regs[2];
#endif
        int64_t wait_ns = poll_wait_begin(t, (int64_t)regs[3]);
        prod_hint_boost(t, key, wait_ns);
        int64_t r = block(t, 2, wait_ns);   // Timeout: the lock is not re-acquired (user mode takes it itself)
        wait_ov_set(t, NULL);
        g_unlock();
        uint64_t wsig = !regs[3] && r == R_TIMEOUT ? fnv_mix(fnv_mix(fnv_mix(0x1c, addr), key), regs[30]) : 0;
        poll_wait_end(t, (int64_t)regs[3], r, regs, wsig); tw_count((int64_t)regs[3], r);
        regs[0] = (uint64_t)r; return 1;
    }
    case 0x1D: {  // SignalProcessWideKey(x0 condition key, w1 count, <=0 all)
        uint64_t key = regs[0]; int cnt = (int)regs[1], n = 0;
        if (!key || (key & 3)) { regs[0] = R_BAD_ADDR; return 1; }
        uint32_t bad = 0, bad_thread = 0; uint64_t bad_addr = 0;   // the first waiter whose lock word named no thread, for the red line after G is let go
        g_lock();
        int left = 0;
        #define SIGNAL_TAKE(w) do { uint64_t a_ = (w)->waddr; uint32_t v_ = lock_acquire_for((w), a_, (w)->wtag); if (v_ && !bad) { bad = v_; bad_thread = (w)->handle; bad_addr = a_; } } while (0)
        if (g_wait_trim)   // the pick says whether another waiter is left: once none is, no pick and no rescan (lock_acquire_for changes only the waiter it is given)
            for (thr_t *w; (cnt <= 0 || n < cnt) && (w = pick_more(2, key, &left)); n++) { SIGNAL_TAKE(w); if (!left) break; }
        else {
            for (thr_t *w; (cnt <= 0 || n < cnt) && (w = pick(2, key)); n++) SIGNAL_TAKE(w);   // In kernel order; once turned into a lock wait or woken it is no longer kind 2
            for (thr_t *w = g_wait; w; w = w->next) if (w->wkind == 2 && w->wkey == key) { left = 1; break; }
        }
        #undef SIGNAL_TAKE
        if (!left) st32(key, 0);
        if (n > 0) prod_hint_record(key, thr_self());
        g_unlock();
        if (bad) lock_owner_red("SignalProcessWideKey", bad_addr, bad, bad & ~WAITERS_BIT, "waiter", bad_thread, "signalled from", regs[30], "InvalidState to the waiter");
        regs[0] = 0; return 1;
    }

    case 0x34: {  // WaitForAddress(x0 address, w1 type, x2 value, x3 timeout): 0 wait if less than, 1 decrement if less than then wait, 2 wait if equal, 3 wait if the 64-bit value is equal
        // (Horizon 18; SDK 19's nn::os::WaitForAddress(const long*, long) uses it, which before fell into the 32-bit less-than test)
        thr_t *t = me ? me : cur(); uint64_t addr = regs[0]; int type = (int)regs[1]; int32_t val = (int32_t)regs[2];
        if (type < 0 || type > 3) { regs[0] = R_BAD_ENUM; return 1; }
        if (!addr || (addr & (type == 3 ? 7ull : 3ull))) { regs[0] = R_BAD_ADDR; return 1; }
        {
            int pre_ok = type == 3 ? (ld64(addr) == regs[2])
                       : type == 2 ? ((int32_t)ld32(addr) == val)
                       : ((int32_t)ld32(addr) < val);
            if (!pre_ok) { regs[0] = (uint64_t)R_BAD_STATE; return 1; }
        }
        g_lock();
        int64_t r; uint32_t v = type == 3 ? 0 : ld32(addr);
        int ok = type == 3 ? ld64(addr) == regs[2] : type == 2 ? (int32_t)v == val : (int32_t)v < val;
        if (ok && type == 1) { while (!cas32(addr, &v, v - 1)) if (!((int32_t)v < val)) { ok = 0; break; } }
        if (!ok) r = R_BAD_STATE;
        else { int64_t wait_ns = poll_wait_begin(t, (int64_t)regs[3]); t->waddr = addr; prod_hint_boost(t, addr, wait_ns); r = block(t, 3, wait_ns); wait_ov_set(t, NULL); }
        g_unlock();
        if (ok) {
            uint64_t wsig = !regs[3] && r == R_TIMEOUT ? fnv_mix(fnv_mix(fnv_mix(fnv_mix(0x34, addr), (uint64_t)type), regs[2]), regs[30]) : 0;
            poll_wait_end(t, (int64_t)regs[3], r, regs, wsig); tw_count((int64_t)regs[3], r);
        }
        regs[0] = (uint64_t)r; return 1;
    }
    case 0x35: {  // SignalToAddress(x0 address, w1 type, w2 value, w3 count): 0 wake, 1 increment if equal and wake, 2 if equal modify the value by waiter count and wake
        uint64_t addr = regs[0]; int type = (int)regs[1]; uint32_t val = (uint32_t)regs[2]; int cnt = (int)regs[3];
        if (type < 0 || type > 2) { regs[0] = R_BAD_ENUM; return 1; }
        if (!addr || (addr & 3)) { regs[0] = R_BAD_ADDR; return 1; }
        g_lock();
        int nw = 0;
        thr_t *first_w = NULL;
        if (g_wait_trim) {
            if (type == 2) {
                wbkt_sync_locked();
                unsigned slot = wbkt_slot(3, addr);
                if (g_wbkt_bmap[slot >> 6] & (1ull << (slot & 63))) {
                    for (thr_t *w = g_wbkt[slot]; w; w = w->bnext) {
                        if (w->wkind != 3 || w->waddr != addr) continue;
                        nw++;
                        if (!first_w || w->prio < first_w->prio || (w->prio == first_w->prio && w->wseq < first_w->wseq))
                            first_w = w;
                    }
                }
            }
        } else {
            for (thr_t *w = g_wait; w; w = w->next) if (w->wkind == 3 && w->waddr == addr) nw++;
        }
        int64_t r = 0;
        if (type != 0) {
            uint32_t nv = val + 1u;
            if (type == 2) {
                // Waking all (count <= 0) with waiters subtracts 2, not 1 (mesosphere KAddressArbiter::SignalAndModifyByWaitingCountIfEqual; Ryujinx and yuzu agree).
                // It used to subtract 1: Unity's (Engage) job fences decide from this value whether jobs are done, waiters were let through early, and the particle geometry job disagreed with the main thread's counts and wrote out of bounds (indices into texture objects, writes to a null pointer).
                if (cnt <= 0) nv = nw > 0 ? val - 2u : val + 1u;
                else nv = nw == 0 ? val + 1u : nw <= cnt ? val - 1u : val;
            }
            uint32_t e = val;
            if (!cas32(addr, &e, nv)) r = R_BAD_STATE;
        }
        if (!r && g_wait_trim) { int n = 0, more = 1;   // type 2 with no waiter picks nothing; the last pick says when none is left
            if (type == 2 && (nw == 1 || (nw > 0 && cnt == 1))) {
                more = (nw > 1);
                wake(first_w, 0);
                n = 1;
            } else if (type != 2 || nw) {
                for (thr_t *w; more && (cnt <= 0 || n < cnt) && (w = pick_more(3, addr, &more)); n++) wake(w, 0);
            }
            if (n > 0) prod_hint_record(addr, thr_self()); }
        else if (!r) { int n = 0;
            for (thr_t *w; (cnt <= 0 || n < cnt) && (w = pick(3, addr)); n++) wake(w, 0);
            if (n > 0) prod_hint_record(addr, thr_self()); }
        g_unlock();
        regs[0] = (uint64_t)r; return 1;
    }

    case 0x45: {  // CreateEvent(→w1 write end, w2 read end)
        event_t *e = calloc(1, sizeof *e);
        if (!e) { regs[0] = R_OUT_OF_RES; regs[1] = 0; regs[2] = 0; return 1; }
        e->refs = 2;
        g_lock(); uint32_t hw = h_new(O_EVENT_W, e), hr = h_new(O_EVENT_R, e); g_unlock();
        regs[0] = 0; regs[1] = hw; regs[2] = hr; return 1;
    }
    case 0x11: case 0x12: case 0x17: {  // SignalEvent(write end) / ClearEvent(either end) / ResetSignal(read end, error if not signaled)
        g_lock();
        // SignalEvent accepts only the write end; ClearEvent accepts both ends; ResetSignal accepts only the read end
        uint32_t h = (uint32_t)regs[0];
        event_t *e = num == 0x11 ? h_peek(h, O_EVENT_W) : num == 0x17 ? h_peek(h, O_EVENT_R)
                   : (h_peek(h, O_EVENT_W) ? h_peek(h, O_EVENT_W) : h_peek(h, O_EVENT_R));
        int64_t r = 0;
        if (!e) { r = R_BAD_HANDLE; LOG("event SVC %#x invalid handle %#x", num, h); }
        else if (num == 0x11) { e->signaled = 1; wake_sync_waiters(e); }
        else if (num == 0x17 && !e->signaled) r = R_BAD_STATE;
        else e->signaled = 0;
        g_unlock();
        regs[0] = (uint64_t)r; return 1;
    }
    case 0x18: {  // WaitSynchronization(→w1 index; x1 handle array, w2 count, x3 timeout)
        thr_t *t = me ? me : cur(); int n = (int)regs[2]; int64_t ns = (int64_t)regs[3];
        if (n < 0 || n > MAX_SYNC_OBJECTS) { regs[0] = R_OUT_OF_RANGE; regs[1] = 0; return 1; }
        if (n > 0 && !regs[1]) { regs[0] = R_BAD_ADDR; regs[1] = 0; return 1; }
        int64_t wait_ns = poll_wait_begin(t, ns);
        uint32_t hs[MAX_SYNC_OBJECTS]; sync_ref_t *objects = t->wobjs;
        if (n) memcpy(hs, (const void *)regs[1], n * sizeof *hs);
        g_lock();
        int held = 0, idx = -1; int64_t r = R_BAD_HANDLE;
        while (held < n && sync_open(hs[held], &objects[held])) held++;
        if (held == n) {
            for (int i = 0; i < n; i++) if (sync_signaled(objects[i])) { idx = i; break; }
            // Ready objects, then a zero-time poll, precede pending cancellation.
            if (idx >= 0) r = 0;
            else if (!ns) r = R_TIMEOUT;
            else if (t->cancel) { t->cancel = 0; r = R_CANCELLED; }
            else {
                t->wn = n; t->widx = -1;
                r = block(t, 4, wait_ns); idx = t->widx;
                t->wn = 0;
            }
        }
        for (int i = 0; i < held; i++) sync_close(objects[i]);
        g_unlock();
        uint64_t wsig = 0;
        if (!ns && r == R_TIMEOUT) {
            wsig = fnv_mix(fnv_mix(0x18, (uint64_t)n), regs[30]);
            for (int i = 0; i < n; i++) wsig = fnv_mix(wsig, hs[i]);
        }
        poll_wait_end(t, ns, r, regs, wsig); tw_count(ns, r);
        regs[0] = (uint64_t)r; regs[1] = idx >= 0 ? (uint64_t)idx : 0; return 1;
    }
    case 0x19: {  // CancelSynchronization(w0 thread)
        g_lock();
        thr_t *t = h_get((uint32_t)regs[0], O_THREAD);
        if (t) { if (t->wkind == 4) wake(t, R_CANCELLED); else t->cancel = 1; }
        g_unlock();
        regs[0] = t ? 0 : R_BAD_HANDLE; return 1;
    }
    case 0x16: {  // CloseHandle(w0): recycle the slot; synchronization waits retain their original objects
        hle_close_handle((uint32_t)regs[0]);
        regs[0] = 0; return 1;
    }
    }
    return 0;
}

void hle_close_handle(uint32_t h) {
    if (h >= 0xd0000u && h < 0xd0040u) {
        if (sf_close_session) sf_close_session(h);
        return;
    }
    g_lock();
    unsigned i = h - 0x1000u;
    if (i > 0 && i < MAX_H && (g_h[i].type == O_EVENT_R || g_h[i].type == O_EVENT_W)) {
        if (g_h[i].type == O_EVENT_W) se_unbind(h);
        event_t *e = g_h[i].obj; if (--e->refs == 0) free(e);
        h_free_slot(i);
    } else if (i > 0 && i < MAX_H && g_h[i].type == O_THREAD) {
        thr_t *t = g_h[i].obj;
        h_free_slot(i);
        if (__atomic_load_n(&t->fast.handle, __ATOMIC_RELAXED) == h)
            __atomic_store_n(&t->fast.handle, 0xffffffffu, __ATOMIC_RELEASE);
        t->closed = 1;
        if (!t->started) pthread_cond_broadcast(&t->cv);   // a thread that never started ends now (thread_main)
        if (t->exited && !t->refs) thr_free(t);
    }
    g_unlock();
}

// ---------- SystemEvent of the service layer ----------
// Real device: the service hands the read end of a kernel event to the client, and the guest waits on it through SDK nn::os. Host: on a guest thread, call the SDK's own
// CreateSystemEvent(inter-process=true), and the SDK creates the kernel event through SVC 0x45; the write-end handle is recorded, after which any thread (including the host audio thread) can signal it.
// The binding table (g_se) sits with the handle table at the top: CloseHandle unbinds through it
void hle_bind_system_event(void *ev, int autoclear) {      // Must be called on a guest thread (it has to execute SDK code)
    pthread_mutex_lock(&g_se_lock); uint32_t wh = se_find(ev); pthread_mutex_unlock(&g_se_lock);
    if (wh) return;
    if (!thr_self()) die("hle_bind_system_event must be called on a guest thread");
    static pthread_mutex_t se_sym_mu = PTHREAD_MUTEX_INITIALIZER;
    static uint32_t (*create)(void *, int, int); static uint32_t (*getw)(const void *); static uint32_t (*getr)(const void *);
    pthread_mutex_lock(&se_sym_mu);
    if (!create) { create = guest_sym("_ZN2nn2os17CreateSystemEventEPNS0_15SystemEventTypeENS0_14EventClearModeEb");
                   getw = guest_sym("_ZN2nn2os30GetWritableHandleOfSystemEventEPKNS0_15SystemEventTypeE");
                   getr = guest_sym("_ZN2nn2os30GetReadableHandleOfSystemEventEPKNS0_15SystemEventTypeE"); }
    uint32_t (*create_fn)(void *, int, int) = create;
    uint32_t (*getw_fn)(const void *) = getw;
    uint32_t (*getr_fn)(const void *) = getr;
    pthread_mutex_unlock(&se_sym_mu);
    pthread_mutex_lock(&g_se_bind_mu);
    pthread_mutex_lock(&g_se_lock); wh = se_find(ev); pthread_mutex_unlock(&g_se_lock);
    if (wh) { pthread_mutex_unlock(&g_se_bind_mu); return; }
    uint32_t r = create_fn(ev, autoclear, 1);
    if (r) { pthread_mutex_unlock(&g_se_bind_mu); die("CreateSystemEvent failed %#x", r); }
    wh = getw_fn(ev);
    uint32_t rh = getr_fn ? getr_fn(ev) : 0;
    pthread_mutex_lock(&g_se_lock);
    uint32_t existing = se_find(ev);
    if (existing) {
        pthread_mutex_unlock(&g_se_lock);
        pthread_mutex_unlock(&g_se_bind_mu);
        if (wh && wh != existing) hle_close_handle(wh);
        if (rh) hle_close_handle(rh);
        return;
    }
    if (g_nse >= (int)(sizeof g_se / sizeof g_se[0])) {
        pthread_mutex_unlock(&g_se_lock);
        pthread_mutex_unlock(&g_se_bind_mu);
        die("SystemEvent binding table full");
    }
    g_se[g_nse].ev = ev; g_se[g_nse].wh = wh; g_se[g_nse++].id = g_next_se_id++;
    pthread_mutex_unlock(&g_se_lock);
    pthread_mutex_unlock(&g_se_bind_mu);
}
uint32_t hle_dup_readable_handle(uint32_t h) {   // A second read end of the same kernel event, as a service's handle copied to its client: each end closes on its own (refs); 0 if h is no read end
    g_lock();
    event_t *e = h_get(h, O_EVENT_R); uint32_t r = 0;
    if (e) { e->refs++; r = h_new(O_EVENT_R, e); }
    g_unlock();
    return r;
}
uint32_t hle_new_event(uint32_t *write_end) {   // A new kernel event, as svcCreateEvent makes it, for a host service to copy to its client: its read end; its write end in *write_end, or none when NULL
    event_t *e = calloc(1, sizeof *e); if (!e) die("event calloc");
    e->refs = write_end ? 2 : 1;
    g_lock(); uint32_t r = h_new(O_EVENT_R, e); if (write_end) *write_end = h_new(O_EVENT_W, e); g_unlock();
    return r;
}
int hle_signal_event_handle(uint32_t write_end) {   // Signal a host-made kernel event (hle_new_event) by its write end, from any thread; 0 once that end is closed
    g_lock();
    event_t *e = h_get(write_end, O_EVENT_W);
    if (e) { e->signaled = 1; wake_sync_waiters(e); }
    g_unlock();
    return e != NULL;
}
uint64_t hle_system_event_binding(void *ev) {
    uint64_t id = 0;
    pthread_mutex_lock(&g_se_lock);
    for (int i = 0; i < g_nse; i++) if (g_se[i].ev == ev) { id = g_se[i].id; break; }
    pthread_mutex_unlock(&g_se_lock);
    return id;
}
int hle_signal_system_event_binding(uint64_t binding) {
    // Match the lifetime and signal under G, just as CloseHandle removes it under
    // G: a stale producer cannot signal a new event that reuses either number.
    g_lock();
    uint32_t wh = 0;
    pthread_mutex_lock(&g_se_lock);
    for (int i = 0; i < g_nse; i++) if (g_se[i].id == binding) { wh = g_se[i].wh; break; }
    pthread_mutex_unlock(&g_se_lock);
    event_t *e = wh ? h_get(wh, O_EVENT_W) : NULL;
    if (e) { e->signaled = 1; wake_sync_waiters(e); }
    g_unlock();
    return e != NULL;
}
void hle_signal_system_event(void *ev) {   // An unbound one is bound on the spot as manual-clear (only on a guest thread: off one it is skipped)
    // Lookup and signal under one hold of G: CloseHandle (which unbinds) also runs under G, so the handle cannot be closed and its number reused in between
    for (int bound = 0; ; bound = 1) {
        g_lock();
        pthread_mutex_lock(&g_se_lock); uint32_t wh = se_find(ev); pthread_mutex_unlock(&g_se_lock);
        if (wh) {
            event_t *e = h_get(wh, O_EVENT_W);
            if (!e) die("SystemEvent write-end handle invalid %#x", wh);
            e->signaled = 1; wake_sync_waiters(e);
            g_unlock();
            return;
        }
        g_unlock();
        if (bound) die("SystemEvent %p still not found after binding", ev);
        // A host thread (audio, vsync) signalling an event the game has destroyed: binding needs SDK code, which only a guest thread can run, and the event is gone anyway
        // (MacNativeGames dab728a: skipped, not fatal)
        if (!thr_self()) { static _Atomic int once; if (!atomic_exchange(&once, 1)) LOG("[RED] SystemEvent %p signalled off a guest thread after the game destroyed it: skipped", ev); return; }
        hle_bind_system_event(ev, 0);   // guest code (SVCs take G): outside the lock
    }
}
// Signal only a bound one, from any thread; 0 when it is not bound (never bound, or the game destroyed it). For state changes the front end reports (hle_hid.c: a controller
// connected or removed), where binding on the spot is impossible off a guest thread and a destroyed event must not be bound again
int hle_signal_bound_system_event(void *ev) {
    g_lock();
    pthread_mutex_lock(&g_se_lock); uint32_t wh = se_find(ev); pthread_mutex_unlock(&g_se_lock);
    event_t *e = wh ? h_get(wh, O_EVENT_W) : NULL;
    if (e) { e->signaled = 1; wake_sync_waiters(e); }
    g_unlock();
    return e != NULL;
}
void hle_clear_system_event(void *ev) {   // Clear a bound service-layer SystemEvent (any thread), as the service does when its condition ends; an unbound one has nothing to clear
    g_lock();
    pthread_mutex_lock(&g_se_lock); uint32_t wh = se_find(ev); pthread_mutex_unlock(&g_se_lock);
    if (wh) {
        event_t *e = h_get(wh, O_EVENT_W);
        if (!e) die("SystemEvent write-end handle invalid %#x", wh);
        e->signaled = 0;
    }
    g_unlock();
}

// Keep direct TLS t_cur_thr in lockstep when unit tests that #include "../hle_thread.c" call pthread_setspecific(g_keythr, ...).
static inline __attribute__((unused)) int dm_thr_setspecific_(pthread_key_t k, const void *v) {
    if (k == g_keythr) t_cur_thr = (thr_t *)(uintptr_t)v;
    return (pthread_setspecific)(k, v);
}
#define pthread_setspecific(k, v) dm_thr_setspecific_((k), (v))
