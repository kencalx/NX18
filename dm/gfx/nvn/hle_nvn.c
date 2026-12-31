// NVN interface layer: takes over the nvnBootstrapLoader imported by main; the NVN driver in sdk is not executed at all.
// All 523 NVN names return counting thunks (nvn_thunks.S), and the thunks forward to the implementations here:
//   - those with semantics (device / memory pools / textures and samplers / queue / window / sync / events / command buffer memory) are implemented per NVN semantics, and the objects are real;
//   - those that only change GPU state and have no CPU-visible result (state objects, bindings, draws, clears...) are recorded as commands and replayed at submit;
//   - the rest (the 307 that main only loads but never calls + those without a prototype in the header) go to nvn_unimpl_entry: reports a failure and prints the name when called.
// GPU address = CPU address (memory pools use the real memory given by the game, also built as zero-copy MTLBuffer). Commands are recorded into the command memory given by the game and replayed at submit into a
// Metal command buffer (nvn_mtl.m): buffer copies / uniform updates go through blit (GPU ordering), event value writes / counters are written after the GPU completes;
// sync object = submit fence value, and waits are released only after the GPU completes.
// Every implementation gets a compile-time signature check against the prototypes in nvn_protos.h (NVNboolean parameters are received as uint32_t, only the low 8 bits are looked at).
// Environment switches: DM_NVN_FRAMES=N prints the call table per frame for the first N frames (default 3); DM_NVN_TSV=path writes the per-frame call table and timing to a TSV (DM_NVN_TSV_CALLS=0 writes timing only); DM_SLOWFRAME=1 writes only the per-frame breakdown of dropped frames to the log; DM_NVN_LOG=1 logs object creation.
#include "../../host/hle.h"
#include "nvn_protos.h"
#include "nvn_count.h"
#include "nvn_tex.h"
#include "../tex/nvn_deswizzle.h"
#include "nvn_mtl.h"
#include "nvn_rt.h"
#include "nvn_pace.h"
#include "nvn_fstep.h"
#include "nvn_heat.h"
#include "nvn_rescue.h"
#include "nvn_slowdown.h"
#include "nvn_cadence.h"
#include "nvn_timestamp.h"
#include "nvn_power.h"
#include "nvn_drs_gpu.h"   // GPU headroom for the game's dynamic resolution (DM_DRS_GPU_TARGET)
#include "nvn_vitals.h"
#include "nvn_lft.h"   // the long-frame line's split of the replay's time
#include "../../host/front.h"
#include "../../host/frame_wg.h"
#include "nvn_dirty.h"
#include "nvn_shkey.h"
#include "dm_copy.h"   // dm_copy_big: sparse gathers, and the big-copy line of the power tick
#include "../../host/dm_line.h"   // DM_LINE: isolate contended queue/submit locks on 128-byte lines
#include "../../host/dm_spin.h"   // dm_thermal_fast() lock-free thermal level
#include "../../host/dm_gov.h"    // Hyper-Governor 250 ms telemetry, RT budget & DRS target readers
#include <os/lock.h>   // the render pass call site table (site_id)
#include <mach/mach_time.h>
#include <CommonCrypto/CommonDigest.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#include <os/proc.h>
#endif
#include <unistd.h>
#include <sys/mman.h>
#include <errno.h>
#if TARGET_OS_OSX
#define DM_MEM_CAP_DEFAULT_GB 24
#else
#define DM_MEM_CAP_DEFAULT_GB 0
#endif
#include <pthread/qos.h>
#include <dispatch/dispatch.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <mach/thread_policy.h>
#include <assert.h>
#include <stdatomic.h>
#include <strings.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

// ---------- Slot table, thunks, unimplemented stubs ----------
typedef struct { _Atomic uint64_t cnt; void *fn; } nvn_slot_t;
nvn_slot_t nvn_slot[NVN_NFUNC];                 // The thunk accesses it by i*16; the layout must not change
_Static_assert(sizeof(nvn_slot_t) == 16, "the trampolines are addressed in 16-byte steps");
extern void *nvn_thunk[NVN_NFUNC], *nvn_thunk_fast[NVN_NFUNC];
// Call counts (the counting trampolines, nvn_thunks.S): only when asked for (DM_NVN_COUNT=1, or a non-empty per-frame table DM_NVN_TSV with its call rows: DM_NVN_TSV_CALLS=0 writes only timing), as
// each count is an atomic add on a cache line all recording threads share. Otherwise the game gets the uncounted trampolines and the per-frame call lines are not written
static int nvn_counting(void) {
    static int v = -1;
    if (v < 0) { const char *e = getenv("DM_NVN_COUNT"), *c = getenv("DM_NVN_TSV_CALLS"), *t = getenv("DM_NVN_TSV"); v = (e && atoi(e)) || (t && *t && !(c && !atoi(c))); }
    return v;
}
// Master diagnostic verbosity switch (DM_DIAG): 0 / off / unset = lean runtime; any other non-empty value = full diagnostic logging.
// Distinct name from nvn_mtl.m's mtl_diag_on() because unit tests (e.g. t_wait_event.m) include both files in one translation unit.
static int hle_diag_on(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("DM_DIAG"); on = e && *e && strcmp(e, "0") != 0 && strcmp(e, "off") != 0; }
    return on;
}
static int longframe_on(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("DM_LONGFRAME"); on = !(e && (!strcmp(e, "0") || !strcmp(e, "off"))); }
    return on;
}
extern const char *nvn_names[NVN_NFUNC];
extern void nvn_unimpl_entry(void);
extern void nvn_prof_entry(void);
extern void nvn_big_entry(void);
void *nvn_big_real[NVN_NFUNC];            // the real implementation of functions that run on the big host stack (nvn_entry.S nvn_big_entry)
void *nvn_real[NVN_NFUNC];               // DM_NVN_PROF: the real implementation called by the timing wrapper
_Atomic uint64_t nvn_prof_ticks[NVN_NFUNC]; // DM_NVN_PROF: cumulative time of each function (cntvct counts)
static uint8_t g_unimpl_seen[NVN_NFUNC];

uint64_t nvn_unimpl_c(nvn_slot_t *slot, uint64_t x0, uint64_t x1, uint64_t x2) {
    unsigned i = (unsigned)(slot - nvn_slot);
    if (!g_unimpl_seen[i]) {   // a flag, not a count (nvn_slot counts the calls): one byte counted up wrapped at 256, and a function called every few frames printed its "once" line again and again (Super Mario RPG: 15 times in six minutes)
        g_unimpl_seen[i] = 1;
        if (!strcmp(nvn_names[i], "nvnDlssParametersSetOverlayDebugLayer") ||
            !strcmp(nvn_names[i], "nvnDlssParametersSetOverlayFullScreen")) {
            LOG("[nvn] %s ignored (debug overlay no-op)", nvn_names[i]);
            return 0;
        }
        LOG("[RED] NVN unimplemented function called: %s (x0=%#llx x1=%#llx x2=%#llx)", nvn_names[i], x0, x1, x2);
    }
    return 0;
}

typedef struct { const char *name; void *fn; } nvn_impl;
#define NVN(name, ret, ...)                                                                       \
    static ret h_##name(__VA_ARGS__);                                                             \
    static const NVNT_##name chk_##name __attribute__((unused)) = h_##name;                       \
    __attribute__((used, section("__DATA,swnvn"))) static const nvn_impl e_##name = {#name, (void *)h_##name}; \
    static ret h_##name(__VA_ARGS__)
// Newer interfaces without prototypes: no signature check
#define NVN_NOPROTO(name, ret, ...)                                                               \
    static ret h_##name(__VA_ARGS__);                                                             \
    __attribute__((used, section("__DATA,swnvn"))) static const nvn_impl e_##name = {#name, (void *)h_##name}; \
    static ret h_##name(__VA_ARGS__)

static int g_log;
DM_LINE(pthread_mutex_t, g_sub_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_sub_mu (g_sub_mu_line_.g_sub_mu)
// The replay may lend g_sub_mu to the game's submits between two commands of a node (nvn_queue.inc nq_sub_yield, DM_NVN_SUB_YIELD): g_sub_lent is set, under g_sub_mu, for as long as
// the replay is in the middle of a node without it. Only a submit's command copy (nq_sub_lock(0)) may run then; program and queue finalization take the lock whole (sub_lock_whole),
// waiting while it is lent. The replay's own job release (nq_worker's nq_job_free) takes it plainly: it runs on the replay thread between nodes, when it is never lent
static int g_sub_lent; static pthread_cond_t g_sub_lent_cv = PTHREAD_COND_INITIALIZER;
static void sub_lock_whole(void) { pthread_mutex_lock(&g_sub_mu); while (g_sub_lent) pthread_cond_wait(&g_sub_lent_cv, &g_sub_mu); }
DM_LINE(_Atomic uint64_t, g_serial);
#define g_serial (g_serial_line_.g_serial)
uint64_t nvn_new_serial(void) { return ++g_serial; }
void nvn_serial_floor(uint64_t s) { uint64_t c = atomic_load(&g_serial); while (c < s && !atomic_compare_exchange_weak(&g_serial, &c, s)) {} }
static unsigned g_nsem;                          // Number of semantic implementations (filled by nvn_init_slots)
#define OLOG(...) do { if (g_log) LOG("[nvn] " __VA_ARGS__); } while (0)

static void nvn_init_slots(void) {
    static int done; if (done) return; done = 1;
    g_log = getenv("DM_NVN_LOG") != NULL;
    unsigned long sz;
    const nvn_impl *im = (const nvn_impl *)getsectiondata(&_mh_execute_header, "__DATA", "swnvn", &sz);
    unsigned nim = im ? (unsigned)(sz / sizeof *im) : 0, hit = 0;
    for (unsigned i = 0; i < NVN_NFUNC; i++) nvn_slot[i].fn = (void *)nvn_unimpl_entry;
    for (unsigned k = 0; k < nim; k++) {
        unsigned i = 0;
        while (i < NVN_NFUNC && strcmp(nvn_names[i], im[k].name)) i++;
        if (i == NVN_NFUNC) die("NVN implementation %s is not in main's name table", im[k].name);
        nvn_slot[i].fn = im[k].fn; hit++;
    }
    g_nsem = hit;
}

enum { NVN_LOOKUP_SLOTS = (NVN_NFUNC < 512) ? 1024u : 2048u };
_Static_assert(NVN_NFUNC < NVN_LOOKUP_SLOTS && NVN_NFUNC <= 65535u, "nvn lookup hash table must hold NVN_NFUNC");
typedef struct { uint32_t hash; uint16_t idx; uint16_t len; } nvn_hash_slot_t;
static nvn_hash_slot_t g_nvn_ht[NVN_LOOKUP_SLOTS];
static pthread_once_t g_nvn_ht_once = PTHREAD_ONCE_INIT;

#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
#if defined(__has_builtin)
#if __has_builtin(__builtin_arm_crc32cd) && __has_builtin(__builtin_arm_crc32cb)
#define NVN_HAS_CRC32C_BUILTIN 1
#endif
#endif
#endif

static inline uint32_t nvn_fnv1a(const char *s, size_t n) {
    const uint8_t *p = (const uint8_t *)s;
#ifdef NVN_HAS_CRC32C_BUILTIN
    uint32_t h = 2166136261u ^ (uint32_t)n;
    while (n >= 8u) {
        uint64_t w;
        memcpy(&w, p, sizeof w);
        h = __builtin_arm_crc32cd(h, w);
        p += 8;
        n -= 8;
    }
    while (n--) h = __builtin_arm_crc32cb(h, *p++);
    return h;
#else
    uint64_t h = 14695981039346656037ull ^ (uint64_t)n;
    while (n >= 8u) {
        uint64_t w;
        memcpy(&w, p, sizeof w);
        h = (h ^ w) * 1099511628211ull;
        p += 8;
        n -= 8;
    }
    while (n--) h = (h ^ (uint64_t)*p++) * 1099511628211ull;
    return (uint32_t)(h ^ (h >> 32));
#endif
}

static void nvn_lookup_ht_init(void) {
    for (unsigned i = 0; i < NVN_NFUNC; i++) {
        size_t len = strlen(nvn_names[i]);
        uint32_t h = nvn_fnv1a(nvn_names[i], len);
        uint32_t slot = h & (NVN_LOOKUP_SLOTS - 1u);
        while (g_nvn_ht[slot].len) slot = (slot + 1u) & (NVN_LOOKUP_SLOTS - 1u);
        g_nvn_ht[slot].hash = h;
        g_nvn_ht[slot].idx = (uint16_t)i;
        g_nvn_ht[slot].len = (uint16_t)len;
    }
}

static void *nvn_lookup(const char *name) {
    nvn_init_slots();
    if (!name) {
        LOG("[RED] NVN address lookup of an unknown name: (null)");
        return NULL;
    }
    size_t len = strlen(name);
    if (len == 0u || len > 65535u) {
        LOG("[RED] NVN address lookup of an unknown name: %s", name);
        return NULL;
    }
    pthread_once(&g_nvn_ht_once, nvn_lookup_ht_init);
    uint32_t h = nvn_fnv1a(name, len);
    uint32_t slot = h & (NVN_LOOKUP_SLOTS - 1u);
    while (g_nvn_ht[slot].len) {
        if (g_nvn_ht[slot].len == (uint16_t)len &&
            g_nvn_ht[slot].hash == h &&
            !memcmp(nvn_names[g_nvn_ht[slot].idx], name, len)) {
            unsigned i = g_nvn_ht[slot].idx;
            return nvn_counting() ? nvn_thunk[i] : nvn_thunk_fast[i];
        }
        slot = (slot + 1u) & (NVN_LOOKUP_SLOTS - 1u);
    }
    LOG("[RED] NVN address lookup of an unknown name: %s", name);
    return NULL;
}

// DM_NVN_PROF=1: each implemented function (but present, counted apart) behind the timing wrapper, once, at the game's first NVN lookup: by then the app has applied env.txt (the
// slots' constructor, nvn_nops_register, runs at load, before it). The game takes its function pointers through these lookups, so the wrapper is in place before any is handed out
static void nvn_prof_install(void) {
    static _Atomic int done; if (atomic_exchange(&done, 1)) return;
    if (!getenv("DM_NVN_PROF")) return;
    for (unsigned i = 0; i < NVN_NFUNC; i++)
        if (nvn_slot[i].fn != (void *)nvn_unimpl_entry && strcmp(nvn_names[i], "nvnQueuePresentTexture")) { nvn_real[i] = nvn_slot[i].fn; nvn_slot[i].fn = (void *)nvn_prof_entry; }
    LOG("[nvn] DM_NVN_PROF: implemented functions timed (the 'translation layer top 5 by time' lines)");
}
// nvnBootstrapLoader is imported by main (defined in sdk); after it is forcibly taken over, the NVN driver in sdk is no longer referenced
HLE_FORCE("nvnBootstrapLoader", "the NVN graphics API is replaced wholesale with a host null device (Metal behind it); the SDK's NVN driver does not run",
          void *, h_nvnBootstrapLoader, const char *name) { nvn_prof_install(); return nvn_lookup(name); }

// ---------- Boolean parameters: Switch callers do not extend them, only look at the low 8 bits ----------
#define B(x) ((x) & 0xff)

#include "nvn_obj.h"
#include "nvn_queue.h"
#include "nvn_capture.h"   // DM_NVN_CAPTURE hooks

// ---------- Device ----------
NVN(nvnDeviceBuilderSetDefaults, void, NVNdeviceBuilder *b) { memset(b, 0, sizeof(dev_builder_t)); }
NVN(nvnDeviceBuilderSetFlags, void, NVNdeviceBuilder *b, int f) { ((dev_builder_t *)b)->flags = f; }
NVN(nvnDeviceBuilderGetFlags, int, const NVNdeviceBuilder *b) { return (int)((const dev_builder_t *)b)->flags; }
NVN(nvnDeviceInitialize, NVNboolean, NVNdevice *d, const NVNdeviceBuilder *b) {
    dev_t_ *o = (dev_t_ *)d; memset(o, 0, sizeof *o);
    o->magic = MAGIC('D', 'E', 'V', 0); o->flags = ((const dev_builder_t *)b)->flags;
    // The Switch 2's order inside a GOB, for the textures the game tiled itself (nvn_deswizzle.h). NVN2 device flag bit 16 asks for the Tegra X1's order instead: Xenoblade Chronicles X's
    // Switch 2 Edition sets it, and with the Switch 2's order its grading LUTs and fonts came out as blocks in the wrong colours (ported from NXNative a3e5ec1e3, which keeps the order per texture)
    nvn_gob_switch2 = dm_sdk_ounce() && !(o->flags & 0x10000);
    nvn_timestamp_ns = dm_sdk_ounce();   // NVN2's counter reports record nanoseconds (nvn_timestamp.h)
    o->origin = NVN_WINDOW_ORIGIN_MODE_LOWER_LEFT; mtl_set_origin_lower_left(1);   // NVN's default; every game so far switched to upper-left right away, Link's Awakening keeps it
    mtl_set_depth_zero(0);   // NVN's default depth mode: near = -w (GL)
#ifdef DM_GAME_PROGRAM_ID
    if (dm_gov_set_title_id) dm_gov_set_title_id((uint64_t)DM_GAME_PROGRAM_ID);
#endif
    OLOG("DeviceInitialize %p flags=%#x", (void *)d, o->flags);
    return 1;
}
NVN(nvnDeviceFinalize, void, NVNdevice *d) { ((dev_t_ *)d)->magic = 0; }
NVN(nvnDeviceGetProcAddress, PFNNVNGENERICFUNCPTRPROC, const NVNdevice *d, const char *name) {
    (void)d; return (PFNNVNGENERICFUNCPTRPROC)nvn_lookup(name);
}

// Device properties: values measured on Tegra X1 (nnheaders nvn_DeviceConstantsNX.h, obtained by calling nvnDeviceGetInteger item by item on SMO), through 0x5E. 0x5F to 0x68, newer
// than SMO's SDK, are the Switch's own driver's: the NVN linked into a game's sdk answers the items it does not read from the device from a table of constants (SDK 19.3: Metroid Prime 4
// sdk+0x4a3cb0, Pokemon Legends: Z-A sdk+0x4a3820, read statically; items 2 to 0x68, and 0 past them), which agrees with the measured items. 0x5F, separate sampler bindings per stage, is 32:
// Frostpunk sizes its renderer's 32-slot binding table per stage to min(0x5E, 0x5F) and clears that many slots each frame, so a larger answer runs past the table into a crash.
// 0x62 is read from the device (+0xbc, copied at nvnDeviceInitialize from the GPU description the system gives, +0x228: sdk+0x4b7f30, sdk+0x4b34e4), and the table answers 32 for it.
// The table's answer is the X1's: where it and the device both answer (0x2B, 0x2D, 0x38), the table holds the measured values
enum { DEVINFO_RT = -1 };   // g_devinfo2: an item NVN2 reads from the GPU at run time
static const int g_devinfo[] = {
    // API version: 55.15 here, 53.313 for SDK 10 and older (nvn_api below; the profile's device_api overrides): SMBW (SDK 16) requires major == 55 and minor >= 15 (main 0x5a7b48); Super Mario 3D World + Bowser's Fury (SDK 10) requires major == 53 and minor >= 313 (main+0x711c88),
    // and on a mismatch it creates no device and leaves the device pointer null, which crashes in nnMain right after. DM_NVN_API=major.minor overrides
    [0x00] = 55, [0x01] = 15,
    [0x02] = 14, [0x03] = 65536, [0x04] = 256, [0x05] = 8, [0x06] = 16, [0x07] = 4, [0x08] = 16, [0x09] = 32,
    [0x0A] = 16, [0x0B] = 4, [0x0C] = 4, [0x0D] = 4, [0x0E] = 16, [0x0F] = 32, [0x10] = 32, [0x11] = 256, [0x12] = 256,
    [0x13] = 4, [0x14] = 8, [0x15] = 512, [0x16] = 256, [0x17] = 2, [0x18] = 256, [0x19] = 4096, [0x1A] = 131072,
    [0x1B] = 16, [0x1C] = 1536, [0x1D] = 1024, [0x1E] = 64, [0x1F] = 1536, [0x20] = 65535, [0x21] = 65535, [0x22] = 65535,
    [0x23] = 8, [0x24] = 1048576, [0x25] = 4096, [0x26] = 16, [0x27] = 4096, [0x28] = 1, [0x29] = 1, [0x2A] = 1,
    [0x2B] = 262144, [0x2C] = 15, [0x2D] = 2048, [0x2E] = 1, [0x2F] = 1, [0x30] = 14, [0x31] = 5, [0x32] = 1, [0x33] = 8,
    [0x34] = 8, [0x35] = 4, [0x36] = 32, [0x37] = 128, [0x38] = 32, [0x39] = 128, [0x3A] = 65536, [0x3B] = 1, [0x3C] = 4,
    [0x3D] = 16384, [0x3E] = 134217728, [0x3F] = 2048, [0x40] = 16384, [0x41] = 16384, [0x42] = 1, [0x43] = 1, [0x44] = 1,
    [0x45] = 1, [0x46] = 5, [0x47] = 1, [0x48] = 1, [0x49] = 1, [0x4A] = 1, [0x4B] = 1, [0x4C] = 1, [0x4D] = 16,
    [0x4E] = 1024, [0x4F] = 32, [0x50] = 4096, [0x51] = 65536, [0x52] = 65536, [0x53] = 256, [0x54] = 16384,
    [0x55] = 262144, [0x56] = 4096, [0x57] = 1, [0x58] = 4, [0x59] = 2, [0x5A] = 0, [0x5B] = 4096, [0x5C] = 16384,
    [0x5D] = 4096, [0x5E] = 128, [0x5F] = 32, [0x60] = 65535, [0x61] = 1, [0x62] = 32, [0x63] = 256, [0x64] = 16,
    [0x65] = 65535, [0x66] = 65535, [0x67] = 256, [0x68] = 16383,
};
// The Switch 2's values: NVN2 compiled into the game's own sdk answers from constants (Donkey Kong Bananza, sdk 20.5.19: the switch at sdk+0x5d9960 and its table lookup
// sdk+0x5c0a20, read statically; the switch's own constants, among them the versions, are read from the game's sdk at run time, dm_sdk_nvn2_item, and this table has the newest seen, SDK 21.4.4's).
// The item numbers are NVN's: API 231.39 at 0 / 1 and GPU code 201.0-201.20 at 0x2E-0x31 (0xc9 = the version of its shaders' control sections).
// Ampere differs from the X1 in: 32 vertex bindings (the host keeps 16, all its tables hold) and attributes, 1,024 compute threads, an unbounded dispatch width, 16 texture
// levels, 16 KB scratch granularity, 2 KB shader code padding, and items up to 0xA9 (both answer 32 separate sampler bindings). DEVINFO_RT: items NVN2 reads from the device's own GPU
// description at run time (scratch scale factors, L2 size, layers, texture sizes, linear stride alignment, pool page size, …), not knowable from the binary: these take the X1 table's
// value where it has one, and otherwise answer 0 with a red line
static const int g_devinfo2[] = {
    [0x00] = 231, [0x01] = 39, [0x02] = 14, [0x03] = 65536, [0x04] = 256, [0x05] = 8, [0x06] = 16 /* NVN2 32 */, [0x07] = 4, [0x08] = 16, [0x09] = 32, [0x0A] = 16, [0x0B] = 4,
    [0x0C] = 4, [0x0D] = 4, [0x0E] = 32, [0x0F] = 32, [0x10] = 32, [0x11] = 256, [0x12] = 256, [0x13] = 4, [0x14] = 8, [0x15] = 512, [0x16] = 256, [0x17] = DEVINFO_RT,
    [0x18] = DEVINFO_RT, [0x19] = 4096, [0x1A] = 16384, [0x1B] = 16, [0x1C] = 1024, [0x1D] = 1024, [0x1E] = 64, [0x1F] = 1024, [0x20] = 2147483647, [0x21] = 65535, [0x22] = 65535,
    [0x23] = 8, [0x24] = 1048576, [0x25] = 4096, [0x26] = 16, [0x27] = 4096, [0x28] = 1, [0x29] = 1, [0x2A] = 1, [0x2B] = DEVINFO_RT, [0x2C] = 16, [0x2D] = DEVINFO_RT,
    [0x2E] = 201, [0x2F] = 201, [0x30] = 20, [0x31] = 0, [0x32] = 1, [0x33] = 8, [0x34] = 8, [0x35] = 4, [0x36] = 32, [0x37] = DEVINFO_RT, [0x38] = DEVINFO_RT, [0x39] = 128,
    [0x3A] = DEVINFO_RT, [0x3B] = 1, [0x3C] = 4, [0x3D] = DEVINFO_RT, [0x3E] = DEVINFO_RT, [0x3F] = DEVINFO_RT, [0x40] = DEVINFO_RT, [0x41] = DEVINFO_RT, [0x42] = 1, [0x43] = 1,
    [0x44] = 1, [0x45] = 1, [0x46] = 5, [0x47] = 1, [0x48] = 1, [0x49] = 1, [0x4A] = 1, [0x4B] = 1, [0x4C] = 1, [0x4D] = 16, [0x4E] = 2048, [0x4F] = 32, [0x50] = 4096,
    [0x51] = 65536, [0x52] = 65536, [0x53] = 256, [0x54] = 16384, [0x55] = 262144, [0x56] = 4096, [0x57] = 1, [0x58] = 4, [0x59] = 2, [0x5A] = 0, [0x5B] = 4096, [0x5C] = 16384,
    [0x5D] = 4096, [0x5E] = 128, [0x5F] = 32, [0x60] = 65535, [0x61] = 1, [0x62] = DEVINFO_RT, [0x63] = 256, [0x64] = 16, [0x65] = 65535, [0x66] = 65535, [0x67] = 256,
    [0x68] = 1, [0x69] = 16, [0x6A] = 16, [0x6B] = 16, [0x6C] = 1, [0x6D] = 1, [0x6E] = 1, [0x6F] = 256, [0x70] = 0, [0x71] = 16, [0x72] = 8, [0x73] = 16, [0x74] = 32,
    [0x75] = 31, [0x76] = 536870912, [0x77] = 16777216, [0x78] = 16777216, [0x79] = 1073741824, [0x7A] = 32, [0x7B] = 1, [0x7C] = 64, [0x7D] = DEVINFO_RT, [0x7E] = 1,
    [0x7F] = 2147483647, [0x80] = 32, [0x81] = 32, [0x82] = 4194303, [0x83] = 512, [0x84] = 256, [0x85] = 32, [0x86] = 16383, [0x87] = DEVINFO_RT, [0x88] = 8, [0x89] = 0,
    [0x8A] = 0, [0x8B] = 4, [0x8C] = 256, [0x8D] = 16, [0x8E] = 0, [0x8F] = 1, [0x90] = 31, [0x91] = 0, [0x92] = 64, [0x93] = 1, [0x94] = 58368, [0x95] = 24576, [0x96] = 0,
    [0x97] = 256, [0x98] = 262144, [0x99] = DEVINFO_RT, [0x9A] = DEVINFO_RT, [0x9B] = 0, [0x9C] = 201, [0x9D] = 14, [0x9E] = 201, [0x9F] = 20, [0xA0] = 163840, [0xA1] = 8,
    [0xA2] = 4, [0xA3] = 256, [0xA4] = 256, [0xA5] = 4, [0xA6] = 65536, [0xA7] = 201, [0xA8] = 5, [0xA9] = 1,
};
// The NVN API version the game's own driver would report follows its SDK: games check it and create no device on a mismatch. SDK 10 and older are API 53 (Super Mario 3D World 10.4,
// Age of Calamity 9.6, Link's Awakening 8, Odyssey 7.3, Three Houses 6.5); SDK 11 and later take 55.15
__attribute__((weak)) int dm_sdk_major(void) { return -1; }   // loader.c; graphics unit tests have no loader
__attribute__((weak)) int dm_sdk_ounce(void) { return 0; }
__attribute__((weak)) int dm_sdk_nvn2_item(unsigned item, int *out) { (void)item; (void)out; return 0; }
__attribute__((weak)) int dm_glslc_gpu_code(int *major, int *minor) { *major = *minor = 0; return 0; }   // hle_glslc.c: the game's own GLSLC's GPU code version
static void nvn_api(int api[2]) {
#ifdef DM_GAME_DYNAMIC
    const dm_runtime_profile_t *rp = dm_runtime_profile();
    if (rp->has_nvn_api) {
        api[0] = rp->nvn_api_major; api[1] = rp->nvn_api_minor; LOG("[nvn] device API %d.%d (game profile device_api)", api[0], api[1]);
        return;
    }
    // The Switch 2's NVN2 is API 231, and its minor moves with the SDK: the game's sdk holds the answer of its own driver (dm_sdk_nvn2_item). Games require it and create their graphics system
    // only then: Donkey Kong Bananza (SDK 20.5.19) major == 231 and minor >= 30 (main+0x5c61a4), Splatoon Raiders (SDK 21.4.4) minor >= 39 (main+0x31b86b0)
    int m = dm_sdk_major();
    if (dm_sdk_ounce()) { api[0] = 231; if (!dm_sdk_nvn2_item(1, &api[1])) api[1] = g_devinfo2[1]; }
    else { api[0] = DM_SDK_OLD(m) ? 53 : g_devinfo[0]; api[1] = DM_SDK_OLD(m) ? 313 : g_devinfo[1]; }
    LOG("[nvn] device API %d.%d (SDK %d%s)", api[0], api[1], m, dm_sdk_ounce() ? ", Switch 2" : "");
#elif defined(DM_GAME_NVN_API_MAJOR)
    api[0] = DM_GAME_NVN_API_MAJOR; api[1] = DM_GAME_NVN_API_MINOR; LOG("[nvn] device API %d.%d (game profile device_api)", api[0], api[1]);
#else
    // The Switch 2's NVN2 is API 231, and its minor moves with the SDK: the game's sdk holds the answer of its own driver (dm_sdk_nvn2_item). Games require it and create their graphics system
    // only then: Donkey Kong Bananza (SDK 20.5.19) major == 231 and minor >= 30 (main+0x5c61a4), Splatoon Raiders (SDK 21.4.4) minor >= 39 (main+0x31b86b0)
    int m = dm_sdk_major();
    if (dm_sdk_ounce()) { api[0] = 231; if (!dm_sdk_nvn2_item(1, &api[1])) api[1] = g_devinfo2[1]; }
    else { api[0] = DM_SDK_OLD(m) ? 53 : g_devinfo[0]; api[1] = DM_SDK_OLD(m) ? 313 : g_devinfo[1]; }
    LOG("[nvn] device API %d.%d (SDK %d%s)", api[0], api[1], m, dm_sdk_ounce() ? ", Switch 2" : "");
#endif
}
NVN(nvnDeviceGetInteger, void, const NVNdevice *d, NVNdeviceInfo what, int *out) {
    (void)d;
    unsigned w = (unsigned)what;
    // The versions (0 / 1) are answered below for both consoles. 0x67, the alignment of shader code in a memory pool (256 on both): FINAL FANTASY TACTICS - The Ivalice Chronicles (SDK 19)
    // reads it before every program it loads and aligns its copies of the shader's control section and code to it (main+0x49800); the host reads shaders by key, so the value only has to be valid
    const unsigned n1 = sizeof g_devinfo / sizeof *g_devinfo, n2 = sizeof g_devinfo2 / sizeof *g_devinfo2;
    if (dm_sdk_ounce() && w > 1 && w < n2 && g_devinfo2[w] != DEVINFO_RT) {   // the sdk's own constant where its switch has one: the GPU code versions move with the SDK
        *out = g_devinfo2[w]; dm_sdk_nvn2_item(w, out); OLOG("DeviceGetInteger %#x -> %d (NVN2)", w, *out); return;
    }
    if (w >= n1) {   // past the X1's items: one NVN2 reads from the GPU at run time, or unknown
        int rt = dm_sdk_ounce() && w < n2 && g_devinfo2[w] == DEVINFO_RT;
        if (rt && (w == 0x7d || w == 0x87 || w == 0x99 || w == 0x9a)) {
            static uint32_t rt_seen;
            uint32_t bit = w == 0x7d ? 1u : w == 0x87 ? 2u : w == 0x99 ? 4u : 8u;
            if (!(rt_seen & bit)) { rt_seen |= bit; LOG("[nvn] nvnDeviceGetInteger item %#x (NVN2 runtime GPU query): returning 0", w); }
            *out = 0; return;
        }
        LOG("[RED] nvnDeviceGetInteger item %#x: %s; returning 0", w, rt ? "NVN2 reads it from the GPU at run time, not known here" : "unknown item");
        *out = 0; return;
    }
    *out = g_devinfo[w];
    // 0x2E / 0x30 describe the GPU code the host can translate, not the linked SDK's driver. Precompiled shaders can come from a newer compiler: ASTRAL CHAIN links SDK 6.4 but its
    // hwfillcolor.vso is 1.15; main+0x9e97d0 rejects the old SDK-based answer 1.14 and initialization unwinds into a null read at main+0x9c0d1c. Our chain translates through 1.16
    // (Bayonetta 3), so advertise that range for every SDK. Retain the floor from a game's own run-time GLSLC (Catherine: Full Body), whose outputs the build also translates.
    if (w == 0x2E || w == 0x30) {
        int gv[2], cur[2] = {1, 16};
        if (dm_glslc_gpu_code(&gv[0], &gv[1]) && (gv[0] > cur[0] || (gv[0] == cur[0] && gv[1] > cur[1]))) { cur[0] = gv[0]; cur[1] = gv[1]; }
        *out = w == 0x2E ? cur[0] : cur[1];
    }
    if (w <= 1) { static int api[2] = {-1, -1}; if (api[0] < 0) { nvn_api(api); const char *e = getenv("DM_NVN_API"); if (e) sscanf(e, "%d.%d", &api[0], &api[1]); } *out = api[w]; }
    OLOG("DeviceGetInteger %#x -> %d", w, *out);
}
NVN(nvnDeviceGetImageHandle, NVNimageHandle, const NVNdevice *d, int id) { (void)d; return (NVNimageHandle)id; }
// NVN2's bindless uniform buffer handle: Ampere's hardware bindless constant buffer descriptor (as NVK's nvk_bindless_cbuf and nvn_mtl.m ucb_handle):
// bits 0..44 = address >> 4, bits 45..63 = (size + 15) >> 4 (clamped to 19 bits). Shaders decode it via (handle & (2^45 - 1)) << 4 (InstEmitAmpere.cs ABindlessConstant);
// returning raw addr shifted every bindless UBO read by 16x and missed gmem (Assassin's Creed Shadows: swapchain composite read 0 for contrast/gamma, rendering solid white).
NVN_NOPROTO(nvnDeviceGetUniformBufferHandle, uint64_t, const NVNdevice *d, NVNbufferAddress addr, size_t size) {
    (void)d;
    static int once; if (!once++) LOG("[nvn] DeviceGetUniformBufferHandle address %#llx size %#zx (first call)", (unsigned long long)addr, size);
    uint64_t s = ((uint64_t)size + 15ull) >> 4;
    return (((uint64_t)addr >> 4) & ((1ull << 45) - 1)) | ((s < (1u << 19) ? s : (1u << 19) - 1) << 45);
}
// Separate texture / sampler handles: value = descriptor index (the sampler index goes in bit 20 and above, consistent with the bit layout of combined handles)
NVN(nvnDeviceGetSeparateTextureHandle, NVNseparateTextureHandle, const NVNdevice *d, int id) { (void)d; return (NVNseparateTextureHandle){(uint64_t)id}; }
NVN(nvnDeviceGetSeparateSamplerHandle, NVNseparateSamplerHandle, const NVNdevice *d, int id) { (void)d; return (NVNseparateSamplerHandle){(uint64_t)id << 20}; }
NVN(nvnDeviceInstallDebugCallback, void, NVNdevice *d, const PFNNVNDEBUGCALLBACKPROC cb, void *data, uint32_t enable) {
    dev_t_ *o = (dev_t_ *)d; o->dbg_cb = B(enable) ? (void *)cb : NULL; o->dbg_data = data;
}
NVN(nvnDeviceSetWindowOriginMode, void, NVNdevice *d, NVNwindowOriginMode m) { ((dev_t_ *)d)->origin = m; mtl_set_origin_lower_left(m == NVN_WINDOW_ORIGIN_MODE_LOWER_LEFT); LOG("[nvn] window origin %s", m ? "upper left (as D3D / Metal)" : "lower left (GL)"); }
NVN(nvnDeviceSetDepthMode, void, NVNdevice *d, NVNdepthMode m) { ((dev_t_ *)d)->depth_mode = m; mtl_set_depth_zero(m != 0); LOG("[nvn] depth mode %s", m ? "near=0 (as D3D / Metal)" : "near=-w (GL)"); }
// Pokémon Sword sets neither mode and reads both, keeping NVN's defaults (lower-left origin, near = -w); the two were red stubs
NVN(nvnDeviceGetWindowOriginMode, NVNwindowOriginMode, const NVNdevice *d) { return ((const dev_t_ *)d)->origin; }
NVN(nvnDeviceGetDepthMode, NVNdepthMode, const NVNdevice *d) { return ((const dev_t_ *)d)->depth_mode; }
// NVN2 getter returning the flags captured at nvnDeviceInitialize (e.g. Unity's Switch 2 DLSS plugin queries bit 10 in Starsand Island)
NVN_NOPROTO(nvnDeviceGetFlags, int, const NVNdevice *d) { return (int)((const dev_t_ *)d)->flags; }
NVN(nvnDeviceFinalizeCommandHandle, void, NVNdevice *d, NVNcommandHandle h) { (void)d; (void)h; }
NVN(nvnDeviceApplyDeferredFinalizes, void, NVNdevice *d, int n) { (void)d; (void)n; }
NVN_NOPROTO(nvnInstallGlobalDebugCallback, void, void *cb, void *ud) { (void)cb; (void)ud; }
NVN_NOPROTO(nvnPrivate0, void, void *a) { (void)a; }

// ---------- Memory pools ----------
NVN(nvnMemoryPoolBuilderSetDefaults, void, NVNmemoryPoolBuilder *b) {
    // SetDefaults preserves SetDevice; NVN defaults to CPU_NO_ACCESS | GPU_CACHED.
    pool_builder_t *o = (pool_builder_t *)b; o->mem = NULL; o->size = 0;
    o->flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED;
}
NVN(nvnMemoryPoolBuilderSetDevice, void, NVNmemoryPoolBuilder *b, NVNdevice *d) { ((pool_builder_t *)b)->dev = d; }
NVN(nvnMemoryPoolBuilderSetStorage, void, NVNmemoryPoolBuilder *b, void *m, size_t n) { ((pool_builder_t *)b)->mem = m; ((pool_builder_t *)b)->size = n; }
NVN(nvnMemoryPoolBuilderSetFlags, void, NVNmemoryPoolBuilder *b, int f) { ((pool_builder_t *)b)->flags = f; }
NVN(nvnMemoryPoolBuilderGetDevice, NVNdevice *, const NVNmemoryPoolBuilder *b) { return ((const pool_builder_t *)b)->dev; }
NVN(nvnMemoryPoolBuilderGetMemory, void *, const NVNmemoryPoolBuilder *b) { return ((const pool_builder_t *)b)->mem; }
NVN(nvnMemoryPoolBuilderGetSize, size_t, const NVNmemoryPoolBuilder *b) { return (size_t)((const pool_builder_t *)b)->size; }
NVN(nvnMemoryPoolBuilderGetFlags, NVNmemoryPoolFlags, const NVNmemoryPoolBuilder *b) { return (NVNmemoryPoolFlags)((const pool_builder_t *)b)->flags; }
static uint8_t *pool_cpu_map(const pool_t *p) {
    // A host address also represents GPU-only storage and virtual GPU ranges.
    // Neither is a CPU mapping in NVN, even after a virtual pool aliases physical pages.
    if (!p) return NULL;
    return (p->flags & (NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_VIRTUAL)) ? NULL : p->mem;
}
static uint8_t *vpool_reserve(pool_t *o); static void vpool_release(pool_t *o); static void vpool_taken(const pool_t *o);   // sparse virtual pools, see MapVirtual
NVN(nvnMemoryPoolInitialize, NVNboolean, NVNmemoryPool *p, const NVNmemoryPoolBuilder *b) {
    if (!p || !b) return 0;
    const pool_builder_t *s = (const pool_builder_t *)b; pool_t *o = (pool_t *)p;
    if (s->mem && s->size > UINTPTR_MAX - (uintptr_t)s->mem) { LOG("[RED] MemoryPoolInitialize: storage %p+%#llx wraps address space", s->mem, (unsigned long long)s->size); return 0; }
    o->magic = MAGIC('P', 'O', 'O', 'L'); o->flags = s->flags; o->mem = s->mem; o->size = s->size; o->vp = NULL; o->vmode = 0; o->asked = 0; o->has_tex = 0;
    if (!o->mem && (o->flags & 0x200)) { uint8_t *vr = vpool_reserve(o); if (vr) o->mem = vr; }   // a virtual pool's own address range until its first mapping decides (see MapVirtual)
    else if (o->mem) { mtl_pool_add_flags(o->mem, o->size, o->flags); nvn_dirty_add_range(o->mem, o->size); }
    mtl_pool_obj_init(o, o->vp != NULL);
    if (o->mem && !(o->flags & 0x200)) dm_device_share(o->mem, o->size, 1);   // the GPU maps the storage: the host refuses to unmap it until Finalize, as Horizon does (hle_svc.c)
    if (o->mem && !(o->flags & (0x200 | NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS))) mtl_preread(o->mem, o->size);   // a pool is usually made over data a load just put there: read back from the guest files ahead of the GPU (DM_NVN_PREREAD)
    if (!o->mem && !(o->flags & 0x200)) LOG("[RED] MemoryPoolInitialize: non-virtual pool has no storage flags=%#x size=%#llx", o->flags, o->size);
    if (getenv("DM_NVN_VLOG")) { LOG("[nvn] MemoryPool %p mem=%p size=%#llx flags=%#x", (void *)p, (void *)o->mem, (unsigned long long)o->size, o->flags); void dm_backtrace(uint64_t fp); dm_backtrace((uint64_t)__builtin_frame_address(0)); }
    OLOG("MemoryPool %p mem=%p size=%#llx flags=%#x", (void *)p, (void *)o->mem, o->size, o->flags);
    return 1;
}
static void fl_add(const uint8_t *a, uint64_t n); static void fl_drop(const uint8_t *a, uint64_t n);   // flushed ranges, see nvn_flushed
static void ft_drop_pool(const void *pool);
uint64_t nvn_queue_seq(void);   // nvn_queue.inc: the queue's submissions so far; the pool stays findable until the replay is past them (nvn_mtl.m mtl_pool_retire)
NVN(nvnMemoryPoolFinalize, void, NVNmemoryPool *p) {
    // Dead to the replay first (the magic cleared, then its IDs marked gone under g_rmu as its textures' entries end), then torn down: a texture resolving on the submit thread must not find the page
    // table or the storage already gone. The magic goes before the entries do: a texture object resolved after that finds the pool gone and takes the entry it has (tex_made); found still
    // set once its entry had gone, the texture was made again and kept under its serial until the object's own Finalize (mtl_alias_drop_pool says more). One that read it just before
    // keeps nothing either: it read the finalize count before the magic, and its puts find the pool finalized since (nvn_mtl.m pool_fin_since). Nothing there reads the magic
    // A pool never initialized, or finalized already, holds garbage or freed fields: nothing is done (ported from S2Arm 120d56ff, Apache-2.0)
    if (((pool_t *)p)->magic != MAGIC('P', 'O', 'O', 'L')) return;
    if (__atomic_load_n(&((pool_t *)p)->has_tex, __ATOMIC_ACQUIRE)) ft_drop_pool(p);   // its textures out of the CPU-write tracking before the pool's memory goes, any poll in flight finished first (NXNative 1c83bb5dd)
    ((pool_t *)p)->magic = 0; mtl_alias_drop_pool(p);
    if (((pool_t *)p)->flags & 0x200 && ((pool_t *)p)->vp) vpool_release((pool_t *)p);
    if (((pool_t *)p)->mem && !(((pool_t *)p)->flags & 0x200)) {   // A virtual pool's storage is borrowed from a physical pool; do not unregister it
 nvn_dirty_remove_range(((pool_t *)p)->mem); mtl_pool_retire(((pool_t *)p)->mem, ((pool_t *)p)->size, nvn_queue_seq()); mtl_sp_phys_gone(((pool_t *)p)->mem, ((pool_t *)p)->size); fl_drop(((pool_t *)p)->mem, ((pool_t *)p)->size);
 dm_device_share(((pool_t *)p)->mem, ((pool_t *)p)->size, 0); } }
static void ft_flush(const uint8_t *a, uint64_t n);
NVN(nvnMemoryPoolFlushMappedRange, void, const NVNmemoryPool *p, ptrdiff_t off, size_t n) {   // see ft_add and nvn_flushed
    if (!p || !n) return;
    const pool_t *o = (const pool_t *)p;
    if (o->magic != MAGIC('P', 'O', 'O', 'L') || !o->mem) return;   // a pool not initialized or finalized: its mem is left over (S2Arm 81f4a9b8)
    if (off < 0 || (uint64_t)off > o->size || n > o->size - (uint64_t)off) return;
    if (!(o->flags & 0x200)) fl_add(o->mem + off, n);
    ft_flush(o->mem + off, n);
}
// A GPU address exists only once the driver has given one: here, by a pool (nvnMemoryPoolGetBufferAddress), a buffer (nvnBufferGetAddress) or a texture (nvnTextureGetTextureAddress). Raw global memory can reach only what these name (mtl_pool_addressed)
static void pool_mark_addressed(const pool_t *o, int kind) {
    if (!o->mem || (o->flags & NVN_MEMORY_POOL_FLAGS_GPU_NO_ACCESS)) return;
    ((pool_t *)o)->asked = 1;
    static __thread const uint8_t *last; static __thread uint64_t last_sz, last_gen; static __thread int last_k;
    uint64_t gen = mtl_pool_addr_rem_gen();
    if (o->mem != last || o->size != last_sz || kind != last_k || gen != last_gen) {
        last = o->mem; last_sz = o->size; last_k = kind; last_gen = gen;
        mtl_pool_addressed_k(o->mem, o->size, kind);
    }
}   // kind: AK_POOL / AK_BUF (census)
static void buf_mark_addressed(const pool_t *o, const uint8_t *addr, uint64_t len) {
    if (!o || !addr || !len || (o->flags & NVN_MEMORY_POOL_FLAGS_GPU_NO_ACCESS)) return;
    ((pool_t *)o)->asked = 1;
    static __thread const uint8_t *last; static __thread uint64_t last_sz, last_gen;
    uint64_t gen = mtl_pool_addr_rem_gen();
    if (addr != last || len != last_sz || gen != last_gen) {
        last = addr; last_sz = len; last_gen = gen;
        mtl_pool_addressed_k(addr, len, AK_BUF);
    }
}
// A shader-code pool's own address (NVN_MEMORY_POOL_FLAGS_SHADER_CODE, not virtual) is asked for to place programs: nvnProgramSetShaders takes code addresses. The GPU never reads that code,
// as the shaders run translated and their constants are copied into the host's buffers (keys_hash reads it on the CPU through mtl_addr_known), so the pool's own address does not put it into
// the raw pool table, where it would be made resident and its pages wired (mtl_pool_code_address). A buffer made in the pool still puts it in (nvnBufferInitialize), and a lookup by address
// still makes it resident. Upstream: Ocarina of Time on the iPhone, 223 such pools, 317 MB (nxnative 1c92e400; MacNativeGames 32c3ef13b, Mac: 150 pools, 316 MB)
// A null pool (ported from S2Arm 05b91f86c, D-B3PR: a Switch 2 game made a 0x170-byte buffer in a null pool, BufferInitialize refused it, then the game asked that null pool for its
// flags, and the host read pool->flags at 0x4 and crashed inside the host). The console's driver would dereference it too; why the game passes one is not known. The host does not
// crash first: a red line (the first 8) with the game's call site, and 0 / NULL
static int pool_null(const void *p, const char *who, uint64_t ra) {   // ra: the function's return address, the game's call site once dm_bigstack_caller has looked (these run through nvn_big_entry)
    if (p) return 0;
    static _Atomic int n; if (atomic_fetch_add(&n, 1) < 8) { ra = (uint64_t)(uintptr_t)dm_bigstack_caller((void *)(uintptr_t)ra); module_t *m = module_of((void *)ra);
        LOG("[RED] %s: the pool is a null pointer (called from %s+%#llx): returning 0, not read", who, m ? m->name : "?", m ? (unsigned long long)(ra - (uint64_t)m->base) : (unsigned long long)ra); }
    return 1;
}
NVN(nvnMemoryPoolGetBufferAddress, NVNbufferAddress, const NVNmemoryPool *p) {
    if (pool_null(p, "nvnMemoryPoolGetBufferAddress", (uint64_t)__builtin_return_address(0))) return 0;
    const pool_t *o = (const pool_t *)p;
    vpool_taken(o);
    if ((o->flags & (NVN_MEMORY_POOL_FLAGS_SHADER_CODE | NVN_MEMORY_POOL_FLAGS_VIRTUAL)) == NVN_MEMORY_POOL_FLAGS_SHADER_CODE) { if (o->mem) mtl_pool_code_address(o->mem, o->size); }
    else pool_mark_addressed(o, AK_POOL);
    return (NVNbufferAddress)o->mem;
}

// ---------- Descriptor pools ----------
// One ID space per pool. In NVN a texture or sampler ID indexes the pool the command buffer has bound (SetTexturePool / SetSamplerPool), and two pools may use the same IDs. The replay keeps
// one table for each kind, so every pool gets a base in it, in creation order: registrations go to base + ID, and binds recorded on a command buffer get the base of the pool that command
// buffer last bound (bind_handles). A game with one pool of each kind is unchanged (base 0).
// Fire Emblem: Three Houses: a 12,544-entry texture pool and a 3,856-entry sampler pool for the scene, and 4,096-entry ones its 2D UI command buffer binds. Both fill IDs from 256 up; the scene's
// default 8×8 white texture overwrote the UI's textures, and the title menu's labels, the name entry and other menus drew as plain bars or not at all. The scene also registers each draw's
// textures into fresh IDs of a ring in its large pool (8,729 and up a few seconds in); with the table's capacity taken from the last pool alone, those all read as empty slots and the screen was black
// Wargroove creates a pair of small pools per texture batch and passes 16 pools during its first campaign scene: every live pool gets a range of its own, a finalized pool's range is
// cleared and taken again by a later pool that fits, so the tables stay bounded as batches retire (upstream 8f33ecac5; before, pools past the 16th shared the first pool's numbering and
// drew from unrelated sprite atlases). NX 18 keys a range by the pool object's address, as before: a pool initialized again at the same address without a Finalize keeps its range
// A texture pool may have 2^20 entries (MAX_TEXTURE_POOL_SIZE), as many as the whole table, and a game may have several: Ys X: Nordics makes three, binds one a frame in turn and registers fewer than 500 IDs
// in each. The second and third were refused, and their frames drew with the first pool's textures. So a texture pool that does not fit whole beside the others, or would leave no room for another,
// gets a part range: DPOOL_PART IDs, more as the game registers higher ones, in place while the IDs after the range are free, else in another place. The pool object holds the number of its g_dpool_part
// entry (DPOOL_BASE_PART | part), which has the base and the size of the moment. NX 18 keeps pool in dpool_range so a pool initialized again in place without Finalize keeps its range
typedef struct { const void *pool; int base, size, used; } dpool_range;
typedef struct { dpool_range *ranges; size_t count, cap; int next, end; } dpool_table;   // next: where a new range starts (256-aligned), one past every range handed out
enum { DPOOL_IDS = 1 << 20, DPOOL_ID_LIMIT = DPOOL_IDS - 1, DPOOL_PART = 4096, DPOOL_PARTS = 64, DPOOL_BASE_PART = 1 << 30, DPOOL_MOVE = -2 };
static dpool_table g_tpb, g_spb;
static struct { _Atomic int base; int size; } g_dpool_part[DPOOL_PARTS];   // size 0: unused. The base of a pool in use changes only under g_sub_mu, so a submission is replayed with one base
DM_LINE(pthread_mutex_t, g_dpool_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_dpool_mu (g_dpool_mu_line_.g_dpool_mu)
static void dpool_clear(int base, int n, int tex) {   // a range's registrations go before another pool takes it (NVN: the game has finished with a pool it finalizes)
    for (int id = base; id < base + n; id++) { if (tex) mtl_reg_tex(id, NULL, NULL); else mtl_reg_samp(id, NULL); }
}
static void dpool_add_range(dpool_table *t, const void *pool, int b, int size) {
    if (t->count == t->cap) {
        size_t cap = t->cap ? t->cap * 2 : 16; dpool_range *r = realloc(t->ranges, cap * sizeof *r);
        if (!r) die("nvn: out of memory for the descriptor pool ranges");
        t->ranges = r; t->cap = cap;
    }
    t->ranges[t->count++] = (dpool_range){.pool = pool, .base = b, .size = size, .used = 1};
    if (b + size > t->next) t->next = b + size;
}
static void dpool_set_end(dpool_table *t, int end, int tex) {
    if (end <= t->end) return;
    t->end = end;
    if (tex) mtl_set_tex_pool_n(end);
}
// The next five are for part ranges only (caller holds g_dpool_mu)
static dpool_range *dpool_hit(const dpool_table *t, int b, int size, const dpool_range *but) {
    for (size_t i = 0; i < t->count; i++) { dpool_range *r = &t->ranges[i]; if (r != but && r->used && r->base < b + size && b < r->base + r->size) return r; }
    return NULL;
}
static void dpool_drop_free(dpool_table *t, int b, int size) {
    t->next = 0;
    for (size_t i = 0; i < t->count;) {
        const dpool_range *r = &t->ranges[i];
        if (!r->used && r->base < b + size && b < r->base + r->size) { t->ranges[i] = t->ranges[--t->count]; continue; }
        if (r->base + r->size > t->next) t->next = r->base + r->size;
        i++;
    }
}
static int dpool_find(const dpool_table *t, int size, const dpool_range *but) {
    int b = 0;
    for (const dpool_range *r; (r = dpool_hit(t, b, size, but));) b = r->base + r->size;
    return b > DPOOL_IDS - size ? -1 : b;
}
static int dpool_place(dpool_table *t, const void *pool, int size) {
    int b = dpool_find(t, size, NULL);
    if (b < 0) return -1;
    dpool_drop_free(t, b, size); dpool_add_range(t, pool, b, size);
    return b;
}
// The host ID of an ID of a pool with a part range, which grows to hold it: to twice its size or more, or if that has no room to just the size it needs. -1: no room. DPOOL_MOVE: the range has to move,
// which takes g_sub_mu (sub_held). Caller holds g_dpool_mu
static int dpool_reach(const dpool_t *p, int id, int sub_held) {
    dpool_table *t = &g_tpb; const int k = p->base & (DPOOL_PARTS - 1), had = g_dpool_part[k].size, least = (id + 256) & ~255;
    int b = atomic_load_explicit(&g_dpool_part[k].base, memory_order_acquire), size = had;
    while (size <= id) size *= 2;
    for (size = size < ((p->n + 255) & ~255) ? size : ((p->n + 255) & ~255); size > had; size = least) {
        const int here = size < DPOOL_IDS - b ? size : DPOOL_IDS - b;
        dpool_range *r = dpool_hit(t, b, 1, NULL);
        if (id < here && !(b && b + id >= DPOOL_ID_LIMIT) && !dpool_hit(t, b, here, r)) { r->size = g_dpool_part[k].size = here; dpool_drop_free(t, b, here); break; }
        if (!sub_held) return DPOOL_MOVE;
        const int to = dpool_find(t, size, r);
        if (to >= 0 && !(to && to + id >= DPOOL_ID_LIMIT)) {
            if (to != b) mtl_tex_pool_move(b, to, had);
            r->used = 0; dpool_drop_free(t, b, had);
            dpool_drop_free(t, to, size); dpool_add_range(t, p, to, size);
            atomic_store_explicit(&g_dpool_part[k].base, to, memory_order_release); b = to; g_dpool_part[k].size = size;
            dpool_set_end(t, (b + p->n < (b ? DPOOL_ID_LIMIT : DPOOL_IDS) ? b + p->n : (b ? DPOOL_ID_LIMIT : DPOOL_IDS)), 1);
            break;
        }
        if (size == least) return -1;
    }
    return b && b + id >= DPOOL_ID_LIMIT ? -1 : b + id;
}
static int dpool_is_part(const dpool_t *p) { return p && p->n && p->base >= 0 && (p->base & DPOOL_BASE_PART); }
static NVNboolean dpool_init(dpool_t *pool, const pool_t *storage, ptrdiff_t off, int n, int tex) {
    *pool = (dpool_t){storage, off, 0, tex ? 0 : ~0};
    const int limit = DPOOL_ID_LIMIT, max_n = tex ? DPOOL_IDS : limit;
    if (n <= 0 || n > max_n) {
        LOG("[RED] %s pool of %d entries refused", tex ? "texture" : "sampler", n);
        return 0;
    }
    int size = (int)(((uint32_t)n + 255u) & ~255u), b = -1, part = -1, stale = -1, stale_n = 0;
    dpool_table *t = tex ? &g_tpb : &g_spb;
    pthread_mutex_lock(&g_dpool_mu);
    // Keep the range when the same pool object is initialized again in place without a Finalize (t_samp_reserved).
    for (size_t i = 0; i < t->count; i++) {
        if (t->ranges[i].used && t->ranges[i].pool == pool) {
            int old_part = -1;
            for (int k = 0; tex && k < DPOOL_PARTS; k++)
                if (g_dpool_part[k].size && atomic_load_explicit(&g_dpool_part[k].base, memory_order_acquire) == t->ranges[i].base) { old_part = k; break; }
            if (old_part < 0 && t->ranges[i].size >= size && !(t->ranges[i].base && n > limit - t->ranges[i].base)) {
                b = t->ranges[i].base;
                goto done;
            }
            stale = t->ranges[i].base; stale_n = t->ranges[i].size;
            dpool_clear(stale, stale_n, tex);
            t->ranges[i].used = 0; t->ranges[i].pool = NULL;
            if (old_part >= 0) { dpool_drop_free(t, stale, stale_n); g_dpool_part[old_part].size = 0; }
            break;
        }
    }
    if (!tex || n <= limit - DPOOL_PART) {
        size_t i = 0;
        while (i < t->count && (t->ranges[i].used || t->ranges[i].size < size || t->ranges[i].base == stale ||
                                (t->ranges[i].base && n > limit - t->ranges[i].base))) i++;
        if (i < t->count) { b = t->ranges[i].base; t->ranges[i].used = 1; t->ranges[i].pool = pool; }
        else if (n <= limit - t->next) { b = t->next; dpool_add_range(t, pool, b, size); }
    }
    if (b < 0 && tex) {
        for (part = DPOOL_PARTS - 1; part >= 0 && g_dpool_part[part].size; part--) {}
        if (part >= 0) {
            int psz = size < DPOOL_PART ? size : DPOOL_PART;
            b = dpool_place(t, pool, psz);
            if (b >= 0) { g_dpool_part[part].size = psz; atomic_store_explicit(&g_dpool_part[part].base, b, memory_order_release); }
        }
    }
    if (b < 0) {
        pthread_mutex_unlock(&g_dpool_mu);
        LOG("[RED] %s descriptor table has no range for %d entries", tex ? "texture" : "sampler", n);
        return 0;
    }
done:
    dpool_set_end(t, (b + n < (b ? limit : DPOOL_IDS) ? b + n : (b ? limit : DPOOL_IDS)), tex);
    *pool = (dpool_t){storage, off, n, part >= 0 ? (DPOOL_BASE_PART | part) : (tex ? b : ~b)};
    pthread_mutex_unlock(&g_dpool_mu);
    OLOG("%s pool n=%d, host base=%d%s", tex ? "texture" : "sampler", n, b, part >= 0 ? ", part range" : "");
    return 1;
}
int nvn_dpool_base(const void *pool, int tex) {
    if (!pool) return 0;
    const dpool_t *p = (const dpool_t *)pool;
    int base = p->base;
    if (tex && base >= 0 && (base & DPOOL_BASE_PART)) return atomic_load_explicit(&g_dpool_part[base & (DPOOL_PARTS - 1)].base, memory_order_acquire);
    return tex ? (base >= 0 ? base : 0) : (base < 0 ? ~base : 0);
}
// A capture's pool with the base it had when recorded (dm/gfx/tests/nvn_replay.m): a range of its own, whatever the other ranges are
static __attribute__((unused)) void dpool_install(dpool_table *t, const void *pool, int base, int n) {
    pthread_mutex_lock(&g_dpool_mu);
    int size = ((n > 0 ? n : 0) + 255) & ~255;
    dpool_add_range(t, pool, base, size);
    if (t == &g_tpb && base > 0) ((dpool_t *)pool)->base = base;
    else if (t == &g_spb && base > 0) ((dpool_t *)pool)->base = ~base;
    pthread_mutex_unlock(&g_dpool_mu);
}
static void dpool_finalize(dpool_t *pool, int tex) {
    if (!pool || !pool->n) return;
    dpool_table *t = tex ? &g_tpb : &g_spb;
    const int b = nvn_dpool_base(pool, tex), part = tex && dpool_is_part(pool), k = pool->base & (DPOOL_PARTS - 1);
    pthread_mutex_lock(&g_dpool_mu);
    int n = pool->n;
    if (part) n = g_dpool_part[k].size;
    else {
        for (size_t i = 0; i < t->count; i++) if (t->ranges[i].used && t->ranges[i].base == b) { n = t->ranges[i].size; break; }
    }
    pthread_mutex_unlock(&g_dpool_mu);
    dpool_clear(b, n, tex);
    pool->n = 0;
    pool->base = tex ? 0 : ~0;
    pthread_mutex_lock(&g_dpool_mu);
    for (size_t i = 0; i < t->count; i++) if (t->ranges[i].used && t->ranges[i].base == b) { t->ranges[i].used = 0; t->ranges[i].pool = NULL; break; }
    if (part) { dpool_drop_free(t, b, n); g_dpool_part[k].size = 0; }
    pthread_mutex_unlock(&g_dpool_mu);
}
static int dpool_slot(const void *pool, int id, int tex) {
    const dpool_t *p = (const dpool_t *)pool;
    if (!p || id < 0 || id >= p->n) return -1;
    if (tex && dpool_is_part(p)) return 0;
    int b = nvn_dpool_base(p, tex);
    if (b < 0 || (b && id >= DPOOL_ID_LIMIT - b) || id >= DPOOL_IDS - b) return -1;
    return b + id;
}
static void dpool_reg_tex(const void *pool, int id, const tex_t *t, const view_t *v, void (*reg)(int, const tex_t *, const view_t *)) {
    int slot = dpool_slot(pool, id, 1); if (slot < 0) return;
    if (!dpool_is_part(pool)) { reg(slot, t, v); return; }
    for (int sub_held = 0;; sub_held = 1) {
        if (sub_held) sub_lock_whole();
        pthread_mutex_lock(&g_dpool_mu);
        slot = dpool_reach(pool, id, sub_held);
        if (slot >= 0) reg(slot, t, v);
        pthread_mutex_unlock(&g_dpool_mu);
        if (sub_held) pthread_mutex_unlock(&g_sub_mu);
        if (slot != DPOOL_MOVE) break;
    }
    static _Atomic int once;
    if (slot < 0 && !atomic_fetch_add(&once, 1)) LOG("[RED] texture descriptor table has no room for ID %d of a pool of %d entries: dropped", id, ((const dpool_t *)pool)->n);
}
// The pools each command buffer last bound are kept in its own host state (cmd_t tex_base / samp_base). They used to be a 64-entry list of command buffers that was never cleared:
// Dark Souls Remastered binds one of 12 sampler pools in more than 64 command buffers, and every later one read its samplers through the first pool's numbering
NVN(nvnTexturePoolInitialize, NVNboolean, NVNtexturePool *tp, const NVNmemoryPool *p, ptrdiff_t off, int n) {
    return dpool_init((dpool_t *)tp, (const pool_t *)p, off, n, 1);
}
NVN(nvnTexturePoolFinalize, void, NVNtexturePool *tp) { dpool_finalize((dpool_t *)tp, 1); }
NVN(nvnTexturePoolRegisterTexture, void, const NVNtexturePool *tp, int id, const NVNtexture *t, const NVNtextureView *v) {
    dpool_reg_tex(tp, id, (const tex_t *)t, (const view_t *)v, mtl_reg_tex);
}
// Image descriptors live in the same pool index space as texture descriptors, and image handles are pool indices (nvnDeviceGetImageHandle; BindImages below), so an image
// registers into the same table. Hyrule Warriors: Age of Calamity registers the images its compute shaders write in the first battle (earlier games registered only textures)
NVN(nvnTexturePoolRegisterImage, void, const NVNtexturePool *tp, int id, const NVNtexture *t, const NVNtextureView *v) {
    dpool_reg_tex(tp, id, (const tex_t *)t, (const view_t *)v, mtl_reg_image);
}
// Entries 0 and 1 of a sampler pool: the game's own NVN driver writes two sampler descriptors there in nvnSamplerPoolInitialize, and a game may sample with sampler ID 0 without
// registering it. The S2Arm project read it in the disassembly of six SDK versions (ported from its 3b477729; not checked against a driver here): linear minification and
// magnification, no mipmap filter, LOD 0..1000, compare LESS (off), wrap CLAMP_TO_EDGE on all three axes, anisotropy 1 for entry 0 and 2 for entry 1; nvnTexturePoolInitialize writes
// none. With the driver replaced the replay had none, and a draw sampling ID 0 drew with the stand-in sampler ("sampler ID %d not registered"; S2Arm counted 5,315 such draws in a run
// of one game on its Android build). They are registered here; a game that registers these IDs itself later overrides them, as its write to the pool memory does on the console.
// A pool too small for both gets what fits
static void samp_pool_reserved(int base, int n) {   // base: the pool's (dpool_init); -1, a pool the table had no room for, registers none over the first pool's
    if (base < 0) return;
    samp_par r; memset(&r, 0, sizeof r);
    r.minf = NVN_MIN_FILTER_LINEAR; r.magf = NVN_MAG_FILTER_LINEAR; r.ws = r.wt = r.wr = NVN_WRAP_MODE_CLAMP_TO_EDGE;
    r.cmp_func = NVN_COMPARE_FUNC_LESS; r.lod_min = 0.f; r.lod_max = 1000.f;
    for (int id = 0; id < 2 && id < n; id++) { r.aniso = id ? 2.f : 1.f; mtl_reg_samp(base + id, &r); }
}
NVN(nvnSamplerPoolInitialize, NVNboolean, NVNsamplerPool *sp, const NVNmemoryPool *p, ptrdiff_t off, int n) {
    if (!dpool_init((dpool_t *)sp, (const pool_t *)p, off, n, 0)) return 0;
    samp_pool_reserved(nvn_dpool_base(sp, 0), n);
    return 1;
}
NVN(nvnSamplerPoolFinalize, void, NVNsamplerPool *sp) { dpool_finalize((dpool_t *)sp, 0); }
NVN(nvnSamplerPoolRegisterSampler, void, const NVNsamplerPool *sp, int id, const NVNsampler *s) {
    if (!s) return;
    int slot = dpool_slot(sp, id, 0);
    if (slot >= 0) mtl_reg_samp(slot, &((const samp_t *)s)->p);
}
// straight from a builder, without a sampler object (FINAL FANTASY TACTICS - The Ivalice Chronicles registers its samplers this way)
NVN(nvnSamplerPoolRegisterSamplerBuilder, void, const NVNsamplerPool *sp, int id, const NVNsamplerBuilder *b) {
    if (!b) return;
    int slot = dpool_slot(sp, id, 0);
    if (slot >= 0) mtl_reg_samp(slot, &((const samp_builder_t *)b)->p);
}
// Unreal Engine reads a descriptor pool's size back at device setup (Octopath Traveler 0)
NVN(nvnTexturePoolGetMemoryPool, const NVNmemoryPool *, const NVNtexturePool *tp) { return (const NVNmemoryPool *)((const dpool_t *)tp)->pool; }
NVN(nvnTexturePoolGetMemoryOffset, ptrdiff_t, const NVNtexturePool *tp) { return (ptrdiff_t)((const dpool_t *)tp)->off; }
NVN(nvnTexturePoolGetSize, int, const NVNtexturePool *tp) { return ((const dpool_t *)tp)->n; }
NVN(nvnSamplerPoolGetMemoryPool, const NVNmemoryPool *, const NVNsamplerPool *sp) { return (const NVNmemoryPool *)((const dpool_t *)sp)->pool; }
NVN(nvnSamplerPoolGetMemoryOffset, ptrdiff_t, const NVNsamplerPool *sp) { return (ptrdiff_t)((const dpool_t *)sp)->off; }
NVN(nvnSamplerPoolGetSize, int, const NVNsamplerPool *sp) { return ((const dpool_t *)sp)->n; }

// ---------- Textures ----------
#define TB(b) ((tex_builder_t *)(b))
NVN(nvnTextureBuilderSetDefaults, void, NVNtextureBuilder *b) {
    NVNdevice *dev = TB(b)->dev; memset(b, 0, sizeof(tex_builder_t)); TB(b)->dev = dev;
    TB(b)->d.target = NVN_TEXTURE_TARGET_2D; TB(b)->d.levels = 1;   // dimensions remain unset (zero)
}
NVN(nvnTextureBuilderSetDevice, void, NVNtextureBuilder *b, NVNdevice *d) { TB(b)->dev = d; }
NVN(nvnTextureBuilderGetDevice, NVNdevice *, const NVNtextureBuilder *b) { return ((const tex_builder_t *)b)->dev; }
NVN(nvnTextureBuilderSetFlags, void, NVNtextureBuilder *b, int f) { TB(b)->d.flags = f; }
NVN(nvnTextureBuilderSetTarget, void, NVNtextureBuilder *b, NVNtextureTarget t) { TB(b)->d.target = t; }
NVN(nvnTextureBuilderSetWidth, void, NVNtextureBuilder *b, int v) { TB(b)->d.width = v; }
NVN(nvnTextureBuilderSetHeight, void, NVNtextureBuilder *b, int v) { TB(b)->d.height = v; }
NVN(nvnTextureBuilderSetDepth, void, NVNtextureBuilder *b, int v) { TB(b)->d.depth = v; }
NVN(nvnTextureBuilderSetSize1D, void, NVNtextureBuilder *b, int w) { TB(b)->d.width = w; TB(b)->d.height = TB(b)->d.depth = 1; }
NVN(nvnTextureBuilderSetLevels, void, NVNtextureBuilder *b, int v) { TB(b)->d.levels = v; }
NVN(nvnTextureBuilderSetFormat, void, NVNtextureBuilder *b, NVNformat f) { TB(b)->d.format = f; }
NVN(nvnTextureBuilderSetSamples, void, NVNtextureBuilder *b, int s) { TB(b)->d.samples = s; }
NVN(nvnTextureBuilderSetStride, void, NVNtextureBuilder *b, ptrdiff_t s) { TB(b)->d.stride = (uint32_t)s; }
NVN(nvnTextureBuilderSetStorage, void, NVNtextureBuilder *b, NVNmemoryPool *p, ptrdiff_t off) { TB(b)->pool = (pool_t *)p; TB(b)->off = off; }
NVN(nvnTextureBuilderSetPackagedTextureLayout, void, NVNtextureBuilder *b, const NVNpackagedTextureLayout *l) {
    TB(b)->has_layout = l != NULL; if (l) memcpy(TB(b)->layout, l->layout, 8);
    TB(b)->d.pkg_layout = l ? (l->layout[0] | (l->layout[1] & 0xf) << 8) + 1 : 0;
}
NVN(nvnTextureBuilderGetFlags, NVNtextureFlags, const NVNtextureBuilder *b) { return (NVNtextureFlags)((const tex_builder_t *)b)->d.flags; }
static uint64_t g_layout_logged;
static void log_layout(const tex_builder_t *b, const nvn_texlayout *L) {
    if (b->has_layout && g_layout_logged++ < 16)
        LOG("[nvn] packaged texture %ux%ux%u levels %u format %#x target %d layout bytes %02x%02x%02x%02x%02x%02x%02x%02x → block height log2=%u width alignment log2=%u size %#llx",
            b->d.width, b->d.height, b->d.depth, b->d.levels, b->d.format, b->d.target, b->layout[0], b->layout[1], b->layout[2],
            b->layout[3], b->layout[4], b->layout[5], b->layout[6], b->layout[7], L->tileH, b->layout[1] & 0xf, L->size);
}
NVN(nvnTextureBuilderGetStorageSize, size_t, const NVNtextureBuilder *b) {
    nvn_texlayout L; nvn_tex_layout(&((const tex_builder_t *)b)->d, &L);
    if (!L.bpb) LOG("[RED] TextureBuilderGetStorageSize unknown format %#x", ((const tex_builder_t *)b)->d.format);
    log_layout((const tex_builder_t *)b, &L);
    return L.size;
}
NVN(nvnTextureBuilderGetStorageAlignment, size_t, const NVNtextureBuilder *b) {
    nvn_texlayout L; nvn_tex_layout(&((const tex_builder_t *)b)->d, &L); return L.align;
}
// The tiled levels of a sparse texture and its tile size (nvn_tex_sparse_tiles). OCTOPATH TRAVELER (Unreal Engine 4 on SDK 3.5.1) sizes a sparse texture's mip tail as storage(all
// levels) − storage(numTiledLevels levels) and allocates it from its heap at boot (main+0x1f1a688); unimplemented, the count was stack garbage and it asked for the whole 1.75 GB texture twice
static void sparse_layout(const nvn_texdesc *d, NVNtextureSparseTileLayout *o) {
    uint32_t tw, th, td; memset(o, 0, sizeof *o);
    o->numTiledLevels = nvn_tex_sparse_tiles(d, &tw, &th, &td); o->tileWidth = (int)tw; o->tileHeight = (int)th; o->tileDepth = (int)td;
}
NVN(nvnTextureBuilderGetSparseTileLayout, void, const NVNtextureBuilder *b, NVNtextureSparseTileLayout *o) { sparse_layout(&((const tex_builder_t *)b)->d, o); }
#define TX(t) ((tex_t *)(t))
#define CTX(t) ((const tex_t *)(t))
// Textures the CPU fills in place (profile tex_flush_upload): Tears of the Kingdom streams its textures (TexToGo, already in the GPU's block-linear layout) straight into
// CPU-cached memory pools and publishes each with nvnMemoryPoolFlushMappedRange (9,436 calls at boot), without a packaged layout or WriteTexels. They stayed GPU-only
// textures with content 0, and the G-buffer's base colour came out black. Textures that can hold such data (not render targets, not linear, no packaged layout, in a pool
// the CPU can write) are registered by address range; a flush that covers part of one marks it CPU-written (mtl_tex_cpu_written: uploaded from guest memory, re-uploaded
// when its pages change). Off by default: in another game a flushed range could cover an image a shader writes, whose GPU content the upload would replace
// stamp: dirty-page generation at registration (tex_dirty_upload); span: its tracked range (nvn_dirty_span), so a check needs no search over every pool; edge_h: hashes of its bytes in its edge pages at the stamp (ft_edges_take), edged = they hold
typedef struct { const uint8_t *mem; uint64_t size; tex_t t; uint64_t stamp; const void *span; uint64_t edge_h[2]; int edged; uint8_t edge_skips, edge_poll; nvn_dirty_hold wp; } flush_tex;
typedef struct { uint64_t serial; uint32_t idx1; } ft_hent;   // open-addressed serial -> g_ft[idx1 - 1] index (0 = empty)
static flush_tex *g_ft; static size_t g_nft, g_cft, g_ft_edge_poll_n; static pthread_mutex_t g_ft_mu = PTHREAD_MUTEX_INITIALIZER;
static ft_hent *g_ft_ht; static size_t g_ft_hcap;
static inline size_t ft_hslot(uint64_t s, size_t mask) {
    s ^= s >> 33; s *= 0xff51afd7ed558ccdull; s ^= s >> 33;
    return (size_t)s & mask;
}
static void ft_ht_grow_locked(size_t need) {
    size_t cap = g_ft_hcap ? g_ft_hcap : 2048;
    while (cap * 7 < need * 10) cap <<= 1;
    ft_hent *nt = calloc(cap, sizeof *nt);
    if (!nt) die("flush_tex hash allocation failed");
    size_t mask = cap - 1;
    for (size_t i = 0; i < g_nft; i++) {
        uint64_t s = g_ft[i].t.serial;
        if (!s) continue;
        size_t h = ft_hslot(s, mask);
        while (nt[h].idx1) h = (h + 1) & mask;
        nt[h].serial = s;
        nt[h].idx1 = (uint32_t)(i + 1);
    }
    free(g_ft_ht); g_ft_ht = nt; g_ft_hcap = cap;
}
static void ft_ht_put_locked(uint64_t serial, size_t idx) {
    if (!serial) return;
    if (!g_ft_hcap || (g_nft + 1) * 10 >= g_ft_hcap * 7) ft_ht_grow_locked(g_nft + 1);
    size_t mask = g_ft_hcap - 1, h = ft_hslot(serial, mask);
    while (g_ft_ht[h].idx1 && g_ft_ht[h].serial != serial) h = (h + 1) & mask;
    g_ft_ht[h].serial = serial;
    g_ft_ht[h].idx1 = (uint32_t)(idx + 1);
}
static void ft_ht_update_locked(uint64_t serial, size_t idx) {
    if (!serial || !g_ft_hcap) return;
    size_t mask = g_ft_hcap - 1, h = ft_hslot(serial, mask);
    while (g_ft_ht[h].idx1) {
        if (g_ft_ht[h].serial == serial) { g_ft_ht[h].idx1 = (uint32_t)(idx + 1); return; }
        h = (h + 1) & mask;
    }
}
static size_t ft_ht_find_locked(uint64_t serial) {
    if (!serial || !g_ft_hcap) return SIZE_MAX;
    size_t mask = g_ft_hcap - 1, h = ft_hslot(serial, mask);
    while (g_ft_ht[h].idx1) {
        if (g_ft_ht[h].serial == serial) return (size_t)g_ft_ht[h].idx1 - 1;
        h = (h + 1) & mask;
    }
    return SIZE_MAX;
}
static void ft_ht_del_locked(uint64_t serial) {   // Knuth backward-shift delete: zero tombstones
    if (!serial || !g_ft_hcap) return;
    size_t mask = g_ft_hcap - 1, hole = ft_hslot(serial, mask);
    while (g_ft_ht[hole].idx1 && g_ft_ht[hole].serial != serial) hole = (hole + 1) & mask;
    if (!g_ft_ht[hole].idx1) return;
    for (size_t scan = (hole + 1) & mask; g_ft_ht[scan].idx1; scan = (scan + 1) & mask) {
        size_t home = ft_hslot(g_ft_ht[scan].serial, mask);
        if (((hole - home) & mask) < ((scan - home) & mask)) {
            g_ft_ht[hole] = g_ft_ht[scan];
            hole = scan;
        }
    }
    g_ft_ht[hole].serial = 0;
    g_ft_ht[hole].idx1 = 0;
}
static void ft_erase_locked(size_t i) {
    nvn_dirty_hold wp = g_ft[i].wp;
    uint64_t old_ser = g_ft[i].t.serial;
    if (g_ft[i].edge_poll && g_ft_edge_poll_n) g_ft_edge_poll_n--;
    ft_ht_del_locked(old_ser);
    size_t next = g_nft - 1;
    if (i != next) {
        g_ft[i] = g_ft[next];
        ft_ht_update_locked(g_ft[i].t.serial, i);
    }
    __atomic_store_n(&g_nft, next, __ATOMIC_RELEASE);
    if (wp.span) nvn_dirty_unhold(&wp);
}
// Serializes nvn_ft_poll's out-of-lock rewrite pass with nvnMemoryPoolFinalize (ft_drop_pool), so a poll never reads freed pool memory or resurrects g_cpu_pools after finalize. Lock order: g_ft_poll_mu → g_ft_mu / g_smu
static pthread_mutex_t g_ft_poll_mu = PTHREAD_MUTEX_INITIALIZER;
// Writes beside a registered texture (tex_dirty_upload). The tracker marks whole host pages (16 KB) dirty, and a texture's storage need not start or end on one: its first and last pages
// are shared with whatever lies beside it, as for the packaged textures' re-uploads (pkg_edges_clean in nvn_mtl.m). The Great Ace Attorney Chronicles keeps its window textures and render
// targets in its 1000 MB CPU_CACHED pool at 0x200 past a page, beside textures it fills from the CPU (ser=262, 256x256, shares the first window texture's last page): every 1920x1080 one,
// no page wholly inside it written, came out CPU-written at the first poll, and the present thread then re-uploaded a window texture from its storage ([RED] "up_begin called on thread
// 'nvn-present'", abort about a second into boot). So hashes of the texture's bytes in its edge pages are kept at the stamp, and a texture whose only written pages are its edges, with
// those bytes unchanged, is stamped and protected again instead of taken as written. The edges are the whole storage when it lies within two pages (no page wholly inside)
static void ft_edge_ranges(const uint8_t *mem, uint64_t size, uintptr_t r[2][2], uintptr_t *ia, uintptr_t *ie) {   // as pkg_edge_ranges
    uintptr_t pg = (uintptr_t)getpagesize(), a = (uintptr_t)mem, e = a + size;
    *ia = (a + pg - 1) & ~(pg - 1); *ie = e & ~(pg - 1);
    if (*ie <= *ia) { r[0][0] = a; r[0][1] = e; r[1][0] = r[1][1] = 0; *ia = *ie = 0; return; }
    r[0][0] = a; r[0][1] = *ia; r[1][0] = *ie; r[1][1] = e;
}
static uint64_t ft_hash(uintptr_t lo, uintptr_t hi) {
    const uint8_t *p = (const uint8_t *)lo; size_t n = hi - lo, i = 0; uint64_t h = 0x9e3779b97f4a7c15ull ^ n, w;
    for (; i + 8 <= n; i += 8) { memcpy(&w, p + i, 8); h ^= w * 0x87c37b91114253d5ull; h = ((h << 31) | (h >> 33)) * 0x4cf5ad432745937full; }
    for (; i < n; i++) h = (h ^ p[i]) * 0x100000001b3ull;
    return h ^ (h >> 29);
}
static void ft_edges_take(flush_tex *f) {   // right after the stamp and the protection: read after them, then dropped if a write reached them meanwhile
    uintptr_t r[2][2], ia, ie; ft_edge_ranges(f->mem, f->size, r, &ia, &ie);
    for (int i = 0; i < 2; i++) f->edge_h[i] = r[i][1] > r[i][0] ? ft_hash(r[i][0], r[i][1]) : 0;
    f->edged = !nvn_dirty_since_span(f->span, f->mem, f->size, f->stamp);
}
enum { FT_EDGE_POLL_K = 2 };
static uint64_t g_ft_edge_skips;
static int ft_written(flush_tex *f) {   // g_ft_mu held: the CPU wrote the texture's bytes since its stamp. Only its edge pages written, with its bytes there unchanged: stamped again, 0
    uintptr_t r[2][2], ia, ie;
    if (f->edge_poll) {
        ft_edge_ranges(f->mem, f->size, r, &ia, &ie);
        if (ie > ia && nvn_dirty_since_span(f->span, (const void *)ia, ie - ia, f->stamp)) return 1;
        for (int i = 0; i < 2; i++) if (r[i][1] > r[i][0] && ft_hash(r[i][0], r[i][1]) != f->edge_h[i]) return 1;
        return 0;
    }
    if (!nvn_dirty_since_span(f->span, f->mem, f->size, f->stamp)) return 0;
    if (!f->edged) return 1;
    ft_edge_ranges(f->mem, f->size, r, &ia, &ie);
    if (ie > ia && nvn_dirty_since_span(f->span, (const void *)ia, ie - ia, f->stamp)) return 1;
    int promote = mtl_edge_poll_on() && f->edge_skips + 1 >= FT_EDGE_POLL_K;
    uint64_t st = nvn_dirty_now();
    if (promote) {
        nvn_dirty_hold old_wp = f->wp, new_wp = {0};
        if (ie > ia) nvn_dirty_hold_protect((const void *)ia, ie - ia, NVN_WP_FT, &new_wp);
        f->wp = new_wp;
        if (old_wp.span) nvn_dirty_unhold(&old_wp);
    } else if (f->wp.span && f->wp.lo == (uintptr_t)f->mem && f->wp.hi == (uintptr_t)f->mem + f->size) {
        nvn_dirty_reprotect_held(&f->wp, NVN_WP_FT);   // take the stamp, protect, then read: a later write is seen at the next check
    } else {
        nvn_dirty_hold old_wp = f->wp, new_wp = {0};
        nvn_dirty_hold_protect(f->mem, f->size, NVN_WP_FT, &new_wp);
        f->wp = new_wp;
        if (old_wp.span) nvn_dirty_unhold(&old_wp);
    }
    if (ie > ia && nvn_dirty_since_span(f->span, (const void *)ia, ie - ia, f->stamp)) return 1;
    for (int i = 0; i < 2; i++) if (r[i][1] > r[i][0] && ft_hash(r[i][0], r[i][1]) != f->edge_h[i]) return 1;
    f->stamp = st;
    if (promote) { f->edge_poll = 1; g_ft_edge_poll_n++; }
    else if (f->edge_skips < 255) f->edge_skips++;
    if (++g_ft_edge_skips <= 4) LOG("[nvn] registered texture: only the pages it shares with other data were written, its bytes there unchanged: not taken as written (ser=%llu %ux%u format %#x, %llu so far)",
                                    (unsigned long long)f->t.serial, f->t.d.width, f->t.d.height, f->t.d.format, (unsigned long long)g_ft_edge_skips);
    return 0;
}
static void ft_add(const tex_t *t) {
    // Buffer textures are views onto the pool buffer the GPU reads directly (tex_mtl in nvn_mtl.m); an upload would push Age of Calamity's 1,048,576-texel R32F one through tex_desc, past Metal's 2D limit
    // COMPRESSIBLE is a memory-compression hint, not a data format: a game that sets it on every texture it creates (SD GUNDAM G GENERATION CROSS RAYS,
    // SDK 9.4.1) still writes plain texels, so those textures must be registered too or the CPU writes that follow stay invisible (its tutorial overlay's
    // background never appeared). A CPU_NO_ACCESS pool keeps the exclusion: there the compression tags may really be there.
    // A sparse pool's addresses are no memory the CPU writes or flushes, and no range nvn_dirty tracks, so they read as dirty at once: every texture in one, a render target too, came out CPU-written at its first
    // use in a profile with tex_dirty_upload. What the CPU wrote into the physical pages behind one is seen through the page table instead (tex_from_storage, sparse_look)
    if (!DM_GAME_TEX_FLUSH_UPLOAD || !t->mem || !t->pool || t->pool->vp || t->has_layout || t->d.target == NVN_TEXTURE_TARGET_BUFFER || (t->pool->flags & NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS) ||
        (t->d.flags & (NVN_TEXTURE_FLAGS_LINEAR | NVN_TEXTURE_FLAGS_LINEAR_RENDER_TARGET))) return;
    // Clamp direct guest-pool byte tracking to [0, pool->size - off) (pool-tail clamp issue first reported by the S2Arm project).
    if (t->off < 0 || (uint64_t)t->off >= t->pool->size) return;
    uint64_t ft_avail = t->pool->size - (uint64_t)t->off;
    uint64_t ft_sz = t->L.size <= ft_avail ? t->L.size : ft_avail;
    if (!ft_sz) return;
    flush_tex f = {t->mem, ft_sz, *t, nvn_dirty_now(), NULL, {0, 0}, 0, 0, 0, {0}};
    if (DM_GAME_TEX_DIRTY_UPLOAD) nvn_dirty_hold_protect(t->mem, ft_sz, NVN_WP_FT, &f.wp);   // see nvn_ft_written
    f.span = nvn_dirty_span(t->mem, ft_sz);
    if (DM_GAME_TEX_DIRTY_UPLOAD) ft_edges_take(&f);
    pthread_mutex_lock(&g_ft_mu);
    if (g_nft == g_cft && !(g_ft = realloc(g_ft, (g_cft = g_cft ? 2 * g_cft : 1024) * sizeof *g_ft))) die("flush_tex allocation failed");
    size_t idx = g_nft;
    g_ft[idx] = f;
    ft_ht_put_locked(f.t.serial, idx);
    __atomic_store_n(&g_nft, idx + 1, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&g_ft_mu);
}
static void ft_del(uint64_t serial) {
    if (!DM_GAME_TEX_FLUSH_UPLOAD || !serial) return;
    if (__builtin_expect(__atomic_load_n(&g_nft, __ATOMIC_ACQUIRE) == 0, 1)) return;
    pthread_mutex_lock(&g_ft_mu);
    size_t i = ft_ht_find_locked(serial);
    if (i < g_nft) ft_erase_locked(i);
    pthread_mutex_unlock(&g_ft_mu);
}
void nvn_ft_del(uint64_t serial) { ft_del(serial); }
// A memory pool's Finalize ends every texture made on its storage, whether or not its texture objects have been finalized yet: drop them from g_ft before the pool's dirty range and
// backing memory go, so nvn_ft_poll never hashes unmapped edge pages (ft_hash) or hands a dangling t->pool to mtl_tex_cpu_rewritten, and ft_flush never matches reused addresses
static void ft_drop_pool(const void *pool) {
    if (!DM_GAME_TEX_FLUSH_UPLOAD || !pool) return;
    pthread_mutex_lock(&g_ft_poll_mu);
    pthread_mutex_lock(&g_ft_mu);
    for (size_t i = 0; i < g_nft;)
        if (g_ft[i].t.pool == pool) ft_erase_locked(i); else i++;
    pthread_mutex_unlock(&g_ft_mu);
    pthread_mutex_unlock(&g_ft_poll_mu);
}
// Profile tex_dirty_upload: Tears of the Kingdom fills some textures from the CPU after creating them and publishes them with no NVN flush at all (os::FlushDataCache runs
// natively; its 121-layer ASTC terrain material arrays, 42 MB each). They stayed GPU-only textures with content 0, which ASTC decodes as the error colour, and the cave came out magenta.
// ft_add write-protects a registered texture's pages, and on its first resolution (tex_mtl, submit thread) a write since then makes it CPU-written like a flushed one
int nvn_ft_written(const tex_t *t) {
    if (!DM_GAME_TEX_DIRTY_UPLOAD || !t->serial) return 0;
    if (__builtin_expect(__atomic_load_n(&g_nft, __ATOMIC_ACQUIRE) == 0, 1)) return 0;
    int r = 0; pthread_mutex_lock(&g_ft_mu);
    size_t i = ft_ht_find_locked(t->serial);
    if (i < g_nft && ft_written(&g_ft[i])) { r = 1; ft_erase_locked(i); }
    pthread_mutex_unlock(&g_ft_mu);
    if (r) mtl_tex_cpu_written(t);
    return r;
}
int nvn_ft_tracked(uint64_t serial) {   // registered and not resolved yet: its storage holds whatever the CPU has written, and the GPU's writes (nvn_mtl.m gsb_store)
    if (!DM_GAME_TEX_FLUSH_UPLOAD || !serial) return 0;
    if (__builtin_expect(__atomic_load_n(&g_nft, __ATOMIC_ACQUIRE) == 0, 1)) return 0;
    pthread_mutex_lock(&g_ft_mu);
    int r = ft_ht_find_locked(serial) < g_nft;
    pthread_mutex_unlock(&g_ft_mu);
    return r;
}
// Later writes (tex_dirty_upload): a texture first resolved before the CPU filled it stays a GPU-only texture, and the first-use check above never runs for it again.
// Once per submission, when guest memory has changed since the last look, the registered textures whose pages were written since registration are handed to mtl_tex_cpu_rewritten
// (nvn_mtl.m), which makes them CPU-written (tex_mtl_ then drops the GPU-only texture and uploads it) unless their content is the GPU's. Tears of the Kingdom fills its 5120x5120 BC4
// roughness atlas from the CPU after first binding it, as tiles stream in; Ocarina of Time rewrites its terrain tiles' maps as tile slots are reused. An uploaded texture, or one left to
// the GPU for good, leaves the list. One whose storage the GPU wrote after the CPU's write (MTL_REWRITE_GPU_NOW) stays on it with a new stamp, so the CPU's next rewrite is asked about
// again: its pages are stamped and protected before the question (nvn_dirty_now's rule), so a write during or after it is seen by a later poll. Entries stay in the list while the
// question is asked outside g_ft_mu, and are found again by serial: one a finalize (ft_del) or a flush (ft_flush) removed meanwhile is not put back
// Each poll looks at no more than FT_POLL_BYTES of registered textures, going on where the last one stopped; any guest write starts another pass over the whole list.
// Checking every texture at every submission cost TOTK 0.4 ms of submit CPU per frame on the Mac; this way a texture is picked up a few submissions later at most
enum { FT_POLL_BYTES = 128 << 20 };
void nvn_ft_poll(void) {
    if (!DM_GAME_TEX_DIRTY_UPLOAD) return;
    pthread_mutex_lock(&g_ft_poll_mu);
    static uint64_t gen; static size_t cur, left;
    static struct { tex_t t; uint64_t size; size_t at; int how; nvn_dirty_hold wp; } *hit; static size_t chit; size_t nhit = 0;
    uint64_t now = nvn_dirty_now(), scanned = 0;
    pthread_mutex_lock(&g_ft_mu);
    if (now != gen) { gen = now; left = g_nft; }   // guest memory changed: every entry gets one more look
    if (left > g_nft) left = g_nft;
    int did_edge = 0;
    while (left && g_nft && scanned < FT_POLL_BYTES) {
        if (cur >= g_nft) cur = 0;
        scanned += g_ft[cur].size; left--;
        if (g_ft[cur].edge_poll) did_edge = 1;
        if (ft_written(&g_ft[cur])) {   // writes beside it only (its edge pages, its bytes there unchanged) restamp it and are no hit
            if (nhit == chit && !(hit = realloc(hit, (chit = chit ? 2 * chit : 64) * sizeof *hit))) die("nvn_ft_poll allocation failed");
            hit[nhit].t = g_ft[cur].t; hit[nhit].size = g_ft[cur].size; hit[nhit].wp = (nvn_dirty_hold){0}; hit[nhit++].at = cur;
        }
        cur++;
    }
    // Edge-polled entries leave their partial edge pages writable, so a real CPU write to their own edge bytes moves neither g_now nor left: poll them here when the main scan has nothing left
    if (!left && !did_edge && g_ft_edge_poll_n) {
        for (size_t i = 0; i < g_nft && scanned < FT_POLL_BYTES; i++) {
            if (!g_ft[i].edge_poll) continue;
            scanned += g_ft[i].size;
            if (ft_written(&g_ft[i])) {
                if (nhit == chit && !(hit = realloc(hit, (chit = chit ? 2 * chit : 64) * sizeof *hit))) die("nvn_ft_poll allocation failed");
                hit[nhit].t = g_ft[i].t; hit[nhit].size = g_ft[i].size; hit[nhit].wp = (nvn_dirty_hold){0}; hit[nhit++].at = i;
            }
        }
    }
    pthread_mutex_unlock(&g_ft_mu);
    if (!nhit) { pthread_mutex_unlock(&g_ft_poll_mu); return; }
    uint64_t st = nvn_dirty_now();
    for (size_t i = 0; i < nhit; i++) nvn_dirty_hold_protect(hit[i].t.mem, hit[i].size, NVN_WP_FT, &hit[i].wp);
    static uint64_t up, kept;
    for (size_t i = 0; i < nhit; i++) {   // outside g_ft_mu: the question takes the serial table's and the storage spans' locks
        const tex_t *t = &hit[i].t;
        hit[i].how = mtl_tex_cpu_rewritten(t);
        if (hit[i].how == MTL_REWRITE_UPLOADED && ++up <= 4)
            LOG("[nvn] registered texture written by the CPU after its first use: uploaded from its storage (ser=%llu %ux%ux%u format %#x levels %u, %llu bytes; %llu so far)",
                (unsigned long long)t->serial, t->d.width, t->d.height, t->d.depth, t->d.format, t->d.levels, (unsigned long long)t->L.size, (unsigned long long)up);
        if (hit[i].how == MTL_REWRITE_GPU_NOW && ++kept <= 4)
            LOG("[nvn] registered texture written by the CPU after its first use, left to the GPU until the CPU rewrites it (the GPU wrote its storage after the CPU): ser=%llu %ux%ux%u format %#x levels %u, %llu bytes (%llu so far, %llu uploaded)",
                (unsigned long long)t->serial, t->d.width, t->d.height, t->d.depth, t->d.format, t->d.levels, (unsigned long long)t->L.size, (unsigned long long)kept, (unsigned long long)up);
    }
    pthread_mutex_lock(&g_ft_mu);
    for (size_t i = 0; i < nhit; i++) {   // where the scan saw it, unless an entry was removed meanwhile (a removal moves the last entry into its place)
        size_t j = hit[i].at;
        if (j >= g_nft || g_ft[j].t.serial != hit[i].t.serial)
            j = ft_ht_find_locked(hit[i].t.serial);
        if (j >= g_nft) { if (hit[i].wp.span) { nvn_dirty_unhold(&hit[i].wp); hit[i].wp = (nvn_dirty_hold){0}; } continue; }
        if (hit[i].how == MTL_REWRITE_GPU_NOW) {
            if (g_ft[j].edge_poll && g_ft_edge_poll_n) g_ft_edge_poll_n--;
            nvn_dirty_hold old_wp = g_ft[j].wp;
            g_ft[j].wp = hit[i].wp; hit[i].wp = (nvn_dirty_hold){0};
            if (old_wp.span) nvn_dirty_unhold(&old_wp);
            g_ft[j].edge_poll = 0; g_ft[j].edge_skips = 0; g_ft[j].stamp = st; ft_edges_take(&g_ft[j]);
        }   // its edges as they are now, read after st's protection
        else {
            ft_erase_locked(j);
            if (hit[i].wp.span) { nvn_dirty_unhold(&hit[i].wp); hit[i].wp = (nvn_dirty_hold){0}; }
        }
    }
    pthread_mutex_unlock(&g_ft_mu);
    pthread_mutex_unlock(&g_ft_poll_mu);
}
static void ft_flush(const uint8_t *a, uint64_t n) {
    if (!DM_GAME_TEX_FLUSH_UPLOAD || !a || !n || n > UINTPTR_MAX - (uintptr_t)a) return;
    if (__builtin_expect(__atomic_load_n(&g_nft, __ATOMIC_ACQUIRE) == 0, 1)) return;
    pthread_mutex_lock(&g_ft_mu);
    for (size_t i = 0; i < g_nft;)
        if (g_ft[i].mem < a + n && a < g_ft[i].mem + g_ft[i].size) { mtl_tex_cpu_written(&g_ft[i].t); ft_erase_locked(i); } else i++;
    pthread_mutex_unlock(&g_ft_mu);
}
// Flushed ranges (every game): what the CPU published with nvnMemoryPoolFlushMappedRange, as disjoint [lo, hi) spans sorted by start (touching spans merge), dropped with their pool.
// Until the GPU first uses a texture it has not written it, so storage the game flushed before that first use is the texture's content: tex_init_fill (nvn_mtl.m) fills the new GPU
// texture from it once, as it does for a pool the CPU cannot access. Breath of the Wild copies its precomputed sky scattering tables (System/KSys/sky.skybin: a 256x32x16 RGBA16F 3D
// texture and two 2D ones) into CPU_CACHED pools of their own with memcpy and flushes them (main+0x1257d50); as GPU textures of zeros the sky had no scattered light and came out
// brownish grey instead of blue (GitHub issue #52). Textures the CPU keeps writing after their first use still need the profile's tex_flush_upload / tex_dirty_upload
typedef struct { const uint8_t *lo, *hi; } fl_span;
static fl_span *g_fl; static size_t g_nfl, g_cfl; static pthread_mutex_t g_fl_mu = PTHREAD_MUTEX_INITIALIZER;
// Per-thread covered-span seqlock cache: g_fl only grows between fl_drop calls, so a thread re-flushing inside a span it already saw at the current even drop generation skips g_fl_mu.
static _Atomic uint64_t g_fl_drop_gen;   // even when idle, odd while fl_drop mutates g_fl
static __thread const uint8_t *t_fl_lo, *t_fl_hi;
static __thread uint64_t t_fl_gen;
static size_t fl_find(const uint8_t *a, int touch) {   // the first span that ends after a (touch: or at a); g_fl_mu held
    size_t l = 0, h = g_nfl;
    while (l < h) { size_t m = (l + h) / 2; if (g_fl[m].hi < a || (!touch && g_fl[m].hi == a)) l = m + 1; else h = m; }
    return l;
}
static void fl_add(const uint8_t *a, uint64_t n) {
    if (!a || !n || n > UINTPTR_MAX - (uintptr_t)a) return;
    const uint8_t *b = a + n;
    uint64_t gen = atomic_load_explicit(&g_fl_drop_gen, memory_order_acquire);
    if (__builtin_expect(!(gen & 1) && t_fl_lo && gen == t_fl_gen && t_fl_lo <= a && b <= t_fl_hi, 1)) return;
    pthread_mutex_lock(&g_fl_mu);
    size_t i = fl_find(a, 1), j = i;
    if (i < g_nfl && g_fl[i].lo <= a && b <= g_fl[i].hi) {
        t_fl_lo = g_fl[i].lo; t_fl_hi = g_fl[i].hi;
        t_fl_gen = atomic_load_explicit(&g_fl_drop_gen, memory_order_relaxed);
        pthread_mutex_unlock(&g_fl_mu);
        return;   // already covered (a buffer flushed every frame)
    }
    while (j < g_nfl && g_fl[j].lo <= b) { if (g_fl[j].lo < a) a = g_fl[j].lo; if (g_fl[j].hi > b) b = g_fl[j].hi; j++; }   // spans i .. j-1 overlap or touch [a, b): merged into one
    if (i == j) {
        if (g_nfl == g_cfl && !(g_fl = realloc(g_fl, (g_cfl = g_cfl ? 2 * g_cfl : 256) * sizeof *g_fl))) die("flushed range allocation failed");
        memmove(g_fl + i + 1, g_fl + i, (g_nfl - i) * sizeof *g_fl); g_nfl++;
    } else if (j > i + 1) { memmove(g_fl + i + 1, g_fl + j, (g_nfl - j) * sizeof *g_fl); g_nfl -= j - i - 1; }
    g_fl[i] = (fl_span){a, b};
    t_fl_lo = g_fl[i].lo; t_fl_hi = g_fl[i].hi;
    t_fl_gen = atomic_load_explicit(&g_fl_drop_gen, memory_order_relaxed);
    pthread_mutex_unlock(&g_fl_mu);
}
static void fl_drop(const uint8_t *a, uint64_t n) {   // a pool goes: its part of every span (spans of neighbouring pools may have merged with it)
    if (!a || !n || n > UINTPTR_MAX - (uintptr_t)a) return;
    const uint8_t *b = a + n;
    pthread_mutex_lock(&g_fl_mu);
    atomic_fetch_add_explicit(&g_fl_drop_gen, 1, memory_order_release);
    for (size_t i = fl_find(a, 0); i < g_nfl && g_fl[i].lo < b;) {
        fl_span s = g_fl[i];
        if (s.lo < a && s.hi > b) {   // the pool lies inside the span: split it
            if (g_nfl == g_cfl && !(g_fl = realloc(g_fl, (g_cfl = 2 * g_cfl) * sizeof *g_fl))) die("flushed range allocation failed");
            memmove(g_fl + i + 2, g_fl + i + 1, (g_nfl - i - 1) * sizeof *g_fl); g_nfl++;
            g_fl[i].hi = a; g_fl[i + 1] = (fl_span){b, s.hi}; break;
        }
        if (s.lo < a) { g_fl[i].hi = a; i++; }
        else if (s.hi > b) { g_fl[i].lo = b; break; }
        else { memmove(g_fl + i, g_fl + i + 1, (g_nfl - i - 1) * sizeof *g_fl); g_nfl--; }
    }
    atomic_fetch_add_explicit(&g_fl_drop_gen, 1, memory_order_release);
    t_fl_lo = t_fl_hi = NULL;
    pthread_mutex_unlock(&g_fl_mu);
}
int nvn_flushed(const void *p, uint64_t n) {   // whether the CPU flushed any of [p, p + n)
    if (!p || !n || n > UINTPTR_MAX - (uintptr_t)p) return 0;
    const uint8_t *a = p;
    pthread_mutex_lock(&g_fl_mu);
    size_t i = fl_find(a, 0); int r = i < g_nfl && g_fl[i].lo < a + n;
    pthread_mutex_unlock(&g_fl_mu);
    return r;
}
NVN(nvnTextureInitialize, NVNboolean, NVNtexture *t, const NVNtextureBuilder *b) {
    const tex_builder_t *s = (const tex_builder_t *)b; tex_t *o = TX(t);
    // Re-initializing a texture object that is still live (without a Finalize first): release the host texture of the old serial first. SMBW re-initializes its transient render targets on the same object every frame and never Finalizes them;
    //   previously every init created a new private MTLTexture and the old one stayed in the serial table forever, so GPU memory grew about 13 MB per frame (killed by the memory watchdog at 24 GB)
    if (o->magic == MAGIC('T', 'E', 'X', 0) && o->serial) { static uint64_t n; if (!n++) LOG("[nvn] TextureInitialize on a texture object that is still live (no Finalize): releasing the old host texture (first case ser=%llu)", (unsigned long long)o->serial); uint64_t old = o->serial; if (mtl_tex_release(o)) ft_del(old); }   // and its registration, when that ends the texture (nvnTextureFinalize)
    memset(o, 0, sizeof *o);
    o->magic = MAGIC('T', 'E', 'X', 0); o->d = s->d; o->pool = s->pool; o->off = s->off;
    if (s->pool) __atomic_store_n(&s->pool->has_tex, 1, __ATOMIC_RELEASE);
    o->has_layout = s->has_layout; memcpy(o->layout, s->layout, 8); o->set_swz = s->set_swz; o->stencil = s->stencil; o->swz = s->swz;
    nvn_tex_layout(&o->d, &o->L);
    // Grand Bazaar puts complete sparse mip chains in non-virtual pools sized without the final 64 KiB tile padding.
    // Limit the backed span to the chain's end if it fits. The sparse flag and every mip's layout still describe the guest bytes.
    if ((o->d.flags & NVN_TEXTURE_FLAGS_SPARSE) && o->L.layers == 1 && s->pool && s->pool->mem &&
        !(s->pool->flags & NVN_MEMORY_POOL_FLAGS_VIRTUAL) && s->off >= 0 && (uint64_t)s->off < s->pool->size) {
        uint64_t available = s->pool->size - (uint64_t)s->off;
        if (o->L.size > available) {
            unsigned levels = o->d.levels ? o->d.levels : 1;
            uint64_t mip_end = nvn_tex_level_offset(&o->d, levels);
            if (mip_end && mip_end <= available) o->L.size = o->L.layer_size = mip_end;
        }
    }
    if (s->pool) vpool_taken(s->pool);
    o->mem = s->pool && s->pool->mem ? s->pool->mem + s->off : NULL;
    o->serial = nvn_new_serial(); mtl_tex_init(o);
    // Clamp direct guest-pool accesses to [0, pool->size - off) (pool-tail clamp issue first reported by the S2Arm project).
    uint64_t pool_avail = (s->pool && s->pool->mem && s->off >= 0 && (uint64_t)s->off < s->pool->size)
                              ? (s->pool->size - (uint64_t)s->off) : 0ull;
    uint64_t preread_sz = o->L.size <= pool_avail ? o->L.size : pool_avail;
    if (o->mem && !s->pkg_data && !(s->pool->flags & (NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | 0x200)) && preread_sz) mtl_preread(o->mem, preread_sz);   // its data back from the guest files ahead of the GPU's first use (DM_NVN_PREREAD)
    {   // DM_NVN_TEXINFO=WxH also logs every texture of that size as it is initialized (render targets included): which ones share storage, and how their descriptions differ
        static int ti = -1; static uint32_t tw, th;
        if (ti < 0) { const char *e = getenv("DM_NVN_TEXINFO"); ti = e && sscanf(e, "%ux%u", &tw, &th) == 2; }
        if (ti && o->d.width == tw && o->d.height == th) { static uint64_t n; if (n++ < 200) LOG("[nvn] TEXINFO init ser=%llu mem=%p pool=%p(mem %p size %#llx flags %#x) off=%#llx target=%d format=%#x flags=%#x samples=%d %ux%ux%u levels=%u stride=%u size=%#llx",
            (unsigned long long)o->serial, (void *)o->mem, (void *)o->pool, o->pool ? (void *)o->pool->mem : NULL, o->pool ? (unsigned long long)o->pool->size : 0ull, o->pool ? o->pool->flags : 0,
            (unsigned long long)o->off, o->d.target, o->d.format, o->d.flags, o->d.samples, o->d.width, o->d.height, o->d.depth, o->d.levels, o->d.stride, (unsigned long long)o->L.size); }
    }
    // See SetPackagedTextureData. Linear textures are not re-uploaded as packaged: they are created on the pool buffer (tex_linear), whatever the pool's CPU access, and read what was copied in
    int cpu_init = 0;
    uint64_t data_sz = nvn_tex_data_size(&o->L);
    uint64_t pkg_copy_sz = data_sz <= pool_avail ? data_sz : pool_avail;
    if (s->pkg_data && o->mem && pkg_copy_sz) {
        memcpy(o->mem, s->pkg_data, pkg_copy_sz);
        if (!(o->d.flags & (NVN_TEXTURE_FLAGS_LINEAR | NVN_TEXTURE_FLAGS_LINEAR_RENDER_TARGET))) { mtl_tex_cpu_written(o); cpu_init = 1; }
    }
    OLOG("Texture %p %ux%ux%u lv%u fmt=%#x tgt=%d flags=%#x size=%#llx", (void *)t, o->d.width, o->d.height, o->d.depth,
         o->d.levels, o->d.format, o->d.target, o->d.flags, o->L.size);
    if (!cpu_init) ft_add(o);
    return 1;
}
// The texture's registration for the CPU's writes (ft_add) goes only when this Finalize ends the texture. NVNtexture is plain data and engines finalize copies of it while the
// object it was initialized in lives on (own_tex_end_locked: Breath of the Wild about 100 a frame, Ocarina of Time every few frames): taken out first, at any copy's Finalize,
// the texture left the poll and its first-use check, so the CPU's later writes to it were never uploaded (GitHub issue #2975)
NVN(nvnTextureFinalize, void, NVNtexture *t) { uint64_t serial = TX(t)->serial; if (mtl_tex_release(TX(t))) ft_del(serial); TX(t)->magic = 0; }
NVN(nvnTextureGetFlags, NVNtextureFlags, const NVNtexture *t) { return (NVNtextureFlags)CTX(t)->d.flags; }
NVN(nvnTextureGetWidth, int, const NVNtexture *t) { return (int)CTX(t)->d.width; }
NVN(nvnTextureGetHeight, int, const NVNtexture *t) { return (int)CTX(t)->d.height; }
NVN(nvnTextureGetDepth, int, const NVNtexture *t) { return (int)CTX(t)->d.depth; }
NVN(nvnTextureGetStorageSize, int, const NVNtexture *t) { return (int)CTX(t)->L.size; }
NVN(nvnTextureGetStride, ptrdiff_t, const NVNtexture *t) { return (ptrdiff_t)CTX(t)->d.stride; }   // the row stride of a linear texture as built (0 for block-linear ones)
// The queries below are used by Engage (Unity) at startup: it calls MemoryPoolMap on "the pool the texture / buffer lives in", and with a stub returning 0 it dereferenced a null pool and crashed
NVN(nvnTextureGetLevels, int, const NVNtexture *t) { return (int)CTX(t)->d.levels; }
NVN(nvnTextureGetSparseTileLayout, void, const NVNtexture *t, NVNtextureSparseTileLayout *o) { sparse_layout(&CTX(t)->d, o); }
NVN(nvnTextureGetSamples, int, const NVNtexture *t) { return CTX(t)->d.samples; }
NVN(nvnTextureGetMemoryPool, NVNmemoryPool *, const NVNtexture *t) { return (NVNmemoryPool *)CTX(t)->pool; }
NVN(nvnTextureGetMemoryOffset, ptrdiff_t, const NVNtexture *t) { return (ptrdiff_t)CTX(t)->off; }
// The GPU address of the texture's storage (DRAGON QUEST XI S, Unreal Engine 4.18, asks for it at start): pool address + offset, the same address space as nvnMemoryPoolGetBufferAddress
// A texture in storage the CPU cannot reach (CPU_NO_ACCESS), block-linear and not a buffer texture, has its content in a Metal texture of its own (a render target, a GPU-made image): its
// storage's bytes are never its texels here, so a raw pointer to them would find nothing the GPU wrote, and its address does not put the pool into the raw pool table. Ocarina of Time
// asks for its render targets' addresses, which lie in virtual pools over one 305 MB physical pool; through them and the mappings that pool was wired whole (upstream NXNative 3dd1f7a65)
static int tex_bytes_elsewhere(const tex_t *o) {
    return o->pool && (o->pool->flags & NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS) && o->d.target != NVN_TEXTURE_TARGET_BUFFER && !(o->d.flags & (NVN_TEXTURE_FLAGS_LINEAR | NVN_TEXTURE_FLAGS_LINEAR_RENDER_TARGET));
}
NVN(nvnTextureGetTextureAddress, NVNtextureAddress, const NVNtexture *t) {
    const tex_t *o = CTX(t);
    if (o->pool) vpool_taken(o->pool);
    if (o->pool && !(o->pool->flags & NVN_MEMORY_POOL_FLAGS_GPU_NO_ACCESS) && !tex_bytes_elsewhere(o)) { ((pool_t *)o->pool)->asked = 1; mtl_pool_addressed_k(o->pool->mem + o->off, o->L.size ? o->L.size : 1, AK_TEX); }
    return o->pool ? (NVNtextureAddress)(o->pool->mem + o->off) : 0;
}
// The size of a texture's ZCull save area (SaveZCullData / RestoreZCullData). The host does no ZCull and never touches the area, but games allocate it from their own pools, and NVN
// does not report 0. Cuphead (Unity 2017.4) allocates one per depth target (main+0x1948060) from its pool allocator, which gives a zero-size request the offset of a live block; its
// map of allocations then loses that block (the zero-size one's size overwrites it, and freeing the zero-size one deletes it), and the block's own free later pushes a garbage-sized
// range onto the free list (main+0x1945b10). Buffers allocated after that overlap live ones: copies read staging bytes other copies had overwritten, and sprites broke into slivers,
// went missing, or flickered every fourth frame (the upload ring's period). The hardware's formula is not known; this one grows with the texture: 8 bytes per 32x32 tile and layer,
// at least 256
static size_t zcull_size(const nvn_texdesc *d) {
    int has_depth = d->format >= NVN_FORMAT_DEPTH16 && d->format <= NVN_FORMAT_DEPTH32F_STENCIL8;
    int has_stencil = d->format == NVN_FORMAT_STENCIL8 && (d->flags & NVN_TEXTURE_FLAGS_ZCULL_SUPPORT_STENCIL);
    if (!has_depth && !has_stencil) return 0;
    uint64_t wt = ((uint64_t)d->width + 31) / 32, ht = ((uint64_t)d->height + 31) / 32, dt = d->depth ? d->depth : 1;
    uint64_t aliquots = 0;
    if (__builtin_mul_overflow(wt, ht, &aliquots) || __builtin_mul_overflow(aliquots, dt, &aliquots) || aliquots > (UINT64_MAX - 224) / 32) return 0x100;
    return (size_t)(aliquots * 32 + 32 + 192);
}
NVN(nvnTextureGetZCullStorageSize, size_t, const NVNtexture *t) { return zcull_size(&CTX(t)->d); }
static unsigned tex_swz(const tex_t *t) { return t->set_swz ? t->swz : 2u | 3u << 3 | 4u << 6 | 5u << 9; }   // the channel mapping: identity R G B A when TextureBuilderSetSwizzle was not called
// The mapping counts: BotW and Odyssey rebuild layout captures on the same storage with a new mapping, and replace the registered descriptor only if the two compare different (BotW main+0xec33f0)
NVN(nvnTextureCompare, NVNboolean, const NVNtexture *a, const NVNtexture *b) {
    const tex_t *x = CTX(a), *y = CTX(b);
    return !memcmp(&x->d, &y->d, sizeof x->d) && x->mem == y->mem && tex_swz(x) == tex_swz(y);
}
// No prototype in the header; call sites such as main 0x174899c compare the return value with 1 and set some status bit 0x100 if not equal. Meaning unverified; return 1 for now
NVN_NOPROTO(nvnTextureGetRawStorageClass, int, const NVNtexture *t) { (void)t; return 1; }
// The class a texture from this builder would report, so the two agree: EA SPORTS FC 27's Frostbite renderer asks the builder (the class names the page kind a virtual pool maps,
// NVNmappingRequest.storageClass, which the host's virtual pools do not distinguish)
NVN_NOPROTO(nvnTextureBuilderGetRawStorageClass, int, const NVNtextureBuilder *b) { (void)b; return 1; }
#define VW(v) ((view_t *)(v))
NVN(nvnTextureViewSetDefaults, void, NVNtextureView *v) { memset(v, 0, sizeof(view_t)); }
NVN(nvnTextureViewSetLevels, void, NVNtextureView *v, int base, int n) { VW(v)->set_levels = 1; VW(v)->base_level = base; VW(v)->nlevels = n; }
NVN(nvnTextureViewSetLayers, void, NVNtextureView *v, int min, int n) { VW(v)->set_layers = 1; VW(v)->min_layer = min; VW(v)->nlayers = n; }
NVN(nvnTextureViewSetFormat, void, NVNtextureView *v, NVNformat f) { VW(v)->set_format = 1; VW(v)->format = f; }
NVN(nvnTextureViewSetTarget, void, NVNtextureView *v, NVNtextureTarget t) { VW(v)->set_target = 1; VW(v)->target = t; }
// Whether two views select the same thing (what each sets, and each set value). What the return value means is taken from the name: no caller in main was found to confirm it (Kirby Air Riders calls it)
NVN(nvnTextureViewCompare, NVNboolean, const NVNtextureView *a, const NVNtextureView *b) {
    const view_t *x = (const view_t *)a, *y = (const view_t *)b;
    return x->set_levels == y->set_levels && x->set_layers == y->set_layers && x->set_format == y->set_format && x->set_target == y->set_target && x->set_swizzle == y->set_swizzle && x->set_dsmode == y->set_dsmode
        && (!x->set_levels || (x->base_level == y->base_level && x->nlevels == y->nlevels)) && (!x->set_layers || (x->min_layer == y->min_layer && x->nlayers == y->nlayers))
        && (!x->set_format || x->format == y->format) && (!x->set_target || x->target == y->target) && (!x->set_swizzle || !memcmp(x->swz, y->swz, sizeof x->swz)) && (!x->set_dsmode || x->dsmode == y->dsmode);
}
NVN(nvnTextureViewGetLayers, NVNboolean, const NVNtextureView *v, int *min, int *n) {
    const view_t *o = (const view_t *)v; *min = o->min_layer; *n = o->nlayers; return o->set_layers;
}
static ptrdiff_t view_offset(const nvn_texdesc *d, uint64_t layer_size, const view_t *w) {
    if (!w) return 0;
    uint64_t off = w->set_levels ? nvn_tex_level_offset(d, (unsigned)w->base_level) : 0;
    if (w->set_layers) off += (uint64_t)w->min_layer * layer_size;
    return (ptrdiff_t)off;
}
NVN(nvnTextureGetViewOffset, ptrdiff_t, const NVNtexture *t, const NVNtextureView *v) {
    const tex_t *o = CTX(t); return view_offset(&o->d, o->L.layer_size, (const view_t *)v);
}
// The same offset before the texture exists (Kirby Air Riders asks at boot); nvn.h of this API has no prototype for it
NVN_NOPROTO(nvnTextureBuilderGetViewOffset, ptrdiff_t, const NVNtextureBuilder *b, const NVNtextureView *v) {
    const nvn_texdesc *d = &((const tex_builder_t *)b)->d; nvn_texlayout L; nvn_tex_layout(d, &L);
    return view_offset(d, L.layer_size, (const view_t *)v);
}
// CPU texture read (NVN ReadTexels): for packaged textures the pool memory is the ground truth (de-layout and read directly); GPU-written textures are read back from the MTLTexture (nvn_mtl.m)
static void read_texels(const tex_t *o, const view_t *v, const NVNcopyRegion *r, uint8_t *dst, ptrdiff_t row, ptrdiff_t img) {
    if (!o || !r || !dst || r->width <= 0 || r->height <= 0) return;
    int bw, bh, bpb = nvn_fmt_bpb(o->d.format, &bw, &bh);
    if (!bpb || bw <= 0 || bh <= 0) return;
    uint32_t wb = (uint32_t)((r->width + bw - 1) / bw) * bpb, hb = (uint32_t)(r->height + bh - 1) / bh;
    if (!row) row = wb;
    if (!img) img = row * hb;
    unsigned level = v && v->set_levels ? (unsigned)v->base_level : 0, layer0 = v && v->set_layers ? (unsigned)v->min_layer : 0;
    mtl_read_texels(o, level, layer0, r, dst, (size_t)row, (size_t)img);
}
NVN(nvnTextureReadTexels, void, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r, void *dst) {
    read_texels(CTX(t), (const view_t *)v, r, dst, 0, 0);
}
NVN(nvnTextureReadTexelsStrided, void, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r, void *dst, ptrdiff_t row, ptrdiff_t img) {
    read_texels(CTX(t), (const view_t *)v, r, dst, row, img);
}
NVN(nvnTextureInvalidateTexels, void, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r) { (void)t; (void)v; (void)r; }

// ---------- Samplers ----------
#define SB(b) (&((samp_builder_t *)(b))->p)
NVN(nvnSamplerBuilderSetDefaults, void, NVNsamplerBuilder *b) {
    NVNdevice *dev = ((samp_builder_t *)b)->dev; memset(b, 0, sizeof(samp_builder_t)); ((samp_builder_t *)b)->dev = dev;
    samp_par *o = SB(b);
    o->minf = NVN_MIN_FILTER_LINEAR; o->magf = NVN_MAG_FILTER_LINEAR;   // NVN defaults: no mip filtering
    o->ws = o->wt = o->wr = NVN_WRAP_MODE_REPEAT; o->cmp_func = NVN_COMPARE_FUNC_LESS;
    o->lod_min = 0.f; o->lod_max = 1000.f; o->aniso = 1.f;
}
NVN(nvnSamplerBuilderSetDevice, void, NVNsamplerBuilder *b, NVNdevice *d) { ((samp_builder_t *)b)->dev = d; }
NVN(nvnSamplerBuilderGetDevice, NVNdevice *, const NVNsamplerBuilder *b) { return ((const samp_builder_t *)b)->dev; }
NVN(nvnSamplerBuilderSetMinMagFilter, void, NVNsamplerBuilder *b, NVNminFilter mi, NVNmagFilter ma) { SB(b)->minf = mi; SB(b)->magf = ma; }
NVN(nvnSamplerBuilderSetWrapMode, void, NVNsamplerBuilder *b, NVNwrapMode s, NVNwrapMode t, NVNwrapMode r) { SB(b)->ws = s; SB(b)->wt = t; SB(b)->wr = r; }
NVN(nvnSamplerBuilderSetLodClamp, void, NVNsamplerBuilder *b, float lo, float hi) { SB(b)->lod_min = lo; SB(b)->lod_max = hi; }
NVN(nvnSamplerBuilderSetLodBias, void, NVNsamplerBuilder *b, float v) { SB(b)->lod_bias = v; }
NVN(nvnSamplerBuilderSetCompare, void, NVNsamplerBuilder *b, NVNcompareMode m, NVNcompareFunc f) { SB(b)->cmp_mode = m; SB(b)->cmp_func = f; }
NVN(nvnSamplerBuilderSetBorderColor, void, NVNsamplerBuilder *b, const float *c) { memcpy(SB(b)->border, c, 16); }
// Metal's fixed border colours are selected numerically, also for integer textures. Bit-casting integer 1 to float would select transparent black instead of opaque black/white.
NVN(nvnSamplerBuilderSetBorderColori, void, NVNsamplerBuilder *b, const int *c) { for (int i = 0; i < 4; i++) SB(b)->border[i] = (float)c[i]; }
NVN(nvnSamplerBuilderSetBorderColorui, void, NVNsamplerBuilder *b, const uint32_t *c) { for (int i = 0; i < 4; i++) SB(b)->border[i] = (float)c[i]; }
NVN(nvnSamplerBuilderSetMaxAnisotropy, void, NVNsamplerBuilder *b, float v) { SB(b)->aniso = v; }
NVN(nvnSamplerBuilderSetLodSnap, void, NVNsamplerBuilder *b, float v) { (void)b; (void)v; }   // No Metal equivalent, ignored
NVN(nvnSamplerBuilderGetMinMagFilter, void, const NVNsamplerBuilder *b, NVNminFilter *mi, NVNmagFilter *ma) {
    const samp_par *o = &((const samp_builder_t *)b)->p; *mi = (NVNminFilter)o->minf; *ma = (NVNmagFilter)o->magf;
}
NVN(nvnSamplerBuilderGetWrapMode, void, const NVNsamplerBuilder *b, NVNwrapMode *s, NVNwrapMode *t, NVNwrapMode *r) {
    const samp_par *o = &((const samp_builder_t *)b)->p; *s = (NVNwrapMode)o->ws; *t = (NVNwrapMode)o->wt; *r = (NVNwrapMode)o->wr;
}
NVN(nvnSamplerBuilderGetLodClamp, void, const NVNsamplerBuilder *b, float *lo, float *hi) {   // Bayonetta 3 reads it back while building its samplers
    const samp_par *o = &((const samp_builder_t *)b)->p; *lo = o->lod_min; *hi = o->lod_max;
}
// The other builder getters read what the setters stored, as the sampler-object getters do (upstream 94a094475: Digimon Story Time Stranger reads them back during renderer setup)
NVN(nvnSamplerBuilderGetLodBias, float, const NVNsamplerBuilder *b) { return ((const samp_builder_t *)b)->p.lod_bias; }
NVN(nvnSamplerBuilderGetCompare, void, const NVNsamplerBuilder *b, NVNcompareMode *mode, NVNcompareFunc *func) {
    const samp_par *o = &((const samp_builder_t *)b)->p; *mode = (NVNcompareMode)o->cmp_mode; *func = (NVNcompareFunc)o->cmp_func;
}
NVN(nvnSamplerBuilderGetBorderColor, void, const NVNsamplerBuilder *b, float *c) { memcpy(c, ((const samp_builder_t *)b)->p.border, 16); }
NVN(nvnSamplerBuilderGetMaxAnisotropy, float, const NVNsamplerBuilder *b) { return ((const samp_builder_t *)b)->p.aniso; }
NVN(nvnSamplerBuilderGetReductionFilter, NVNsamplerReduction, const NVNsamplerBuilder *b) { return (NVNsamplerReduction)((const samp_builder_t *)b)->p.reduction; }
NVN(nvnSamplerInitialize, NVNboolean, NVNsampler *s, const NVNsamplerBuilder *b) {
    samp_t *o = (samp_t *)s; memset(o, 0, sizeof *o); o->magic = MAGIC('S', 'M', 'P', 0); o->p = ((const samp_builder_t *)b)->p; return 1;   // nvn_obj.h samp_t: games hash the bytes
}
NVN(nvnSamplerFinalize, void, NVNsampler *s) { ((samp_t *)s)->magic = 0; }

// ---------- Programs ----------
NVN(nvnProgramInitialize, NVNboolean, NVNprogram *p, NVNdevice *d) {
    (void)d; memset(p, 0, sizeof(prog_t)); ((prog_t *)p)->magic = MAGIC('P', 'R', 'O', 'G'); return 1;
}
NVN(nvnProgramFinalize, void, NVNprogram *p) {
    sub_lock_whole(); mtl_prog_forget((const prog_t *)p); mtl_prog_release((prog_t *)p); pthread_mutex_unlock(&g_sub_mu);   // not mid-node: it changes the replay's bindings
    ((prog_t *)p)->magic = 0;
}
// A program's per-stage keys, one record per SetShaders, found by prog_t.serial (bit i of ok = stage i computed). A game may copy an NVNprogram after SetShaders and draw with
// the copy, as on the console the struct holds the whole program: Unity does (Ori and the Will of the Wisps: 135 single-stage programs a boot). The copy carries the serial
// but not the address; looked up by address, a copy had no record, so its stages were keyed at the first draw from the control section, which the game had freed by then:
// random keys, "not in the shader map", draws skipped and a picture of noise. A record stays as long as the process (64 bytes and a table entry a SetShaders): a copy can
// outlive the program it was made from, and the host cannot see when the last copy goes. The Metal side finds a program's translation by its serial too (prog_get)
typedef struct { uint8_t key[6][8]; uint8_t ok; } prog_keys_t;
static pthread_mutex_t g_pk_mu = PTHREAD_MUTEX_INITIALIZER; static CFMutableDictionaryRef g_pk;   // serial → record
static prog_keys_t *pk_get_locked(uint64_t serial) {
    if (!g_pk) g_pk = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    prog_keys_t *k = (prog_keys_t *)CFDictionaryGetValue(g_pk, (const void *)(uintptr_t)serial);
    if (!k) { k = calloc(1, sizeof *k); CFDictionarySetValue(g_pk, (const void *)(uintptr_t)serial, k); }
    return k;
}
static prog_keys_t *pk_get(uint64_t serial) {
    pthread_mutex_lock(&g_pk_mu);
    prog_keys_t *k = pk_get_locked(serial);
    pthread_mutex_unlock(&g_pk_mu);
    return k;
}
// mapped = 1: computed only when the code area is in a registered memory pool (at SetShaders: Mario sets some programs with an unmapped address first and fills it in before the first draw).
// The key itself, the bytes it takes and the profile's shader_key_skip: nvn_shkey.h, which hle_glslc.c keys a run-time GLSLC output's stages with
void nvn_ctl_lens(const void *control, uint32_t *nctl, uint32_t *ncode) { nvn_shkey_lens(control, nctl, ncode); }
// Whether the CPU can read [a, a + n): not in the lowest 64 KB (no game memory is there in any layout; a null address plus a small offset lands there), and every page
// readable by vm_read_overwrite, which returns an error instead of faulting. Ported from S2Arm 2ec0fcea and aad3c740 (Apache-2.0): a code area at 0x100 (a finalized buffer's
// address 0 plus 0x100) and a code area on a page the game never mapped stopped the host in CC_SHA256 while it keyed the shader. A page at a time, so the cost is a system call per
// page of the control section and code area, once per SetShaders (and per stage keyed later)
static int shader_bytes_readable(uint64_t a, uint64_t n) {
    uint64_t e = a + n, pg = (uint64_t)vm_page_size;
    if (a < 0x10000 || e < a) return 0;
    for (uint64_t q = a & ~(pg - 1); q < e; q += pg) {
        uint8_t b; vm_size_t got = 0; uint64_t at = q < a ? a : q;
        if (vm_read_overwrite(mach_task_self(), (vm_address_t)at, 1, (vm_address_t)&b, &got) != KERN_SUCCESS || got != 1) return 0;
    }
    return 1;
}
static int keys_hash(const NVNshaderData *sd, int mapped, uint8_t out[8]) {
    uint32_t ncode = 0, nctl;
    if (!sd->control) return 0;
    // nvn_shkey_lens reads the magic and version (+0, +4), then NVN2's +0x44 or NVN's +0x20 and +0x704
    uint64_t ctl = (uint64_t)(uintptr_t)sd->control;
    if (!shader_bytes_readable(ctl, 8) || !shader_bytes_readable(ctl, nvn_shkey_nvn2(sd->control) ? NVN2_KEY_CTL : 0x708)) {
        static _Atomic int nc; if (atomic_fetch_add(&nc, 1) < 8) LOG("[RED] shader control section %p is not readable: no key, the stage is reported missing", sd->control);
        return 0; }
    nvn_shkey_lens(sd->control, &nctl, &ncode);
    if (!shader_bytes_readable(ctl, nctl)) { static _Atomic int nl; if (atomic_fetch_add(&nl, 1) < 8) LOG("[RED] shader control section %p is not readable to its %#x key bytes: no key, the stage is reported missing", sd->control, nctl); return 0; }
    int code = sd->data && ncode && ncode < (1u << 24);
    if (mapped && !(code && mtl_addr_known(sd->data, ncode))) return 0;   // its code in a memory pool (the pool is not made resident for that: the GPU runs the translated shader); else keyed at its first use, with no red line (Mario fills some code areas in after SetShaders)
    if (code && !shader_bytes_readable(sd->data, ncode)) {
        static _Atomic int nd; if (atomic_fetch_add(&nd, 1) < 8) LOG("[RED] shader code area %#llx +%#x is not readable (control %p): no key, the stage is reported missing", (unsigned long long)sd->data, ncode, sd->control);
        return 0; }
    nvn_shkey(sd->control, nctl, code ? (const void *)(uintptr_t)sd->data : NULL, ncode, out);
    return 1;
}
int prog_key(const prog_t *p, unsigned st, uint8_t key[8]) {
    if (st >= p->nstage) return 0;
    if (!p->serial) return keys_hash(&p->sd[st], 0, key);   // not set by SetShaders (the game wrote the struct itself): no record to keep the key in
    pthread_mutex_lock(&g_pk_mu);
    prog_keys_t *k = pk_get_locked(p->serial);
    if (!(k->ok >> st & 1)) {
        uint8_t tmp[8];
        pthread_mutex_unlock(&g_pk_mu);
        if (!keys_hash(&p->sd[st], 0, tmp)) return 0;
        pthread_mutex_lock(&g_pk_mu);
        if (!(k->ok >> st & 1)) { memcpy(k->key[st], tmp, 8); k->ok |= (uint8_t)(1u << st); }
    }
    memcpy(key, k->key[st], 8);
    pthread_mutex_unlock(&g_pk_mu);
    return 1;
}
void prog_key_ensure(const prog_t *p) {
    if (!p || !p->serial || !p->nstage) return;
    uint8_t want = (uint8_t)((1u << (p->nstage < 6 ? p->nstage : 6)) - 1u);
    pthread_mutex_lock(&g_pk_mu);
    prog_keys_t *k = pk_get_locked(p->serial);
    uint8_t ok = k->ok;
    pthread_mutex_unlock(&g_pk_mu);
    if (__builtin_expect((ok & want) == want, 1)) return;
    uint8_t dummy[8];
    for (unsigned st = 0; st < (unsigned)p->nstage && st < 6; st++)
        if (!(ok >> st & 1)) (void)prog_key(p, st, dummy);
}
NVN(nvnProgramSetShaders, NVNboolean, NVNprogram *p, int n, const NVNshaderData *sd) {
    if (!p || n < 0 || n > 6 || (n > 0 && !sd)) { LOG("[RED] ProgramSetShaders stage count %d (sd=%p)", n, (const void *)sd); return 0; }
    prog_t *o = (prog_t *)p;
    mtl_prog_release_later(o->serial);   // no g_sub_mu: the replay drains it before its next submission (mtl_prog_release_drain)
    o->nstage = n; if (n) memcpy(o->sd, sd, (size_t)n * sizeof *sd); o->serial = nvn_new_serial();
    // The keys are computed here (see prog_key in nvn_obj.h): the control section is only guaranteed valid during this call; the code area lives in a memory pool and stays valid while the program is in use
    static int dump = -1; if (dump < 0) dump = getenv("DM_NVN_SHDUMP") != NULL;
    static const char *trace; static int trace_init;
    if (!trace_init) { trace = getenv("DM_NVN_PROGTRACE"); trace_init = 1; }
    prog_keys_t *k = pk_get(o->serial);   // a new serial: a new record
    for (int i = 0; i < n; i++) {
        if (keys_hash(&sd[i], 1, k->key[i])) k->ok |= (uint8_t)(1u << i);
        // A stage keyed later (its code area is in no memory pool yet) is keyed from the host's copy of its control section's key bytes, as NVN lets the game free its own
        // once this call returns; DM_NVN_SHDUMP keeps a copy of every stage, for the replay layer to save shaders missing from the map (it writes the same bytes). The program
        // and its copies point at it, so it stays as long as the process, as the record does. nvn_ctl_lens reads it again: NVN's key bytes hold +0x20 and +0x704, NVN2's +0x44
        if (sd[i].control && (dump || !(k->ok >> i & 1))) {
            uint64_t ctl = (uint64_t)(uintptr_t)sd[i].control;
            uint32_t nctl = 0, ncode = 0;
            if (shader_bytes_readable(ctl, 8) && shader_bytes_readable(ctl, nvn_shkey_nvn2(sd[i].control) ? NVN2_KEY_CTL : 0x708)) {
                nvn_ctl_lens(sd[i].control, &nctl, &ncode);
                if (nctl && nctl <= (16u << 20) && shader_bytes_readable(ctl, nctl)) {
                    void *c = malloc(nctl);
                    if (c) { memcpy(c, sd[i].control, nctl); o->sd[i].control = c; }
                    else o->sd[i].control = NULL;
                } else {
                    o->sd[i].control = NULL;
                }
            } else {
                o->sd[i].control = NULL;
            }
        }
        // Diagnostic: trace the loader of selected shader keys (comma-separated hex).
        if (trace && (k->ok & (1u << i))) {
            char key[17]; for (int j = 0; j < 8; j++) snprintf(key + j * 2, 3, "%02x", k->key[i][j]);
            if (strstr(trace, key)) {
                LOG("[nvn] ProgramSetShaders key=%s control=%p code=%#llx", key, sd[i].control, (unsigned long long)sd[i].data);
                dm_backtrace((uint64_t)__builtin_frame_address(0));
            }
        }
    }
    OLOG("ProgramSetShaders %p n=%d data0=%#llx", (void *)p, n, n ? (unsigned long long)sd[0].data : 0ull);
    mtl_prog_prefetch(o);   // its libraries load in the background now, not at its first draw
    return 1;
}

// ---------- Sync / events ----------
NVN(nvnSyncInitialize, NVNboolean, NVNsync *s, NVNdevice *d) { (void)d; *(sync_t *)s = (sync_t){MAGIC('S', 'Y', 'N', 'C'), 0, 0}; return 1; }
NVN(nvnSyncFinalize, void, NVNsync *s) { nvn_sync_release((sync_t *)s); ((sync_t *)s)->magic = 0; }
NVN(nvnSyncSetDebugLabel, void, NVNsync *s, const char *l) { (void)s; (void)l; }
// Fence = "all commands previously submitted to the queue have completed": record the fence value of the most recent submit
NVN(nvnQueueFenceSync, void, NVNqueue *q, NVNsync *s, NVNsyncCondition c, int f) { (void)c; (void)f; nvn_queue_fence((queue_t *)q,(sync_t *)s); }
// A sync object that was never fenced has nothing pending: SyncWait answers ALREADY_SIGNALED (below); a fenced one is released only after the GPU has actually completed up to that fence value
// Queue dependencies capture the current logical receipt; later re-fencing or finalizing the sync cannot retarget work already queued.
NVN(nvnQueueWaitSync, NVNboolean, NVNqueue *q, const NVNsync *s) { nvn_queue_wait_sync((queue_t *)q,(const sync_t *)s); return 1; }
// ZCull data: the host does no ZCull, so there is nothing to save / restore
NVN(nvnCommandBufferRestoreZCullData, void, NVNcommandBuffer *c, NVNbufferAddress a, size_t n) { (void)c; (void)a; (void)n; }
NVN(nvnCommandBufferSaveZCullData, void, NVNcommandBuffer *c, NVNbufferAddress a, size_t n) { (void)c; (void)a; (void)n; }
// The stencil test ZCull's stencil cull assumes (a stencil function, then its reference and mask): only a hint for culling ahead of the real stencil test, which the draws'
// depth-stencil state still does. The host does no ZCull, so there is nothing to set (Donkey Kong Bananza: EQUAL, 0xff)
NVN_NOPROTO(nvnCommandBufferSetStencilCullCriteria, void, NVNcommandBuffer *c, int func, int ref) { (void)c; (void)func; (void)ref; }
static _Atomic uint64_t g_sync_ns;
// A long wait that expires is what a game's GPU watchdog acts on (PRAGMATA aborts when its 15 s wait for the previous frame's sync does): said with the sync's state
static NVNsyncWaitResult sync_expired(const sync_t *o, uint64_t timeout, uint64_t waited) {
    static _Atomic int n;
    if (timeout >= 1000000000ull && atomic_fetch_add(&n, 1) < 8)
        LOG("[RED] nvnSyncWait: a %.1f s wait on sync %p expired after %.1f s (%s, fence %#llx)", timeout / 1e9, (const void *)o, waited / 1e9,
            o->fenced == 0 ? "never fenced since its Initialize" : o->fenced == 3 ? "its queue receipt not published" : o->fenced == 4 ? "its acquire's wait not done" : "its fence not reached", (unsigned long long)o->fence);
    return NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED;
}
static int gpu_wait_begin(void); static void gpu_wait_end(int began);   // the game's GPU waits give its core away while they block (nvn_acquire_block, below)
static NVNsyncWaitResult acq_sync_wait(const sync_t *o, uint64_t timeout);   // a deferred acquire's sync (fenced 4: nvnWindowAcquireTexture, DM_NVN_ACQ_DEFER)
static void acq_sync_waited(const sync_t *o, uint64_t timeout);   // arms the deferred acquire once the game waits on an acquire's sync on the CPU
static NVNsyncWaitResult sync_wait_plain(const sync_t *o, uint64_t timeout);
// nvnSyncWait's call sites (diagnostics, off by default; NX18-X2.0 s1-ghidra-2026-11-29.md E12, E7): DM_NVN_SYNCWAIT_SITES=1 records each wait with a timeout, by its guest call site (the
// thunk is a tail jump, so this function's return address is the game's call) and the caller one guest frame up, with the time it took, and DM_NVN_SYNCSPIN_TRACE=1 each zero-timeout
// poll that found its fence unreached, by site. Every 300 frames a "[nvn] sync waits" line names the 4 sites that blocked longest and the 4 that polled most (sws_text), then each
// table starts again. Monster Hunter Rise's begin-frame waits (main+0x770eee0 / +0x770ef6c) and update helper (main+0x7717970), Bayonetta 3's bare poll loop (main+0xd02e80, its
// readback job at main+0xb986d4) are what they price. A table keeps SWS_N sites by weight (blocked time, or polls): the least gives way, its weight kept as the newcomer's floor
enum { SWS_N = 32 };
typedef struct { uint64_t lr, up, w, n; } sws_ent;   // w: the weight (ns blocked, or polls), n: the calls
static sws_ent g_sws[2][SWS_N]; static os_unfair_lock g_sws_mu = OS_UNFAIR_LOCK_INIT;
static _Atomic int g_sws_mode = -1;   // bit 0 DM_NVN_SYNCWAIT_SITES, bit 1 DM_NVN_SYNCSPIN_TRACE; -1 until the first wait reads them
static uint64_t guest_up_ra(const uint64_t *fp0);
int nvn_sws_mode(void) {
    int m = atomic_load_explicit(&g_sws_mode, memory_order_relaxed);
    if (m >= 0) return m;
    const char *a = getenv("DM_NVN_SYNCWAIT_SITES"), *b = getenv("DM_NVN_SYNCSPIN_TRACE");
    m = (a && *a && strcmp(a, "0") ? 1 : 0) | (b && *b && strcmp(b, "0") ? 2 : 0);
    int was = -1;
    if (atomic_compare_exchange_strong(&g_sws_mode, &was, m)) {
        if (m & 1) LOG("[nvn] DM_NVN_SYNCWAIT_SITES: nvnSyncWait calls with a timeout recorded by guest call site and caller with their blocked time; the 4 longest every 300 frames");
        if (m & 2) LOG("[nvn] DM_NVN_SYNCSPIN_TRACE: zero-timeout nvnSyncWait polls that find their fence unreached counted by guest call site and caller; the 4 most every 300 frames"); }
    return atomic_load_explicit(&g_sws_mode, memory_order_relaxed);
}
static void sws_note(int k, uint64_t lr, uint64_t up, uint64_t w) {
    os_unfair_lock_lock(&g_sws_mu);
    sws_ent *e = g_sws[k], *low = &e[0];
    for (int i = 0; i < SWS_N; i++) {
        if (e[i].n && e[i].lr == lr && e[i].up == up) { e[i].w += w; e[i].n++; os_unfair_lock_unlock(&g_sws_mu); return; }
        if (e[i].w < low->w || !e[i].n) { low = &e[i]; if (!e[i].n) break; }
    }
    *low = (sws_ent){lr, up, (low->n ? low->w : 0) + w, 1};
    os_unfair_lock_unlock(&g_sws_mu);
}
// The 4 heaviest sites of each table, as main+offset, and the tables emptied: "" when neither switch is on or nothing was recorded
size_t nvn_sws_text(char *out, size_t n) {
    if (!n) return 0;
    out[0] = 0; if (atomic_load_explicit(&g_sws_mode, memory_order_relaxed) <= 0) return 0;
    size_t o = 0;
    os_unfair_lock_lock(&g_sws_mu);
    for (int k = 0; k < 2; k++) {
        sws_ent *e = g_sws[k];
        for (int r = 0; r < 4 && o < n; r++) {
            int b = -1; for (int i = 0; i < SWS_N; i++) if (e[i].n && (b < 0 || e[i].w > e[b].w)) b = i;
            if (b < 0) break;
            const module_t *m = module_of((void *)(uintptr_t)e[b].lr), *mu = e[b].up ? module_of((void *)(uintptr_t)e[b].up) : NULL;
            char up[64] = ""; if (mu) snprintf(up, sizeof up, " from %s+%#llx", mu->name, (unsigned long long)(e[b].up - (uint64_t)(uintptr_t)mu->base));
            const char *lead = r ? ", " : k ? (o ? "; zero-timeout polls of an unreached fence " : "zero-timeout polls of an unreached fence ") : "blocked waits ";
            if (k) o += (size_t)snprintf(out + o, n - o, "%s%s+%#llx%s %llu", lead, m ? m->name : "?", m ? (unsigned long long)(e[b].lr - (uint64_t)(uintptr_t)m->base) : (unsigned long long)e[b].lr, up, (unsigned long long)e[b].n);
            else o += (size_t)snprintf(out + o, n - o, "%s%s+%#llx%s %llu waits %.1f ms", lead, m ? m->name : "?", m ? (unsigned long long)(e[b].lr - (uint64_t)(uintptr_t)m->base) : (unsigned long long)e[b].lr, up, (unsigned long long)e[b].n, e[b].w / 1e6);
            e[b].n = 0;
        }
        memset(e, 0, sizeof g_sws[k]);
    }
    os_unfair_lock_unlock(&g_sws_mu);
    return o < n ? o : n;
}
static NVNsyncWaitResult sync_wait_any(const sync_t *o, uint64_t timeout) {
    if (o->fenced == 4) return acq_sync_wait(o, timeout);
    acq_sync_waited(o, timeout);
    return sync_wait_plain(o, timeout);
}
NVN(nvnSyncWait, NVNsyncWaitResult, const NVNsync *s, uint64_t timeout) {
    const sync_t *o = (const sync_t *)s;
    int sm = atomic_load_explicit(&g_sws_mode, memory_order_relaxed);
    if (__builtin_expect(!sm, 1)) return sync_wait_any(o, timeout);
    if (sm < 0 && !(sm = nvn_sws_mode())) return sync_wait_any(o, timeout);
    uint64_t lr = (uint64_t)__builtin_return_address(0), t0 = now_ns();
    NVNsyncWaitResult r = sync_wait_any(o, timeout);
    if (!module_of((void *)(uintptr_t)lr)) return r;   // not a guest call
    if (timeout && (sm & 1)) sws_note(0, lr, guest_up_ra(__builtin_frame_address(0)), now_ns() - t0);
    else if (!timeout && (sm & 2) && r == NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED) sws_note(1, lr, guest_up_ra(__builtin_frame_address(0)), 1);
    return r;
}
// hle_thread.c: a zero-timeout poll of a GPU fence noted for the thread's next SleepThread or yield, which then ends when the fence completes (DM_NVN_SYNCPOLL_WAKE); none in graphics unit tests
__attribute__((weak)) void dm_syncpoll_note(const volatile uint64_t *done, uint64_t fence) { (void)done; (void)fence; }
// Bare poll loops held on their fence (DM_NVN_SYNCSPIN_WAKE; NX18-X2.0 s1-ghidra-2026-11-29.md E7). Bayonetta 3's per-frame GPU readback job polls nvnSyncWait(sync, 0) in a loop
// of three instructions with no sleep or yield (main+0xb986d4..+0xb986dc around its wrapper main+0xd02e80, the engine fence at object+0x310), so DM_NVN_SYNCPOLL_WAKE, which wakes the
// sleep or yield after a poll, has nothing to act on and the thread keeps its core polling until the GPU gets there. A zero-timeout poll that finds its fence unreached for the
// (SSW_K + 1)th time running on one thread, the same sync and fence each time, no SVC between (dm_thread_svc_seq) and each within SSW_GAP_NS of the last one's end, waits for the fence
// instead, at most SSW_BOUND_NS, giving its core away while it blocks as a timed wait does: reached, the poll answers ALREADY_SIGNALED (a poll that takes up to its bound is legal NVN
// behaviour; the game's own loop then goes on as it would have once its fence was reached); not reached, TIMEOUT_EXPIRED, and the loop polls again, each further poll held the same way.
// The wait is the fence's own (mtl_wait, nvn_sync_wait for a queue receipt): the completion's store and broadcast under the GPU lock, which the waiter checks under the same lock
// before it sleeps, so no completion is lost. A poll after a sleep, a yield or any other SVC, a different sync or fence, or a gap starts a new run: polls between sleeps keep
// DM_NVN_SYNCPOLL_WAKE's path. Counted on a "[nvn] sync poll holds" line every 300 frames when any ran. On by default; =0 polls as before
enum { SSW_K = 4 };
#define SSW_GAP_NS 50000ull
#define SSW_BOUND_NS 1000000ull
DM_LINE(_Atomic int, g_ssw_mode, -1);
#define g_ssw_mode (g_ssw_mode_line_.g_ssw_mode)
static _Atomic uint64_t g_ssw_n[2];   // held polls: [0] the fence reached in the hold, [1] still unreached at its bound
static __thread const sync_t *t_ssw_o; static __thread uint64_t t_ssw_f, t_ssw_t, t_ssw_svc; static __thread int t_ssw_n;
// hle_thread.c: the calling guest thread's count of SVCs (thr_t nsvc_any), "no other SVC between" two polls; graphics unit tests have none and count 0
__attribute__((weak)) uint64_t dm_thread_svc_seq(void) { return 0; }
static int ssw_mode(void) {
    int m = atomic_load_explicit(&g_ssw_mode, memory_order_relaxed);
    if (m >= 0) return m;
    const char *e = getenv("DM_NVN_SYNCSPIN_WAKE"); m = !(e && !strcmp(e, "0"));
    int was = -1;
    if (atomic_compare_exchange_strong(&g_ssw_mode, &was, m)) {
        if (m) LOG("[nvn] DM_NVN_SYNCSPIN_WAKE: a zero-timeout nvnSyncWait polled again and again on one unreached fence with nothing between waits for the fence, %llu ms at most, from its %dth poll (=0: polls as before)", SSW_BOUND_NS / 1000000ull, SSW_K + 1);
        else LOG("[nvn] DM_NVN_SYNCSPIN_WAKE=0: zero-timeout nvnSyncWait polls answer at once, as before"); }
    return atomic_load_explicit(&g_ssw_mode, memory_order_relaxed);
}
// This unreached poll continues the thread's run on (o, fence): 1 when the run has passed SSW_K polls, so this one is held
static int ssw_hold(const sync_t *o, uint64_t fence) {
    int m = atomic_load_explicit(&g_ssw_mode, memory_order_relaxed);
    if (!m || (m < 0 && !ssw_mode())) return 0;
    uint64_t now = now_ns(), svc = dm_thread_svc_seq();
    if (t_ssw_n && t_ssw_o == o && t_ssw_f == fence && t_ssw_svc == svc && now - t_ssw_t <= SSW_GAP_NS) t_ssw_n += t_ssw_n <= SSW_K;
    else { t_ssw_o = o; t_ssw_f = fence; t_ssw_svc = svc; t_ssw_n = 1; }
    t_ssw_t = now;
    return t_ssw_n > SSW_K;
}
// After a hold: counted, and the next poll's gap measured from its end
static void ssw_held(int reached) { atomic_fetch_add_explicit(&g_ssw_n[!reached], 1, memory_order_relaxed); t_ssw_t = now_ns(); }
// The holds since the last call, "" when none ran
size_t nvn_ssw_text(char *out, size_t n) {
    if (!n) return 0;
    out[0] = 0;
    uint64_t r = atomic_exchange_explicit(&g_ssw_n[0], 0, memory_order_relaxed), u = atomic_exchange_explicit(&g_ssw_n[1], 0, memory_order_relaxed);
    if (!r && !u) return 0;
    int k = snprintf(out, n, "%llu polls held: the fence reached in %llu, still unreached after %llu ms in %llu", (unsigned long long)(r + u), (unsigned long long)r, SSW_BOUND_NS / 1000000ull, (unsigned long long)u);
    return k < 0 ? 0 : (size_t)k < n ? (size_t)k : n - 1;
}
static NVNsyncWaitResult sync_wait_plain(const sync_t *o, uint64_t timeout) {
    // Recorded into a command buffer with nvnCommandBufferFenceSync, not yet submitted to a queue.
    if (o->fenced == NVN_SYNC_RECORDED) return NVN_SYNC_WAIT_RESULT_FAILED;
    // Never fenced since its Initialize: no GPU work stands behind it, so it is signalled. PRAGMATA initializes its two frame syncs again at a screen change (the Initial Settings
    // menu's Next) and then waits 15 s on the one it has not fenced yet, aborting on TIMEOUT_EXPIRED or FAILED (main+0x4a8cf0) once two frames are in flight: a shipped path,
    // so on the console that wait does not expire. Answered as a timeout (the host's rule from its first version, with no game behind it), the game aborted at once
    if (!o->fenced) return NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED;
    // The polls (timeout 0) keep the core, as a satisfied wait does on Horizon; the waits after them give it away while they block
    // A poll that finds its GPU fence unreached (a fence, or a queue receipt the replay has published; the acquire syncs, fenced 2 and 4, keep their own paths): the thread's next
    // SleepThread or yield waits for that fence's completion, as long as it would have slept (hle_thread.c dm_syncpoll_note; KTGL's fence polls, Pokémon Pokopia main+0x17aad60)
    if(o->fenced==3) { if(nvn_sync_wait(o,0)) return NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED;
        if(!timeout && ssw_hold(o,o->fence)) { int gw=gpu_wait_begin(); uint64_t t0=now_ns(); int ok=nvn_sync_wait(o,SSW_BOUND_NS); gpu_wait_end(gw); atomic_fetch_add(&g_sync_ns,now_ns()-t0); ssw_held(ok); if(ok) return NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED; }   // a bare poll loop (DM_NVN_SYNCSPIN_WAKE)
        if(!timeout) { uint64_t f=nvn_sync_published_fence(o); if(f) dm_syncpoll_note(mtl_done_word(),f); } int gw=gpu_wait_begin(); uint64_t t0=now_ns(); int ok=nvn_sync_wait(o,timeout); gpu_wait_end(gw); atomic_fetch_add(&g_sync_ns,now_ns()-t0); return ok?NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED:sync_expired(o,timeout,now_ns()-t0); }
    int (*w)(uint64_t, uint64_t) = o->fenced == 2 ? mtl_wait_acq : mtl_wait;
    if (w(o->fence, 0)) return NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED;
    if (!timeout && o->fenced == 1 && ssw_hold(o, o->fence)) {   // a bare poll loop (DM_NVN_SYNCSPIN_WAKE): held on the fence, its bound the most
        int gw = gpu_wait_begin(); uint64_t t0 = now_ns(); int ok = mtl_wait(o->fence, SSW_BOUND_NS); gpu_wait_end(gw); atomic_fetch_add(&g_sync_ns, now_ns() - t0);
        ssw_held(ok); if (ok) return NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED;
    }
    if (!timeout && o->fenced == 1) dm_syncpoll_note(mtl_done_word(), o->fence);
    int gw = gpu_wait_begin();
    uint64_t t0 = now_ns(); int ok = w(o->fence, timeout); atomic_fetch_add(&g_sync_ns, now_ns() - t0);   // the frame's blocked SyncWait time (@sync_ms)
    gpu_wait_end(gw);
    return ok ? NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED : sync_expired(o, timeout, now_ns() - t0);
}
NVN(nvnEventBuilderSetDefaults, void, NVNeventBuilder *b) { memset(b, 0, sizeof(ev_builder_t)); }
NVN(nvnEventBuilderSetStorage, void, NVNeventBuilder *b, const NVNmemoryPool *p, int64_t off) { *(ev_builder_t *)b = (ev_builder_t){(const pool_t *)p, off}; }
static void nq_evt_register(volatile uint32_t *word, const void *pool, uint64_t size, int64_t off);   // nvn_queue.inc: DM_NVN_EVWAIT_TRACE names each word's pool and offset
NVN(nvnEventInitialize, NVNboolean, NVNevent *e, const NVNeventBuilder *b) {
    if (!e || !b) return 0;
    const ev_builder_t *s = (const ev_builder_t *)b;
    if (!s->pool || !s->pool->mem || s->off < 0 || (s->off & 3) || (uint64_t)s->off > s->pool->size || s->pool->size - (uint64_t)s->off < 4) {
        LOG("[RED] EventInitialize invalid storage (pool=%p off=%lld size=%llu)", (const void *)s->pool, (long long)s->off, s->pool ? (unsigned long long)s->pool->size : 0ull);
        memset(e, 0, sizeof(ev_t));
        return 0;
    }
    vpool_taken(s->pool);
    *(ev_t *)e = (ev_t){MAGIC('E', 'V', 'N', 'T'), (volatile uint32_t *)(s->pool->mem + s->off), s->pool, s->off};
    nq_evt_register(((ev_t *)e)->val, s->pool->mem, s->pool->size, s->off);
    return 1;
}
// Assassin's Creed Revelations asks an event for its storage and maps that pool at start-up; a null pool crashed it in MemoryPoolMap
NVN_NOPROTO(nvnEventGetMemoryPool, NVNmemoryPool *, const NVNevent *e) { return (NVNmemoryPool *)((const ev_t *)e)->pool; }
NVN_NOPROTO(nvnEventGetMemoryOffset, int64_t, const NVNevent *e) { return ((const ev_t *)e)->off; }
NVN(nvnEventFinalize, void, NVNevent *e) { ((ev_t *)e)->magic = 0; }
// hle_thread.c: an event poll's SleepThread woken when the word it read is written (DM_NVN_EVPOLL_WAKE); none in graphics unit tests
__attribute__((weak)) void dm_evpoll_note(volatile uint32_t *word, uint32_t v) { (void)word; (void)v; }
__attribute__((weak)) void dm_evpoll_publish(volatile uint32_t *word) { (void)word; }
// The read is noted for the calling thread's next SleepThread, which then ends when the word is written (hle_thread.c dm_evpoll_note, DM_NVN_EVPOLL_WAKE)
NVN(nvnEventGetValue, uint32_t, const NVNevent *e) {
    if (!e || ((const ev_t *)e)->magic != MAGIC('E', 'V', 'N', 'T') || !((const ev_t *)e)->val) return 0;
    volatile uint32_t *w = ((const ev_t *)e)->val; uint32_t v = atomic_load_explicit((_Atomic uint32_t *)w,memory_order_acquire); dm_evpoll_note(w, v); return v;
}
static void ev_signal(const ev_t *e, int mode, uint32_t v) { if (!e || e->magic != MAGIC('E', 'V', 'N', 'T') || !e->val) return; nvn_event_publish(e->val,mode,v); }
NVN(nvnEventSignal, void, NVNevent *e, NVNeventSignalMode m, uint32_t v) { ev_signal((const ev_t *)e, m, v); }

// ---------- Queue ----------
#define QB(b) ((queue_builder_t *)(b))
// The memory sizes start unset (0) and a setter marks its size set, as in NVN2's driver (PRAGMATA's sdk: SetDefaults 0x5e70e0 clears the sizes at +0x2c..+0x38 and their flags at
// +0x24..+0x27; SetCommandMemorySize 0x5e7120 stores the size and sets its flag); the queue takes its defaults for those left unset (qb_size)
NVN(nvnQueueBuilderSetDefaults, void, NVNqueueBuilder *b) {
    NVNdevice *dev = QB(b)->dev; memset(b, 0, sizeof(queue_builder_t)); QB(b)->dev = dev;
}
static void qb_set(NVNqueueBuilder *b, int k, size_t n) { QB(b)->sz[k] = (uint32_t)n; QB(b)->set[k] = 1; }
static uint64_t qb_size(const queue_builder_t *o, int k) { static const uint32_t def[4] = {65536, 262144, 16384, 0}; return o->set[k] ? o->sz[k] : def[k]; }   // Device defaults
NVN(nvnQueueBuilderSetDevice, void, NVNqueueBuilder *b, NVNdevice *d) { QB(b)->dev = d; }
NVN(nvnQueueBuilderSetFlags, void, NVNqueueBuilder *b, int f) { QB(b)->flags = f; }
NVN(nvnQueueBuilderSetCommandMemorySize, void, NVNqueueBuilder *b, size_t n) { qb_set(b, QB_CMD, n); }
NVN(nvnQueueBuilderSetComputeMemorySize, void, NVNqueueBuilder *b, size_t n) { qb_set(b, QB_COMP, n); }
NVN(nvnQueueBuilderSetControlMemorySize, void, NVNqueueBuilder *b, size_t n) { qb_set(b, QB_CTL, n); }
NVN_NOPROTO(nvnQueueBuilderSetRayTracingMemorySize, void, NVNqueueBuilder *b, size_t n) { qb_set(b, QB_RT, n); }   // NVN2; the host traces no rays, and only reports it back
NVN(nvnQueueBuilderSetCommandFlushThreshold, void, NVNqueueBuilder *b, size_t n) { QB(b)->flush = (uint32_t)n; }
// The getters write the size and return whether it was set (0x5e7450 and on: ldr w8, [x0, #0x2c]; str w8, [x1]; ldrb w0, [x0, #0x24]). PRAGMATA reads all four into its own
// queue description after SetDefaults and the setters; unimplemented, they left its fields as they were
static NVNboolean qb_get(const NVNqueueBuilder *b, int k, int *size) { *size = (int)QB(b)->sz[k]; return QB(b)->set[k]; }
NVN_NOPROTO(nvnQueueBuilderGetCommandMemorySize, NVNboolean, const NVNqueueBuilder *b, int *size) { return qb_get(b, QB_CMD, size); }
NVN_NOPROTO(nvnQueueBuilderGetComputeMemorySize, NVNboolean, const NVNqueueBuilder *b, int *size) { return qb_get(b, QB_COMP, size); }
NVN_NOPROTO(nvnQueueBuilderGetControlMemorySize, NVNboolean, const NVNqueueBuilder *b, int *size) { return qb_get(b, QB_CTL, size); }
NVN_NOPROTO(nvnQueueBuilderGetRayTracingMemorySize, NVNboolean, const NVNqueueBuilder *b, int *size) { return qb_get(b, QB_RT, size); }
// Queue memory: the sum of the command + compute + control blocks rounded to 4 KiB (the host does not use it; the game only needs to allocate this size)
NVN(nvnQueueBuilderGetQueueMemorySize, size_t, const NVNqueueBuilder *b) {
    const queue_builder_t *o = (const queue_builder_t *)b;
    return (qb_size(o, QB_CMD) + qb_size(o, QB_COMP) + qb_size(o, QB_CTL) + 4095) & ~(size_t)4095;
}
NVN(nvnQueueBuilderSetQueueMemory, void, NVNqueueBuilder *b, void *m, size_t n) { QB(b)->mem = m; QB(b)->mem_sz = n; }
NVN(nvnQueueInitialize, NVNboolean, NVNqueue *q, const NVNqueueBuilder *b) {
    NVNdevice *d = ((const queue_builder_t *)b)->dev;
    // NVN emits SET_WINDOW_ORIGIN / FLIP_Y into the queue's initial GPU state.
    // Changing the device origin later changes viewport construction, but does
    // not rewrite that queue state (Xenoblade 2 creates its queue first).
    *(queue_t *)q = (queue_t){MAGIC('Q', 'U', 'E', 'U'), d, 0,
                            !d || ((const dev_t_ *)d)->origin == NVN_WINDOW_ORIGIN_MODE_LOWER_LEFT, nvn_new_serial()};
    OLOG("QueueInitialize %p", (void *)q); return 1;
}
NVN(nvnQueueFinalize, void, NVNqueue *q) {
    nvn_queue_forget((queue_t *)q);
    sub_lock_whole(); mtl_queue_forget(((queue_t *)q)->serial); ((queue_t *)q)->magic = 0; pthread_mutex_unlock(&g_sub_mu);   // not mid-node: it may reset the active queue's state
}
NVN(nvnQueueGetError, NVNqueueGetErrorResult, NVNqueue *q, NVNqueueErrorInfo *info) {
    (void)q; if (info) memset(info, 0, sizeof *info); return NVN_QUEUE_GET_ERROR_RESULT_GPU_NO_ERROR;
}
NVN(nvnQueueGetTotalCommandMemoryUsed, size_t, NVNqueue *q) { (void)q; return 0; }
NVN(nvnQueueGetTotalControlMemoryUsed, size_t, NVNqueue *q) { (void)q; return 0; }
NVN(nvnQueueGetTotalComputeMemoryUsed, size_t, NVNqueue *q) { (void)q; return 0; }
NVN_NOPROTO(nvnQueueGetTotalRayTracingMemoryUsed, size_t, NVNqueue *q) { (void)q; return 0; }
NVN(nvnQueueResetMemoryUsageCounts, void, NVNqueue *q) { (void)q; }
NVN(nvnQueueFlush, void, NVNqueue *q) { (void)q; }
// A kernel wait on Horizon: the replay's encoding, the GPU and, with snapshots off, the last present's ticket give the core away while they block (gpu_wait_begin)
NVN(nvnQueueFinish, void, NVNqueue *q) { int gw = gpu_wait_begin(); nvn_queue_finish((queue_t *)q); gpu_wait_end(gw); }

// ---------- Command buffer: record into the game's command memory, perform CPU-visible side effects at submit ----------
#define CB(c) ((cmd_t *)(c))
// Command memory holds only the records; what strings them together is in the game's control memory (nvn_obj.h ctl_e), as NVN keeps a recording's end, the links between its
// pieces of command memory and its calls of other recordings in control memory (the device reports control memory aligned to 8 bytes, item 0x14, and at least 256 of it, 0x16).
// So nothing is ever written past what GetCommandMemoryUsed reported, which games size and place their command memory by:
// - Tears of the Kingdom (GitHub issue #61) gives each model's prerecorded lists fixed slots of the size a recording of that list measured, slot k at base + size × k, and passes
//   AddCommandMemory max(size, 512) (main+0xbb120). A JUMP written after the last record that fit reached 8 bytes into the next slot, whose first record overwrote its target,
//   and the replay jumped to 0x1000000003 (that CALL record's header) after 8 to 30 minutes of play.
// - Engines that measure scratch recordings to size a model's prerecorded commands against a fixed resource budget (Breath of the Wild, Super Mario Bros. Wonder and its Nintendo
//   Switch 2 Edition, Drag x Drive) counted 8 bytes of END per recording, and 16 per call and per link, that the driver puts in control memory (docs/reference/memory.md,
//   "Model heaps sized by the host's command record sizes").

NVN(nvnCommandBufferInitialize, NVNboolean, NVNcommandBuffer *c, NVNdevice *d) {
    memset(c, 0, sizeof(cmd_t)); CB(c)->magic = MAGIC('C', 'M', 'D', 'B'); CB(c)->dev = d; return 1;
}
NVN(nvnCommandBufferFinalize, void, NVNcommandBuffer *c) { CB(c)->magic = 0; }
NVN(nvnCommandBufferSetMemoryCallback, void, NVNcommandBuffer *c, PFNNVNCOMMANDBUFFERMEMORYCALLBACKPROC cb) { CB(c)->cb = cb; }
NVN(nvnCommandBufferSetMemoryCallbackData, void, NVNcommandBuffer *c, void *d) { CB(c)->cb_data = d; }
static uint8_t *align8(uint8_t *p) { return (uint8_t *)(((uintptr_t)p + 7) & ~(uintptr_t)7); }
// Diagnostic DM_NVN_CMDSTAT=1: every 300 frames log one line of command recording usage -- how many bytes / records were recorded per frame, how large a command memory segment the game gives each time, how many out-of-memory callbacks per frame, how many host-supplied segments,
// and the count and bytes of each command type (to find "how much larger our records are than real-device commands"). Counts only; does not change recording / replay
static struct { int on; uint64_t bytes, recs, grants, grant_bytes, grant_min, grant_max, cbs, hostseg, op_n[256], op_b[256], frame0, waste; } g_cs = { .on = -1 };
static pthread_mutex_t g_cs_mu = PTHREAD_MUTEX_INITIALIZER;
uint64_t dm_nvn_frame_count(void);
static int cs_on(void) { if (g_cs.on < 0) g_cs.on = getenv("DM_NVN_CMDSTAT") != NULL; return g_cs.on; }
static void cs_op(uint32_t op, uint32_t size) { op &= 0xff; if (!cs_on()) return; pthread_mutex_lock(&g_cs_mu); g_cs.op_n[op]++; g_cs.op_b[op] += size; pthread_mutex_unlock(&g_cs_mu); }
static void cs_dump(void) {   // Called once per frame (at present)
    if (!cs_on()) return; uint64_t f = dm_nvn_frame_count(); if (f - g_cs.frame0 < 300) return;
    pthread_mutex_lock(&g_cs_mu); double n = (double)(f - g_cs.frame0); char top[700]; int k = 0; uint8_t used[256] = {0};
    for (int r = 0; r < 8; r++) { int bi = -1; for (int i = 0; i < 256; i++) if (!used[i] && g_cs.op_b[i] && (bi < 0 || g_cs.op_b[i] > g_cs.op_b[bi])) bi = i; if (bi < 0) break; used[bi] = 1;
        k += snprintf(top + k, sizeof top - k, " op %d: %.0f × %.0f bytes = %.1f KB;", bi, g_cs.op_n[bi] / n, (double)g_cs.op_b[bi] / (double)g_cs.op_n[bi], g_cs.op_b[bi] / n / 1024.0); }
    LOG("[nvn] command memory up to frame %llu: recorded per frame %.1f KB / %.0f records; segments from the game per frame %.2f, mean %.1f KB each (min %.1f / max %.1f); out-of-memory callbacks per frame %.2f; host-lent segments per frame %.3f; segment tails dropped on a switch per frame %.1f KB | per frame%s",
        (unsigned long long)f, g_cs.bytes / n / 1024.0, g_cs.recs / n, g_cs.grants / n, g_cs.grants ? g_cs.grant_bytes / (double)g_cs.grants / 1024.0 : 0, g_cs.grant_min / 1024.0, g_cs.grant_max / 1024.0, g_cs.cbs / n, g_cs.hostseg / n, g_cs.waste / n / 1024.0, top);
    int on = g_cs.on; memset(&g_cs, 0, sizeof g_cs); g_cs.on = on; g_cs.frame0 = f; pthread_mutex_unlock(&g_cs_mu);
}
static void put_hdr(uint8_t *p, uint32_t op, uint32_t size) { op_hdr h = {op, size}; memcpy(p, &h, sizeof h); if (op) cs_op(op, size); }
static void ctl_chunk_close(cmd_t *o);
// The recording's first byte in the current segment (cmd_t own_back), and setting it to p when it has none yet
static uint8_t *cmd_own(const cmd_t *o) { return o->own_back ? o->end - o->own_back : NULL; }
static void cmd_own_at(cmd_t *o, uint8_t *p) { if (!o->own_back && p < o->end && (uint64_t)(o->end - p) <= UINT32_MAX) o->own_back = (uint32_t)(o->end - p); }
// New segment: the records the recording in progress has in the old segment become one piece of its control list (written at its next record: ctl_push), and its next record
// opens a piece in the new one
static void cmd_new_segment(cmd_t *o, uint8_t *mem, size_t n) {
    if (!mem || n > UINTPTR_MAX - (uintptr_t)mem) { o->cur = o->end = NULL; o->own_back = 0; return; }
    uint8_t *start = align8(mem), *end = mem + n;
    if (start > end) start = end;
    if (o->recording == 1 && o->cur && cs_on() && o->end > o->cur) { pthread_mutex_lock(&g_cs_mu); g_cs.waste += (uint64_t)(o->end - o->cur); pthread_mutex_unlock(&g_cs_mu); }
    if (o->recording) ctl_chunk_close(o);
    o->cur = start; o->end = end; o->own_back = 0;
}
// Host-supplied segment when the game's own command memory runs out: when the game's out-of-memory callback cannot allocate from its command memory pool, it calls AddCommandMemory with an empty pool (p = NULL, n = 0)
// (opening the advanced stats page on the level 88 sorceress save: many list items in one frame, and the original implementation segfaulted here reading NULL+8). Our records are larger than real-device NVN commands, so the budget the game reserved for real-device usage is not necessarily enough,
// so this is not an error state of the game but something we must catch: provide a segment of host memory to keep recording. The segment is replayed in place at submit and reclaimed after being kept for 8 frames (submit is in the same frame as recording or the next one).
// (Do not use the whole game chunk as the range: SMBW sub-allocates many recordings out of one big chunk, and a later grant inside that chunk freed segments still in use.)
// Reclaim follows the game's command memory chunks, not a frame count: the game caches recorded command handles and CALLs them every frame until it re-records them itself (SMBW's object setup handles);
// once a handle was recorded into a host segment, the old "reclaim 8 frames after lending" rewrote the segment while the game still CALLed it (with overflow forced on the Mac, the replay read garbage commands: RGBA16F used as a depth format for a pipeline).
// A segment hangs off the recording that overflowed into it, by that recording's bytes in the game's memory it ran short in: [its first record there, the write position), or, when it
// wrote nothing there, the byte at the write position (cmd_t own). The game only lets a recording write at a position once the list there is dead (when it re-records that
// material in place; packing the next recording right behind by used never touches them). So a segment remembers that guest range and is reclaimed when another recording writes
// records over it, or tries to write a record at a position in it and the record does not fit there (hostseg_written; cmd_alloc): in the game's count (GetCommandMemoryUsed) the record
// goes there, so the list there is dead. Segments overflowing from a host segment keep the same range.
// - A grant over the range is not enough: games grant at least 512 bytes for a list measured smaller and write only its records (Tears of the Kingdom's model lists, max(S, 512); the
//   same pattern in Splatoon Raiders' agl), so a grant for one list can cover the next list, still called. Freeing at the grant lent that list's tail to the next overflow.
// - A record that does not fit claims its position: Pokémon Legends: Z-A, Legends: Arceus and Violet grant 1 KB blocks, and a recording that opens with a 1,400-byte SET_RT overflows
//   before it writes anything; the next recording given that block does the same, so only its attempt shows that the block was given out again (with writes alone, 4,096 segments).
// - The range is in the one segment the recording ran short in: a recording whose callback added memory elsewhere does not own the memory between its first segment and that one.
// The segment pool grows on demand (SMBW opening course: many small command buffers each overflow once per frame, and the old fixed 64 segments × 1 MB ran out within 8 frames); abort only beyond HOSTSEG_CAP in total.
// A segment is HOSTSEG_SZ, with two exceptions (hostseg_size): an empty pool with a length of at most HOSTSEG_SMALL outside a recording gets that much rounded up to HOSTSEG_SMALL
// (Super Mario Odyssey hands out many such 512-byte grants before recording; at 256 KB each, and with no recording to reclaim them by, they reached the cap entering the Wooded
// Kingdom), and a record larger than HOSTSEG_SZ gets a segment that holds it. A free segment is taken again only for a request of its own size; the cap counts every segment's bytes.
// An empty-pool grant outside a recording means the game's own allocator for command memory came back empty. On hardware a null pool cannot be written to, so a game only gets here
// when the host's records outgrew what it measured for them (Odyssey's "DisplayList" heap: docs/reference/memory.md, "Model heaps sized by the host's command record sizes").
// Those segments have no guest range to be reclaimed by, so they are not reclaimed; the cap's abort names the state, and the fix belongs in the record sizes
#define HOSTSEG_SZ (256u << 10)
#define HOSTSEG_SMALL (4u << 10)
#define HOSTSEG_CAP (1u << 30)
uint64_t dm_nvn_frame_count(void);
typedef struct { uint8_t *mem; size_t n; uint64_t frame; int busy; uintptr_t org_lo, org_hi; uint32_t rec_id; } hostseg_t;   // org: the guest range of the recording it hangs off (0 = unknown, never reclaimed); rec_id: the recording that took it
static hostseg_t *g_hostseg; static int g_nhostseg, g_caphostseg; static uint64_t g_hostseg_bytes;
static _Atomic int g_hostseg_held;   // busy segments with a guest range: 0 lets hostseg_written return without the lock (no game seen so far lends one from its own pool)
DM_LINE(_Atomic uint32_t, g_rec_serial);   // BeginRecording's serials (cmd_t rec_id; one that wraps around to a recording whose segment is still lent only keeps that segment lent)
#define g_rec_serial (g_rec_serial_line_.g_rec_serial)
DM_LINE(pthread_mutex_t, g_hostseg_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_hostseg_mu (g_hostseg_mu_line_.g_hostseg_mu)
#define SNAP_OFF(T) ((sizeof(T) + 7) & ~(size_t)7)
static size_t hostseg_size(const cmd_t *o, int empty_pool, size_t want) {
    if (empty_pool) return want && want <= HOSTSEG_SMALL && !o->recording ? HOSTSEG_SMALL : HOSTSEG_SZ;
    return want > HOSTSEG_SZ ? (want + 0xfff) & ~(size_t)0xfff : HOSTSEG_SZ;
}
// Take a segment of n bytes: origin = the current recording's guest bytes in the segment it ran short in, [own, write position), at least the byte at own; if the write pointer is already
// in a host segment (overflowing again), keep that segment's origin. A recording that owns no byte there (it starts at the very end of the game's memory, and the game's callback added
// none) has no range, and its segment is not reclaimed. anchor: the game's command bytes [anchor, anchor + anchor_size) a record kept in host memory stands for (rec_staged_texture_upload)
static uint8_t *hostseg_take(cmd_t *o, size_t n, const uint8_t *anchor, size_t anchor_size) {
    static unsigned total; uint64_t f = dm_nvn_frame_count(); uint8_t *m = NULL;
    if (o && o->recording && !anchor) ctl_chunk_close(o);   // the records written so far count as written (hostseg_written) before a free segment is chosen
    uintptr_t lo = 0, hi = 0, cur = o ? (uintptr_t)o->cur : 0;
    pthread_mutex_lock(&g_hostseg_mu);
    int in_seg = 0;   // by the segment's end too: a small segment can end where another one starts
    for (int i = 0; i < g_nhostseg && cur; i++) if (cur >= (uintptr_t)g_hostseg[i].mem && o->end == g_hostseg[i].mem + g_hostseg[i].n) { lo = g_hostseg[i].org_lo; hi = g_hostseg[i].org_hi; in_seg = 1; break; }
    if (!in_seg && o && o->recording && cur) {
        uintptr_t own = anchor ? (uintptr_t)anchor : cmd_own(o) && (uintptr_t)cmd_own(o) <= cur ? (uintptr_t)cmd_own(o) : cur < (uintptr_t)o->end ? cur : 0;
        if (own) { lo = own; hi = anchor ? lo + anchor_size : cur > lo ? cur : lo + 1; }
        else { static int once; if (!once++) LOG("[RED] NVN command memory: a recording ran short at the very end of the game's memory with no byte of its own there; the segment the host lends it is never reclaimed"); }
    }
    for (int i = 0; i < g_nhostseg && !m; i++)
        if (!g_hostseg[i].busy && g_hostseg[i].n == n) { g_hostseg[i] = (hostseg_t){ g_hostseg[i].mem, n, f, 1, lo, hi, o ? o->rec_id : 0 }; m = g_hostseg[i].mem; }
    if (!m && g_hostseg_bytes + n <= HOSTSEG_CAP && (m = malloc(n))) {
        if (g_nhostseg == g_caphostseg) {
            int ncap = g_caphostseg ? g_caphostseg * 2 : 64;
            hostseg_t *np = realloc(g_hostseg, sizeof *g_hostseg * (size_t)ncap);
            if (!np) { free(m); m = NULL; }
            else { g_hostseg = np; g_caphostseg = ncap; }
        }
        if (m) { g_hostseg[g_nhostseg++] = (hostseg_t){ m, n, f, 1, lo, hi, o ? o->rec_id : 0 }; g_hostseg_bytes += n; }
    }
    if (m && hi > lo) atomic_fetch_add_explicit(&g_hostseg_held, 1, memory_order_relaxed);
    unsigned t = anchor ? 0 : ++total; int ns = g_nhostseg; uint64_t bytes = g_hostseg_bytes;
    pthread_mutex_unlock(&g_hostseg_mu);
    if (!m) die("NVN command memory: the game's pool is empty and host-lent segments reached %u MB without being reclaimed by the game's blocks", HOSTSEG_CAP >> 20);
    if (t && (t == 1 || t % 1024 == 0)) LOG("[nvn] the game's command memory ran short, the host lends a segment of %zu KB (%u times so far, frame %llu, segment pool %d segments, %llu KB)", n >> 10, t, (unsigned long long)f, ns, (unsigned long long)(bytes >> 10));
    return m;
}
// Recording o wrote records at [p, p + n) (a piece it closes: ctl_chunk_close, cmd_alloc), or tried to write one at p (n = 1: cmd_alloc): segments of other recordings whose guest bytes
// these overlap are dead, reclaim them
static void hostseg_written(const cmd_t *o, const uint8_t *p, uint64_t n) {
    if (!n || !atomic_load_explicit(&g_hostseg_held, memory_order_relaxed)) return;
    uintptr_t lo = (uintptr_t)p, hi = lo + n;
    pthread_mutex_lock(&g_hostseg_mu);
    for (int i = 0; i < g_nhostseg; i++) {
        hostseg_t *s = &g_hostseg[i];
        if (s->busy && s->org_hi > s->org_lo && s->rec_id != o->rec_id && s->org_hi > lo && s->org_lo < hi) { s->busy = 0; atomic_fetch_sub_explicit(&g_hostseg_held, 1, memory_order_relaxed); }
    }
    pthread_mutex_unlock(&g_hostseg_mu);
}
NVN(nvnCommandBufferAddCommandMemory, void, NVNcommandBuffer *c, const NVNmemoryPool *p, ptrdiff_t off, size_t n) {
    const pool_t *pl = (const pool_t *)p;
    if (pl) __atomic_store_n(&CB(c)->cmd_size, n, __ATOMIC_RELAXED);   // GetCommandMemorySize: the memory the game added, whether the host records into it or into a segment it lends
    // Real grants may be only 40/56 bytes. Keep their guest storage so overflow has an origin to reclaim when another recording writes there, not merely on a regrant.
    // Accept a record header; cmd_alloc checks whether each full record fits.
    if (!pl || n < sizeof(op_hdr)) { if (cs_on()) { pthread_mutex_lock(&g_cs_mu); g_cs.hostseg++; pthread_mutex_unlock(&g_cs_mu); } size_t sz = hostseg_size(CB(c), !pl, n); cmd_new_segment(CB(c), hostseg_take(CB(c), sz, NULL, 0), sz); return; }
    if (pl->magic != MAGIC('P', 'O', 'O', 'L') || !pl->mem) { LOG("[RED] AddCommandMemory: pool has no CPU storage"); return; }
    if (off < 0 || (uint64_t)off >= pl->size || pl->size - (uint64_t)off < sizeof(op_hdr)) {
        LOG("[RED] AddCommandMemory: range +%#lx length %#zx leaves pool %p (size %#llx)", (long)off, n, (const void *)pl, (unsigned long long)pl->size);
        size_t sz = hostseg_size(CB(c), 1, n); cmd_new_segment(CB(c), hostseg_take(CB(c), sz, NULL, 0), sz); return;
    }
    // Games such as TotK (agl) pass max(measured_size, 512) at the pool tail (e.g. +0xffe08 length 0x200 in a 0x100000 pool):
    // keep cmd_size = n for GetCommandMemorySize, clamp the writable segment to bytes left in the pool, emit no [RED], and lend no hostseg.
    uint64_t rem = pl->size - (uint64_t)off;
    size_t avail = n > rem ? (size_t)rem : n;
    if (cs_on()) { pthread_mutex_lock(&g_cs_mu); g_cs.grants++; g_cs.grant_bytes += avail; if (!g_cs.grant_min || avail < g_cs.grant_min) g_cs.grant_min = avail; if (avail > g_cs.grant_max) g_cs.grant_max = avail; pthread_mutex_unlock(&g_cs_mu); }
    { static int cblog = -1; if (cblog < 0) cblog = getenv("DM_NVN_CBLOG") != NULL; static uint64_t ng; if (cblog && (++ng <= 60 || ng % 500 == 0)) LOG("[nvn] AddCommandMemory #%llu cmd=%p pool %p +%#lx length %#zx (avail %#zx, recording %d)", (unsigned long long)ng, (void *)c, (const void *)pl, (long)off, n, avail, CB(c)->recording); }
    vpool_taken(pl);
    cmd_new_segment(CB(c), pl->mem + off, avail);
    CB(c)->used = 0;   // GetCommandMemoryUsed counts from the start of the memory the game last added, across recordings (see there)
}
// Control memory: each recording's control list (nvn_obj.h ctl_e). A non-final entry is written only with 8 bytes left after it, so a list cut off by new control memory can always
// be linked on (CTL_LINK) from where it stopped, whether the game added the memory from its callback or on its own.
static void ctl_set(cmd_t *o, uint8_t *m, size_t n) {
    uint8_t *a = m ? align8(m) : NULL; size_t pad = (size_t)(a - m); n = a && n > pad ? (n - pad) & ~(size_t)7 : 0;
    if (n > 0xfffffff8u) n = 0xfffffff8u;
    if (o->ctl_list && o->ctl_mem) {
        if (n < 8) return;   // nothing to link to: the list goes on in the old block's reserved bytes, and the next entry asks for memory again
        uint64_t e = ctl_e(CTL_LINK, a, 0); memcpy(o->ctl_mem + o->ctl_used, &e, 8);
    }
    o->ctl_mem = a; o->ctl_size = (uint32_t)n; o->ctl_used = 0;
}
// Control memory the host lends when the game's callback gives none (or none is set): never reclaimed, as nothing tells when the game is done with the handles listed in it. On hardware
// recording stops there, so a game only gets here if the host needs more control memory than the driver would
#define CTLSEG_SZ (64u << 10)
static uint8_t *ctlseg_take(void) {
    static uint64_t bytes; static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&mu); uint64_t b = bytes += CTLSEG_SZ; pthread_mutex_unlock(&mu);
    if (b > (256u << 20)) die("NVN control memory: the game gives none and host-lent control memory reached 256 MB");
    uint8_t *m = malloc(CTLSEG_SZ); if (!m) die("NVN control memory: cannot lend a block");
    if (b == CTLSEG_SZ || b % (16u << 20) == 0) LOG("[nvn] the game gave no control memory when asked, the host lends a block (%llu KB so far)", (unsigned long long)(b >> 10));
    return m;
}
static void ctl_put(cmd_t *o, uint64_t e) {
    uint32_t need = e & CTL_LAST ? 8 : 16;
    for (int tries = 0; !o->ctl_mem || o->ctl_size - o->ctl_used < need; tries++) {
        if (!o->cb || tries == 2) { ctl_set(o, ctlseg_take(), CTLSEG_SZ); break; }
        o->cb((NVNcommandBuffer *)o, NVN_COMMAND_BUFFER_MEMORY_EVENT_OUT_OF_CONTROL_MEMORY, need, o->cb_data);
    }
    uint8_t *p = o->ctl_mem + o->ctl_used; memcpy(p, &e, 8); o->ctl_used += 8;
    if (!o->ctl_list) o->ctl_list = p;   // the list's first entry is the recording's handle
}
// Entries wait in ctl_q: the newest until the next one shows whether it is the last; one closed by a segment switch until host code writes it (ctl_flush), not inside AddCommandMemory
static void ctl_push(cmd_t *o, uint64_t e) {
    if (o->ctl_q[1]) { ctl_put(o, o->ctl_q[0]); o->ctl_q[0] = o->ctl_q[1]; o->ctl_q[1] = 0; }
    o->ctl_q[o->ctl_q[0] ? 1 : 0] = e;
}
static void ctl_flush(cmd_t *o) { if (o->ctl_q[1]) { ctl_put(o, o->ctl_q[0]); o->ctl_q[0] = o->ctl_q[1]; o->ctl_q[1] = 0; } }
static void ctl_chunk_close(cmd_t *o) {
    if (o->chunk && o->cur > o->chunk) { hostseg_written(o, o->chunk, (uint64_t)(o->cur - o->chunk)); ctl_push(o, ctl_e(CTL_CHUNK, o->chunk, (uint64_t)(o->cur - o->chunk))); }
    o->chunk = NULL;
}
NVN(nvnCommandBufferAddControlMemory, void, NVNcommandBuffer *c, void *m, size_t n) { ctl_set(CB(c), m, n); }
// DM_NVN_REC_FAST (default; upstream NXNative 6ccaca8e2, slice 1 of PR #3344): a record that fits in the open piece of a recording already under way takes the few stores the full path
// would make for it (cmd_alloc's fast case), and a compact record zeroes only its padding, as every caller writes its whole payload (crec). =0: every record through the full paths, as before
static int g_rec_fast = -1;
static __attribute__((noinline, cold)) int rec_fast_init(void) { const char *e = getenv("DM_NVN_REC_FAST"); g_rec_fast = !(e && !strcmp(e, "0")); if (!g_rec_fast) LOG("DM_NVN_REC_FAST=0: every NVN command record takes the full allocation path and zeroes its whole payload, as before"); return g_rec_fast; }
static inline int rec_fast(void) { return __builtin_expect(g_rec_fast >= 0, 1) ? g_rec_fast : rec_fast_init(); }
static uint8_t *cmd_alloc_full(cmd_t *o, uint32_t size);
// Get space for one record; if not enough, call back into the game per the NVN convention to add command memory. The record joins the recording's open piece of the control list.
// The fast case is what the full path does when the record fits in the segment, the recording has its first byte and an open piece this record leaves within CTL_CHUNK_MAX, no
// control entry waits to be written (ctl_q[1]) and no command statistics are taken: the header, cur and used, and nothing else
static inline __attribute__((always_inline)) uint8_t *cmd_alloc(cmd_t *o, uint32_t size) {
    size = (size + 7) & ~7u;
    uint8_t *p = o->cur;
    if (__builtin_expect(rec_fast() && o->recording == 1 && p && size <= (size_t)(o->end - p) && p < o->end && o->chunk && o->own_back && !o->ctl_q[1] && g_cs.on == 0
                         && (uint64_t)(p + size - o->chunk) <= CTL_CHUNK_MAX, 1)) {
        o->cur = p + size; o->used += size; op_hdr h = {0, size}; memcpy(p, &h, sizeof h);
        return p;
    }
    return cmd_alloc_full(o, size);
}
static __attribute__((noinline)) uint8_t *cmd_alloc_full(cmd_t *o, uint32_t size) {
    for (int tries = 0; !o->cur || o->cur > o->end || (size_t)(o->end - o->cur) < size; tries++) {
        // The record goes here in the game's count, though it does not fit: a lent segment hanging off this position belongs to a dead list (see hostseg_take)
        if (o->recording && o->cur && o->cur < o->end) { cmd_own_at(o, o->cur); hostseg_written(o, o->cur, 1); }
        // The game's callback cannot supply enough (newer-SDK games hand out small chunks sized for real-device commands, or disable the callback and manage memory themselves): continue recording in a host segment instead of aborting
        if (!o->cb || tries == 2) {
            static int once; if (!once++) LOG("[nvn] command memory: the game's callback did not add enough (cb=%p, need %u bytes), using a host-lent segment", (void *)o->cb, size);
            size_t sz = hostseg_size(o, 0, size); cmd_new_segment(o, hostseg_take(o, sz, NULL, 0), sz); break;
        }
        if (cs_on()) { pthread_mutex_lock(&g_cs_mu); g_cs.cbs++; pthread_mutex_unlock(&g_cs_mu); }
        { static int cblog = -1; if (cblog < 0) cblog = getenv("DM_NVN_CBLOG") != NULL; static uint64_t ncb;
          if (cblog && (++ncb <= 40 || ncb % 1000 == 0)) LOG("[nvn] command memory callback #%llu cmd=%p need %u (used in this segment %ld)", (unsigned long long)ncb, (void *)o, size, o->cur && o->end ? (long)(o->cur - (o->end - 1)) : -1L); }
        o->cb((NVNcommandBuffer *)o, NVN_COMMAND_BUFFER_MEMORY_EVENT_OUT_OF_COMMAND_MEMORY, size, o->cb_data);
    }
    if (cs_on()) { pthread_mutex_lock(&g_cs_mu); g_cs.bytes += size; g_cs.recs++; pthread_mutex_unlock(&g_cs_mu); }
    uint8_t *p = o->cur; o->cur += size; o->used += size; put_hdr(p, 0, size);
    if (o->recording == 2) { o->begin = p; o->recording = 1; }
    if (o->recording) cmd_own_at(o, p);
    if (o->recording) {
        if (o->chunk && (uint64_t)(o->cur - o->chunk) > CTL_CHUNK_MAX) { if (p > o->chunk) { hostseg_written(o, o->chunk, (uint64_t)(p - o->chunk)); ctl_push(o, ctl_e(CTL_CHUNK, o->chunk, (uint64_t)(p - o->chunk))); } o->chunk = NULL; }
        if (size > CTL_CHUNK_MAX) { hostseg_written(o, p, size); ctl_push(o, ctl_e(CTL_CHUNK, p, CTL_ONE)); }   // a record longer than a piece can say gets an entry of its own
        else if (!o->chunk) o->chunk = p;
        ctl_flush(o);
    }
    return p;
}
// A recording starts with its first command, as in NVN: no BEGIN record, and an empty recording takes no command memory, only its control entry. Games size command memory by
// GetCommandMemoryUsed (nvn_obj.h draw_rec): Breath of the Wild sums one scratch recording per mesh and per shape and render pass into each model's prerecorded commands, and with an
// 8-byte BEGIN on each of several hundred recordings a model came out a 4 KB page over its resource size table entry
NVN(nvnCommandBufferBeginRecording, void, NVNcommandBuffer *c) {
    cmd_t *o = CB(c);
    if (o->recording) LOG("[RED] BeginRecording re-entered");
    o->recording = 2;   // 2: recording, no command yet (cmd_alloc sets begin)
    o->rec_id = atomic_fetch_add_explicit(&g_rec_serial, 1, memory_order_relaxed) + 1;
    o->chunk = NULL; o->ctl_list = NULL; o->ctl_q[0] = o->ctl_q[1] = 0; o->own_back = 0;
}
// The recording's last entry carries CTL_LAST; an empty recording's list is one empty piece. The handle is the list's first entry
NVN(nvnCommandBufferEndRecording, NVNcommandHandle, NVNcommandBuffer *c) {
    cmd_t *o = CB(c);
    ctl_chunk_close(o);
    if (!o->ctl_q[0]) o->ctl_q[0] = ctl_e(CTL_CHUNK, NULL, 0);
    ctl_flush(o); ctl_put(o, o->ctl_q[0] | CTL_LAST); o->ctl_q[0] = 0;
    uint8_t *h = o->ctl_list; o->ctl_list = NULL; o->recording = 0;
    return (NVNcommandHandle)h;
}
NVN(nvnCommandBufferIsRecording, NVNboolean, const NVNcommandBuffer *c) { return ((const cmd_t *)c)->recording != 0; }
// The pieces of a recording's control list in order (CTL_CHUNK entries, following links); NULL past the last. A handle that is not a list gives a red line and no pieces
typedef struct { const uint8_t *e; int done; } ctl_iter;
static int ctl_next(ctl_iter *it, uint64_t *out) {
    for (int links = 0; !it->done && links < 1024; links++) {
        if (!it->e) { it->done = 1; return 0; }
        uint64_t v; memcpy(&v, it->e, 8);
        unsigned k = ctl_kind(v);
        if (__builtin_expect(k == CTL_CHUNK || k == CTL_SYNC, 1)) {
            if (__builtin_expect((k == CTL_SYNC || ctl_len(v)) && !ctl_addr(v), 0)) { LOG("[RED] NVN command list: chunk with null address at %p", (const void *)it->e); it->done = 1; return 0; }
            it->e += 8; it->done = !!(v & CTL_LAST); *out = v & ~CTL_LAST; return 1;
        }
        if (k == CTL_LINK) {
            const uint8_t *nxt = ctl_addr(v);
            if (!nxt || ((uintptr_t)nxt & 7)) { LOG("[RED] NVN command list: invalid link target %p at %p", (const void *)nxt, (const void *)it->e); it->done = 1; return 0; }
            it->e = nxt; continue;
        }
        LOG("[RED] NVN command list: control entry %#llx at %p is no piece", (unsigned long long)v, (const void *)it->e); it->done = 1; return 0;
    }
    if (!it->done) { LOG("[RED] NVN command list: more than 1024 links in a row at %p", (const void *)it->e); it->done = 1; }
    return 0;
}
static int ctl_handle_ok(NVNcommandHandle h) {
    if (h && !(h & 7) && !(h >> 47)) return 1;
    LOG("[RED] CallCommands / CopyCommands: handle %#llx is no command list", (unsigned long long)h); return 0;
}
// The record at p in a piece [ctl_addr(v), pe) of list, into h; 0 at the piece's end, or when the record there does not fit in what is left of the piece. A piece's bytes are
// what its command memory holds when they are read, as the GPU runs a command set's bytes at submit: a game may record over a called recording before the list that called it is
// submitted, and then the piece holds the head of other records. Advance Wars 1+2's Unity rendering plugin (main+0x1545800) rotates three command buffers, each re-adding its own
// block from the start for every render event after a SyncWait on the fence it recorded there last; with four events in a frame the wait is on a fence in the frame's list, not
// submitted yet, so it returns (on the console too: Unity does not submit between events, and a wait that held would stop the game) and the block's 16-byte fence-only recording
// became the head of a 504-byte SET_RT. The records that fit run and the piece ends at the first that does not, where the GPU would run part of it (docs/reference/nvn-objects.md,
// "A called recording recorded over before its caller is submitted")
static __attribute__((noinline, cold)) void nvn_piece_record_bad(const void *list, uint64_t v, const uint8_t *p, const uint8_t *pe, const op_hdr *h) {
    static _Atomic uint64_t n; uint64_t k = atomic_fetch_add(&n, 1) + 1;
    if (k <= 8 || k % 1000 == 0)
        LOG("[RED] NVN command list %p: record {op %u, size %u} at %p, %zu bytes into its piece of %zu at %p, does not fit: the piece was recorded over after it was called; the rest of the piece is skipped (%llu so far)",
            list, h->op, h->size, (const void *)p, (size_t)(p - ctl_addr(v)), (size_t)(pe - ctl_addr(v)), (const void *)ctl_addr(v), (unsigned long long)k);
}
static inline __attribute__((always_inline)) int nvn_piece_record(const void *list, uint64_t v, const uint8_t *p, const uint8_t *pe, op_hdr *h) {
    if (__builtin_expect(p >= pe, 0)) return 0;
    memcpy(h, p, sizeof *h);
    if (__builtin_expect(h->size >= 8 && !(h->size & 7) && h->size <= (size_t)(pe - p), 1)) return 1;
    nvn_piece_record_bad(list, v, p, pe, h);
    return 0;
}
// In real NVN (verified in SDK 1.6.0 subsdk1: 0x7c3ec / 0x7c668), FenceSync and WaitSync write control-memory tokens (opcodes 5 / 6), never command memory.
// Recording them as CTL_SYNC entries keeps command memory untouched, so a game that fences its command buffer inside its OUT_OF_COMMAND_MEMORY callback before adding memory
// (Cars 3: Driven to Win, main+0x556e8) does not re-enter the callback in infinite recursion.
static void cmd_emit_sync(cmd_t *o, uint32_t op, const NVNsync *s) {
    uintptr_t a = (uintptr_t)s;
    if (o->recording && a && !(a & 7) && !(a >> 47)) {
        ctl_chunk_close(o);
        ctl_push(o, ctl_e(CTL_SYNC, s, op == OP_WAIT_SYNC ? CTL_SYNC_WAIT : CTL_SYNC_FENCE));
        ctl_flush(o);
        return;
    }
    uint8_t *p = cmd_alloc(o, 16); put_hdr(p, op, 16); memcpy(p + 8, &s, 8);
}
// CallCommands: the called recording's pieces join the caller's list (its records run in place at submit: what its command memory holds then, nvn_piece_record; its control
// memory may be given out again at once). It takes no command memory
NVN(nvnCommandBufferCallCommands, void, NVNcommandBuffer *c, int n, const NVNcommandHandle *h) {
    cmd_t *o = CB(c);
    if (!o->recording) { LOG("[RED] CallCommands outside a recording"); return; }
    if (n <= 0 || !h) return;
    for (int i = 0; i < n; i++) {
        if (!ctl_handle_ok(h[i])) continue;
        ctl_chunk_close(o);
        ctl_iter it = { (const uint8_t *)(uintptr_t)h[i], 0 }; uint64_t v;
        while (ctl_next(&it, &v)) if (ctl_kind(v) == CTL_SYNC || ctl_len(v)) ctl_push(o, v);
    }
    ctl_flush(o);
}
// CopyCommands: the called recording's records are copied into the caller's command memory, as the driver copies the GPU commands; the source may be recorded over at once
NVN(nvnCommandBufferCopyCommands, void, NVNcommandBuffer *c, int n, const NVNcommandHandle *h) {
    cmd_t *o = CB(c);
    if (!o->recording) { LOG("[RED] CopyCommands outside a recording"); return; }
    if (n <= 0 || !h) return;
    for (int i = 0; i < n; i++) {
        if (!ctl_handle_ok(h[i])) continue;
        ctl_iter it = { (const uint8_t *)(uintptr_t)h[i], 0 }; uint64_t v; op_hdr r;
        while (ctl_next(&it, &v)) {
            if (ctl_kind(v) == CTL_SYNC) { cmd_emit_sync(o, ctl_len(v) == CTL_SYNC_WAIT ? OP_WAIT_SYNC : OP_FENCE_SYNC, (const NVNsync *)ctl_addr(v)); continue; }
            for (const uint8_t *p = ctl_addr(v), *pe = p + ctl_chunk_bytes(v); nvn_piece_record((const void *)(uintptr_t)h[i], v, p, pe, &r); p += r.size) {
                uint8_t *d = cmd_alloc(o, r.size); memcpy(d, p, r.size); cs_op(r.op, r.size);
                if (r.op == OP_COPY_B2T && r.size >= sizeof r + COPY_STRIDES_OFF) {   // a staged upload's texture snapshot is its own copy's
                    p_copy_b2t *copy = (p_copy_b2t *)(d + sizeof r);
                    if (copy->flags & DM_COPY_SNAPSHOT) copy->tex = (const tex_t *)((const uint8_t *)copy + SNAP_OFF(p_copy_b2t));
                }
            }
        }
    }
}
static size_t rec_expand(const uint8_t *rec_, uint8_t *out);
// Its records in order, ending in OP_END
uint8_t *nvn_rec_linear(uint64_t handle, size_t *len) {
    size_t n = 0, cap = 4096; uint8_t *buf = malloc(cap);
    if (!buf) die("NVN command list: out of memory for a linear copy");
    if (!ctl_handle_ok(handle)) { put_hdr(buf, OP_END, 8); if (len) *len = 8; return buf; }
    ctl_iter it = { (const uint8_t *)(uintptr_t)handle, 0 }; uint64_t v;
    while (ctl_next(&it, &v)) {
        if (ctl_kind(v) == CTL_SYNC) {
            if (n + 24 > cap) { uint8_t *nb = realloc(buf, cap = (n + 24) * 2); if (!nb) die("NVN command list: out of memory for a linear copy"); buf = nb; }
            const void *s = ctl_addr(v);
            put_hdr(buf + n, ctl_len(v) == CTL_SYNC_WAIT ? OP_WAIT_SYNC : OP_FENCE_SYNC, 16);
            memcpy(buf + n + 8, &s, 8); n += 16;
            continue;
        }
        size_t k = ctl_chunk_bytes(v), want = n + k + 8;
        if (want > cap) { uint8_t *nb = realloc(buf, cap = want * 2); if (!nb) die("NVN command list: out of memory for a linear copy"); buf = nb; }
        if (!k) continue;
        op_hdr h;
        for (const uint8_t *p = ctl_addr(v), *pe = p + k; nvn_piece_record((const void *)(uintptr_t)handle, v, p, pe, &h); ) {   // compact records expanded, as the queue's flatten does
            uint8_t x[REC_EXPAND_MAX] __attribute__((aligned(8))); const uint8_t *src = p; size_t m = h.size;
            if (rec_compact(h.op)) { m = rec_expand(p, x); src = x; }
            if (n + m + 8 > cap) { uint8_t *nb = realloc(buf, cap = (n + m + 8) * 2); if (!nb) die("NVN command list: out of memory for a linear copy"); buf = nb; }
            memcpy(buf + n, src, m); n += m; p += h.size;
        }
    }
    put_hdr(buf + n, OP_END, 8); n += 8;
    if (len) *len = n;
    return buf;
}
NVN(nvnCommandBufferWaitEvent, void, NVNcommandBuffer *c, const NVNevent *e, NVNeventWaitMode mode, uint32_t value) {
    uint8_t *p=cmd_alloc(CB(c),24); put_hdr(p,OP_WAIT_EVENT,24); volatile uint32_t *word=((const ev_t *)e)->val; uint32_t m=mode;
    memcpy(p+8,&word,8); memcpy(p+16,&m,4); memcpy(p+20,&value,4);
}
NVN(nvnCommandBufferWaitSync, void, NVNcommandBuffer *c, const NVNsync *s) {
    cmd_emit_sync(CB(c), OP_WAIT_SYNC, s);
}
NVN(nvnCommandBufferSignalEvent, void, NVNcommandBuffer *c, const NVNevent *e, NVNeventSignalMode m, NVNeventSignalLocation loc, int flags, uint32_t v) {
    (void)loc; (void)flags;
    uint8_t *p = cmd_alloc(CB(c), 24); put_hdr(p, OP_SIGNAL_EVENT, 24);
    const ev_t *ev = (const ev_t *)e; volatile uint32_t *val = ev->val; uint32_t mm = m;
    memcpy(p + 8, &val, 8); memcpy(p + 16, &mm, 4); memcpy(p + 20, &v, 4);
}
// A fence recorded in a command buffer: mark the sync recorded (so SyncWait before submit returns FAILED rather than ALREADY_SIGNALED); submission replaces it with a logical receipt (OP_FENCE_SYNC)
// Unreal Engine's NVN RHI fences its command buffers this way (Octopath Traveler 0); Pokémon Legends: Z-A fences once a frame this way and waits on it; CryEngine's SBufferPool polls it before submit
NVN(nvnCommandBufferFenceSync, void, NVNcommandBuffer *c, NVNsync *s, NVNsyncCondition cond, int flags) {
    (void)cond; (void)flags;
    nvn_sync_record((sync_t *)s);
    cmd_emit_sync(CB(c), OP_FENCE_SYNC, s);
}
NVN(nvnCommandBufferResetCounter, void, NVNcommandBuffer *c, NVNcounterType t) {
    uint8_t *p = cmd_alloc(CB(c), 16); put_hdr(p, OP_RESET_COUNTER, 16); uint64_t tt = t; memcpy(p + 8, &tt, 8);
}
NVN(nvnCommandBufferReportCounter, void, NVNcommandBuffer *c, NVNcounterType t, NVNbufferAddress a) {
    uint8_t *p = cmd_alloc(CB(c), 24); put_hdr(p, OP_REPORT_COUNTER, 24); uint64_t tt = t; memcpy(p + 8, &tt, 8); memcpy(p + 16, &a, 8);
}
NVN(nvnCommandBufferCopyBufferToBuffer, void, NVNcommandBuffer *c, NVNbufferAddress src, NVNbufferAddress dst, size_t n, int flags) {
    (void)flags;
    uint8_t *p = cmd_alloc(CB(c), 32); put_hdr(p, OP_COPY_B2B, 32); uint64_t nn = n;
    memcpy(p + 8, &src, 8); memcpy(p + 16, &dst, 8); memcpy(p + 24, &nn, 8);
}
// uniform update: the data is copied into command memory at record time (NVN semantics: the caller may modify the original data after recording) and written into the buffer at submit.
// Split an overflowing update so no single cmd_alloc exceeds NVN_DEVICE_INFO_COMMAND_BUFFER_MIN_COMMAND_SIZE (512 B): real NVN splits inline pushbuffer data, and games whose
// OUT_OF_COMMAND_MEMORY callback wraps only when remaining < minCommandSize (Cars 3: Driven to Win, main+0x55764) re-grant a 512..1879 B tail instead of wrapping if asked for more.
NVN(nvnCommandBufferUpdateUniformBuffer, void, NVNcommandBuffer *c, NVNbufferAddress buf, size_t bufsz, ptrdiff_t off, size_t n, const void *data) {
    (void)bufsz;
    if (!n) return;
    if (!data || n > UINT32_MAX - 32 || n > HOSTSEG_CAP - 32) {
        LOG("[RED] UpdateUniformBuffer invalid length %zu or null data", n);
        return;
    }
    cmd_t *o = CB(c);
    const uint8_t *src = (const uint8_t *)data;
    uint64_t dst = buf + (uint64_t)off;
    do {
        size_t chunk = n;
        size_t avail = o->cur && o->end > o->cur ? (size_t)(o->end - o->cur) : 0;
        if (o->cb && chunk > 480 && (24 + ((chunk + 7) & ~(size_t)7)) > avail)
            chunk = avail >= 512 ? ((avail - 24) & ~(size_t)7) : 480;
        uint32_t sz = (uint32_t)((24 + chunk + 7) & ~(size_t)7);
        uint8_t *p = cmd_alloc(o, sz); put_hdr(p, OP_UPDATE_UB, sz);
        uint64_t nn = chunk;
        memcpy(p + 8, &dst, 8); memcpy(p + 16, &nn, 8);
        if (chunk) memcpy(p + 24, src, chunk);
        dst += chunk; src += chunk; n -= chunk;
    } while (n);
}

// ---------- Render commands: parameters are recorded into command memory in the payload format of nvn_obj.h; for replay see nvn_mtl.m ----------
static void *rec(NVNcommandBuffer *c, uint32_t op, size_t payload) {
    uint32_t sz = (uint32_t)((8 + payload + 7) & ~(size_t)7);
    uint8_t *p = cmd_alloc(CB(c), sz); put_hdr(p, op, sz);
    memset(p + 8, 0, sz - 8);
    return p + 8;
}
#define REC(c, OP, T) ((T *)rec((c), (OP), sizeof(T)))
// Binding records with arrays are allocated by the actual count: prefix fields + n elements (the replay side reads only the first n). Previously they were recorded at fixed length for the maximum count (bind vertex buffers 272 bytes, bind textures / samplers 280 bytes,
// while there are usually only 1–2 in practice), and the empty tail took 40–50% of the command bytes per frame; the advanced stats page of the level 88 sorceress recorded 12.5 MB per frame, using up the game's own command memory pool (about 105 segments x 128 KB per frame)
#define RECN(c, OP, T, ARR, N) ((T *)rec((c), (OP), offsetof(T, ARR) + sizeof(((T *)0)->ARR[0]) * (size_t)(N)))
// Compact records (nvn_obj.h OPC_*): what a game records per mesh and per pass, in no more bytes than the driver's command where the 8-byte header allows. Measured against the NVN2
// driver of Ocarina of Time's sdk, run in an emulator on a command buffer of its own layout (bytes of command memory, driver / canonical host record → compact):
//   DrawArrays 16 / 32 → 16, DrawElements 24 / 40 → 24, DrawElementsBaseVertex 48-72 / 40 → 24, DrawArraysInstanced 24 / 32 → 24, DrawElementsInstanced 48 / 40 → 32,
//   DrawElementsIndirect 36 / 64 → 24, SetViewports (one) 36 / 400 → 24, SetStencilRef 8 / 32 → 8, BindImage 20 / 40 → 16, BindTextures (two) 28 / 48 → 16,
//   BindStorageBuffer 20 / 32 → 24, BindUniformBuffers (two) 24 / 48 → 32, BindVertexBuffers (two) 40 / 48 → 32, BindVertexAttribState (four) 24 / 32 → 24,
//   BindVertexStreamState (two) 24 / 32 → 24.
// Not compact, as their canonical record is at the header's floor or must keep its layout: BindTexture (24, its handle 16 bytes in for engines that patch it, see there; driver 16),
// BindUniformBuffer (24; 20), BindDepthStencilState (16 + 8; 8), BindColorState (16; 12), SetScissor (24; 12), SetPrimitiveRestart (16; 12), SetBlendColor (24; 20).
// Tests set g_rec_compact to 0 to record the canonical forms and compare them with the expanded compact ones
static int g_rec_compact = 1;
static uint8_t *crec(NVNcommandBuffer *c, uint32_t opc, uint32_t args, size_t payload) {   // every caller writes the whole payload (DM_NVN_REC_FAST: only the padding after it is zeroed)
    uint32_t sz = (uint32_t)((8 + payload + 7) & ~(size_t)7);
    uint8_t *p = cmd_alloc(CB(c), sz); put_hdr(p, opc | args << 8, sz);
    if (rec_fast()) { size_t pad = (size_t)sz - 8 - payload; if (pad) memset(p + 8 + payload, 0, pad); } else memset(p + 8, 0, sz - 8);
    return p + 8;
}
static void put32(uint8_t **q, uint32_t v) { memcpy(*q, &v, 4); *q += 4; }
static void put64(uint8_t **q, uint64_t v) { memcpy(*q, &v, 8); *q += 8; }
// NVN polygons (NVN_DRAW_PRIMITIVE_POLYGON = 9; Metal has none) are recorded as triangle fans (6): a convex polygon v0..vn-1 is the fan (v0, vi, vi+1), the same coverage, as GL
// defines it. From there the fan paths (expansion, indirect conversion, primitive restart) take them; they used to be skipped whole at replay ("primitive type 9 not implemented").
// Quad strips (8) are kept as primitive 8 so nvn_mtl.m expands consecutive vertex pairs with NVN's A-D diagonal and first-vertex flat-shading winding.
static int32_t prim_in(int32_t prim) { return prim == NVN_DRAW_PRIMITIVE_POLYGON ? NVN_DRAW_PRIMITIVE_TRIANGLE_FAN : prim; }
// Draws carry the indirect / multi-draw fields (ind onwards) only when they use them: a plain indexed draw record is 0x28 bytes instead of 0x40 (nvn_obj.h draw_rec)
static void rec_draw(NVNcommandBuffer *c, p_draw d) {
    d.prim = prim_in(d.prim);
    if (g_rec_compact && !d.mdi_cnt && (uint32_t)d.prim < 0x100) {
        uint8_t *q;
        if (d.ind) { q = crec(c, OPC_DRAW_IND, (uint32_t)d.prim, 8); put64(&q, d.ind); return; }
        if (d.instances == 1 && !d.base_instance) { q = crec(c, OPC_DRAW, (uint32_t)d.prim, 8); put32(&q, (uint32_t)d.first); put32(&q, (uint32_t)d.count); return; }
        q = crec(c, OPC_DRAW_INST, (uint32_t)d.prim, 16); put32(&q, (uint32_t)d.first); put32(&q, (uint32_t)d.count); put32(&q, (uint32_t)d.base_instance); put32(&q, (uint32_t)d.instances); return;
    }
    size_t n = d.ind || d.mdi_cnt ? sizeof d : offsetof(p_draw, ind); memcpy(rec(c, OP_DRAW, n), &d, n);
}
static void rec_draw_idx(NVNcommandBuffer *c, p_draw_idx d) {
    if (d.prim == NVN_DRAW_PRIMITIVE_QUAD_STRIP && !d.ind) d.count &= ~1;   // a quad strip's odd last vertex draws nothing (GL); as a triangle strip it would add a triangle
    d.prim = prim_in(d.prim);
    if (g_rec_compact && !d.mdi_cnt && (uint32_t)d.prim < 0x100 && (uint32_t)d.itype < 0x100) {
        uint32_t a = (uint32_t)d.prim | (uint32_t)d.itype << 8; uint8_t *q;
        if (d.ind) { if (d.count || d.base_vertex || d.base_instance || d.instances != 1) goto full; q = crec(c, OPC_DRAW_IDX_IND, a, 16); put64(&q, d.ibuf); put64(&q, d.ind); return; }
        if (d.instances == 1 && !d.base_instance) { q = crec(c, OPC_DRAW_IDX, a, 16); put32(&q, (uint32_t)d.count); put32(&q, (uint32_t)d.base_vertex); put64(&q, d.ibuf); return; }
        q = crec(c, OPC_DRAW_IDX_INST, a, 24); put32(&q, (uint32_t)d.count); put32(&q, (uint32_t)d.base_vertex); put32(&q, (uint32_t)d.base_instance); put32(&q, (uint32_t)d.instances); put64(&q, d.ibuf); return;
    }
full:;
    size_t n = d.ind || d.mdi_cnt ? sizeof d : offsetof(p_draw_idx, ind); memcpy(rec(c, OP_DRAW_IDX, n), &d, n);
}
// A compact record's canonical records, written to out (at least REC_EXPAND_MAX bytes); returns their bytes
static inline uint8_t *xrec(uint8_t *out, size_t *n, uint32_t op, size_t payload) {
    uint32_t sz = (uint32_t)((8 + payload + 7) & ~(size_t)7); uint8_t *p = out + *n;
    if (__builtin_expect(*n + sz > REC_EXPAND_MAX, 0)) die("NVN compact record: its expansion exceeds REC_EXPAND_MAX");
    op_hdr h = {op, sz}; memcpy(p, &h, 8); memset(p + 8, 0, sz - 8); *n += sz; return p + 8;
}
// Zeroes only the 8-byte alignment tail (0..7 bytes) when the caller writes every byte of payload
static inline uint8_t *xrec_raw(uint8_t *out, size_t *n, uint32_t op, size_t payload) {
    uint32_t sz = (uint32_t)((8 + payload + 7) & ~(size_t)7); uint8_t *p = out + *n;
    if (__builtin_expect(*n + sz > REC_EXPAND_MAX, 0)) die("NVN compact record: its expansion exceeds REC_EXPAND_MAX");
    op_hdr h = {op, sz}; memcpy(p, &h, 8);
    size_t pad = (size_t)sz - 8 - payload;
    if (pad) memset(p + 8 + payload, 0, pad);
    *n += sz; return p + 8;
}
static inline uint32_t get32(const uint8_t **q) { uint32_t v; memcpy(&v, *q, 4); *q += 4; return v; }
static inline uint64_t get64(const uint8_t **q) { uint64_t v; memcpy(&v, *q, 8); *q += 8; return v; }
static size_t rec_expand(const uint8_t *rec_, uint8_t *out) {
    op_hdr h; memcpy(&h, rec_, 8); uint32_t a = h.op >> 8; const uint8_t *q = rec_ + 8; size_t n = 0;
    size_t avail = h.size >= 8 ? (size_t)h.size - 8 : 0;
    switch (h.op & 0xff) {
    case OPC_DRAW: {
        if (avail < 8) return 0;
        _Static_assert(offsetof(p_draw, ind) == 24 && offsetof(p_draw, base_instance) == 16, "OP_DRAW direct layout");
        const op_hdr dh = {OP_DRAW, (uint32_t)(8 + offsetof(p_draw, ind))};
        memcpy(out, &dh, 8);
        p_draw *d = (p_draw *)(out + 8);
        d->prim = (int32_t)(a & 0xff);
        d->first = (int32_t)get32(&q);
        d->count = (int32_t)get32(&q);
        d->instances = 1;
        d->base_instance = 0;
        memset(out + 8 + offsetof(p_draw, base_instance) + 4, 0, offsetof(p_draw, ind) - (offsetof(p_draw, base_instance) + 4));
        return 8 + offsetof(p_draw, ind); }
    case OPC_DRAW_INST: case OPC_DRAW_IND: {
        size_t need = (h.op & 0xff) == OPC_DRAW_INST ? 16 : 8;
        if (avail < need) return 0;
        p_draw d = { .prim = (int32_t)(a & 0xff), .instances = 1 };
        if ((h.op & 0xff) == OPC_DRAW_IND) d.ind = get64(&q);
        else { d.first = (int32_t)get32(&q); d.count = (int32_t)get32(&q); d.base_instance = (int32_t)get32(&q); d.instances = (int32_t)get32(&q); }
        size_t k = d.ind ? sizeof d : offsetof(p_draw, ind); memcpy(xrec_raw(out, &n, OP_DRAW, k), &d, k); break; }
    case OPC_DRAW_IDX: {
        if (avail < 16) return 0;
        const op_hdr dh = {OP_DRAW_IDX, (uint32_t)(8 + offsetof(p_draw_idx, ind))};
        memcpy(out, &dh, 8);
        p_draw_idx *d = (p_draw_idx *)(out + 8);
        d->prim = (int32_t)(a & 0xff); d->itype = (int32_t)(a >> 8 & 0xff);
        d->count = (int32_t)get32(&q); d->base_vertex = (int32_t)get32(&q);
        d->base_instance = 0; d->instances = 1; d->ibuf = get64(&q);
        return 8 + offsetof(p_draw_idx, ind); }
    case OPC_DRAW_IDX_INST: {
        if (avail < 24) return 0;
        const op_hdr dh = {OP_DRAW_IDX, (uint32_t)(8 + offsetof(p_draw_idx, ind))};
        memcpy(out, &dh, 8);
        p_draw_idx *d = (p_draw_idx *)(out + 8);
        d->prim = (int32_t)(a & 0xff); d->itype = (int32_t)(a >> 8 & 0xff);
        d->count = (int32_t)get32(&q); d->base_vertex = (int32_t)get32(&q);
        d->base_instance = (int32_t)get32(&q); d->instances = (int32_t)get32(&q);
        d->ibuf = get64(&q);
        return 8 + offsetof(p_draw_idx, ind); }
    case OPC_DRAW_IDX_IND: {
        if (avail < 16) return 0;
        p_draw_idx d = { .prim = (int32_t)(a & 0xff), .itype = (int32_t)(a >> 8 & 0xff), .instances = 1 };
        d.ibuf = get64(&q); d.ind = get64(&q);
        size_t k = d.ind ? sizeof d : offsetof(p_draw_idx, ind); memcpy(xrec_raw(out, &n, OP_DRAW_IDX, k), &d, k); break; }
    case OPC_VIEWPORTS: {
        int cnt = (int)(a >> 8 & 0xff);
        if (cnt > 16 || (size_t)cnt * 16 > avail) return 0;
        p_viewports *r = (p_viewports *)xrec(out, &n, OP_VIEWPORTS, sizeof *r); r->first = (int32_t)(a & 0xff); r->n = cnt; r->origin = (uint8_t)(a >> 16 & 3);
        for (int i = 0; i < r->n; i++) { memcpy(r->v[i], q, 16); q += 16; }
        break; }
    case OPC_STENCIL: {
        p_stencil s = { .face = (int32_t)(a & 3), .which = (int32_t)(a >> 2 & 3) }; int32_t v = (int32_t)(a >> 4);
        if (s.which == 0) s.value_mask = v; else if (s.which == 1) s.mask = v; else s.ref = v;
        memcpy(xrec_raw(out, &n, OP_STENCIL, sizeof s), &s, sizeof s); break; }
    case OPC_HANDLES: {
        int cnt = (int)(a >> 17 & 0x3f);
        if (cnt > 32 || (size_t)cnt * 4 > avail) return 0;
        p_bind_handles *r = (p_bind_handles *)xrec_raw(out, &n, a & 0x3f, offsetof(p_bind_handles, h) + 8 * (size_t)cnt);
        r->stage = (int32_t)(a >> 6 & 7); r->first = (int32_t)(a >> 9 & 0xff); r->n = cnt; r->defer = 0; r->src = 0;
        int i = 0;
#if defined(__aarch64__)
        for (; i + 4 <= cnt; i += 4, q += 16) {
            uint32x4_t v = vld1q_u32((const uint32_t *)q);
            vst1q_u64(&r->h[i], vmovl_u32(vget_low_u32(v)));
            vst1q_u64(&r->h[i + 2], vmovl_high_u32(v));
        }
#endif
        for (; i < cnt; i++) r->h[i] = get32(&q);
        break; }
    case OPC_BUFS: {
        uint32_t op = a & 0x3f, st = a >> 6 & 7, first = a >> 9 & 0xff, cnt = a >> 17 & 0x3f;
        if (cnt > 16 || (size_t)cnt * 12 > avail) return 0;
        uint8_t *dst = out;
        if (op == OP_BIND_UBO_SMALL) {
            const op_hdr uh = {OP_BIND_UBO_SMALL, (uint32_t)(8 + sizeof(p_bind_ubo_small))};
            for (uint32_t i = 0; i < cnt; i++, dst += 8 + sizeof(p_bind_ubo_small)) {
                uint64_t addr = get64(&q); uint32_t size = get32(&q);
                p_bind_ubo_small u = {(uint16_t)st, (uint16_t)(first + i), size, addr};
                memcpy(dst, &uh, 8); memcpy(dst + 8, &u, sizeof u);
            }
        } else {
            const op_hdr bh = {op, (uint32_t)(8 + sizeof(p_bind_buf))};
            for (uint32_t i = 0; i < cnt; i++, dst += 8 + sizeof(p_bind_buf)) {
                uint64_t addr = get64(&q); uint32_t size = get32(&q);
                p_bind_buf b = {(int32_t)st, (int32_t)(first + i), addr, size};
                memcpy(dst, &bh, 8); memcpy(dst + 8, &b, sizeof b);
            }
        }
        return (size_t)(dst - out); }
    case OPC_VBUFS: {
        int cnt = (int)(a >> 8 & 0xff);
        if (cnt > 16 || (size_t)cnt * 12 > avail) return 0;
        p_bind_vbuf *r = (p_bind_vbuf *)xrec_raw(out, &n, OP_BIND_VBUF, offsetof(p_bind_vbuf, r) + sizeof(NVNbufferRange) * (size_t)cnt); r->first = (int32_t)(a & 0xff); r->n = cnt;
        for (int i = 0; i < cnt; i++) { r->r[i].address = get64(&q); r->r[i].size = get32(&q); }
        break; }
    case OPC_VATTR: {
        int cnt = (int)(a & 0xff);
        if (cnt > 32 || (size_t)cnt * 4 > avail) return 0;
        p_bind_vattr *r = (p_bind_vattr *)xrec_raw(out, &n, OP_BIND_VATTR, offsetof(p_bind_vattr, st) + 4 * (size_t)cnt); r->first = 0; r->n = cnt; memcpy(r->st, q, 4 * (size_t)cnt);
        break; }
    case OPC_VSTREAM: {
        int cnt = (int)(a & 0xff);
        if (cnt > 16 || (size_t)cnt * 8 > avail) return 0;
        p_bind_vstream *r = (p_bind_vstream *)xrec_raw(out, &n, OP_BIND_VSTREAM, offsetof(p_bind_vstream, st) + 8 * (size_t)cnt); r->first = 0; r->n = cnt; memcpy(r->st, q, 8 * (size_t)cnt);
        break; }
    case OPC_UBO: {
        uint32_t st = a & 7, first = a >> 3 & 0xf, cnt = a >> 7 & 0x1f;
        if (cnt > 16 || (size_t)cnt * 8 > avail) return 0;
        _Static_assert(sizeof(p_bind_ubo_small) == 16 && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__, "OP_BIND_UBO_SMALL direct layout");
        const uint64_t uh64 = (uint64_t)OP_BIND_UBO_SMALL | ((uint64_t)(8 + sizeof(p_bind_ubo_small)) << 32);
        uint8_t *dst = out;
        for (uint32_t i = 0; i < cnt; i++, dst += 8 + sizeof(p_bind_ubo_small)) {
            uint64_t v = get64(&q);
            uint64_t meta = (uint64_t)(uint16_t)st | ((uint64_t)(uint16_t)(first + i) << 16) | ((v >> 40) << 32);
            uint64_t addr = (v & ((UINT64_C(1) << 40) - 1)) << 8;
            memcpy(dst, &uh64, 8);
            memcpy(dst + 8, &meta, 8);
            memcpy(dst + 16, &addr, 8);
        }
        return (size_t)(dst - out); }
    case OPC_STATE: {
        _Static_assert(offsetof(p_bind_state, bytes) == 4, "OP_BIND_STATE direct layout");
        const op_hdr sh = {OP_BIND_STATE, 16};
        memcpy(out, &sh, 8);
        int32_t kind = (int32_t)(a & 7);
        uint32_t v = a >> 3;
        memcpy(out + 8, &kind, 4);
        memcpy(out + 12, &v, 4);
        return 16; }
    case OPC_STATE8: {
        if (avail < 8) return 0;
        const op_hdr sh = {OP_BIND_STATE, 24};
        memcpy(out, &sh, 8);
        int32_t kind = (int32_t)(a & 7);
        uint32_t pad = 0;
        memcpy(out + 8, &kind, 4);
        memcpy(out + 12, q, 8);
        memcpy(out + 20, &pad, 4);
        return 24; }
    case OPC_BARRIER: { int32_t b = (int32_t)a; uint8_t *dst = xrec_raw(out, &n, OP_BARRIER, 4); memcpy(dst, &b, 4); break; }
    case OPC_PRIM_RESTART: *(p_prim_restart *)xrec_raw(out, &n, OP_PRIM_RESTART, sizeof(p_prim_restart)) = (p_prim_restart){a & 1, a & 2 ? UINT32_MAX : a >> 2}; break;
    case OPC_SCISSOR: { if (avail < 8) return 0; uint16_t v[4]; memcpy(v, q, 8); *(p_scissor *)xrec_raw(out, &n, OP_SCISSOR, sizeof(p_scissor)) = (p_scissor){v[0], v[1], v[2], v[3]}; break; }
    default: die("NVN command list: unknown compact record %#x", h.op);
    }
    return n;
}
static void copy_view(view_t *dst, uint8_t *has, const NVNtextureView *v) { *has = v != NULL; if (v) *dst = *(const view_t *)v; }
// Records with textures snapshot the texture objects (0x80 bytes each, after the record struct) and replay reads the snapshots: an NVN command no longer depends on the API object once recorded, and the game may finalize, free or reuse it before submitting.
// Unity (Engage) does so when it changes scenes; only the object pointer used to be recorded, and replay read other data (a texture 1869367126 high, a Metal assertion abort).
#define REC_SNAP(c, OP, T, K) ((T *)rec((c), (OP), SNAP_OFF(T) + (size_t)(K) * sizeof(tex_t)))
static const tex_t *tex_snap(void *rec_, size_t off, int k, const NVNtexture *t, uint64_t ra) {
    if (!t) return NULL;
    tex_t *s = (tex_t *)((uint8_t *)rec_ + off) + k;
    memcpy(s, t, sizeof *s);
    // The object is invalid at record time (Unity finalizes and re-initializes the same render target object between recording and submitting): keep the object pointer as before and read it at submit, when it is usually valid again; replay still checks the magic
    if (s->magic != MAGIC('T', 'E', 'X', 0)) {
        static int red;
        if (red++ < 4) {   // the first 4 log the call site and the start of the object, to tell what the game passed
            module_t *m = module_of((void *)ra); const uint64_t *q = (const uint64_t *)t;
            LOG("[RED] texture object invalid while recording (uninitialized or already finalized): %p index %d, call site %s+%#llx, object start %llx %llx %llx %llx %llx %llx; read again at submit", (const void *)t, k,
                m ? m->name : "?", m ? (unsigned long long)(ra - (uint64_t)m->base) : (unsigned long long)ra,
                (unsigned long long)q[0], (unsigned long long)q[1], (unsigned long long)q[2], (unsigned long long)q[3], (unsigned long long)q[4], (unsigned long long)q[5]);
        }
        return (const tex_t *)t;
    }
    return s;
}
// The guest call site of each render pass (DM_NVN_PASS_LR; docs/reference/rendering.md "Which game function sets each pass's targets"): SetRenderTargets records, in its record's
// padding (p_set_rt.site), the id of its call site: its return address in the game, as DispatchCompute records its own (the thunk is a tail jump, so the host function's return
// address is the call site), and the return address one guest frame up, the caller of the function that called it, for engines that bind every pass through one function
// (Ocarina of Time's main bind main+0x23dae0 has about 60 callers). The replay prints them on DM_NVN_PASSDUMP's P and E rows and DM_NVN_GPUPROF's render pass rows (nvn_mtl.m
// pass_site_text), as main+offset. The pairs are kept in a table (an id each, at most SITE_MAX; past it 0, logged once), so the record keeps its size and a capture its layout.
// On with DM_NVN_PASSDUMP or DM_NVN_GPUPROF set; DM_NVN_PASS_LR=1 turns it on alone, =0 off. Off, the record's site is 0 as before (rec() zeroes it)
_Static_assert(offsetof(p_set_rt, site) == 236 && sizeof(p_set_rt) == 240, "p_set_rt.site lies in the struct's padding");
enum { SITE_MAX = 8192, SITE_HASH = 16384 };
static struct { uint64_t lr, up; } g_site[SITE_MAX + 1];   // [id]: written once under g_site_mu before g_nsite counts it
static uint32_t g_site_hash[SITE_HASH];   // (lr, up) -> id, open addressing, under g_site_mu
static _Atomic uint32_t g_nsite; static os_unfair_lock g_site_mu = OS_UNFAIR_LOCK_INIT;
static _Atomic int g_pass_lr = -1;
int nvn_pass_site_alt_ok(void);
static int pass_lr_on(void) {
    int v = atomic_load_explicit(&g_pass_lr, memory_order_relaxed);
    if (v >= 0) return v;
    const char *e = getenv("DM_NVN_PASS_LR"), *ds = getenv("DM_NVN_DRAW_SKIP_LR"); int alt = nvn_pass_site_alt_ok(), dsk = ds && *ds && strcmp(ds, "0");   // DM_NVN_DRAW_SKIP_LR: a skipped draw's line names its pass's site (nvn_mtl.m ds_note)
    v = e && *e ? strcmp(e, "0") != 0 : getenv("DM_NVN_PASSDUMP") || getenv("DM_NVN_GPUPROF") || alt || dsk;
    int was = -1;
    if (atomic_compare_exchange_strong(&g_pass_lr, &was, v)) {
        if (v) LOG("[nvn] render passes tagged with their guest call site (%s): pass dump P / E rows and GPU profile pass rows name it", e && *e ? "DM_NVN_PASS_LR" : alt ? "for the profile's pass_alternate_sites" : getenv("DM_NVN_PASSDUMP") || getenv("DM_NVN_GPUPROF") ? "with DM_NVN_PASSDUMP or DM_NVN_GPUPROF" : "for DM_NVN_DRAW_SKIP_LR's skipped draws");
        else if (alt) LOG("[nvn] DM_NVN_PASS_LR=0: no render pass is tagged with its call site, so the profile's pass_alternate_sites name none"); }
    return atomic_load_explicit(&g_pass_lr, memory_order_relaxed);
}
// The id of call site (lr, up), made on first sight; 0 when the table is full
static uint32_t site_id(uint64_t lr, uint64_t up) {
    static __thread uint64_t t_lr, t_up; static __thread uint32_t t_id;   // a thread's last site: a pass's targets set again from the same place takes no lock
    if (t_id && lr == t_lr && up == t_up) return t_id;
    uint64_t h = (lr ^ (up * 0x9e3779b97f4a7c15ull)) * 0xff51afd7ed558ccdull; unsigned k = (unsigned)(h >> 50) & (SITE_HASH - 1);
    uint32_t id = 0;
    os_unfair_lock_lock(&g_site_mu);
    for (;; k = (k + 1) & (SITE_HASH - 1)) {
        uint32_t e = g_site_hash[k];
        if (!e) { uint32_t n = atomic_load_explicit(&g_nsite, memory_order_relaxed);
            if (n < SITE_MAX) { id = n + 1; g_site[id].lr = lr; g_site[id].up = up; g_site_hash[k] = id; atomic_store_explicit(&g_nsite, id, memory_order_release); }
            else { static int full; if (!full++) LOG("[nvn] the render pass call site table is full (%d sites): later sites are not named", SITE_MAX); }
            break; }
        if (g_site[e].lr == lr && g_site[e].up == up) { id = e; break; }
    }
    os_unfair_lock_unlock(&g_site_mu);
    if (id) { t_lr = lr; t_up = up; t_id = id; }
    return id;
}
// A site's return addresses (host addresses: module_of names them), 0 when id is none (a capture's records from another process name none)
int nvn_pass_site(uint32_t id, uint64_t *lr, uint64_t *up) {
    if (!id || id > atomic_load_explicit(&g_nsite, memory_order_acquire)) return 0;
    *lr = g_site[id].lr; *up = g_site[id].up; return 1;
}
// The profile's pass_alternate_sites (DM_NVN_PASS_ALT_LR; nvn_mtl.m pa_site_drop, rp_begin_ex_): passes whose site or caller is one of the profile's return addresses in main are drawn every
// other frame, on the main build the addresses were found in (another build names none: its code is elsewhere). nvn_pass_site_alt_ok: the profile has such entries for this build
#ifdef DM_GAME_DYNAMIC
static const uint32_t *g_pa_sites = NULL; static int g_pa_nsites = -1; static const char *g_pa_sites_build = NULL;   // t_pass_site sets its own
#else
static const uint32_t g_pa_sites_profile[] = DM_GAME_ALT_SITES;
static const uint32_t *g_pa_sites = g_pa_sites_profile; static int g_pa_nsites = DM_GAME_ALT_SITE_N; static const char *g_pa_sites_build = DM_GAME_ALT_SITE_BUILD;   // t_pass_site sets its own
#endif
static _Atomic int g_pa_sites_ok = -1;
int nvn_pass_site_alt_ok(void) {
    int r = atomic_load_explicit(&g_pa_sites_ok, memory_order_acquire);
    if (r >= 0) return r;
#ifdef DM_GAME_DYNAMIC
    static pthread_mutex_t pa_mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&pa_mu);
    r = atomic_load_explicit(&g_pa_sites_ok, memory_order_relaxed);
    if (r >= 0) { pthread_mutex_unlock(&pa_mu); return r; }
    const dm_runtime_profile_t *rp = dm_runtime_profile();
    if (!g_pa_sites) g_pa_sites = rp->alt_sites;
    if (g_pa_nsites < 0) g_pa_nsites = rp->alt_site_n;
    if (!g_pa_sites_build) g_pa_sites_build = rp->alt_site_build;
    r = g_pa_nsites && !strcmp(dm_main_build(), g_pa_sites_build);
    if (g_pa_nsites && !r) LOG("[nvn] pass_alternate_sites: main's build %s is not the build its %d sites were found in (%s): no pass is drawn every other frame by its call site", dm_main_build(), g_pa_nsites, g_pa_sites_build);
    atomic_store_explicit(&g_pa_sites_ok, r, memory_order_release);
    pthread_mutex_unlock(&pa_mu);
    return r;
#else
    r = g_pa_nsites && !strcmp(dm_main_build(), g_pa_sites_build);
    if (g_pa_nsites && !r) LOG("[nvn] pass_alternate_sites: main's build %s is not the build its %d sites were found in (%s): no pass is drawn every other frame by its call site", dm_main_build(), g_pa_nsites, g_pa_sites_build);
    atomic_store_explicit(&g_pa_sites_ok, r, memory_order_release); return r;
#endif
}
// Whether site id's return address or its caller's is one of them: asked by the replay thread alone, kept per id (0 not asked yet, 1 no, 2 yes)
static uint8_t g_site_alt[SITE_MAX + 1];
int nvn_pass_site_alt(uint32_t id) {
    if (!id || id > SITE_MAX || !nvn_pass_site_alt_ok()) return 0;
    if (g_site_alt[id]) return g_site_alt[id] == 2;
    uint64_t ra[2]; int hit = 0;
    if (nvn_pass_site(id, &ra[0], &ra[1]))
        for (int k = 0; k < 2 && !hit; k++) { module_t *m = ra[k] ? module_of((void *)(uintptr_t)ra[k]) : NULL;
            if (m && !strcmp(m->name, "main")) for (int i = 0; i < g_pa_nsites && !hit; i++) hit = ra[k] - (uint64_t)(uintptr_t)m->base == g_pa_sites[i]; }
    g_site_alt[id] = hit ? 2 : 1; return hit;
}
// As the pass dump's P and E rows and the GPU profile's pass rows print it (nvn_mtl.m): " site main+0x… from main+0x…", the caller only when known; "" for none
const char *nvn_pass_site_text(uint32_t id, char *b, size_t n) {
    uint64_t lr, up; if (!n) return b; b[0] = 0; if (!nvn_pass_site(id, &lr, &up)) return b;
    module_t *m = module_of((void *)(uintptr_t)lr), *mu = up ? module_of((void *)(uintptr_t)up) : NULL;
    int o = snprintf(b, n, " site %s+%#llx", m ? m->name : "?", m ? (unsigned long long)(lr - (uint64_t)(uintptr_t)m->base) : (unsigned long long)lr);
    if (mu && o > 0 && (size_t)o < n) snprintf(b + o, n - (size_t)o, " from %s+%#llx", mu->name, (unsigned long long)(up - (uint64_t)(uintptr_t)mu->base));
    return b;
}
// The return address one guest frame up from an NVN function entered through its tail-jumping thunk, given that function's own frame (__builtin_frame_address(0)): its saved frame
// pointer is the guest's x29, whose frame record holds the guest function's own return address. 0 when that does not look like a frame record of the guest stack just above
// (16-byte aligned, above this frame, within 64 KB) or the address is in no module. The low 47 bits: a return address the guest signed (pacibsp) carries its signature above them
static uint64_t guest_up_ra(const uint64_t *fp0) {
    uint64_t f1 = fp0[0];
    if ((f1 & 15) || f1 <= (uint64_t)(uintptr_t)fp0 || f1 - (uint64_t)(uintptr_t)fp0 > 65536) return 0;
    uint64_t ra = ((const uint64_t *)(uintptr_t)f1)[1] & 0x00007fffffffffffull;
    return module_of((void *)(uintptr_t)ra) ? ra : 0;
}
// The engine's bind wrappers a pass's site is named past (profile key pass_lr_skip; NX18-X2.0 s2-ghidra-2026-11-28.md, E7): main offset ranges of one main build. Some engines bind
// every pass through two or more layers, so the call site and the caller one frame up are the same few wrapper addresses for every pass (Pokémon Pokopia: every draw-time bind
// returns to main+0x1144c44 from main+0x17b6b74, two KTGL layers; Fortune's Weave binds through four virtual gxc wrappers, main+0x55d50..+0x55ec0; Fast Fusion through FrameBuffer
// wrappers main+0xf5500 / +0xf58c4 and gfx::SetRenderTargets main+0x109f80). With the key, a site whose return address lies in a range is named by the first return address up the
// guest's frame chain outside them (at most LR_WALK frames; saved x30 stripped of its pointer signature), and that one's caller: the same table and text as before, so the pass dump,
// the GPU profile, gpuprof.py --by site and pass_alternate_sites name the owner. Only on the main build the ranges were found in
enum { LR_WALK = 8 };
#ifdef DM_GAME_DYNAMIC
static const uint32_t *g_lr_skip = NULL; static int g_lr_nskip = -1; static const char *g_lr_skip_build = NULL;   // t_pass_site sets its own
#else
static const uint32_t g_lr_skip_profile[] = DM_GAME_LR_SKIP;
static const uint32_t *g_lr_skip = g_lr_skip_profile; static int g_lr_nskip = DM_GAME_LR_SKIP_N; static const char *g_lr_skip_build = DM_GAME_LR_SKIP_BUILD;   // t_pass_site sets its own
#endif
static _Atomic int g_lr_skip_ok = -1;
static int lr_skip_ok(void) {
    int r = atomic_load_explicit(&g_lr_skip_ok, memory_order_acquire);
    if (r >= 0) return r;
#ifdef DM_GAME_DYNAMIC
    static pthread_mutex_t lr_mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&lr_mu);
    r = atomic_load_explicit(&g_lr_skip_ok, memory_order_relaxed);
    if (r >= 0) { pthread_mutex_unlock(&lr_mu); return r; }
    const dm_runtime_profile_t *rp = dm_runtime_profile();
    if (!g_lr_skip) g_lr_skip = rp->lr_skip;
    if (g_lr_nskip < 0) g_lr_nskip = rp->lr_skip_n;
    if (!g_lr_skip_build) g_lr_skip_build = rp->lr_skip_build;
    r = g_lr_nskip && !strcmp(dm_main_build(), g_lr_skip_build);
    if (g_lr_nskip) { if (r) LOG("[nvn] pass_lr_skip: render pass sites named past %d bind wrapper ranges of main, up to %d frames up the guest's frame chain", g_lr_nskip, LR_WALK);
                      else LOG("[nvn] pass_lr_skip: main's build %s is not the build its %d ranges were found in (%s): sites are the SetRenderTargets call and its caller", dm_main_build(), g_lr_nskip, g_lr_skip_build); }
    atomic_store_explicit(&g_lr_skip_ok, r, memory_order_release);
    pthread_mutex_unlock(&lr_mu);
    return r;
#else
    r = g_lr_nskip && !strcmp(dm_main_build(), g_lr_skip_build);
    if (g_lr_nskip) { if (r) LOG("[nvn] pass_lr_skip: render pass sites named past %d bind wrapper ranges of main, up to %d frames up the guest's frame chain", g_lr_nskip, LR_WALK);
                      else LOG("[nvn] pass_lr_skip: main's build %s is not the build its %d ranges were found in (%s): sites are the SetRenderTargets call and its caller", dm_main_build(), g_lr_nskip, g_lr_skip_build); }
    atomic_store_explicit(&g_lr_skip_ok, r, memory_order_release); return r;
#endif
}
static int lr_skipped(uint64_t ra) {   // a return address inside one of the ranges, in main
    module_t *m = module_of((void *)(uintptr_t)ra); if (!m || strcmp(m->name, "main")) return 0;
    uint64_t o = ra - (uint64_t)(uintptr_t)m->base;
    for (int i = 0; i < g_lr_nskip; i++) if (o >= g_lr_skip[2 * i] && o < g_lr_skip[2 * i + 1]) return 1;
    return 0;
}
// A frame record of the guest stack can be read: inside a readable region of this thread's stack (one region query a thread, then a range check)
static __thread uint64_t t_stk_lo, t_stk_hi;
static int stk_readable(uint64_t f) {
    if (f >= t_stk_lo && f + 16 <= t_stk_hi) return 1;
    vm_address_t a = (vm_address_t)f; vm_size_t sz = 0; vm_region_basic_info_data_64_t info; mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t obj = MACH_PORT_NULL;
    if (vm_region_64(mach_task_self(), &a, &sz, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &obj) != KERN_SUCCESS) return 0;   // vm_region_64: iOS has no mach_vm.h
    if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
    if (a > f || !(info.protection & VM_PROT_READ)) return 0;
    t_stk_lo = a; t_stk_hi = a + sz; return f + 16 <= t_stk_hi;
}
// The return addresses up the guest's frame chain from an NVN function's own frame (as guest_up_ra's first): ra[0] its guest caller's caller, ra[1] the next ... at most max; each
// frame record above the last, 16-byte aligned, within 1 MB and readable, its address in a module. → how many
static int guest_ras(const uint64_t *fp0, uint64_t *ra, int max) {
    uint64_t f = fp0[0], below = (uint64_t)(uintptr_t)fp0; int n = 0;
    while (n < max) {
        if ((f & 15) || f <= below || f - below > (n ? 1048576u : 65536u) || !stk_readable(f)) break;
        const uint64_t *rec = (const uint64_t *)(uintptr_t)f; uint64_t r = rec[1] & 0x00007fffffffffffull;
        if (!module_of((void *)(uintptr_t)r)) break;
        ra[n++] = r; below = f; f = rec[0];
    }
    return n;
}
// The site a pass is named by: its SetRenderTargets call (ra) and the caller one guest frame up, or with pass_lr_skip past the wrapper ranges
static uint32_t site_pick(uint64_t ra, const uint64_t *fp0) {
    if (!g_lr_nskip || !lr_skip_ok() || !lr_skipped(ra)) return site_id(ra, guest_up_ra(fp0));
    uint64_t c[LR_WALK + 1]; c[0] = ra; int n = 1 + guest_ras(fp0, c + 1, LR_WALK), k = 0;
    while (k < n - 1 && lr_skipped(c[k])) k++;   // the first outside the ranges; the chain's last when every one is inside
    return site_id(c[k], k + 1 < n ? c[k + 1] : 0);
}
NVN(nvnCommandBufferSetRenderTargets, void, NVNcommandBuffer *c, int n, const NVNtexture *const *ct, const NVNtextureView *const *cv,
    const NVNtexture *dt, const NVNtextureView *dv) {
    if (n < 0 || n > 8) { LOG("[RED] SetRenderTargets count %d", n); n = n < 0 ? 0 : 8; }
    p_set_rt *r = REC_SNAP(c, OP_SET_RT, p_set_rt, n + 1); r->n = n;
    if (pass_lr_on()) { uint64_t ra = (uint64_t)__builtin_return_address(0); r->site = module_of((void *)(uintptr_t)ra) ? site_pick(ra, __builtin_frame_address(0)) : 0; }
    for (int i = 0; i < n; i++) { r->color[i] = ct ? tex_snap(r, SNAP_OFF(p_set_rt), i, ct[i], (uint64_t)__builtin_return_address(0)) : NULL; copy_view(&r->cview[i], &r->has_cview[i], cv ? cv[i] : NULL); }
    r->depth = tex_snap(r, SNAP_OFF(p_set_rt), n, dt, (uint64_t)__builtin_return_address(0)); copy_view(&r->dview, &r->has_dview, dv);
    for (int i = 0; i < n; i++) if (r->color[i]) mtl_tex_gpu_written(r->color[i]);
    if (r->depth) mtl_tex_gpu_written(r->depth);
}
NVN(nvnCommandBufferClearColor, void, NVNcommandBuffer *c, int index, const float *rgba, int mask) {
    if (!rgba) return;
    p_clear_color *r = REC(c, OP_CLEAR_COLOR, p_clear_color); r->index = index; r->mask = mask; memcpy(r->rgba, rgba, 16);
}
// Clears of integer targets (Paper Mario: The Thousand-Year Door): recorded as floats, which both replay paths convert to the attachment's integer type (the load action's MTLClearColor,
// clear_color_tri); exact up to 2^24 in magnitude, and 0xffffffff rounds to 2^32, which converts back to it
NVN(nvnCommandBufferClearColori, void, NVNcommandBuffer *c, int index, const int *rgba, int mask) {
    if (!rgba) return;
    p_clear_color *r = REC(c, OP_CLEAR_COLOR, p_clear_color); r->index = index; r->mask = mask; for (int i = 0; i < 4; i++) r->rgba[i] = (float)rgba[i];
}
NVN(nvnCommandBufferClearColorui, void, NVNcommandBuffer *c, int index, const uint32_t *rgba, int mask) {
    if (!rgba) return;
    p_clear_color *r = REC(c, OP_CLEAR_COLOR, p_clear_color); r->index = index; r->mask = mask; for (int i = 0; i < 4; i++) r->rgba[i] = (float)rgba[i];
}
NVN(nvnCommandBufferClearDepthStencil, void, NVNcommandBuffer *c, float depth, uint32_t dmask, int stencil, int smask) {
    p_clear_ds *r = REC(c, OP_CLEAR_DS, p_clear_ds); *r = (p_clear_ds){depth, (int)B(dmask), stencil, smask};
}
// The leading slots of a guest's range [first, first + n) that lie in a stage's table of `slots`: 0 for a stage beyond the six the replay keeps or a negative first or count (the replay
// would index before its table: SetViewports with first -1 wrote S.vp[-1]); computed without forming first + n, which a first near INT_MAX overflows. st 0 for state without a stage
static inline int slots_fit(int st, int first, int n, int slots) { return (unsigned)st >= 6 || first < 0 || n < 0 || first >= slots ? 0 : n < slots - first ? n : slots - first; }
// A bind whose range leaves its table binds the slots inside it (the replay dropped the others before, without a word): named in a red line
static int slots_bound(const char *what, int st, int first, int n, int slots) {
    int k = slots_fit(st, first, n, slots);
    if (k != n) { static _Atomic int red; if (red++ < 16) LOG("[RED] %s stage %d first=%d n=%d: the host keeps %d slots a stage (6 stages), %d bound", what, st, first, n, slots, k); }
    return k;
}
NVN(nvnCommandBufferSetViewports, void, NVNcommandBuffer *c, int first, int n, const float *v) {
    if (slots_fit(0, first, n, 16) != n) { LOG("[RED] SetViewports first=%d n=%d", first, n); return; }
    if (!n || !v) return;
    uint8_t orig = CB(c)->dev ? (uint8_t)(((dev_t_ *)CB(c)->dev)->origin + 1) : 1;
    if (g_rec_compact && first >= 0) { uint8_t *q = crec(c, OPC_VIEWPORTS, (uint32_t)first | (uint32_t)n << 8 | (uint32_t)orig << 16, 16 * (size_t)n); memcpy(q, v, 16 * (size_t)n); return; }
    p_viewports *r = REC(c, OP_VIEWPORTS, p_viewports); r->first = first; r->n = n;
    for (int i = 0; i < n; i++) memcpy(r->v[i], v + 4 * i, 16);
    r->origin = orig;
}
NVN(nvnCommandBufferSetScissor, void, NVNcommandBuffer *c, int x, int y, int w, int h) {
    if (g_rec_compact && (unsigned)x < 0x10000 && (unsigned)y < 0x10000 && (unsigned)w < 0x10000 && (unsigned)h < 0x10000) {
        uint16_t v[4] = {(uint16_t)x, (uint16_t)y, (uint16_t)w, (uint16_t)h}; memcpy(crec(c, OPC_SCISSOR, 0, 8), v, 8); return;
    }
    *REC(c, OP_SCISSOR, p_scissor) = (p_scissor){x, y, w, h};
}
NVN(nvnCommandBufferSetDepthRange, void, NVNcommandBuffer *c, float n, float f) { *REC(c, OP_DEPTH_RANGE, p_depth_range) = (p_depth_range){n, f}; }
NVN(nvnCommandBufferBindProgram, void, NVNcommandBuffer *c, const NVNprogram *p, int stages) {
    *REC(c, OP_BIND_PROGRAM, p_bind_program) = (p_bind_program){(const prog_t *)p, stages};
}
static void bind_state(NVNcommandBuffer *c, int kind, const void *st, size_t n) {
    if (g_rec_compact && (unsigned)kind < 8 && n == 4) { uint32_t v; memcpy(&v, st, 4); if (v < (1u << 21)) { crec(c, OPC_STATE, (uint32_t)kind | v << 3, 0); return; } }
    if (g_rec_compact && (unsigned)kind < 8 && n == 8) { memcpy(crec(c, OPC_STATE8, (uint32_t)kind, 8), st, 8); return; }
    p_bind_state *r = rec(c, OP_BIND_STATE, offsetof(p_bind_state, bytes) + n); r->kind = kind; memcpy(r->bytes, st, n); }   // only the state's own bytes (nvn_obj.h p_bind_state)
NVN(nvnCommandBufferBindBlendState, void, NVNcommandBuffer *c, const NVNblendState *st) { bind_state(c, 0, st, sizeof(blend_st)); }
NVN(nvnCommandBufferBindColorState, void, NVNcommandBuffer *c, const NVNcolorState *st) { bind_state(c, 1, st, sizeof(color_st)); }
NVN(nvnCommandBufferBindChannelMaskState, void, NVNcommandBuffer *c, const NVNchannelMaskState *st) { bind_state(c, 2, st, sizeof(chmask_st)); }
NVN(nvnCommandBufferBindMultisampleState, void, NVNcommandBuffer *c, const NVNmultisampleState *st) { bind_state(c, 3, st, sizeof(ms_st)); }
NVN(nvnCommandBufferBindPolygonState, void, NVNcommandBuffer *c, const NVNpolygonState *st) { bind_state(c, 4, st, sizeof(poly_st)); }
NVN(nvnCommandBufferBindDepthStencilState, void, NVNcommandBuffer *c, const NVNdepthStencilState *st) { bind_state(c, 5, st, sizeof(ds_st)); }
NVN(nvnCommandBufferBindVertexAttribState, void, NVNcommandBuffer *c, int n, const NVNvertexAttribState *st) {
    // 32 on NVN2 (16 on NVN): Yoshi and the Mysterious Book's Unreal Engine 5.4 binds 17, the last on its own stream, and refusing the bind left the scene's draws without vertex layouts: a black scene
    if (n < 0 || n > 32 || (n > 0 && !st)) { LOG("[RED] BindVertexAttribState n=%d", n); return; }
    if (g_rec_compact) { uint8_t *q = crec(c, OPC_VATTR, (uint32_t)n, 4 * (size_t)n); if (n) memcpy(q, st, 4 * (size_t)n); return; }
    p_bind_vattr *r = RECN(c, OP_BIND_VATTR, p_bind_vattr, st, n); r->first = 0; r->n = n; if (n) memcpy(r->st, st, 4 * (size_t)n);
}
NVN(nvnCommandBufferBindVertexStreamState, void, NVNcommandBuffer *c, int n, const NVNvertexStreamState *st) {
    if (n < 0 || n > 16 || (n > 0 && !st)) { LOG("[RED] BindVertexStreamState n=%d", n); return; }
    if (g_rec_compact) { uint8_t *q = crec(c, OPC_VSTREAM, (uint32_t)n, 8 * (size_t)n); if (n) memcpy(q, st, 8 * (size_t)n); return; }
    p_bind_vstream *r = RECN(c, OP_BIND_VSTREAM, p_bind_vstream, st, n); r->first = 0; r->n = n; if (n) memcpy(r->st, st, 8 * (size_t)n);
}
NVN(nvnCommandBufferBindVertexBuffers, void, NVNcommandBuffer *c, int first, int n, const NVNbufferRange *rg) {
    // NVN has 16 streams. Mario Tennis Fever clears 32 before each model (first = 16 to 31 with a null range, thousands of times a run): nothing can read those, so only a real range past the limit is wrong
    if (n > 0 && !rg) return;
    if (first >= 16 && n == 1 && !rg[0].address && !rg[0].size) return;
    if (slots_fit(0, first, n, 16) != n) { static int red; if (red++ < 8) LOG("[RED] BindVertexBuffers first=%d n=%d", first, n); return; }
    if (!n) return;
    if (n == 1 && (unsigned)first < 16 && rg[0].size <= UINT32_MAX) {
        *REC(c, OP_BIND_VBUF1, p_bind_vbuf1) = (p_bind_vbuf1){(uint32_t)first, (uint32_t)rg[0].size, rg[0].address}; return;
    }
    int fit = g_rec_compact && first >= 0; for (int i = 0; i < n && fit; i++) fit = rg[i].size <= UINT32_MAX;
    if (fit) { uint8_t *q = crec(c, OPC_VBUFS, (uint32_t)first | (uint32_t)n << 8, 12 * (size_t)n); for (int i = 0; i < n; i++) { put64(&q, rg[i].address); put32(&q, (uint32_t)rg[i].size); } return; }
    p_bind_vbuf *r = RECN(c, OP_BIND_VBUF, p_bind_vbuf, r, n); r->first = first; r->n = n; memcpy(r->r, rg, sizeof *rg * n);
}
// NVN2's task and mesh stages (6, 7) keep their bindings in the tessellation stages' places (3, 4): a program has mesh shaders or tessellation, never both, and the replay keeps six stages
static inline NVNshaderStage st_host(NVNshaderStage st) { return (unsigned)st == 6 ? 3 : (unsigned)st == 7 ? 4 : st; }
// Uniform bindings with a 256-aligned address (the device's uniform buffer alignment) and a size below 2^18 (NVN's limit is 64 KB) take 8 bytes each after one header (OPC_UBO)
static int rec_ubo(NVNcommandBuffer *c, int st, int first, int n, const NVNbufferRange *rg) {
    if (!g_rec_compact || (unsigned)st >= 6 || first < 0 || n < 1 || first + n > 16) return 0;
    for (int i = 0; i < n; i++) if ((rg[i].address & 0xff) || rg[i].address >> 48 || rg[i].size >= (1u << 18)) return 0;
    uint8_t *q = crec(c, OPC_UBO, (uint32_t)st | (uint32_t)first << 3 | (uint32_t)n << 7, 8 * (size_t)n);
    for (int i = 0; i < n; i++) put64(&q, rg[i].address >> 8 | (uint64_t)rg[i].size << 40);
    return 1;
}
NVN(nvnCommandBufferBindUniformBuffer, void, NVNcommandBuffer *c, NVNshaderStage st, int i, NVNbufferAddress a, size_t n) { st = st_host(st);
    if (!slots_bound("BindUniformBuffer", st, i, 1, 16)) return;
    NVNbufferRange r = {a, n}; if (rec_ubo(c, st, i, 1, &r)) return;
    if (n <= UINT32_MAX) {
        *REC(c, OP_BIND_UBO_SMALL, p_bind_ubo_small) = (p_bind_ubo_small){(uint16_t)st, (uint16_t)i, (uint32_t)n, a}; return;
    }
    *REC(c, OP_BIND_UBO, p_bind_buf) = (p_bind_buf){st, i, a, n};
}
// Several uniform or storage buffer bindings in one compact record (OPC_BUFS), when each fits its canonical record's compact form
static int rec_bufs(NVNcommandBuffer *c, uint32_t op, int st, int first, int n, const NVNbufferRange *rg, int slots) {
    if (!g_rec_compact || n < 1 || n > 63 || (unsigned)st >= 8 || first < 0 || first + n > slots || first > 0xff) return 0;
    for (int i = 0; i < n; i++) if (rg[i].size > UINT32_MAX) return 0;
    uint8_t *q = crec(c, OPC_BUFS, op | (uint32_t)st << 6 | (uint32_t)first << 9 | (uint32_t)n << 17, 12 * (size_t)n);
    for (int i = 0; i < n; i++) { put64(&q, rg[i].address); put32(&q, (uint32_t)rg[i].size); }
    return 1;
}
NVN(nvnCommandBufferBindUniformBuffers, void, NVNcommandBuffer *c, NVNshaderStage st, int first, int n, const NVNbufferRange *rg) { st = st_host(st);
    n = slots_bound("BindUniformBuffers", st, first, n, 16);
    if (!n || !rg) return;
    if (n >= 2 && (rec_ubo(c, st, first, n, rg) || rec_bufs(c, OP_BIND_UBO_SMALL, st, first, n, rg, 16))) return;
    for (int i = 0; i < n; i++) h_nvnCommandBufferBindUniformBuffer(c, st, first + i, rg[i].address, rg[i].size);
}
NVN(nvnCommandBufferBindStorageBuffer, void, NVNcommandBuffer *c, NVNshaderStage st, int i, NVNbufferAddress a, size_t n) { st = st_host(st);
    if (!slots_bound("BindStorageBuffer", st, i, 1, 16)) return;   // the replay keeps 16 storage buffer slots a stage (NVN's limit)
    NVNbufferRange r = {a, n}; if (rec_bufs(c, OP_BIND_SSBO, st, i, 1, &r, 256)) return;
    *REC(c, OP_BIND_SSBO, p_bind_buf) = (p_bind_buf){st, i, a, n};
}
NVN(nvnCommandBufferBindStorageBuffers, void, NVNcommandBuffer *c, NVNshaderStage st, int first, int n, const NVNbufferRange *rg) { st = st_host(st);
    n = slots_bound("BindStorageBuffers", st, first, n, 16);
    if (!n || !rg) return;
    if (rec_bufs(c, OP_BIND_SSBO, st, first, n, rg, 256)) return;
    for (int i = 0; i < n; i++) *REC(c, OP_BIND_SSBO, p_bind_buf) = (p_bind_buf){st, first + i, rg[i].address, rg[i].size};
}
// compact: as one OPC_HANDLES record (the handles' final values; BindTexturesDeferred edits its record afterwards, so it takes the canonical one)
static p_bind_handles *bind_handles_ex(NVNcommandBuffer *c, int op, int st, int first, int n, const uint64_t *h, int compact) {
    if (n < 0 || n > 32) { LOG("[RED] bind handle count %d", n); return NULL; }   // a record holds 32
    // the replay's tables: textures 0-255 (separate texture r at 128 + r), samplers 0-127, images 0-31
    n = slots_bound(op == OP_BIND_SAMP ? "BindSamplers" : op == OP_BIND_IMG ? "BindImages" : "BindTextures", st, first, n,
                    op == OP_BIND_SAMP ? DMSH_C2_SEP_SLOTS : op == OP_BIND_IMG ? 32 : NVN_SEPTEX_SLOT0 + DMSH_C2_SEP_SLOTS);
    if (!n || !h) return NULL;
    p_bind_handles tmp, *r;
    if (compact && g_rec_compact && (unsigned)st < 8 && first >= 0 && first <= 0xff && n >= 1) r = &tmp;
    else r = RECN(c, op, p_bind_handles, h, n);
    r->stage = st; r->first = first; r->n = n; r->defer = 0; r->src = 0;
    // The driver writes each handle into the c2 table as a 32-bit word (texture ID in bits 0-19, sampler ID in bits 20-31), so the GPU never sees the upper half of the 64-bit handle.
    // EA SPORTS FC 27 binds separate textures with bit 32 set (0x1000001d1): read whole, its sampler ID was 4096, beyond any pool, where the GPU reads sampler 0
    for (int i = 0; i < n; i++) r->h[i] = (uint32_t)h[i];
    {   // this command buffer may have bound a pool other than the first: move its IDs to that pool's part of the table (handle: texture ID in bits 0-19, sampler ID from bit 20)
        int tb = CB(c)->tex_base, sb = CB(c)->samp_base;
        for (int i = 0; i < n && (tb || sb); i++) {
            uint64_t v = r->h[i], tid = v & 0xfffff, sid = v >> 20;
            if (op == OP_BIND_SAMP) { if (sid) r->h[i] = (sid + (uint64_t)sb) << 20; }
            else { if (tid) tid += (uint64_t)tb; if (sid && op == OP_BIND_TEX) sid += (uint64_t)sb; r->h[i] = tid | sid << 20; }
        }
    }
    if (r == &tmp) {
        uint8_t *q = crec(c, OPC_HANDLES, (uint32_t)op | (uint32_t)st << 6 | (uint32_t)first << 9 | (uint32_t)n << 17, 4 * (size_t)n);
        for (int i = 0; i < n; i++) put32(&q, (uint32_t)r->h[i]);
        return NULL;
    }
    return r;
}
static p_bind_handles *bind_handles(NVNcommandBuffer *c, int op, int st, int first, int n, const uint64_t *h) { return bind_handles_ex(c, op, st, first, n, h, 1); }
// Image (writable texture): handle = texture pool index (GetImageHandle returns it as-is; RegisterImage writes the same table as RegisterTexture)
NVN(nvnCommandBufferBindImages, void, NVNcommandBuffer *c, NVNshaderStage st, int first, int n, const NVNimageHandle *h) { st = st_host(st);
    bind_handles(c, OP_BIND_IMG, st, first, n, (const uint64_t *)h);
}
// Separate texture binds: on hardware they fill their own handle table (c2 0x168 + 8 slot), apart from BindTexture's, so they go to slots 128 + n (NVN_SEPTEX_SLOT0)
NVN(nvnCommandBufferBindSeparateTextures, void, NVNcommandBuffer *c, NVNshaderStage st, int first, int n, const NVNseparateTextureHandle *h) { st = st_host(st);
    bind_handles(c, OP_BIND_TEX, st, NVN_SEPTEX_SLOT0 + first, n, (const uint64_t *)h);
}
NVN(nvnCommandBufferBindSeparateTexture, void, NVNcommandBuffer *c, NVNshaderStage st, int i, NVNseparateTextureHandle h) { st = st_host(st); uint64_t v; memcpy(&v, &h, 8); bind_handles(c, OP_BIND_TEX, st, NVN_SEPTEX_SLOT0 + i, 1, &v); }   // single (Engage): as the plural version
NVN(nvnCommandBufferBindSeparateSamplers, void, NVNcommandBuffer *c, NVNshaderStage st, int first, int n, const NVNseparateSamplerHandle *h) { st = st_host(st);
    bind_handles(c, OP_BIND_SAMP, st, first, n, (const uint64_t *)h);
}
NVN(nvnCommandBufferBindSeparateSampler, void, NVNcommandBuffer *c, NVNshaderStage st, int i, NVNseparateSamplerHandle h) { st = st_host(st);
    bind_handles(c, OP_BIND_SAMP, st, i, 1, &h.value);
}
// which: 0 value mask, 1 write mask, 2 reference value (p_stencil)
static void rec_stencil(NVNcommandBuffer *c, NVNface f, int which, int v) {
    if (g_rec_compact && (unsigned)f < 4 && (unsigned)v < (1u << 20)) { crec(c, OPC_STENCIL, (uint32_t)f | (uint32_t)which << 2 | (uint32_t)v << 4, 0); return; }
    *REC(c, OP_STENCIL, p_stencil) = (p_stencil){f, which == 0 ? v : 0, which == 1 ? v : 0, which == 2 ? v : 0, which};
}
NVN(nvnCommandBufferSetStencilValueMask, void, NVNcommandBuffer *c, NVNface f, int m) { rec_stencil(c, f, 0, m); }
NVN(nvnCommandBufferSetStencilMask, void, NVNcommandBuffer *c, NVNface f, int m) { rec_stencil(c, f, 1, m); }
NVN(nvnCommandBufferSetStencilRef, void, NVNcommandBuffer *c, NVNface f, int v) { rec_stencil(c, f, 2, v); }
NVN(nvnCommandBufferSetPolygonOffsetClamp, void, NVNcommandBuffer *c, float fa, float un, float cl) {
    *REC(c, OP_POLY_OFFSET, p_poly_offset) = (p_poly_offset){fa, un, cl};
}
NVN(nvnCommandBufferDrawArrays, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, int first, int n) { rec_draw(c, (p_draw){pr, first, n, 1, 0, 0}); }
// Indirect: the {count, instances, first, base instance} record at ind is usually written by the GPU earlier in the frame (Hyrule Warriors: Age of Calamity's first battle), so the replay
// issues a Metal indirect draw from the pool buffer instead of reading it at record or replay time (nvn_mtl.m draw)
// NVN2 mesh shading: count task workgroups from first, or mesh workgroups in a program with no task shader (nvn_geometry.inc mesh_tasks_draw)
NVN_NOPROTO(nvnCommandBufferDrawMeshTasks, void, NVNcommandBuffer *c, int first, int count) { rec_draw(c, (p_draw){DM_PRIM_MESH_TASKS, first, count, 1, 0, 0}); }
// Indirect: the record {count, first} is written by the GPU's culling earlier in the frame (Ocarina of Time: zeros at record time): nvn_geometry.inc mesh_tasks_draw
NVN_NOPROTO(nvnCommandBufferDrawMeshTasksIndirect, void, NVNcommandBuffer *c, NVNbufferAddress ind) { rec_draw(c, (p_draw){DM_PRIM_MESH_TASKS, 0, 0, 1, 0, ind}); }
// 3D NVN2 mesh shading: {x, y, z} workgroup grid (FINAL FANTASY VII REBIRTH's MassiveEnvironment): nvn_geometry.inc mesh_tasks_draw / mdx_mask
NVN_NOPROTO(nvnCommandBufferDrawMeshTasks3D, void, NVNcommandBuffer *c, int x, int y, int z) { rec_draw(c, (p_draw){DM_PRIM_MESH_TASKS_3D, 0, x, y, z, 0}); }
NVN_NOPROTO(nvnCommandBufferDrawMeshTasks3DIndirect, void, NVNcommandBuffer *c, NVNbufferAddress ind) { rec_draw(c, (p_draw){DM_PRIM_MESH_TASKS_3D, 0, 0, 1, 0, ind}); }
// Multi-draw indirect mesh tasks (Assassin's Creed Shadows calls MultiDrawMeshTasks3DIndirect with stride 0x10): expand into per-record indirect mesh task draws (tightly packed stride is 12 for 3D {x,y,z} and 8 for 1D {count,first})
NVN_NOPROTO(nvnCommandBufferMultiDrawMeshTasks3DIndirect, void, NVNcommandBuffer *c, NVNbufferAddress ind, int count, ptrdiff_t stride) {
    uint64_t step = stride ? (uint64_t)stride : 12u;
    for (int i = 0; i < count; i++) rec_draw(c, (p_draw){DM_PRIM_MESH_TASKS_3D, 0, 0, 1, 0, ind + (uint64_t)i * step});
}
NVN_NOPROTO(nvnCommandBufferMultiDrawMeshTasksIndirect, void, NVNcommandBuffer *c, NVNbufferAddress ind, int count, ptrdiff_t stride) {
    uint64_t step = stride ? (uint64_t)stride : 8u;
    for (int i = 0; i < count; i++) rec_draw(c, (p_draw){DM_PRIM_MESH_TASKS, 0, 0, 1, 0, ind + (uint64_t)i * step});
}
// Variable rate shading: the image, its palettes and their mode ask the hardware to shade some tiles at a coarser rate. Metal's render passes have no per-tile rate (a rasterization rate
// map resamples the whole target), and shading every pixel is the most a rate can ask, so these change no result but its sharpness: nothing is recorded
NVN_NOPROTO(nvnCommandBufferBindShadingRateImage, void, NVNcommandBuffer *c, const void *view, const void *tex) { (void)c; (void)view; (void)tex; }
NVN_NOPROTO(nvnCommandBufferShadingRateImagePalette, void, NVNcommandBuffer *c, int first, int n, const void *entries) { (void)c; (void)first; (void)n; (void)entries; }
NVN_NOPROTO(nvnCommandBufferSetShadingRatePaletteMode, void, NVNcommandBuffer *c, int mode) { (void)c; (void)mode; }
NVN(nvnCommandBufferDrawArraysIndirect, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, NVNbufferAddress ind) { rec_draw(c, (p_draw){pr, 0, 0, 1, 0, ind}); }
NVN(nvnCommandBufferDrawElementsInstanced, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, NVNindexType it, int n, NVNbufferAddress ib,
    int bv, int bi, int inst) {
    rec_draw_idx(c, (p_draw_idx){pr, it, n, bv, bi, inst, ib});
}
NVN(nvnCommandBufferDispatchCompute, void, NVNcommandBuffer *c, int x, int y, int z) {
    // The thunk is a tail jump (br), so the return address here is the call site in the game
    *REC(c, OP_DISPATCH, p_dispatch) = (p_dispatch){x, y, z, (uint64_t)__builtin_return_address(0)};
}
// Indirect: the three group counts at ind are read by the GPU when the dispatch runs (nvn_mtl.m dispatch)
NVN(nvnCommandBufferDispatchComputeIndirect, void, NVNcommandBuffer *c, NVNbufferAddress ind) {
    *REC(c, OP_DISPATCH, p_dispatch) = (p_dispatch){0, 0, 0, (uint64_t)__builtin_return_address(0), ind};
}
NVN(nvnCommandBufferBarrier, void, NVNcommandBuffer *c, int bits) {
    if (g_rec_compact && (unsigned)bits < (1u << 24)) { crec(c, OPC_BARRIER, (uint32_t)bits, 0); return; }
    *(int32_t *)rec(c, OP_BARRIER, 8) = bits;
}
NVN(nvnCommandBufferSetTexturePool, void, NVNcommandBuffer *c, const NVNtexturePool *p) { REC(c, OP_SET_TEX_POOL, p_set_pool)->pool = (const dpool_t *)p; CB(c)->tex_base = nvn_dpool_base(p, 1); }
NVN(nvnCommandBufferSetSamplerPool, void, NVNcommandBuffer *c, const NVNsamplerPool *p) { REC(c, OP_SET_SAMP_POOL, p_set_pool)->pool = (const dpool_t *)p; CB(c)->samp_base = nvn_dpool_base(p, 0); }

// A buffer <-> texture copy: the record, its texture snapshot, and the command buffer's copy strides after them when one is set (p_copy_strides in nvn_obj.h)
static p_copy_b2t *rec_copy(NVNcommandBuffer *c, uint32_t op) {
    const cmd_t *o = CB(c); int st = o->copy_row || o->copy_image;
    p_copy_b2t *r = (p_copy_b2t *)rec(c, op, COPY_STRIDES_OFF + (st ? sizeof(p_copy_strides) : 0));
    if (st) { p_copy_strides cs = { o->copy_row, o->copy_image }; memcpy((uint8_t *)r + COPY_STRIDES_OFF, &cs, sizeof cs); }
    return r;
}
// A CPU staging upload whose source block the game reuses as soon as the copy is recorded (profile key tex_copy_staging; upstream NXNative ff18e88a4): Catherine: Full Body's
// GFD loader returns the block to its free list right after the call, and its resource thread wrote the next texture into it before the replay reached the copy (the Night 2
// landing overbright at its first load, the subtitle band's gradient another texture's blocks). The copy's bytes are taken at record time, as UpdateUniformBuffer's are: the
// record is expanded into host command memory (the game's own memory keeps its ordinary record, which the control entry no longer names), its source bytes after the strides
static int tex_copy_staging(uintptr_t ra) {
    if (!DM_GAME_TEX_COPY_STAGING_PC) return 0;
    const module_t *m = module_of((void *)ra);
    return m && ra - (uintptr_t)m->base == DM_GAME_TEX_COPY_STAGING_PC && !strcmp(m->name, "main") && !strcmp(m->build_id, DM_GAME_TEX_COPY_STAGING_BUILD);
}
static void rec_staged_texture_upload(cmd_t *cb, p_copy_b2t *copy, size_t n) {
    uint8_t *anchor = (uint8_t *)copy - sizeof(op_hdr);
    op_hdr h; memcpy(&h, anchor, sizeof h);
    const p_copy_strides strides = { cb->copy_row, cb->copy_image };
    uint32_t size = (uint32_t)((sizeof h + COPY_STRIDES_OFF + sizeof strides + n + 7) & ~(size_t)7);
    cb->chunk = NULL;   // the anchor owns its memory, but the control entry names the expanded copy
    hostseg_written(cb, anchor, h.size);
    uint8_t *dst = hostseg_take(cb, (size + 4095u) & ~(size_t)4095, anchor, h.size);
    memcpy(dst, anchor, sizeof h + COPY_STRIDES_OFF);
    put_hdr(dst, OP_COPY_B2T, size);
    p_copy_b2t *staged = (p_copy_b2t *)(dst + sizeof h);
    staged->tex = (const tex_t *)((const uint8_t *)staged + SNAP_OFF(p_copy_b2t));
    staged->flags |= DM_COPY_SNAPSHOT;
    uint8_t *data = (uint8_t *)staged + COPY_STRIDES_OFF;
    memcpy(data, &strides, sizeof strides);
    memcpy(data + sizeof strides, (const void *)(uintptr_t)staged->src, n);
    staged->src = 0;
    memset(data + sizeof strides + n, 0, (8 - (n & 7)) & 7);
    ctl_push(cb, ctl_e(CTL_CHUNK, dst, CTL_ONE));
    ctl_flush(cb);
}
NVN(nvnCommandBufferCopyBufferToTexture, void, NVNcommandBuffer *c, NVNbufferAddress src, const NVNtexture *t, const NVNtextureView *v,
    const NVNcopyRegion *r, int flags) {
    if (!r) return;
    uintptr_t ra = (uintptr_t)__builtin_return_address(0);
    cmd_t *cb = CB(c);
    size_t n = 0;   // the staged bytes: the region's rows by the copy strides, all of it in a pool
    if (cb->recording && t && CTX(t)->magic == MAGIC('T', 'E', 'X', 0) && tex_copy_staging(ra)) {
        int bw, bh, bpb = nvn_fmt_bpb(CTX(t)->d.format, &bw, &bh);
        size_t row, img, rows, layers;
        if (bpb && r->width > 0 && r->height > 0 && r->depth >= 0 && cb->copy_row >= 0 && cb->copy_image >= 0) {
            row = cb->copy_row ? (size_t)cb->copy_row : ((r->width + (size_t)bw - 1) / bw) * bpb;
            rows = (r->height + (size_t)bh - 1) / bh;
            layers = r->depth ? (size_t)r->depth : 1;
            if (cb->copy_image) img = (size_t)cb->copy_image;
            else if (__builtin_mul_overflow(row, rows, &img)) img = 0;
            if (__builtin_mul_overflow(img, layers, &n) || n > UINT32_MAX - 8192 || !mtl_addr_known(src, n)) n = 0;
        }
    }
    if (n) ctl_chunk_close(cb);
    p_copy_b2t *o = rec_copy(c, OP_COPY_B2T); o->src = src; o->tex = tex_snap(o, SNAP_OFF(p_copy_b2t), 0, t, ra); copy_view(&o->view, &o->has_view, v); o->r = *r; o->flags = flags;
    if (o->tex) mtl_tex_gpu_written(o->tex);
    if (n) rec_staged_texture_upload(cb, o, n);
}
NVN(nvnCommandBufferCopyTextureToBuffer, void, NVNcommandBuffer *c, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r,
    NVNbufferAddress dst, int flags) {
    if (!r) return;
    p_copy_b2t *o = rec_copy(c, OP_COPY_T2B); o->src = dst; o->tex = tex_snap(o, SNAP_OFF(p_copy_b2t), 0, t, (uint64_t)__builtin_return_address(0)); copy_view(&o->view, &o->has_view, v); o->r = *r; o->flags = flags;
}
// Clear a texture region with the given value (float / unsigned integer versions; mask = channel write mask)
NVN(nvnCommandBufferClearTexture, void, NVNcommandBuffer *c, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r, const float *rgba, int mask) {
    if (!r || !rgba) return;
    p_clear_tex *o = REC_SNAP(c, OP_CLEAR_TEX, p_clear_tex, 1); o->tex = tex_snap(o, SNAP_OFF(p_clear_tex), 0, t, (uint64_t)__builtin_return_address(0)); if (o->tex) mtl_tex_gpu_written(o->tex); copy_view(&o->view, &o->has_view, v); o->r = *r; o->mask = mask; o->is_uint = 0; memcpy(o->c.f, rgba, 16);
}
NVN(nvnCommandBufferClearTextureui, void, NVNcommandBuffer *c, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r, const uint32_t *rgba, int mask) {
    if (!r || !rgba) return;
    p_clear_tex *o = REC_SNAP(c, OP_CLEAR_TEX, p_clear_tex, 1); o->tex = tex_snap(o, SNAP_OFF(p_clear_tex), 0, t, (uint64_t)__builtin_return_address(0)); if (o->tex) mtl_tex_gpu_written(o->tex); copy_view(&o->view, &o->has_view, v); o->r = *r; o->mask = mask; o->is_uint = 1; memcpy(o->c.u, rgba, 16);
}
NVN(nvnCommandBufferCopyTextureToTexture, void, NVNcommandBuffer *c, const NVNtexture *s, const NVNtextureView *sv, const NVNcopyRegion *sr,
    const NVNtexture *d, const NVNtextureView *dv, const NVNcopyRegion *dr, int flags) {
    if (!sr || !dr) return;
    p_copy_t2t *o = REC_SNAP(c, OP_COPY_T2T, p_copy_t2t, 2); o->src = tex_snap(o, SNAP_OFF(p_copy_t2t), 0, s, (uint64_t)__builtin_return_address(0)); o->dst = tex_snap(o, SNAP_OFF(p_copy_t2t), 1, d, (uint64_t)__builtin_return_address(0));
    copy_view(&o->sv, &o->has_sv, sv); copy_view(&o->dv, &o->has_dv, dv); o->sr = *sr; o->dr = *dr; o->flags = flags;
    if (o->dst) mtl_tex_gpu_written(o->dst);
}
// A textured rectangle into the bound colour targets, replayed as draw_tex (nvn_mtl.m). The handle's IDs are moved to the pools this command buffer bound, as bind_handles does:
// Streets of Rage 4 draws its movie frames into its scene target this way, from a second texture pool. Only the handle's lower 32 bits reach the GPU (bind_handles)
NVN(nvnCommandBufferDrawTexture, void, NVNcommandBuffer *c, NVNtextureHandle h, const NVNdrawTextureRegion *d, const NVNdrawTextureRegion *s) {
    if (!d || !s) return;
    uint64_t tid = (uint32_t)h & 0xfffff, sid = (uint32_t)h >> 20;
    if (tid) tid += (uint64_t)CB(c)->tex_base;
    if (sid) sid += (uint64_t)CB(c)->samp_base;
    *REC(c, OP_DRAW_TEX, p_draw_tex) = (p_draw_tex){tid | sid << 20, *d, *s};
}
// Copy strides are command buffer state, as in NVN: they take no command memory, and each copy recorded after them carries them (rec_copy). Link's Awakening sets the image stride
NVN(nvnCommandBufferSetCopyRowStride, void, NVNcommandBuffer *c, ptrdiff_t st) { CB(c)->copy_row = st; }
NVN(nvnCommandBufferSetCopyImageStride, void, NVNcommandBuffer *c, ptrdiff_t st) { CB(c)->copy_image = st; }
NVN(nvnCommandBufferGetCopyRowStride, ptrdiff_t, const NVNcommandBuffer *c) { return ((const cmd_t *)c)->copy_row; }
NVN(nvnCommandBufferGetCopyImageStride, ptrdiff_t, const NVNcommandBuffer *c) { return ((const cmd_t *)c)->copy_image; }
NVN(nvnCommandBufferSetBlendColor, void, NVNcommandBuffer *c, const float *v) { if (!v) return; memcpy(REC(c, OP_BLEND_COLOR, p_blend_color)->rgba, v, 16); }

// ---------- State objects: packed in place (nvn_obj.h) ----------
#define ST(T, x) ((T *)(x))
NVN(nvnBlendStateSetDefaults, void, NVNblendState *s) { *ST(blend_st, s) = (blend_st){0, NVN_BLEND_FUNC_ONE, NVN_BLEND_FUNC_ZERO, NVN_BLEND_FUNC_ONE, NVN_BLEND_FUNC_ZERO, NVN_BLEND_EQUATION_ADD, NVN_BLEND_EQUATION_ADD}; }
NVN(nvnBlendStateSetBlendTarget, void, NVNblendState *s, int t) { ST(blend_st, s)->target = t; }
NVN(nvnBlendStateSetBlendFunc, void, NVNblendState *s, NVNblendFunc sr, NVNblendFunc dr, NVNblendFunc sa, NVNblendFunc da) {
    blend_st *o = ST(blend_st, s); o->src_rgb = sr; o->dst_rgb = dr; o->src_a = sa; o->dst_a = da;
}
NVN(nvnBlendStateSetBlendEquation, void, NVNblendState *s, NVNblendEquation er, NVNblendEquation ea) { ST(blend_st, s)->eq_rgb = er; ST(blend_st, s)->eq_a = ea; }
// Advanced blend modes (NV_blend_equation_advanced): kept in the state, and while one is set the hardware ignores the blend functions. The replay blends the Porter-Duff modes with
// the fixed-function factors they amount to (adv_blend in nvn_mtl.m); multiply, screen, overlay and the rest have no Metal blend state. Mode 0 (none, which Luigi's Mansion 3 sets
// on every blend state) is the default; Mario vs. Donkey Kong 1.0.1 sets SRC_OVER (8) on one state in its levels
NVN(nvnBlendStateSetAdvancedMode, void, NVNblendState *s, NVNblendAdvancedMode mode) { ST(blend_st, s)->adv = (unsigned)mode <= NVN_BLEND_ADVANCED_MODE_HSL_LUMINOSITY ? mode : 0; }
NVN(nvnBlendStateSetAdvancedPremultipliedSrc, void, NVNblendState *s, uint32_t pm) { ST(blend_st, s)->adv_npm = !B(pm); }
NVN(nvnBlendStateSetAdvancedNormalizedDst, void, NVNblendState *s, uint32_t n) { ST(blend_st, s)->adv_dst_free = !B(n); }   // whether the equation clamps the destination to 0..1: kept for the getter; the fixed-function factors the replay uses read a normalized target as it is (Kirby Air Riders sets it to true, the default)
NVN(nvnBlendStateSetAdvancedOverlap, void, NVNblendState *s, NVNblendAdvancedOverlap o) { ST(blend_st, s)->adv_ovl = (unsigned)o & 3; }
NVN(nvnColorStateSetDefaults, void, NVNcolorState *s) { *ST(color_st, s) = (color_st){0, NVN_LOGIC_OP_COPY, NVN_ALPHA_FUNC_ALWAYS}; }
NVN(nvnColorStateSetBlendEnable, void, NVNcolorState *s, int i, uint32_t en) {
    color_st *o = ST(color_st, s); if (i < 0 || i > 7) return;
    o->blend_en = B(en) ? (o->blend_en | 1u << i) : (o->blend_en & ~(1u << i));
}
NVN(nvnChannelMaskStateSetDefaults, void, NVNchannelMaskState *s) { ST(chmask_st, s)->mask = 0xffffffffu; }
NVN(nvnChannelMaskStateSetChannelMask, void, NVNchannelMaskState *s, int i, uint32_t r, uint32_t g, uint32_t b, uint32_t a) {
    if (i < 0 || i > 7) return;
    uint32_t m = (B(r) ? 1 : 0) | (B(g) ? 2 : 0) | (B(b) ? 4 : 0) | (B(a) ? 8 : 0);
    chmask_st *o = ST(chmask_st, s); o->mask = (o->mask & ~(0xfu << (4 * i))) | m << (4 * i);
}
NVN(nvnMultisampleStateSetDefaults, void, NVNmultisampleState *s) { memset(s, 0, sizeof(ms_st)); ST(ms_st, s)->enable = ST(ms_st, s)->a2c_dither = 1; }
NVN(nvnMultisampleStateSetMultisampleEnable, void, NVNmultisampleState *s, uint32_t e) { ST(ms_st, s)->enable = B(e) != 0; }
NVN(nvnMultisampleStateSetSamples, void, NVNmultisampleState *s, int n) { ST(ms_st, s)->samples = (uint8_t)n; }
NVN(nvnMultisampleStateSetAlphaToCoverageEnable, void, NVNmultisampleState *s, uint32_t e) { ST(ms_st, s)->a2c = B(e) != 0; }
NVN(nvnMultisampleStateSetSampleLocationsEnable, void, NVNmultisampleState *s, uint32_t e) { ST(ms_st, s)->sl_en = B(e) != 0; }
NVN(nvnMultisampleStateSetSampleLocations, void, NVNmultisampleState *s, int start, int n, const float *v) { (void)s; (void)start; (void)n; (void)v; }
NVN(nvnMultisampleStateGetSamples, int, const NVNmultisampleState *s) { return ((const ms_st *)s)->samples; }
NVN(nvnMultisampleStateGetMultisampleEnable, NVNboolean, const NVNmultisampleState *s) { return ((const ms_st *)s)->enable; }
NVN(nvnPolygonStateSetDefaults, void, NVNpolygonState *s) { *ST(poly_st, s) = (poly_st){NVN_FACE_NONE, NVN_FRONT_FACE_CCW, NVN_POLYGON_MODE_FILL, 0}; }
NVN(nvnPolygonStateSetCullFace, void, NVNpolygonState *s, NVNface f) { ST(poly_st, s)->cull = f; }
NVN(nvnPolygonStateSetFrontFace, void, NVNpolygonState *s, NVNfrontFace f) { ST(poly_st, s)->front = f; }
NVN(nvnPolygonStateSetPolygonMode, void, NVNpolygonState *s, NVNpolygonMode m) { ST(poly_st, s)->mode = m; }
NVN(nvnPolygonStateSetPolygonOffsetEnables, void, NVNpolygonState *s, int e) { ST(poly_st, s)->offset_en = e; }
NVN(nvnDepthStencilStateSetDefaults, void, NVNdepthStencilState *s) {
    *ST(ds_st, s) = (ds_st){0, 1, NVN_DEPTH_FUNC_LESS, 0, NVN_STENCIL_FUNC_ALWAYS, NVN_STENCIL_FUNC_ALWAYS,
                            NVN_STENCIL_OP_KEEP, NVN_STENCIL_OP_KEEP, NVN_STENCIL_OP_KEEP, NVN_STENCIL_OP_KEEP, NVN_STENCIL_OP_KEEP, NVN_STENCIL_OP_KEEP};
}
NVN(nvnDepthStencilStateSetDepthTestEnable, void, NVNdepthStencilState *s, uint32_t e) { ST(ds_st, s)->dt = B(e) != 0; }
NVN(nvnDepthStencilStateSetDepthWriteEnable, void, NVNdepthStencilState *s, uint32_t e) { ST(ds_st, s)->dw = B(e) != 0; }
NVN(nvnDepthStencilStateSetDepthFunc, void, NVNdepthStencilState *s, NVNdepthFunc f) { ST(ds_st, s)->df = f; }
NVN(nvnDepthStencilStateSetStencilTestEnable, void, NVNdepthStencilState *s, uint32_t e) { ST(ds_st, s)->st = B(e) != 0; }
NVN(nvnDepthStencilStateSetStencilFunc, void, NVNdepthStencilState *s, NVNface f, NVNstencilFunc fn) {
    ds_st *o = ST(ds_st, s); if (f & NVN_FACE_FRONT) o->sf_f = fn; if (f & NVN_FACE_BACK) o->sf_b = fn;
}
NVN(nvnDepthStencilStateSetStencilOp, void, NVNdepthStencilState *s, NVNface f, NVNstencilOp fail, NVNstencilOp zfail, NVNstencilOp zpass) {
    ds_st *o = ST(ds_st, s);
    if (f & NVN_FACE_FRONT) { o->fail_f = fail; o->zfail_f = zfail; o->zpass_f = zpass; }
    if (f & NVN_FACE_BACK) { o->fail_b = fail; o->zfail_b = zfail; o->zpass_b = zpass; }
}
NVN(nvnVertexAttribStateSetDefaults, void, NVNvertexAttribState *s) { *ST(va_st, s) = (va_st){0, 0, 0}; }
NVN(nvnVertexAttribStateSetFormat, void, NVNvertexAttribState *s, NVNformat f, ptrdiff_t off) {
    if (off < 0 || off >= (1 << 19)) LOG("[RED] vertex attribute offset %td exceeds the packed range", off);
    ST(va_st, s)->fmt = f; ST(va_st, s)->offset = (uint32_t)off;
}
NVN(nvnVertexAttribStateSetStreamIndex, void, NVNvertexAttribState *s, int i) { ST(va_st, s)->stream = i; }
NVN(nvnVertexStreamStateSetDefaults, void, NVNvertexStreamState *s) { *ST(vs_st, s) = (vs_st){0, 0}; }
NVN(nvnVertexStreamStateSetStride, void, NVNvertexStreamState *s, ptrdiff_t st) { ST(vs_st, s)->stride = (uint32_t)st; }
NVN(nvnVertexStreamStateSetDivisor, void, NVNvertexStreamState *s, int d) { ST(vs_st, s)->divisor = d; }
// Getters: Monster Hunter Rise reads its stream states back when it builds a draw (about 24,000 calls in its character creation)
NVN(nvnVertexStreamStateGetStride, ptrdiff_t, const NVNvertexStreamState *s) { return (ptrdiff_t)((const vs_st *)s)->stride; }
NVN(nvnVertexStreamStateGetDivisor, int, const NVNvertexStreamState *s) { return ((const vs_st *)s)->divisor; }
NVN(nvnVertexAttribStateGetFormat, void, const NVNvertexAttribState *s, NVNformat *f, ptrdiff_t *off) { const va_st *o = (const va_st *)s; if (f) *f = (NVNformat)o->fmt; if (off) *off = (ptrdiff_t)o->offset; }
NVN(nvnVertexAttribStateGetStreamIndex, int, const NVNvertexAttribState *s) { return ((const va_st *)s)->stream; }

static _Atomic uint64_t g_sub_wall_ns, g_sub_cpu_ns, g_sub_instr;   // Wall clock / this thread's CPU time / this thread's retired instruction count for submit (excluding present) (taken away per frame)
static _Atomic uint64_t g_cum_sub_instr, g_cum_sub_cpu_ns;   // Cumulative versions of the above (the "translation" summary row every 300 frames takes the difference; on a real device read through the log port: instructions per draw / submit CPU per frame)
extern int thread_selfcounts(int type, void *buf, size_t nbytes);   // This thread's cumulative {instructions, cycles} (libSystem private interface, present on both Mac and iOS)
// Supplementary readings for the submit path (on a real device Metal 4 instruction count is -18% while submit CPU time is +49%; need to tell apart kernel mode, execution efficiency, or frequency throttling):
// this thread's cycle count (the second item of the same interface), kernel-mode CPU time (THREAD_BASIC_INFO), wall clock
static void thr_counts(uint64_t *instr, uint64_t *cyc) { uint64_t c[2] = {0, 0}; thread_selfcounts(1, c, sizeof c); *instr = c[0]; *cyc = c[1]; }
// Core placement of the frame's serial chain (the threads line, DM_POWER_DETAIL on, the default): the CPU time and energy by core type of the thread that acquires the window texture
// (the game's frame thread), the NVN queue replay, the encode thread (dm-encode) and the thread that presents (the display link's or nvn-present). The power detail line splits only
// the whole process by core type (RUSAGE_INFO_V6). Each thread samples itself at most once a frame (dm_tcore_sample: thread_selfcounts' per-perf-level time and energy, kind 6,
// THSC_TIME_ENERGY_CPI_PER_PERF_LEVEL in xnu's resource_private.h; index 0 is perflevel 0, the performance cores); a role that moved to another thread starts again from there
int dm_power_detail_on(void);
enum { TCORE_LV = 3 };
typedef struct { uint64_t instr, cyc, user_mach, sys_mach, energy_nj; } tcore_cnt;
static struct { _Atomic uint64_t tid, frame; uint64_t base_t[TCORE_LV], base_e[TCORE_LV]; _Atomic uint64_t t[TCORE_LV], e[TCORE_LV]; } g_tcore[DM_TCORE_N];
void dm_tcore_sample(int role, uint64_t frame) {
    if ((unsigned)role >= DM_TCORE_N || !dm_power_detail_on()) return;
    if (atomic_load_explicit(&g_tcore[role].frame, memory_order_relaxed) == frame && frame) return;
    atomic_store_explicit(&g_tcore[role].frame, frame, memory_order_relaxed);
    tcore_cnt c[TCORE_LV]; memset(c, 0, sizeof c);
    if (thread_selfcounts(6, c, sizeof c)) return;
    uint64_t tid = 0; pthread_threadid_np(NULL, &tid);
    int moved = atomic_load_explicit(&g_tcore[role].tid, memory_order_relaxed) != tid;
    for (int i = 0; i < TCORE_LV; i++) {
        uint64_t t = c[i].user_mach + c[i].sys_mach, e = c[i].energy_nj;
        if (!moved && t >= g_tcore[role].base_t[i]) atomic_fetch_add_explicit(&g_tcore[role].t[i], t - g_tcore[role].base_t[i], memory_order_relaxed);
        if (!moved && e >= g_tcore[role].base_e[i]) atomic_fetch_add_explicit(&g_tcore[role].e[i], e - g_tcore[role].base_e[i], memory_order_relaxed);
        g_tcore[role].base_t[i] = t; g_tcore[role].base_e[i] = e;
    }
    if (moved) atomic_store_explicit(&g_tcore[role].tid, tid, memory_order_relaxed);
}
// The threads line's part: since the last call, per second of the window, each role's CPU on the performance / efficiency cores (ms/s) and its energy (mW)
void dm_tcore_text(char *out, size_t n, double secs) {
    static const char *const nm[DM_TCORE_N] = {"acquiring (frame) thread", "replay", "encode", "present"};
    static uint64_t pt[DM_TCORE_N][TCORE_LV], pe[DM_TCORE_N][TCORE_LV];
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    size_t o = (size_t)snprintf(out, n, "; by core type, CPU on performance / efficiency cores (energy):");
    for (int r = 0; r < DM_TCORE_N && o < n; r++) {
        double tp = 0, te = 0, en = 0;
        for (int i = 0; i < TCORE_LV; i++) {
            uint64_t t = atomic_load_explicit(&g_tcore[r].t[i], memory_order_relaxed), e = atomic_load_explicit(&g_tcore[r].e[i], memory_order_relaxed);
            double ms = (double)(t - pt[r][i]) * tb.numer / tb.denom / 1e6;
            if (i == 0) tp += ms; else te += ms;
            en += (double)(e - pe[r][i]); pt[r][i] = t; pe[r][i] = e;
        }
        o += (size_t)snprintf(out + o, n - o, "%s %s %.0f / %.0f ms/s (%.0f mW)", r ? "," : "", nm[r], tp / secs, te / secs, en / 1e6 / secs);
    }
}
static uint64_t thr_sys_ns(void) {
    thread_basic_info_data_t bi; mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT; mach_port_t me = mach_thread_self(); uint64_t r = 0;
    if (thread_info(me, THREAD_BASIC_INFO, (thread_info_t)&bi, &n) == KERN_SUCCESS) r = (uint64_t)bi.system_time.seconds * 1000000000ull + (uint64_t)bi.system_time.microseconds * 1000ull;
    mach_port_deallocate(mach_task_self(), me); return r;
}
// Thread CPU/kernel time helper using a cached pthread Mach port (avoids mach_thread_self + mach_port_deallocate per call).
// In default DM_NVN_SUBMIT_PROBES mode 1 (nvn_queue.inc nq_cost_begin / nq_cost_end_role), per-scope CPU time uses clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
// plus thr_counts, while thr_times (THREAD_BASIC_INFO) and nq_task_events (TASK_EVENTS_INFO) are coalesced to slow scopes (>= 250 us) or every 4 ms per thread.
// DM_NVN_SUBMIT_PROBES=full keeps per-scope clock_gettime + thr_sys_ns + nq_task_events.
static __thread mach_port_t thr_port;
static void thr_times(uint64_t *cpu, uint64_t *sys) {
    if (!thr_port) thr_port = pthread_mach_thread_np(pthread_self());
    thread_basic_info_data_t bi; mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT; *cpu = *sys = 0;
    if (thread_info(thr_port, THREAD_BASIC_INFO, (thread_info_t)&bi, &n) != KERN_SUCCESS) return;
    *sys = (uint64_t)bi.system_time.seconds * 1000000000ull + (uint64_t)bi.system_time.microseconds * 1000ull;
    *cpu = *sys + (uint64_t)bi.user_time.seconds * 1000000000ull + (uint64_t)bi.user_time.microseconds * 1000ull;
}
static _Atomic uint64_t g_cum_sub_cyc, g_cum_sub_sys_ns, g_cum_sub_wall_ns;
static int frame_rec(void);
static _Atomic uint64_t g_nvn_ns;   // Host time spent in submit / present this frame (replay encoding + present), used by the timing instrumentation
// The long-frame line's split of the submit scopes (nvn_queue.inc nq_cost_end_role): [0] the replay's nodes, [1] submits on the game's thread; wall, CPU and kernel CPU time. A replay
// whose wall time is far over its CPU time waited (the disk, a lock, the GPU); CPU near wall is translation work. Ocarina of Time's area loads had frames of 150-390 ms whose
// replay split named under half of it (NX18-X2.0, 2026-11-22). Logging only
static _Atomic uint64_t g_lfs_wall[2], g_lfs_cpu[2], g_lfs_sys[2];
// The process's page-ins and faults (task_info TASK_EVENTS_INFO: one call, about a microsecond) while each kind of scope ran, and the frame's for the whole process: a replay that
// waits on game memory still being read from its file shows page-ins inside its scopes. Process-wide counts: another thread's page-ins during a scope count too (the game's own
// loading threads at an area load), so a replay with few against a frame with many says the replay was not the one paging in
static _Atomic uint64_t g_lfs_pin[2], g_lfs_flt[2];
static inline void nq_task_events(uint64_t *pin, uint64_t *flt) {
    task_events_info_data_t ev; mach_msg_type_number_t c = TASK_EVENTS_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_EVENTS_INFO, (task_info_t)&ev, &c) == KERN_SUCCESS) { *pin = (uint64_t)(uint32_t)ev.pageins; *flt = (uint64_t)(uint32_t)ev.faults; } else *pin = *flt = 0;
}

// ---------- Lifecycle: dm_gfx_suspend (called before iOS goes to the background; equivalent to Switch suspend) ----------
// on=1: subsequent submits / presents block until on=0; before returning, wait for in-progress submit / present calls to exit and for all in-flight GPU work to complete (iOS requires no GPU work in the background).
DM_LINE(pthread_mutex_t, g_susp_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_susp_mu (g_susp_mu_line_.g_susp_mu)
static pthread_cond_t g_susp_cv = PTHREAD_COND_INITIALIZER;
static int g_susp, g_inflight_api;
__thread _Atomic int dm_host_work;   // see dm.h (defined here: the graphics unit tests compile this file but not hle_thread.c)
static void gfx_enter(void) { pthread_mutex_lock(&g_susp_mu); while (g_susp) pthread_cond_wait(&g_susp_cv, &g_susp_mu); g_inflight_api++; pthread_mutex_unlock(&g_susp_mu); dm_host_work++; }
static void gfx_leave(void) { dm_host_work--; pthread_mutex_lock(&g_susp_mu); g_inflight_api--; if (g_susp && !g_inflight_api) pthread_cond_broadcast(&g_susp_cv); pthread_mutex_unlock(&g_susp_mu); }
void dm_gfx_enter(void) { gfx_enter(); }   // the same gate from outside the NVN calls: t_pso_archive's draw under way that never leaves (DM_TEST_STUCK_DRAW)
void dm_gfx_leave(void) { gfx_leave(); }
// Time spent suspended (the app in the background; a minimized Mac window): in all before the current stay, and when that stay began (0 = none). A frame across a stay is time
// the game never ran, not a long frame: the long-frame log says how much of a frame it was (away_ns at both ends), and the frame step can leave it out (fstep_tick)
static uint64_t g_away_sum, g_away_since;
static uint64_t away_ns(void) { pthread_mutex_lock(&g_susp_mu); uint64_t a = g_away_sum + (g_away_since ? now_ns() - g_away_since : 0); pthread_mutex_unlock(&g_susp_mu); return a; }
// The same stays on now_cont_ns, which counts the device's sleep (a break with the phone locked is mostly sleep), for the heat hold (thermal_capped): nothing is sampled away,
// so its calm pauses there, and a stay of the longest calm wait or more that comes back at thermal state 0 ends it. now: a now_cont_ns() taken before the call
static uint64_t g_stay_sum, g_stay_since;
static uint64_t stay_ns(uint64_t now) {
    pthread_mutex_lock(&g_susp_mu); uint64_t a = g_stay_sum + (g_away_since && now > g_stay_since ? now - g_stay_since : 0); pthread_mutex_unlock(&g_susp_mu); return a;   // g_away_since: in a stay
}
// DM_FIELD_LOG=0 writes the frame step, thread policy and long-frame lines as X1.0 did: one 40-line budget for the frame step's changes and their old reasons, no counts per
// window, no dynamic-resolution line, the thread policy read on the presenting thread with no names, no background time on a long frame. On by default (logging only)
static int field_log(void) { static int v = -1; if (v < 0) { const char *e = getenv("DM_FIELD_LOG"); v = !(e && !strcmp(e, "0")); if (!v) LOG("[nvn] DM_FIELD_LOG=0: the frame step, thread policy and long-frame lines as in X1.0"); } return v; }
// The suspend has a limit. Ocarina of Time's test 3 (baf45a97) on an iPhone 18 Pro Max froze once as Link stepped into water (presents stopped, audio went on, no [RED] line);
// the owner closed it from the app switcher and the log ended at "oe focus state -> 2/3" and "audio suspended": front_ios.m's sceneDidEnterBackground calls this on the main
// thread, and it waited with no limit for the graphics calls in progress (g_inflight_api), then mtl_drain for the present on the GPU, the present queue, the snapshot copies, a
// one-off command buffer and the last fence. With the GPU or the feedback queue stuck it never returned, so archive_background and save_sync_background after it never started (the
// cloud save of what the game had written), and the relaunch came up black. Now everything going to the background takes at most SUSP_LIMIT_NS (3 s) of the main thread: the
// graphics calls are waited for until then, and the drain runs on a thread of its own (gfx_drain_by) with every wait on its path ending at the same time (nvn_mtl.m mtl_drain_by,
// t_drain_by), the main thread waiting for it no longer (plus SUSP_GRACE_NS for the drain to say which step it was); a lock it takes has no limit, the thread does. When the limit
// comes first: "[RED] suspend: the GPU did not drain in 3 s" with the step, the freeze detector's dump on a utility queue (dm_stall_dump; the guest thread table's locks are only
// tried, but for up to a second each, which the main thread does not wait for), and the rest is skipped: the drain, the memory trim (it frees what the GPU may still read) and
// the pipeline archive's hand-over, which needs the compiler, not the GPU (a new MTL4Compiler for the next period: nvn_mtl.m mtl_arch_hold says why). The gate stays closed, so no
// submission or present starts, and the call returns: the archive's background task (periods handed over before) and the cloud save start as before.
// Coming back (on 0) after such a suspend: the drain is tried again, up to SUSP_RESUME_NS; done, graphics resume as after any suspend ("the drain ... has finished since"); not,
// the gate stays closed (nothing is submitted or presented: the game stands as it stood) with a red line, and a thread of its own tries again every second while the app stays in
// the foreground (susp_retry_main), opening the gate when a drain finishes; a stall that only outlasted the 3 s, such as a long residency commit holding the feedback queue, then
// resumes by itself instead of leaving the game frozen until the next trip to the background. Behaviour with a drain that finishes in time is unchanged
#define SUSP_LIMIT_NS 3000000000ull
#define SUSP_GRACE_NS 100000000ull
#define SUSP_RESUME_NS 1000000000ull
#define SUSP_RETRY_NS 1000000000ull
// A residency commit in the kernel this long is not waited for (susp_drain). Ocarina of Time on the iPhone 18 Pro Max (build 431d5d18): the replay thread sat 16.5 s in
// iokit_user_client_trap under res_commit (nvn_mtl.m), inside a graphics call and holding g_res_commit_mu, and going to the background waited the whole 3 s for that call and then
// went with the drain undone; iOS ended the app soon after. Every step of the drain would wait for the commit lock or for that call, and a commit still in the kernel holds g_res,
// which nothing may touch until it is back. So once such a commit has been in the kernel SUSP_COMMIT_NS, the suspend stops waiting, starts no drain, and goes to the background as
// a suspend that did not drain does (its red line names the commit); the resume and its retry do the same until the commit is back
#define SUSP_COMMIT_NS 1000000000ull
#define SUSP_LOOK_NS 100000000ull   // how often a wait for the graphics calls looks for such a commit
static int g_susp_stuck;   // under g_susp_mu: the last suspend's drain did not finish in its limit, and none has since
static int g_susp_want, g_susp_retry;   // under g_susp_mu: a resume is owed (a resume that could not drain sets it, any suspend clears it); the retry's thread runs
static uint64_t g_susp_gen;   // under g_susp_mu: suspends so far; a retry's drain begun before a suspend never opens the gate after it
static uint64_t susp_now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }   // the drain's limit's clock (nvn_mtl.m t_drain_by)
static int susp_wait_until(pthread_cond_t *cv, pthread_mutex_t *mu, uint64_t until) {   // one timed wait; 0 once until has passed
    uint64_t now = susp_now(); if (now >= until) return 0;
    uint64_t left = until - now; struct timespec ts = {(time_t)(left / 1000000000ull), (long)(left % 1000000000ull)};
    pthread_cond_timedwait_relative_np(cv, mu, &ts); return 1;
}
// The drain's thread: one at a time (g_drain_run), its result in g_drain_what (NULL: drained). A thread still held past its limit (by a lock) makes the next drain wait for it
DM_LINE(pthread_mutex_t, g_drain_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_drain_mu (g_drain_mu_line_.g_drain_mu)
static pthread_cond_t g_drain_cv = PTHREAD_COND_INITIALIZER;
static int g_drain_run; static uint64_t g_drain_by; static const char *g_drain_what;
static void *gfx_drain_main(void *arg) {
    (void)arg; pthread_setname_np("nvn suspend drain");
    pthread_mutex_lock(&g_drain_mu); uint64_t by = g_drain_by; pthread_mutex_unlock(&g_drain_mu);
    const char *what = mtl_drain_by(by);
    pthread_mutex_lock(&g_drain_mu); g_drain_what = what; g_drain_run = 0; pthread_cond_broadcast(&g_drain_cv); pthread_mutex_unlock(&g_drain_mu);
    return NULL;
}
// One wait for the drain's thread (under g_drain_mu) until until or a residency commit in the kernel SUSP_COMMIT_NS (into buf; → 1): looked at every SUSP_LOOK_NS meanwhile
static int drain_wait(uint64_t until, char *buf, size_t n) {
    while (g_drain_run) {
        if (mtl_res_commit_stuck(SUSP_COMMIT_NS, buf, n)) return 1;
        uint64_t now = susp_now(); if (now >= until) break;
        susp_wait_until(&g_drain_cv, &g_drain_mu, until - now > SUSP_LOOK_NS ? now + SUSP_LOOK_NS : until);
    }
    return 0;
}
// Drain with every wait ending at by; the caller waits no longer than by plus the grace. NULL: drained; else what did not. A residency commit that turns stuck while it waits ends
// the wait at once (*kcommit 2, buf names it): a drain is begun before the commit has been in the kernel SUSP_COMMIT_NS (the call it waits for may be the guest's SyncWait, no graphics
// call), and its thread then waits for the commit's lock with no limit (once_drain, a settle's res_commit), which the suspend need not wait the rest of its 3 s for
static const char *gfx_drain_by(uint64_t by, char *buf, size_t n, int *kcommit) {
    pthread_mutex_lock(&g_drain_mu);
    if (drain_wait(by, buf, n)) { pthread_mutex_unlock(&g_drain_mu); *kcommit = 2; return buf; }
    if (g_drain_run) { pthread_mutex_unlock(&g_drain_mu); return "an earlier drain, still held where no wait has a limit (a lock)"; }
    g_drain_run = 1; g_drain_by = by; g_drain_what = NULL;
    pthread_mutex_unlock(&g_drain_mu);
    pthread_attr_t at; pthread_attr_init(&at); pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    pthread_attr_set_qos_class_np(&at, QOS_CLASS_USER_INTERACTIVE, 0);   // the main thread waits for it
    pthread_t th; int err = pthread_create(&th, &at, gfx_drain_main, NULL); pthread_attr_destroy(&at);
    if (err) { pthread_mutex_lock(&g_drain_mu); g_drain_run = 0; pthread_mutex_unlock(&g_drain_mu); return "the drain's thread, which could not start"; }
    pthread_mutex_lock(&g_drain_mu);
    if (drain_wait(by + SUSP_GRACE_NS, buf, n)) { pthread_mutex_unlock(&g_drain_mu); *kcommit = 2; return buf; }
    const char *what = g_drain_run ? "the drain's thread, held where no wait has a limit (a lock)" : g_drain_what;
    pthread_mutex_unlock(&g_drain_mu);
    return what;
}
// The freeze detector's dump (stall.c); a build without the detector (the graphics tests) has this weak one, the graphics wait points
__attribute__((weak)) void dm_stall_dump(void) { mtl_wait_state_dump(); }
static void susp_dump(void *arg) { (void)arg; dm_stall_dump(); LOG("[nvn] suspend: dump end"); }
// The graphics calls in progress and the drain, both ending at by: NULL when done, else what was not (into buf for the calls)
// A residency commit in the kernel for SUSP_COMMIT_NS or more ends both at once: before the drain, with none started (*kcommit 1), or while the drain runs (2); buf names it
static const char *susp_drain(uint64_t by, char *buf, size_t n, int *kcommit) {
    *kcommit = 0;
    pthread_mutex_lock(&g_susp_mu);
    for (;;) {
        if (mtl_res_commit_stuck(SUSP_COMMIT_NS, buf, n)) { pthread_mutex_unlock(&g_susp_mu); *kcommit = 1; return buf; }
        uint64_t now = susp_now();
        if (!g_inflight_api || now >= by) break;
        susp_wait_until(&g_susp_cv, &g_susp_mu, by - now > SUSP_LOOK_NS ? now + SUSP_LOOK_NS : by);
    }
    int api = g_inflight_api;
    pthread_mutex_unlock(&g_susp_mu);
    if (api) { snprintf(buf, n, "%d graphics call%s in progress (a submission or a present that did not return)", api, api == 1 ? "" : "s"); return buf; }
    return gfx_drain_by(by, buf, n, kcommit);
}
// After a resume that could not drain, in the foreground with the gate closed: every SUSP_RETRY_NS, while that resume is still owed, a look that costs nothing (no graphics call in
// progress, every fence back) and only then a drain of up to SUSP_RESUME_NS (so a GPU that stays stuck gets no one-off command buffer a second; the drain's own thread is still one
// at a time). A drain done opens the gate as the resume would have; a suspend meanwhile (g_susp_want cleared, g_susp_gen moved on) ends the thread with the gate left to it
static void *susp_retry_main(void *arg) {
    (void)arg; pthread_setname_np("nvn resume retry");
    uint64_t t0 = susp_now(); int tries = 0; char buf[320];   // the commit's mark can be long (mtl_res_commit_stuck: a page-in with its progress)
    pthread_mutex_lock(&g_susp_mu);
    for (;;) {
        uint64_t until = susp_now() + SUSP_RETRY_NS;
        while (g_susp_want && g_susp_stuck && susp_wait_until(&g_susp_cv, &g_susp_mu, until)) {}
        if (!g_susp_want || !g_susp_stuck) break;
        uint64_t gen = g_susp_gen; int api = g_inflight_api;
        pthread_mutex_unlock(&g_susp_mu);
        const char *what = "";
        int kc = 0;
        if (!api && mtl_completed_fence() >= mtl_last_fence()) { tries++; what = susp_drain(susp_now() + SUSP_RESUME_NS, buf, sizeof buf, &kc); }
        pthread_mutex_lock(&g_susp_mu);
        if (!what && g_susp_want && g_susp_stuck && gen == g_susp_gen) {
            g_susp_want = 0; g_susp_stuck = 0; g_susp = 0; pthread_cond_broadcast(&g_susp_cv);
            pthread_mutex_unlock(&g_susp_mu);
            LOG("[nvn] the drain that did not finish going to the background has finished since (%.1f s after the resume, drain %d): graphics resumed", (susp_now() - t0) / 1e9, tries);
            pthread_mutex_lock(&g_susp_mu);
            break;
        }
    }
    g_susp_retry = 0;
    pthread_mutex_unlock(&g_susp_mu);
    return NULL;
}
static void susp_retry_start(void) {   // a resume that could not drain: owed from now on, and the retry's thread started unless one runs
    pthread_mutex_lock(&g_susp_mu); g_susp_want = 1; int start = !g_susp_retry; g_susp_retry = 1; pthread_mutex_unlock(&g_susp_mu);
    if (!start) return;
    pthread_attr_t at; pthread_attr_init(&at); pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    pthread_attr_set_qos_class_np(&at, QOS_CLASS_UTILITY, 0);
    pthread_t th; int err = pthread_create(&th, &at, susp_retry_main, NULL); pthread_attr_destroy(&at);
    if (err) { pthread_mutex_lock(&g_susp_mu); g_susp_retry = 0; pthread_mutex_unlock(&g_susp_mu); LOG("[RED] resume: the retry's thread could not start (%d): graphics stay suspended until the next suspend and resume", err); }
}
_Alignas(128) static struct {
    _Atomic uint64_t last_present_ns;
    _Atomic uint32_t ui_paused;     // bit 0: inactive (resign active); bit 1: suspended (background); bit 2: occluded (macOS window covered)
    _Atomic uint32_t resume_reset;  // 1 after pause/resume so first post-resume present skips stale hitch gap
    char pad[112];
} g_gov_hb_line_;
_Static_assert(sizeof(g_gov_hb_line_) == 128, "g_gov_hb_line_ must be 128 B");
static void gov_lifecycle_set(uint32_t bit, int on) {
    if (on) {
        uint32_t prev = atomic_fetch_or_explicit(&g_gov_hb_line_.ui_paused, bit, memory_order_acq_rel);
        atomic_store_explicit(&g_gov_hb_line_.resume_reset, 1u, memory_order_release);
        if (prev == 0u && dm_gov_note_lifecycle_pause) dm_gov_note_lifecycle_pause(1);
    } else {
        uint32_t prev = atomic_fetch_and_explicit(&g_gov_hb_line_.ui_paused, ~bit, memory_order_acq_rel);
        if ((prev & ~bit) == 0u) {
            atomic_store_explicit(&g_gov_hb_line_.last_present_ns, now_ns(), memory_order_relaxed);
            atomic_store_explicit(&g_gov_hb_line_.resume_reset, 1u, memory_order_release);
            if (prev != 0u && dm_gov_note_lifecycle_pause) dm_gov_note_lifecycle_pause(0);
        }
    }
}
// The scene resigns active (on 1: the app switcher, a system sheet; a swipe there kills the app without a trip to the background) or becomes active (0): only the bundled
// pipeline archive's crash guard takes it (a start that ends meanwhile is no crash of the archive); the game goes on as before
void dm_gfx_inactive(int on) { mtl_pso_guard_away(2, on); gov_lifecycle_set(1u, on); }
void dm_gfx_window_occluded(int on) { gov_lifecycle_set(4u, on); }
// The host's graceful exit begins (hle_lifecycle.c, its first step, before the waits that come before dm_gfx_suspend and before its 1.5 s fallback can end it): only the crash
// guard takes it, so a start that ends there is no crash of the archive
void dm_gfx_exiting(void) { mtl_pso_guard_away(4, 1); }
static void lean_summary(uint64_t frame, int force);
void dm_gfx_suspend(int on) {
    mtl_pso_guard_away(1, on);   // first, before any wait (the graphics calls, the drain and its 3 s limit, a resume's retry): a start that ends while the app is in the background
                                 // (swiped away, jetsam) or while a stuck drain holds it is no crash of the bundled pipeline archive
    if (on) gov_lifecycle_set(2u, 1);
    mtl_gpu_keep_suspend(on);   // the Mac's GPU clock keeper: stands down and its spin on the GPU finishes before the drain below (no-op on iOS). After a resume whose drain is still owed
                                // it may run again, but nothing is presented then, which stands it down too
    uint64_t t0 = susp_now();
    if (!on) mtl_bg_purge(0);   // before the gate opens: the textures marked purgeable going to the background are non-volatile again, the emptied ones queued for upload (nothing after a stuck drain, which marks none)
    pthread_mutex_lock(&g_susp_mu);
    if (on && !g_away_since) { g_away_since = now_ns() | 1; g_stay_since = now_cont_ns(); }
    else if (!on && g_away_since) {
        g_away_sum += now_ns() - g_away_since; g_away_since = 0;
        uint64_t c = now_cont_ns(); g_stay_sum += c > g_stay_since ? c - g_stay_since : 0; g_stay_since = 0;
    }
    int stuck = g_susp_stuck;
    if (on) { g_susp = 1; g_susp_gen++; if (g_susp_want) { g_susp_want = 0; pthread_cond_broadcast(&g_susp_cv); } }   // a resume owed is not owed in the background: the retry ends
    else if (!stuck) { g_susp = 0; pthread_cond_broadcast(&g_susp_cv); }
    pthread_mutex_unlock(&g_susp_mu);
    char buf[320];   // as susp_retry_main's
    if (!on) {
        if (stuck) {   // the last suspend did not drain: resume only once it has
            int kc = 0; const char *what = susp_drain(t0 + SUSP_RESUME_NS, buf, sizeof buf, &kc);
            if (what) {
                mtl_arch_resume();
                LOG("[RED] resume: the GPU has still not drained (%s): graphics stay suspended, nothing is submitted or presented (the picture stands); tried again every second "
                    "while in the foreground, and by the next suspend and resume", what);
                susp_retry_start();
                return;
            }
            pthread_mutex_lock(&g_susp_mu); g_susp_stuck = 0; g_susp_want = 0; g_susp = 0; pthread_cond_broadcast(&g_susp_cv); pthread_mutex_unlock(&g_susp_mu);
            LOG("[nvn] the drain that did not finish going to the background has finished since (%.0f ms now)", (susp_now() - t0) / 1e6);
        }
        gov_lifecycle_set(2u, 0);
        mtl_arch_resume(); LOG("[nvn] graphics resumed");
        return;
    }
    int kc = 0;
    const char *what = susp_drain(t0 + SUSP_LIMIT_NS, buf, sizeof buf, &kc);
    if (what) {
        pthread_mutex_lock(&g_susp_mu); g_susp_stuck = 1; pthread_mutex_unlock(&g_susp_mu);
        mtl_arch_hold();
        if (kc) LOG("[RED] suspend: not waiting for %s (at %.1f s): %s, nothing touches the residency set while it is there; the memory trim and the pipeline archive's "
                "hand-over are skipped; graphics stay suspended, nothing new is submitted; a dump follows", what, (susp_now() - t0) / 1e9,
                kc == 2 ? "the drain begun before it waits behind it, no other is started" : "no drain is started");
        else LOG("[RED] suspend: the GPU did not drain in %.0f s (at %.1f s, still waiting for %s): the rest of the drain, the memory trim and the pipeline archive's hand-over (it needs the "
            "compiler) are skipped; graphics stay suspended, nothing new is submitted; a dump follows", SUSP_LIMIT_NS / 1e9, (susp_now() - t0) / 1e9, what);
        dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), NULL, susp_dump);
        return;
    }
    pthread_mutex_lock(&g_susp_mu); g_susp_stuck = 0; pthread_mutex_unlock(&g_susp_mu);
    if (!hle_diag_on()) { uint64_t f = dm_nvn_frame_count(); if (f > 0) lean_summary(f, 1); }
    if (dm_gov_flush_cache) dm_gov_flush_cache(0);
    mtl_arch_save(0, 0); LOG("[nvn] graphics suspended: in-flight GPU work drained"); if (mtl_bg_trim_on()) dm_gfx_trim(3);
    mtl_bg_purge(1);   // after the trim: what can be made again is marked purgeable, the GPU drained and the gate closed (nvn_mtl.m, DM_NVN_BG_PURGE)
    // The pipeline archive starts writing what it holds: a process in the background may be ended without a word (iOS), and a prewarm's captures wait for a full period. Then, with the gate closed and nothing in flight, the idle caches go
    // (dm_gfx_trim: a suspended app holding less is less likely to be ended for memory; DM_BG_TRIM=0 keeps them)
}
void dm_gfx_quit(int wait_ms) { mtl_arch_save(wait_ms, 1); }
// The guest's files (hle_svc.c, DM_GUEST_FILE): the pages the game gave back punched out now instead of at the next 10 s sweep; the bytes. A binary without the SVC layer (the graphics unit tests) has this weak one
__attribute__((weak)) uint64_t dm_guest_file_trim(void) { return 0; }
__attribute__((weak)) uint64_t dm_guest_file_trim_urgent(int urgent) { (void)urgent; return dm_guest_file_trim(); }
__attribute__((weak)) int dm_gov_linked(void) { return 0; }
__attribute__((weak)) void dm_gov_tick_250ms(const dm_gov_sample_t *s) { (void)s; }
__attribute__((weak)) void dm_gov_pretick_250ms(const dm_gov_sample_t *s_preview) { (void)s_preview; }
__attribute__((weak)) void dm_gov_heartbeat_nopresent(uint64_t now_ns, uint32_t avail_mb, uint32_t footprint_mb, int th, int lp) {
    (void)now_ns; (void)avail_mb; (void)footprint_mb; (void)th; (void)lp;
}
__attribute__((weak)) void dm_gov_note_lifecycle_pause(int paused) { (void)paused; }
__attribute__((weak)) void dm_gov_set_title_id(uint64_t title_id) { (void)title_id; }
__attribute__((weak)) void dm_gov_flush_cache(int sync) { (void)sync; }
__attribute__((weak)) void nvn_hyper_gov_trim(int level) { (void)level; }
#ifndef NVN_NATIVE_SCALE_LIVE_API
__attribute__((weak)) float mtl_native_scale_ceiling(void) { return 1.0f; }
__attribute__((weak)) float mtl_native_scale_now(void) { return 1.0f; }
__attribute__((weak)) int mtl_set_native_scale_target(float target_scale) { (void)target_scale; return 0; }
__attribute__((weak)) uint32_t mtl_gov_residency_permille(void) { return 0u; }
#endif
static void nq_spare_trim(int level);
// Memory pressure (front_ios.m, front_mac.m: a dispatch source on the system's memory pressure): mtl_pressure logs it and asks the next submission to trim the graphics caches (nvn_mtl.m mtl_trim_at); the guest's files are swept here, on the caller's queue
void dm_gfx_pressure(int level) {
    dm_gov_note_os_memory_pressure(level);
    if (!mtl_pressure(level)) return;
    nq_spare_trim(level);
    uint64_t b = (level >= 2) ? dm_guest_file_trim_urgent(1) : dm_guest_file_trim();
    if (b) LOG("[mem] guest file: %.1f MB given back as holes for the memory pressure", b / 1048576.0);
}
// The trim at once: the graphics caches (mtl_trim) and the guest's files. Only with no submission open and the GPU drained, as after dm_gfx_suspend(1)'s drain
uint64_t dm_gfx_trim(int level) {
    if (nvn_hyper_gov_trim) nvn_hyper_gov_trim(level);
    nq_spare_trim(level);
    uint64_t b = mtl_trim(level), g = dm_guest_file_trim();
    if (g) LOG("[mem] guest file: %.1f MB given back as holes for the memory trim", g / 1048576.0);
    return b + g;
}
int dm_gfx_save_wait(int wait_ms) { return mtl_arch_wait(wait_ms); }
void dm_gfx_quit_begin(void) { mtl_warm_stop(); mtl_arch_save(0, 0); }   // the end's first step: no more prewarm compiles, and what the archive holds starts writing beside the drain (which can wait on a draw that compiles)
_Static_assert(DM_QUIT_ARCH_MS == MTL_QUIT_ARCH_MS, "a graceful exit gives the pipeline archive the time a quit does");
// One submission at a time: the Metal replay keeps one command buffer and one upload batch for the submission in progress (nvn_mtl.m g_cb). Fire Emblem: Three Houses initializes two queues and
// submits on both from two threads; the second submission arrived while the first was replaying and the host stopped with "submit re-entered" at the ninth frame. NVN orders work on different queues only
// through syncs and events. The continuation scheduler parks unresolved queues and serializes only ready prefixes onto this Metal queue.
// The first submission's prepare step (mtl_prepare: the prewarm and the pipeline prebuild) loads shaders and builds pipelines and submits no GPU work, so it runs under the lock but outside the
// graphics gate: inside it, going to the background meanwhile (dm_gfx_suspend, on the main thread) waited for it, minutes on a first start. It stays host work for the guest scheduler. The lock
// comes before the gate: a second submission waiting for it must not count as in flight, or the suspend waits for it while the first waits to enter the closed gate holding the lock
// The deferred acquire (hle_nvn.c, below nvnWindowAcquireTexture) as the queue sees it: a sync that holds one (fenced 4) gives the receipts it waits for to a queue wait
typedef struct acq_defer acq_defer_t;
static void acq_defer_ref(acq_defer_t *aw);
static void acq_defer_unref_take(acq_defer_t *aw, uint64_t *tk, uint64_t *nx);
static void acq_defer_snap(acq_defer_t *aw, uint64_t *tk, uint64_t *nx, uint64_t *gf);
void nvn_frame_wg_join_worker(const char *who);
void dm_thread_promote_display_qos(void);
void dm_thread_promote_display_qos_below(int max_prio);
static void nvn_hold_ring_set(uint64_t ticket, uint8_t hold);
#include "nvn_queue.inc"
NVN(nvnQueueSubmitCommands, void, NVNqueue *q, int n, const NVNcommandHandle *h) {
    dm_thread_promote_display_qos_below(44);
    ((queue_t *)q)->submits++;
    nvn_queue_submit((queue_t *)q,n,(const uint64_t *)h);
}

// Commands that only affect GPU state / only execute on the GPU: the null device only counts them (the thunk has already counted)
static void nvn_nop(void) {}
static const char *const g_nops[] = {
    "nvnCommandBufferSetPatchSize",
    "nvnCommandBufferSetShaderScratchMemory",
    "nvnCommandBufferPushDebugGroupDynamic",
    "nvnCommandBufferPopDebugGroup",
    "nvnCommandBufferInsertDebugMarkerDynamic",
    "nvnCommandBufferInsertDebugMarker",   // 13 Sentinels
    "nvnCommandBufferPushDebugGroup",      // Super Mario 3D World + Bowser's Fury (NVN 53)
    "nvnCommandBufferPushDebugGroupStatic",
    "nvnCommandBufferPopDebugGroupId",
    "nvnCommandBufferInsertDebugMarkerStatic",
};
// Audited pure-C leaf NVN functions that bypass nvn_big_entry and run directly on the caller's guest stack:
// tiny stack frame (< 128 B), zero Metal/ObjC/CoreGraphics calls, zero pool_null / dm_bigstack_caller,
// zero locks/waits/malloc/snprintf/sscanf (LOG already switches to the 512 KiB host stack via log_emit_bs).
// Excluded from direct bypass: nvnWindowGetPresentInterval (window_interval -> present_cfg / present_itv calls
// mtl_display_hz -> CGDisplayCopyDisplayMode and fps_step_cap -> mtl_has_window / thermal_capped).
static const char *const g_nvn_direct_prefixes[] = {
    "nvnBlendState", "nvnColorState", "nvnChannelMaskState", "nvnMultisampleState",
    "nvnPolygonState", "nvnDepthStencilState", "nvnVertexAttribState", "nvnVertexStreamState",
    "nvnTextureView",
    "nvnDeviceBuilder", "nvnMemoryPoolBuilder", "nvnBufferBuilder", "nvnTextureBuilder",
    "nvnSamplerBuilder", "nvnWindowBuilder", "nvnQueueBuilder", "nvnEventBuilder",
    "nvnProgramBuilder", "nvnDlssNetworkBuilder", "nvnDlssParameters", "nvnDirtyTileMapParameters",
    "nvnTexturePoolGet", "nvnSamplerPoolGet", "nvnSamplerGet",
};
static const char *const g_nvn_direct_exact[] = {
    "nvnDeviceGetTextureHandle", "nvnDeviceGetTexelFetchHandle", "nvnDeviceGetImageHandle",
    "nvnDeviceGetSeparateTextureHandle", "nvnDeviceGetSeparateSamplerHandle",
    "nvnDeviceGetTimestampInNanoseconds", "nvnDeviceGetCurrentTimestampInNanoseconds",
    "nvnDeviceGetWindowOriginMode", "nvnDeviceGetDepthMode", "nvnDeviceGetFlags",
    "nvnDeviceRegisterFastClearColor", "nvnDeviceRegisterFastClearColori", "nvnDeviceRegisterFastClearColorui",
    "nvnDeviceRegisterFastClearDepth",
    "nvnDeviceRegisterFastClearColorIndex", "nvnDeviceRegisterFastClearColoriIndex",
    "nvnDeviceRegisterFastClearColoruiIndex", "nvnDeviceRegisterFastClearDepthIndex",
    "nvnDeviceRegisterFastClearStencilIndex",
    "nvnDeviceSetIntermediateShaderCache",
    "nvnEventGetValue", "nvnEventGetMemoryPool", "nvnEventGetMemoryOffset",
    "nvnBufferGetSize", "nvnBufferGetMemoryPool", "nvnBufferGetMemoryOffset",
    "nvnTextureGetFlags", "nvnTextureGetTarget", "nvnTextureGetWidth", "nvnTextureGetHeight",
    "nvnTextureGetDepth", "nvnTextureGetLevels", "nvnTextureGetFormat", "nvnTextureGetSamples",
    "nvnTextureGetStride", "nvnTextureGetMemoryPool", "nvnTextureGetMemoryOffset",
    "nvnTextureGetStorageSize", "nvnTextureGetZCullStorageSize", "nvnTextureGetRawStorageClass",
    "nvnTextureGetSparseTileLayout", "nvnTextureGetDepthStencilMode", "nvnTextureCompare",
    "nvnSamplerCompare",
    "nvnWindowGetNativeWindow", "nvnWindowGetNumActiveTextures",
    "nvnWindowGetCrop",
};
static int nvn_is_direct_leaf(const char *name) {
    for (unsigned k = 0; k < sizeof g_nvn_direct_prefixes / sizeof *g_nvn_direct_prefixes; k++) {
        size_t len = strlen(g_nvn_direct_prefixes[k]);
        if (!strncmp(name, g_nvn_direct_prefixes[k], len)) return 1;
    }
    for (unsigned k = 0; k < sizeof g_nvn_direct_exact / sizeof *g_nvn_direct_exact; k++)
        if (!strcmp(name, g_nvn_direct_exact[k])) return 1;
    return 0;
}
__attribute__((constructor)) static void nvn_nops_register(void) {
    // Empty implementations overwrite the unimplemented stubs after the slot table is initialized; a misspelled name (not in main's name table) reports a failure and aborts at startup
    nvn_init_slots();
    for (unsigned k = 0; k < sizeof g_nops / sizeof *g_nops; k++) {
        unsigned i = 0;
        while (i < NVN_NFUNC && strcmp(nvn_names[i], g_nops[k])) i++;
        if (i == NVN_NFUNC) die("NVN empty implementation %s is not in main's name table", g_nops[k]);
        if (nvn_slot[i].fn != (void *)nvn_unimpl_entry) die("NVN %s has an implementation and is also listed as an empty implementation", g_nops[k]);
        nvn_slot[i].fn = (void *)nvn_nop;
    }
    unsigned nnop = sizeof g_nops / sizeof *g_nops;
    // Implemented functions other than command recording (nvnCommandBuffer*, tens of thousands per frame, where the host only appends records) and audited pure-C leaf functions
    // (nvn_is_direct_leaf) run on the big host stack: submit / present / object creation do Metal work, and a game thread's stack may be too small (see nvn_entry.S nvn_big_entry)
    unsigned nbig = 0, ndirect = 0;
    for (unsigned i = 0; i < NVN_NFUNC; i++)
        if (nvn_slot[i].fn != (void *)nvn_unimpl_entry && nvn_slot[i].fn != (void *)nvn_nop && strncmp(nvn_names[i], "nvnCommandBuffer", 16)) {
            if (nvn_is_direct_leaf(nvn_names[i])) { ndirect++; continue; }
            nvn_big_real[i] = nvn_slot[i].fn; nvn_slot[i].fn = (void *)nvn_big_entry; nbig++;
        }
    // DM_NVN_PROF=1: implemented functions (except unimplemented stubs and present: present includes the display-link wait and is counted separately) get a timing wrapper, used to break down the time spent in the "translation layer recording phase"
    // (installed at the game's first NVN lookup, nvn_prof_install: this constructor runs at load, before the app applies env.txt, so a switch set there was never seen)
    LOG("[nvn] null device: %u names, %u implemented (%u semantic + %u empty, %u of them on the large host stack, %u direct leaf), the other %u go to the red-reporting stub",
        NVN_NFUNC, g_nsem + nnop, g_nsem, nnop, nbig, ndirect, NVN_NFUNC - g_nsem - nnop);
}

// ---------- Window / present ----------
#define WB(b) ((win_builder_t *)(b))
NVN(nvnWindowBuilderSetDefaults, void, NVNwindowBuilder *b) { NVNdevice *dev = WB(b)->dev; memset(b, 0, sizeof(win_builder_t)); WB(b)->dev = dev; WB(b)->interval = 1; }
NVN(nvnWindowBuilderSetDevice, void, NVNwindowBuilder *b, NVNdevice *d) { WB(b)->dev = d; }
NVN(nvnWindowBuilderSetNativeWindow, void, NVNwindowBuilder *b, NVNnativeWindow w) { WB(b)->native = w; }
NVN(nvnWindowGetNativeWindow, NVNnativeWindow, const NVNwindow *w) { return ((const win_t *)w)->native; }
NVN(nvnWindowBuilderSetTextures, void, NVNwindowBuilder *b, int n, NVNtexture *const *t) {
    if (n < 0 || n > 4) { LOG("[RED] WindowBuilderSetTextures count %d", n); n = n < 0 ? 0 : 4; }
    WB(b)->ntex = n; for (int i = 0; i < n; i++) WB(b)->tex[i] = t[i];
}
// A present interval past the hardware's range (0..5: nvnDeviceGetInteger MAX_PRESENT_INTERVAL, [0x46] in the device table above) counts as 0: no vsync wait, presentation
// still capped by the present pacing. A frame-rate mod written for an emulator sets 1000 (emulators ignore it); taken raw, every present waited 1000 vsyncs and the picture froze on
// its first frames while the sound went on (reported by the S2Arm project). Both setters go through it; 0..5 unchanged
#define NVN_ITV_MAX 5
static int itv_in(int v) {
    if (v >= 0 && v <= NVN_ITV_MAX) return v;
    static int said; if (!said++) LOG("[nvn] the game asks for present interval %d, past the hardware's 0..%d (a frame-rate mod's \"no vsync\", usually): taken as 0, paced by presentation", v, NVN_ITV_MAX);
    return 0;
}
NVN(nvnWindowBuilderSetPresentInterval, void, NVNwindowBuilder *b, int v) { WB(b)->interval = itv_in(v); }
NVN(nvnWindowBuilderGetPresentInterval, int, const NVNwindowBuilder *b) { return WB(b)->interval; }   // Yoshi and the Mysterious Book (Unreal Engine 5.4) reads it back
// The swap chain's textures AcquireTexture hands out: the first nactive (SetNumActiveTextures; the rest stay the game's, unused), or all of them. Super Mario Bros. Wonder sets 2 of its 3
// (reported by the S2Arm project), which keeps one frame fewer queued than rotating through all three
static int window_active(const win_t *o) { return o->nactive > 0 && o->nactive < o->ntex ? o->nactive : o->ntex; }
// Pick the least recently acquired active texture in [0, n) and move it to the back of lru.
// Unlike a modular counter (next++ % n), changing n never collides with the just-presented image
// and always yields the oldest active slot (minimum ticket / next_ticket / avail).
static int window_image(win_t *o, int n) {
    if (n <= 0) return 0;
    int pos = 0;
    while (pos < 3 && o->lru[pos] >= n) pos++;
    int idx = o->lru[pos];
    for (int i = pos; i < 3; i++) o->lru[i] = o->lru[i + 1];
    o->lru[3] = (uint8_t)idx;
    return idx;
}
static int wa_log(void);   // DM_NVN_WIN_ACTIVE_LOG, read when the first window is made (below)
static _Atomic int g_last_win_itv = 1;   // last window present interval seen (nvn_game_present_itv, read by nvn_mtl.m link_sync / frame generation)
int nvn_game_present_itv(void) { return atomic_load_explicit(&g_last_win_itv, memory_order_relaxed); }
static int effective_win_itv_60hz(const win_t *o);
NVN(nvnWindowInitialize, NVNboolean, NVNwindow *w, const NVNwindowBuilder *b) {
    const win_builder_t *s = (const win_builder_t *)b; win_t *o = (win_t *)w; wa_log();
    memset(o, 0, sizeof *o); o->magic = MAGIC('W', 'I', 'N', 'D'); o->native = s->native; o->ntex = s->ntex; o->interval = s->interval; o->nactive = s->nactive;
    for (int i = 0; i < 4; i++) o->lru[i] = (uint8_t)i;
    atomic_store_explicit(&g_last_win_itv, effective_win_itv_60hz(o), memory_order_relaxed);
    memcpy(o->tex, s->tex, sizeof o->tex);
    LOG("[nvn] WindowInitialize swap chain %d textures (%d active), interval %d, first %dx%d format %#x", o->ntex, window_active(o), o->interval,
        o->ntex && o->tex[0] ? (int)CTX(o->tex[0])->d.width : 0, o->ntex && o->tex[0] ? (int)CTX(o->tex[0])->d.height : 0, o->ntex && o->tex[0] ? CTX(o->tex[0])->d.format : 0);
    return 1;
}
static int window_interval(const win_t *o);
NVN(nvnWindowGetPresentInterval, int, const NVNwindow *w) { return window_interval((const win_t *)w); }   // Link's Awakening reads it back every frame
// Changes of the present interval by the game: not a line for each (upstream NXNative 5cf87e305). Mario Kart World 1.8.0, once it cannot hold 60 fps on an iPhone, sets 1 → 2 → 1 on
// alternate frames (upstream: 11,614 changes in a 7-minute race, most of its log). The first 8 changes are written, then each whose count is a power of two, and tsummary writes how many
// there were in its 300 frames
static _Atomic uint64_t g_itv_changes;
static int itv_log(uint64_t n) { return n <= 8 || !(n & (n - 1)); }
static uint64_t g_itv_ra;   // the last change's caller (t_nvn)
// How many window textures a game keeps active while it runs (DM_NVN_WIN_ACTIVE_LOG=1, a diagnostic, off by default): Ocarina of Time (main+0x11e7c80, called from main+0x11e7a50)
// and Donkey Kong Bananza (main+0x157d438) switch between 2 and 3 of their 3 by their own measure, and a third texture in the rotation can add a frame of latency where 2 would
// hold the rate (NX18-X2.0 zelda-ghidra-2026-11-28.md, s2-ghidra-2026-11-28.md). On, each change of the active count is a line with its caller and the present it came at (the
// first 8, then each whose count is a power of two, as the interval's changes), and the timing summary every 300 frames gives the presents made at each count and the changes.
// Read once
static _Atomic int g_wa_log = -1;
static _Atomic uint64_t g_wa_changes, g_wa_at[5];   // changes of the active count; presents by the count active then (1, 2, 3, 4 or more; [0] unused)
static int wa_log(void) {
    int v = atomic_load_explicit(&g_wa_log, memory_order_relaxed);
    if (v >= 0) return v;
    const char *e = getenv("DM_NVN_WIN_ACTIVE_LOG"); v = e && *e && strcmp(e, "0") != 0;
    int was = -1; if (atomic_compare_exchange_strong(&g_wa_log, &was, v) && v) LOG("[nvn] DM_NVN_WIN_ACTIVE_LOG: each change of the window's active textures logged, and the presents at each count every 300 frames");
    return atomic_load_explicit(&g_wa_log, memory_order_relaxed);
}
// ra: the game's call site. nvnWindowSetNumActiveTextures runs on the big host stack (nvn_big_entry) when a game thread calls it on its own stack, and its return address is then
// the entry's (dm_bigstack_ret), so the caller comes from dm_bigstack_caller. g_wa_ra: the last change's caller (t_nvn)
static uint64_t g_wa_ra;
static void wa_change(const win_t *o, int from, int to, uint64_t ra) {
    uint64_t n = atomic_fetch_add(&g_wa_changes, 1) + 1; g_wa_ra = ra;
    if (!itv_log(n)) return;
    module_t *m = module_of((void *)(uintptr_t)ra); char nth[48] = ""; if (n > 8) snprintf(nth, sizeof nth, ", change %llu", (unsigned long long)n);
    LOG("[nvn] the game sets its window's active textures %d → %d of %d at present %llu (from %s+%#llx%s)", from, to, o->ntex, (unsigned long long)o->presents, m ? m->name : "?",
        m ? (unsigned long long)(ra - (uint64_t)(uintptr_t)m->base) : (unsigned long long)ra, nth);
}
NVN(nvnWindowSetPresentInterval, void, NVNwindow *w, int v) {
    v = itv_in(v);
    if (((win_t *)w)->interval != v) { uint64_t n = atomic_fetch_add(&g_itv_changes, 1) + 1;
        // the game's call site: on a game thread's own stack this runs on the big host stack (nvn_big_entry), and its return address is the entry's (dm_bigstack_caller)
        uint64_t ra = (uint64_t)(uintptr_t)dm_bigstack_caller(__builtin_return_address(0)); g_itv_ra = ra;
        if (itv_log(n)) { module_t *m = module_of((void *)(uintptr_t)ra); char nth[48] = ""; if (n > 8) snprintf(nth, sizeof nth, ", change %llu", (unsigned long long)n);
            LOG("[nvn] the game sets present interval %d → %d (from %s+%#llx%s)", ((win_t *)w)->interval, v, m ? m->name : "?", m ? (unsigned long long)(ra - (uint64_t)m->base) : 0ULL, nth); } }
    ((win_t *)w)->interval = v;
    atomic_store_explicit(&g_last_win_itv, effective_win_itv_60hz((const win_t *)w), memory_order_relaxed);
}
NVN(nvnWindowSetCrop, void, NVNwindow *w, int x, int y, int ww, int hh) {
    win_t *o = (win_t *)w; int v[4] = {x, y, ww, hh};
    if (memcmp(o->crop, v, sizeof v)) LOG("[nvn] WindowCrop %d,%d %dx%d", x, y, ww, hh);
    memcpy(o->crop, v, sizeof v);
}
NVN(nvnWindowGetCrop, void, const NVNwindow *w, NVNrectangle *r) {   // Bayonetta 3 reads it back every few frames; before any SetCrop it is the whole first texture, as NVN starts it
    const win_t *o = (const win_t *)w;
    if (o->crop[2] > 0 && o->crop[3] > 0) { r->x = o->crop[0]; r->y = o->crop[1]; r->width = o->crop[2]; r->height = o->crop[3]; return; }
    r->x = r->y = 0; r->width = o->ntex && o->tex[0] ? (int)CTX(o->tex[0])->d.width : 0; r->height = o->ntex && o->tex[0] ? (int)CTX(o->tex[0])->d.height : 0;
}
static void trow(uint64_t f, const char *name, double v);
static void set_time_constraint(uint64_t period_ns);
static void rt_comp_tick(uint64_t period_ns);
static double g_rt_comp_ms;   // Currently declared real-time computation amount (ms; 0 = not declared)
static double g_rt_period_ms;
static pthread_t g_rt_th; static char g_rt_name[64];   // the thread the time-constraint policy was last set on, and its name (a guest thread's is its handle and name, hle_thread.c)
DM_LINE(pthread_mutex_t, g_rt_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_rt_mu (g_rt_mu_line_.g_rt_mu)
static mach_port_t g_rt_port;   // the thread the policy was last set on (g_rt_th), with a send right of our own; 0 = none
static _Atomic uint64_t g_acq_moves;   // acquires on another thread than the acquire before
static _Atomic uint64_t g_rt_over;     // main-thread frames whose CPU time exceeded declared g_rt_comp_ms
static _Atomic uint64_t g_rt_frame_ns;   // the present thread's real-time period (rt_period_ns at the acquire, whether or not DM_RT=0), which the replay threads declare (nvn_rtw_tick); 0 = none yet
static nvn_rtw *g_rtw[4]; static int g_nrtw;   // the replay threads whose time-constraint policy is set (nvn_rtw_tick), under g_rt_mu: the thread policy line reads each
static void th_name(pthread_t th, char *out, size_t n) { out[0] = 0; pthread_getname_np(th, out, n); if (!out[0]) snprintf(out, n, "thread %#x", (unsigned)pthread_mach_thread_np(th)); }
static void dr_line(uint64_t frame);
static void drs_gpu_tick(uint64_t frame); static void drs_gpu_summary(char *out, size_t n);   // GPU headroom (DM_DRS_GPU_TARGET), below dr_line
static int rt_on(void);
static void sleep_until_ns(uint64_t dl);
static uint64_t present_period(const win_t *o);
static uint64_t rt_period_ns(const win_t *o, uint64_t period);
static int present_itv(const win_t *o);
static int present_unpaced(const win_t *o);
static int link_wait(const win_t *o, uint64_t timeout_ns);
__attribute__((weak)) void dm_main_yield_stats(uint64_t *n, uint64_t *ns) { *n = 0; *ns = 0; }   // The host's hle_thread.c provides the ground truth; 0 in graphics unit tests
__attribute__((weak)) uint32_t dm_guest_work_qos(unsigned *count) { if (count) *count = 0; return QOS_CLASS_UNSPECIFIED; }
__attribute__((weak)) void dm_guest_work_qos_counts(unsigned *ui, unsigned *in, unsigned *ut, unsigned *other) { if (ui) *ui = 0; if (in) *in = 0; if (ut) *ut = 0; if (other) *other = 0; }
__attribute__((weak)) void dm_thread_promote_display_qos(void) {}
__attribute__((weak)) void dm_thread_promote_display_qos_below(int max_prio) { (void)max_prio; }
int mtl_probe_ramp_on(void);   // nvn_mtl.m: DM_FSTEP_PROBE_RAMP (default on; ab with DM_AB)
int mtl_fstep_gpu_retry_on(void);   // nvn_mtl.m: DM_FSTEP_GPU_RETRY (default on; ab with DM_AB)
__attribute__((weak)) void dm_yield_top(char *out, size_t n) { if (n) snprintf(out, n, "-"); }   // hle_thread.c: the threads that yielded most since the last call; none in graphics unit tests
__attribute__((weak)) void dm_thread_acquire_mark(void) {}   // hle_thread.c: the calling guest thread acquires the window texture, so DM_YIELD_STORM=sleep leaves its storms spinning; nothing in graphics unit tests
__attribute__((weak)) void dm_thread_display_wait(int entering) { (void)entering; }   // hle_thread.c: the calling guest thread blocks for the display (1) or is back (0); nothing in graphics unit tests
// The acquire's waits for the display block the acquiring guest thread as a kernel wait does on Horizon, so a same-core handoff that made it runnable lets its waker go there
// (hle_thread.c dm_thread_display_wait). Only a wait that really blocks counts: the display link's ticks, the host's own 60 Hz clock, a snapshot ring slot, the present queue's
// return of the texture (each calls nvn_acquire_block just before it blocks: nvn_mtl.m for the link and the present queue). An acquire that waits for nothing (the frame is behind)
// keeps the core, and its waker stays held as on Horizon. Entered at most once an acquire; the acquire's return leaves it. g_acq_blocks counts the acquires that blocked (threads line)
// The game's nvnQueueFinish and nvnSyncWait are kernel waits on Horizon too (the GPU's syncpoint), and take the same path as a GPU wait (gpu_wait_begin, t_acq_in 2;
// hle_thread.c dm_thread_gpu_wait): the replay's encoding of the work (nvn_queue.inc nvn_sync_wait), the GPU's signal of the fence (nvn_mtl.m mtl_wait_at) and, after a present
// with snapshots off, the present queue's processing of its ticket (present_wait_at), each just before it blocks. Luigi's Mansion 3's render thread ('CommandQueue', priority 30,
// core 1) finishes its queue before each present, and after the acquire was marked it still held 'worker core 1' 871 ms of every second, at 16,581 polls a second, with no
// acquire blocking (the finish had waited out the GPU and the last present). g_gpu_wait_blocks counts the finishes and sync waits that blocked (threads line)
__attribute__((weak)) void dm_thread_gpu_wait(int entering) { (void)entering; }   // hle_thread.c: the calling guest thread blocks for the GPU (1) or is back (0); nothing in graphics unit tests
static __thread int t_acq_in, t_acq_blocked;   // t_acq_in: 1 inside an acquire, 2 inside the game's queue finish or sync wait
static _Atomic uint64_t g_acq_blocks, g_gpu_wait_blocks;
void nvn_acquire_block(void) {
    if (!t_acq_in || t_acq_blocked) return;   // not inside an acquire or the game's GPU wait (the suspend's flush, a host thread's wait), or already blocked in this one
    t_acq_blocked = 1; atomic_fetch_add_explicit(t_acq_in == 1 ? &g_acq_blocks : &g_gpu_wait_blocks, 1, memory_order_relaxed);
    if (t_acq_in == 1) dm_thread_display_wait(1); else dm_thread_gpu_wait(1);
}
// Not under the deterministic clock, as the acquire (whether the GPU wait blocks depends on the host's load), and not inside another such wait. Returns whether it began one
static int gpu_wait_begin(void) { if (t_acq_in || dm_detclock_enabled()) return 0; t_acq_in = 2; return 1; }
static void gpu_wait_end(int began) { if (!began) return; t_acq_in = 0; if (t_acq_blocked) { t_acq_blocked = 0; dm_thread_gpu_wait(0); } }   // runnable before the game's code runs again
__attribute__((weak)) void dm_thread_cpu(char *out, size_t n, double secs) { (void)secs; if (n) snprintf(out, n, "-"); }   // hle_thread.c: guest-thread CPU by Switch priority band since the last call
__attribute__((weak)) void dm_wake_stats(char *out, size_t n, double secs) { (void)secs; if (n) snprintf(out, n, "-"); }   // hle_thread.c: the host's wake sources per second since the last call (sleeps, handoff polls)
void mtl_res_stats(char *out, size_t n); int mtl_fwire_stats(char *out, size_t n);
void mtl_barrier_stats(uint64_t *skip, uint64_t *full);
extern uint32_t mtl_present_qos(void);
DM_LINE(_Atomic uint64_t, g_frame);
#define g_frame (g_frame_line_.g_frame)
static _Atomic uint64_t g_acq_wait_ns, g_pq_wait_ns;   // Accumulated display-link wait / wait for the present queue to return the texture inside acquire (with a snapshot present, for its copy to run on the GPU: mtl_present_wait_texture), recorded per frame at present (there can be several acquires within one frame)
static uint64_t g_fs_start, g_fs_wait, g_fs_away;   // frame step (fstep_tick): when the first acquire after a present returned (the frame's start, 0 = none yet), its pacing wait, and away_ns then
uint64_t dm_nvn_frame_count(void) { return g_frame; }
// The frame workgroup (the host's frame_wg.c; profile key frame_wg, DM_FRAME_WG=1 / 0 overriding it; off for every game): one work interval, finished just before the acquire's pacing
// wait and started just after it, once per frame, with the frame's deadline (docs/reference/frame-rate.md, A frame deadline told through a work interval). The acquiring thread joins
// when its time-constraint policy is first set on it (set_time_constraint_comp; while armed, every thread's first acquire sets it, so an acquire that moves to another thread
// takes the policy and joins there too), the replay threads at their first declaration (rtw_declare), so it needs DM_RT on: with DM_RT=0 it is not armed and nothing is called.
// Only a thread that joined calls start or finish (frame_wg.c counts the other frames as skipped). The graphics unit tests link no AudioToolbox: these stand-ins do nothing
// (t_nvn_framewg links counting ones)
__attribute__((weak)) int dm_frame_wg_join(const char *who) { (void)who; return -1; }
__attribute__((weak)) void dm_frame_wg_end(void) {}
__attribute__((weak)) void dm_frame_wg_begin(uint64_t period_ns) { (void)period_ns; }
__attribute__((weak)) void dm_frame_wg_counts_read(dm_frame_wg_counts *c) { memset(c, 0, sizeof *c); }
__attribute__((weak)) void dm_frame_wg_request_rearm(void) {}
__attribute__((weak)) void dm_frame_wg_poll_rearm(void) {}
__attribute__((weak)) uint64_t dm_frame_wg_rearm_count(void) { return 0; }
DM_LINE(_Atomic uint64_t, g_rt_reapply_gen, 0);
#define g_rt_reapply_gen (g_rt_reapply_gen_line_.g_rt_reapply_gen)
DM_LINE(_Atomic uint64_t, g_rt_reapply_cnt, 0);
#define g_rt_reapply_cnt (g_rt_reapply_cnt_line_.g_rt_reapply_cnt)
void nvn_rt_request_reapply(void) { atomic_fetch_add_explicit(&g_rt_reapply_gen, 1, memory_order_acq_rel); }
uint64_t nvn_rt_reapply_count(void) { return atomic_load_explicit(&g_rt_reapply_cnt, memory_order_relaxed); }
static void set_time_constraint_comp_ex(uint64_t period_ns, uint64_t comp_ns, int force);
static int rt_comp_fixed_ms(void);
#ifndef DM_GAME_RRT_EXPLICIT
#define DM_GAME_RRT_EXPLICIT 0
#endif
#ifndef DM_GAME_FWG_EXPLICIT
#define DM_GAME_FWG_EXPLICIT 0
#endif
static int frame_wg_mode(const char *e, int dflt) { return e && *e ? *e != '0' : dflt; }   // DM_FRAME_WG: 1 on, 0 off; unset or empty, the profile's
static int frame_wg_pick(const char *e, int profile, int explicit_key, int is_ios, const char **src) {
    if (e && *e) { if (src) *src = "DM_FRAME_WG"; return *e != '0'; }
    if (explicit_key) { if (src) *src = "game profile frame_wg"; return profile != 0; }
    if (is_ios) { if (src) *src = "the iOS default"; return 1; }
    if (src) *src = "game profile frame_wg";
    return profile != 0;
}
static int frame_wg_on(void) {
    static _Atomic int v = -1; int c = atomic_load_explicit(&v, memory_order_relaxed); if (c >= 0) return c;
    const char *e = getenv("DM_FRAME_WG"), *src = NULL;
    int want = frame_wg_pick(e, DM_GAME_FRAME_WG, DM_GAME_FWG_EXPLICIT, TARGET_OS_IPHONE, &src), on = want && rt_on(), was = -1;
    if (atomic_compare_exchange_strong(&v, &was, on) && want) {
        if (on) LOG("[nvn] frame workgroup (%s): the acquiring thread tells each frame's start and deadline through a work interval; it and the replay threads join it", src);
        else LOG("[nvn] frame workgroup (%s) needs DM_RT on: not armed (DM_RT=0)", src); }
    return atomic_load_explicit(&v, memory_order_relaxed);
}
// DM_FRAME_WG_PERIOD=<ms> (with the frame workgroup armed; NX18-X2.0 gpu-clock-collapse.md): every frame's deadline is this period at any present interval, where it is otherwise
// the real-time period (33.3 ms at the game's interval 2). The hypothesis it tests: iOS picks the lowest GPU clock that meets the deadline it is told, and at interval 2 it is told
// 33 ms, so a game that flips 1 <-> 2 never sees its clock come back. The present thread's time-constraint period and the replay threads' (g_rt_frame_ns) follow it too: a policy
// re-declared at 33.3 ms on each flip beside a 16.7 ms workgroup would tell the scheduler two deadlines, and a device A/B showed the workgroup alone at the interval's deadline
// does not hold the clock. Declaring the shorter deadline at a longer interval is what rt_period_ns already does for a frame step's hold (TOTK's step to the efficiency cores).
// The pacing stays the game's interval. Valid 8 to 34: 8, 11, 16 and 33 name 120, 90, 60 and 30 Hz's period (16 is 16.667 ms); any other value is milliseconds as written.
// Unset, out of range or without the workgroup: 0, nothing changes
uint64_t nvn_frame_wg_period_parse(const char *e) {
    if (!e || !*e) return 0;
    char *end; double ms = strtod(e, &end);
    if (end == e || *end || !(ms >= 8 && ms <= 34)) return UINT64_MAX;   // refused
    static const int hz[] = {120, 90, 60, 30};
    for (unsigned i = 0; i < sizeof hz / sizeof *hz; i++) if (ms == 1000 / hz[i]) return 1000000000ull / (uint64_t)hz[i];
    return (uint64_t)(ms * 1e6 + 0.5);
}
static uint64_t frame_wg_period(void) {
    static _Atomic int64_t v = -1; int64_t c = atomic_load_explicit(&v, memory_order_relaxed); if (c >= 0) return (uint64_t)c;
    const char *e = getenv("DM_FRAME_WG_PERIOD"); uint64_t p = nvn_frame_wg_period_parse(e); int64_t was = -1, want = p == UINT64_MAX ? 0 : (int64_t)p;
    if (p && !frame_wg_on()) want = 0;
    if (atomic_compare_exchange_strong(&v, &was, want) && p) {
        if (p == UINT64_MAX) LOG("[RED] [nvn] DM_FRAME_WG_PERIOD=%s: refused (milliseconds, 8 to 34; 16 is 60 Hz's 16.667): the frame deadline stays the real-time period", e);
        else if (!want) LOG("[nvn] DM_FRAME_WG_PERIOD=%s: ignored, the frame workgroup is not armed (it needs DM_FRAME_WG=1 and DM_RT on)", e);
        else LOG("[nvn] frame workgroup deadline (DM_FRAME_WG_PERIOD=%s): %.3f ms a frame at any present interval (at the game's interval 2 it would be 33.333 ms); the present thread's and the replay threads' time-constraint period follow it, the pacing stays the game's interval",
                 e, p / 1e6);
    }
    return (uint64_t)atomic_load_explicit(&v, memory_order_relaxed);
}
static _Atomic uint64_t g_wg_longer;   // frames the workgroup started with DM_FRAME_WG_PERIOD's deadline shorter than their own real-time period (the game at a longer interval)
static void frame_wg_line(uint64_t frame) {   // every 300 frames while armed
    static dm_frame_wg_counts p; dm_frame_wg_counts c; dm_frame_wg_counts_read(&c);
    static uint64_t pl; const uint64_t wp = frame_wg_period(), lg = atomic_load_explicit(&g_wg_longer, memory_order_relaxed);
    char dl[128] = ""; if (wp) snprintf(dl, sizeof dl, "; deadline %.3f ms (DM_FRAME_WG_PERIOD), %llu of the frames at a longer present interval", wp / 1e6, (unsigned long long)(lg - pl));
    LOG("[nvn] frame workgroup up to frame %llu: intervals started %llu, finished %llu (%llu past the deadline); skipped %llu frames (acquired on a thread that is not a member); errors start %llu, finish %llu (last %d)%s",
        (unsigned long long)frame, (unsigned long long)(c.started - p.started), (unsigned long long)(c.finished - p.finished), (unsigned long long)(c.late - p.late), (unsigned long long)(c.skipped - p.skipped),
        (unsigned long long)(c.start_err - p.start_err), (unsigned long long)(c.finish_err - p.finish_err), c.last_err, dl);
    p = c; pl = lg;
}
extern uint64_t g_t0_ns;   // Host process start point (main.c; same base as the UIMSG timestamps)
// The acquire thread's real-time policy, checked once a frame on that thread (DM_POWER_DETAIL, logging only): frames checked, and of them those where the thread ran as a standard thread
// (policy not POLICY_RR, as xnu's fail-safe leaves a real-time thread that ran too long without blocking) or below priority 97. Only on the thread the policy was set on (g_rt_th, with
// a computation declared): a thread the acquire moved to, or one whose thread_policy_set failed, never had the policy, and its frames are not demotions. Its own port from
// pthread_mach_thread_np, which makes no send right (mach_thread_self would leak one a frame). The thread policy line and the power tick read them
static _Atomic uint64_t g_acq_chk, g_acq_dem;
int dm_power_detail_on(void);
static void acq_demote_check(void) {
    static uint64_t last = UINT64_MAX; uint64_t f = atomic_load_explicit(&g_frame, memory_order_relaxed);
    if (f == last || !rt_on()) return;   // once a frame: acquire can run more than once in one
    if (!dm_power_detail_on()) {
        if (!dm_gov_is_active() || (f & 31u) != 0u) return;
    }
    last = f;
    if (!(g_rt_comp_ms > 0) || !pthread_equal(g_rt_th, pthread_self())) return;   // no policy set on this thread (both written on the acquiring thread, set_time_constraint_comp)
    thread_extended_info_data_t xi; mach_msg_type_number_t xc = THREAD_EXTENDED_INFO_COUNT;
    if (thread_info(pthread_mach_thread_np(pthread_self()), THREAD_EXTENDED_INFO, (thread_info_t)&xi, &xc) != KERN_SUCCESS) return;
    atomic_fetch_add_explicit(&g_acq_chk, 1, memory_order_relaxed);
    if (xi.pth_policy != POLICY_RR || xi.pth_curpri < 97) atomic_fetch_add_explicit(&g_acq_dem, 1, memory_order_relaxed);
}
// A window's present tickets (ticket, next_ticket, last_pres) and its deferred acquire (pending_acq): the present and acquire threads can differ. Taken before nq_mu, never inside it
static pthread_mutex_t g_win_tk_mu = PTHREAD_MUTEX_INITIALIZER;
// DM_NVN_ACQ_NEXT (on by default): an acquired image's sync is the GPU end of the present after the image's last one, as Horizon's (nvnWindowAcquireTexture)
static int acq_next_on(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("DM_NVN_ACQ_NEXT"); on = !e || atoi(e) != 0; if (!on) LOG("DM_NVN_ACQ_NEXT=0: an acquired image's sync is the commits at the acquire (the old acquire fence)"); }
    return on;
}
static __thread int t_fwg_joined;    // per-thread guard: dm_frame_wg_join is called at most once per thread
static _Atomic int g_acq_wg_replay;  // 1 when steady-state acquires come from generic job-pool workers so 'NVN queue replay' drives frame_wg intervals
static void rt_release_orphaned_main(void);
static int acquirer_is_job_worker(void) {
    char nm[64];
    th_name(pthread_self(), nm, sizeof nm);
    return nvn_is_generic_job_worker_name(nm);
}
// The acquire's display waits (pacing): the display link's ticks for the present interval, or the image's slot time on the host's clock, the screen-depth and snapshot-ring waits,
// the frame workgroup's end before them and optional deferred begin period (*wg_begin_ns) so callers start the workgroup interval after acq_ticket_wait. at: the image's slot time (avail);
// rtp / rtp_own: the acquire's real-time period (DM_FRAME_WG_PERIOD's, and its own). Returns the time it spent pacing (the frame step's g_fs_wait). Run by the acquire, or for a deferred
// acquire by the wait that takes it over (acq_defer_settle), with t_acq_in set by the caller
static uint64_t acq_pace(win_t *o, uint64_t at, uint64_t rtp, uint64_t rtp_own, uint64_t *wg_begin_ns) {
    int det = dm_detclock_enabled();
    uint64_t now = det ? guest_ns() : now_ns(), wait = at > now ? at - now : 0, pace_ns = 0;
    int wgb = 0; uint64_t period = 0;
    if (!det) {
        period = present_period(o);
        static uint64_t wg_frame = UINT64_MAX; uint64_t wf = atomic_load_explicit(&g_frame, memory_order_relaxed);
        int own_wg = !acquirer_is_job_worker() && !atomic_load_explicit(&g_acq_wg_replay, memory_order_relaxed);
        wgb = frame_wg_on() && own_wg && wf != wg_frame;   // the frame workgroup: one interval a frame (acquire can run more than once in one)
        if (wgb) { wg_frame = wf; dm_frame_wg_end(); }   // the frame before ends at its pacing wait
        uint64_t p0 = now_ns(); int snap = mtl_snap_on();
        o->follow = 1;   // the beat paces this frame only where the branches below wait for the slot time (nvn_pace_follow)
        if (present_unpaced(o)) {}   // present interval 0: no vsync wait (below); only the free texture the ticket wait below gives
        else if (snap && mtl_link_active() && mtl_link_stalled()) { o->follow = 0; if (wait) sleep_until_ns(at); }   // present snapshots (nvn_mtl.m) while the display link is silent (the window in the background or covered):
            // frames are dropped as fast as they come and nothing frees a ring slot later, so the texture's slot time paces the game: unpaced, Breath of the Wild ran 3 to 4.5 times real time there.
            // Otherwise snapshots take the display link's wait below like any present. The wait for a free ring slot (mtl_snap_acquire_wait) alone did not pace: the link takes frames in
            // order and drops all but the newest two, and a dropped frame frees its slot, so Donkey Kong Bananza at the 30 fps cap ran 43-65 fps of game time and dropped about 110 of every 300 frames
        else if (mtl_link_active()) { if (!link_wait(o, period ? 2 * period : 33333333ull)) { o->follow = 0; if (wait) sleep_until_ns(at); } }   // DM_PRESENT_LINK: pacing fully follows the display link (wait for the present interval's display-link ticks when running fast, go immediately when behind); our own 60 Hz clock is only the fallback when no display-link tick arrives
        else { o->follow = 0; if (wait) sleep_until_ns(at); }
        pace_ns = now_ns() - p0;
    } else {   // DM_DETCLOCK_PACE=1 (used by the screenshot gate): while the guest clock advances per frame, each frame's wall clock is no shorter than one step -- frame count and in-game time are deterministic, and the background loading thread has at least one step of wall clock available per frame;
               // When the machine is fully loaded frames only get slower and the background only gets more wall clock, so the picture captured at "the Nth frame after the message" is independent of load
        static int pace = -1; static uint64_t step, last;
        if (pace < 0) { const char *e = getenv("DM_DETCLOCK_PACE"), *d = getenv("DM_DETCLOCK"); step = d ? strtoull(d, 0, 0) : 0; pace = e && atoi(e) && step; }
        if (pace) { if (last && now_ns() < last + step) sleep_until_ns(last + step); last = now_ns(); }
    }
    pace_ns += mtl_snap_acquire_wait();   // ring capacity is waited for at acquire, where the game does not hold its present lock
    uint64_t wg_ns = 0;
    if (!det && wgb) {
        if (rtp_own > rtp) atomic_fetch_add_explicit(&g_wg_longer, 1, memory_order_relaxed);
        wg_ns = rtp ? rtp : period ? period : 16666667ull;
    }
    if (wg_begin_ns) *wg_begin_ns = wg_ns;
    else if (wg_ns) dm_frame_wg_begin(wg_ns);   // fallback if caller does not defer begin past acq_ticket_wait
    atomic_fetch_add_explicit(&g_acq_wait_ns, wait, memory_order_relaxed);
    uint64_t woke = wait ? now_ns() : at;
    trow(g_frame, "@late_ms", woke > at ? (woke - at) / 1e6 : 0);   // a display-link tick can wake the acquire before the slot
    return pace_ns;
}
// The previous present of this texture has not yet been processed by the present thread (display cannot keep up, a whole swapchain round behind): wait for it to be returned before the game draws into it
static void acq_ticket_wait(uint64_t tk) { if (tk) { uint64_t w0 = now_ns(); nvn_queue_present_wait(tk); atomic_fetch_add_explicit(&g_pq_wait_ns, now_ns() - w0, memory_order_relaxed); } }
static void acq_display_leave(void) { t_acq_in = 0; if (t_acq_blocked) { t_acq_blocked = 0; dm_thread_display_wait(0); } }   // back from the display: runnable before the game's code runs again
static void acq_frame_start(uint64_t pace_ns) { if (!g_fs_start) { g_fs_start = now_ns(); g_fs_wait = pace_ns; g_fs_away = away_ns(); } }   // the frame starts when the first acquire wait after a present returns: on a display-link tick when on time

// ---------- Deferred acquire (DM_NVN_ACQ_DEFER, on by default; upstream c17a54984, a hand port) ----------
// On Horizon nvnWindowAcquireTexture returns the image at once, and the wait until the display has let it go is the returned sync's: nvnSyncWait on the CPU or nvnQueueWaitSync
// on the GPU. The host's acquire waited itself (the display link's ticks for the present interval, the image's own last present). A game that times its CPU frame across the acquire
// and only then waits on the acquire's sync counted that wait as CPU time: Super Mario Bros. Wonder – Nintendo Switch 2 Edition's sead::GameFrameworkNx (main+0x1bba10) acquires
// before it records the frame and waits on the sync in waitDrawDone_; after one slow frame its interval controller (main+0x1bbee0, interval set at main+0x1bc1f0) saw every frame
// take 33 ms with the wait, set present interval 2 and never stepped back to 1 (the owner's iPhone 18 Pro Max: 30 fps from 13 s in).
// Deferred, the acquire picks the image, takes over its own last present (tk) and the present after it (nx) at once, before a present thread can present the image again, and hands
// the rest to the sync (fenced 4, acq_defer_t): the first nvnSyncWait on it runs the acquire's waits exactly as the acquire did (acq_pace, the ticket wait) and then waits for the
// GPU part of the old sync (nx's GPU end, else the commits when the wait ended, or at the acquire once the game has submitted since). A queue wait on it (nvnQueueWaitSync, a command buffer's WaitSync) does not run the pacing: the queue
// waits for the image's last present to give its texture back and for the GPU part (nvn_queue.inc nq_snapshot_sync), and a wait nobody took on the CPU runs at the window's next
// acquire, so each frame still takes one display wait. NX 18 differs from upstream: it defers only once the game has waited on an acquire's sync on the CPU with a timeout
// (acq_sync_waited, g_acq_armed): a game that never does keeps the acquire's wait exactly as before; a null sync (nvnQueueAcquireTexture, NVN 53), and the deterministic clock,
// keep it too. A poll (timeout 0) or a finite wait on a deferred acquire whose wait has not run runs it whole (what the acquire took before), not upstream's non-blocking readiness
// checks. Frame generation, present repeat and snapshots are present-side and unchanged; a frame cap (Battery Saver's 30, the heat ladder's 30 fps rung) is read by the pacing when
// it runs, so it caps as before. Lock order: g_win_tk_mu, then nq_mu, then g_acq_mu (a leaf: nothing is taken inside it)
struct acq_defer {
    win_t *win;            // the window, NULL once the wait has run or the window was finalized
    int idx, want_next, state;   // state 0 not run, 1 running, 2 done; want_next: the image had no next present at the acquire, so the window's next present of another image becomes it
    unsigned refs;         // the window's pending_acq, the sync (fenced 4) and each thread waiting on it
    uint64_t at, tk, nx, gf, rtp, rtp_own, subs;   // the image's slot time; its own last present and the present after it (receipts it owns); the commits (at the acquire, then when the wait ended if the game submitted nothing since: subs); the real-time period
};
static pthread_mutex_t g_acq_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_acq_cv = PTHREAD_COND_INITIALIZER;
static _Atomic int g_acq_armed;   // the game waited on an acquire's sync on the CPU with a timeout: acquires with a sync defer from then on
static _Atomic uint64_t g_acq_deferred, g_acq_drained;   // deferred acquires; of them, the waits the window's next acquire ran (no CPU wait took them)
static int acq_defer_on(void) {
    static int on = -1;
    if (on < 0) { const char *e = getenv("DM_NVN_ACQ_DEFER"); on = !e || atoi(e) != 0; if (!on) LOG("DM_NVN_ACQ_DEFER=0: the acquire takes its display wait itself, also for a game that waits on the acquire's sync on the CPU"); }
    return on;
}
// The acquires' syncs as set (pointer and fence), for acq_sync_waited: the last four, while not armed
static struct { _Atomic uintptr_t s; _Atomic uint64_t fence; } g_acq_sync_rec[4]; static _Atomic unsigned g_acq_sync_n;
static void acq_sync_note(const sync_t *s) {
    if (atomic_load_explicit(&g_acq_armed, memory_order_relaxed) || !acq_defer_on()) return;
    unsigned k = atomic_fetch_add_explicit(&g_acq_sync_n, 1, memory_order_relaxed) & 3;
    atomic_store(&g_acq_sync_rec[k].s, 0); atomic_store(&g_acq_sync_rec[k].fence, s->fence); atomic_store(&g_acq_sync_rec[k].s, (uintptr_t)s);
}
static void acq_sync_waited(const sync_t *o, uint64_t timeout) {
    if (!timeout || (o->fenced != 2 && o->fenced != 3) || atomic_load_explicit(&g_acq_armed, memory_order_relaxed) || !acq_defer_on()) return;
    for (int k = 0; k < 4; k++) if (atomic_load(&g_acq_sync_rec[k].s) == (uintptr_t)o && atomic_load(&g_acq_sync_rec[k].fence) == o->fence) {
        int was = 0;
        if (atomic_compare_exchange_strong(&g_acq_armed, &was, 1))
            LOG("[nvn] the game waits on its acquired image's sync on the CPU (nvnSyncWait): from its next acquire the acquire returns at once and its display wait is that wait's, as on the console (DM_NVN_ACQ_DEFER=0 keeps it in the acquire)");
        return;
    }
}
static void acq_defer_ref(acq_defer_t *aw) { pthread_mutex_lock(&g_acq_mu); aw->refs++; pthread_mutex_unlock(&g_acq_mu); }
// Drops a reference; with the last one the receipts it still holds go to the caller (*tk, *nx), to be released under nq_mu or with nvn_queue_present_release
static void acq_defer_unref_take(acq_defer_t *aw, uint64_t *tk, uint64_t *nx) {
    *tk = *nx = 0;
    pthread_mutex_lock(&g_acq_mu);
    int last = !--aw->refs;
    if (last) { *tk = aw->tk; *nx = aw->nx; }
    pthread_mutex_unlock(&g_acq_mu);
    if (last) free(aw);
}
static void acq_defer_unref(acq_defer_t *aw) { uint64_t tk, nx; acq_defer_unref_take(aw, &tk, &nx); nvn_queue_present_release(tk); nvn_queue_present_release(nx); }
static void acq_defer_snap(acq_defer_t *aw, uint64_t *tk, uint64_t *nx, uint64_t *gf) { pthread_mutex_lock(&g_acq_mu); *tk = aw->tk; *nx = aw->nx; *gf = aw->gf; pthread_mutex_unlock(&g_acq_mu); }
// Runs a deferred acquire's waits once, on the first thread to come (the game's nvnSyncWait, the window's next acquire); one that comes while they run waits for them.
// Returns whether this call waited
static int acq_defer_settle(acq_defer_t *aw) {
    int waited = 0;
    pthread_mutex_lock(&g_acq_mu);
    while (aw->state == 1) { waited = 1; pthread_cond_wait(&g_acq_cv, &g_acq_mu); }
    if (aw->state == 2) { pthread_mutex_unlock(&g_acq_mu); return waited; }
    aw->state = 1;
    win_t *o = aw->win; const uint64_t at = aw->at, tk = aw->tk, rtp = aw->rtp, rtp_own = aw->rtp_own;
    pthread_mutex_unlock(&g_acq_mu);
    uint64_t pace_ns = 0;
    if (o) {   // the same waits, in the same order, as an acquire that does not defer (deferral is off under the deterministic clock, so t_acq_in is 1)
        if (frame_wg_on() && !t_fwg_joined && !acquirer_is_job_worker()) { t_fwg_joined = 1; char nm[64]; th_name(pthread_self(), nm, sizeof nm); dm_frame_wg_join(nm); }
        t_acq_in = 1;
        uint64_t wg_ns = 0;
        pace_ns = acq_pace(o, at, rtp, rtp_own, &wg_ns);
        acq_ticket_wait(tk);
        waited |= t_acq_blocked;
        acq_display_leave();
        if (wg_ns) dm_frame_wg_begin(wg_ns);   // start workgroup interval after swapchain ticket wait finishes
    }
    uint64_t gf = mtl_last_fence(), rel;
    pthread_mutex_lock(&g_acq_mu);
    rel = aw->tk; aw->tk = 0;
    // No present after the image's last one yet: the commits now, as the acquire's sync was after its waits, but only while the game has submitted nothing since the acquire. A wait
    // after the game recorded and submitted its frame (Wonder's waitDrawDone_) took the commits of that frame too, so the CPU waited for the GPU to finish the frame it had just
    // submitted (every frame with DM_NVN_ACQ_NEXT=0, where nx is always 0): the acquire's commits then, as upstream c17a54984 keeps them
    if (!aw->nx && atomic_load_explicit(&nq_stat_submits, memory_order_relaxed) == aw->subs) aw->gf = gf;
    aw->want_next = 0; aw->win = NULL; aw->state = 2;
    pthread_cond_broadcast(&g_acq_cv);
    pthread_mutex_unlock(&g_acq_mu);
    nvn_queue_present_release(rel);
    if (o) acq_frame_start(pace_ns);
    return waited;
}
// A deferred acquire on this window whose waits no CPU wait took (the game waited on its sync on the GPU only, or not at all): they run at the next acquire, so each frame still
// takes one display wait. Before the window lets it go, so a present meanwhile can still become its next present
static void acq_defer_drain(win_t *o) {
    pthread_mutex_lock(&g_win_tk_mu);
    acq_defer_t *aw = o->pending_acq; if (aw) acq_defer_ref(aw);
    pthread_mutex_unlock(&g_win_tk_mu);
    if (!aw) return;
    pthread_mutex_lock(&g_acq_mu); int run = aw->state == 0; pthread_mutex_unlock(&g_acq_mu);
    if (run) atomic_fetch_add_explicit(&g_acq_drained, 1, memory_order_relaxed);
    acq_defer_settle(aw);
    pthread_mutex_lock(&g_win_tk_mu);
    int mine = o->pending_acq == aw; if (mine) o->pending_acq = NULL;
    pthread_mutex_unlock(&g_win_tk_mu);
    if (mine) acq_defer_unref(aw);   // the window's reference
    acq_defer_unref(aw);
}
static void acq_defer_start(win_t *o, int idx, NVNsync *s, uint64_t rtp, uint64_t rtp_own) {
    acq_defer_t *aw = calloc(1, sizeof *aw);
    if (!aw) die("deferred acquire allocation failed");
    aw->win = o; aw->idx = idx; aw->rtp = rtp; aw->rtp_own = rtp_own; aw->refs = 2;   // the window's and the sync's
    aw->subs = atomic_load_explicit(&nq_stat_submits, memory_order_relaxed); aw->gf = mtl_last_fence();   // until the wait has run: the commits so far (a queue wait on the sync meanwhile)
    uint64_t drop = 0;
    pthread_mutex_lock(&g_win_tk_mu);
    if (idx < 4) { aw->at = o->avail[idx]; aw->tk = o->ticket[idx]; aw->nx = o->next_ticket[idx]; o->ticket[idx] = 0; o->next_ticket[idx] = 0; }   // taken over here: a present meanwhile cannot release them
    if (!acq_next_on()) { drop = aw->nx; aw->nx = 0; }
    aw->want_next = !aw->nx && aw->tk && acq_next_on();
    o->pending_acq = aw;
    pthread_mutex_unlock(&g_win_tk_mu);
    nvn_queue_present_release(drop);
    nvn_sync_set_acq((sync_t *)s, (uintptr_t)aw);
    atomic_fetch_add_explicit(&g_acq_deferred, 1, memory_order_relaxed);
}
// nvnSyncWait on a deferred acquire's sync: the acquire's waits (if no one has run them yet), then the GPU part of its sync, with what is left of the timeout
static NVNsyncWaitResult acq_sync_wait(const sync_t *o, uint64_t timeout) {
    acq_defer_t *aw = (acq_defer_t *)(uintptr_t)nvn_sync_ref_acq(o);
    if (!aw) return sync_wait_plain(o, timeout);   // fenced again meanwhile
    uint64_t t0 = now_ns();
    int waited = acq_defer_settle(aw);
    pthread_mutex_lock(&g_acq_mu); uint64_t nx = aw->nx, gf = aw->gf; pthread_mutex_unlock(&g_acq_mu);
    sync_t t = {MAGIC('S', 'Y', 'N', 'C'), 0, 0};
    if (nx) nvn_sync_set_present(&t, nx);   // the GPU end of the present after the image's last one (DM_NVN_ACQ_NEXT)
    else if (gf) { t.fenced = 2; t.fence = gf; }
    uint64_t el = now_ns() - t0, rem = timeout == UINT64_MAX ? UINT64_MAX : el >= timeout ? 0 : timeout - el;
    NVNsyncWaitResult r = sync_wait_plain(&t, rem);
    nvn_sync_release(&t);
    acq_defer_unref(aw);
    return r == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED && waited ? NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED : r;
}
NVN(nvnWindowAcquireTexture, NVNwindowAcquireTextureResult, NVNwindow *w, NVNsync *s, int *idx) {
    win_t *o = (win_t *)w;
    acq_defer_drain(o);
    pthread_mutex_lock(&g_win_tk_mu);
    *idx = window_image(o, window_active(o));
    // Vsync blocks here (real-device NVN: when all textures in the swapchain are waiting for display, wait for the next one to be released), not in present -- the game often calls present while holding a lock
    uint64_t at = *idx >= 0 && *idx < 4 ? o->avail[*idx] : 0;
    pthread_mutex_unlock(&g_win_tk_mu);
    int det = dm_detclock_enabled();
    uint64_t rtp = 0, rtp_own = 0;
    { static pthread_t acq_th; if (!pthread_equal(acq_th, pthread_self())) { if (acq_th) atomic_fetch_add_explicit(&g_acq_moves, 1, memory_order_relaxed); acq_th = pthread_self(); } }   // rt_policy_line counts them
    dm_thread_acquire_mark();   // every acquire, not only when the pthread changes: a new acquirer can reuse an exited guest thread's pthread_t (a TLS read and a compare)
    dm_thread_promote_display_qos();
    dm_tcore_sample(DM_TCORE_MAIN, atomic_load_explicit(&g_frame, memory_order_relaxed));   // the threads line's core placement (at most once a frame)
    if (!det) {   // Register the acquire thread as a time-constraint thread (no longer registered only when it "arrived early": it must also declare itself when it is constantly behind in the hot state)
        static uint64_t rt_period; uint64_t period = present_period(o); rtp = rt_period_ns(o, period); rtp_own = rtp;
        if (rtp) { uint64_t wp = frame_wg_period(); if (wp) rtp = wp; }   // DM_FRAME_WG_PERIOD: one deadline at any interval (the policy, the replay threads' and the workgroup's)
        if (rtp) atomic_store_explicit(&g_rt_frame_ns, rtp, memory_order_relaxed);
        if (acquirer_is_job_worker()) {
            // Generic work-stealing job-pool workers return immediately to the pool after acquire/defer and run
            // arbitrary decompression/physics/streaming tasks; giving them Mach RT or frame_wg causes RT preemption
            // of audio/replay/encode followed by XNU RT fail-safe throttling on pool barriers. Release any prior boot
            // splash RT owner and let 'NVN queue replay' drive frame_wg intervals instead.
            rt_release_orphaned_main();
            atomic_store_explicit(&g_acq_wg_replay, 1, memory_order_relaxed);
        } else {
            atomic_store_explicit(&g_acq_wg_replay, 0, memory_order_relaxed);
            static __thread int wg_seen; int wg_new = rtp && !wg_seen && frame_wg_on(); if (wg_new) wg_seen = 1;   // the frame workgroup: each thread that acquires gets the policy, and joins, at its first acquire
            if (rtp && (rt_period != rtp || wg_new)) { rt_period = rtp; set_time_constraint(rtp); }   // (otherwise an acquire that moved to a thread with the same period would only ever skip)
            rt_comp_tick(rtp);
            {
                static __thread uint64_t t_rt_reapply_seen;
                uint64_t rgen = atomic_load_explicit(&g_rt_reapply_gen, memory_order_acquire);
                if (rtp && rt_on() && t_rt_reapply_seen != rgen) {
                    t_rt_reapply_seen = rgen;
                    int f = rt_comp_fixed_ms();
                    uint64_t cns = f > 0 ? (uint64_t)f * 1000000ull : g_rt_comp_ms > 0 ? (uint64_t)(g_rt_comp_ms * 1e6) : 2000000ull;
                    set_time_constraint_comp_ex(rtp, cns, 1);
                }
            }
            if (rtp) acq_demote_check();
        }
    }
    if (s && !det && atomic_load_explicit(&g_acq_armed, memory_order_relaxed) && acq_defer_on()) { acq_defer_start(o, *idx, s, rtp, rtp_own); return NVN_WINDOW_ACQUIRE_TEXTURE_RESULT_SUCCESS; }
    // The waits below give the core away when they block (nvn_acquire_block). Not under the deterministic clock: its waits are the DM_DETCLOCK_PACE floor (a host wall-clock
    // floor that gives the loader time, not a display wait) and the present queue's return, and whether either blocks depends on the host's load; marked then, whether a
    // same-core waker is let go at the acquire or held until the acquirer's next guest wait would too, and the screenshot gate's capture with it. Never marked, as before
    t_acq_in = !det;
    uint64_t wg_ns = 0;
    uint64_t pace_ns = acq_pace(o, at, rtp, rtp_own, &wg_ns);
    uint64_t tk = 0, nx = 0;
    pthread_mutex_lock(&g_win_tk_mu);
    if (*idx < 4) { tk = o->ticket[*idx]; nx = o->next_ticket[*idx]; o->ticket[*idx] = 0; o->next_ticket[*idx] = 0; }   // taken over here: a present meanwhile cannot release them
    pthread_mutex_unlock(&g_win_tk_mu);
    acq_ticket_wait(tk); nvn_queue_present_release(tk);
    acq_display_leave();
    if (wg_ns) dm_frame_wg_begin(wg_ns);   // start workgroup interval after swapchain ticket wait finishes
    // The sync: Horizon hands an image back once the compositor has taken the next present in its place, so the GPU has finished the frame after the image's last one. Games that
    // pace their CPU-written per-frame data by this sync alone (Xenoblade Chronicles 3, Xenoblade DE: constants in two slots that alternate by frame) need that frame done, not
    // whatever the replay had committed at this call (mtl_last_fence() can trail what the game submitted while the queue worker is behind, or over-wait with three images).
    // DM_NVN_ACQ_NEXT (on by default): the sync is the GPU end of that next present (nvn_sync_set_present); =0, or before an image has a next present: the commits so far, as before
    if (s) {
        if (nx && acq_next_on()) nvn_sync_set_present((sync_t *)s, nx);
        else { nvn_sync_release((sync_t *)s); ((sync_t *)s)->fenced = 2; ((sync_t *)s)->fence = mtl_last_fence(); }   // the commits before this point (fenced 2: an acquire sync, for the wait ledger)
        acq_sync_note((const sync_t *)s);   // a CPU wait on it arms the deferred acquire (acq_sync_waited)
    }
    if (nx) nvn_queue_present_release(nx);
    acq_frame_start(pace_ns);
    return NVN_WINDOW_ACQUIRE_TEXTURE_RESULT_SUCCESS;
}
// The older API (NVN 53, Super Mario 3D World + Bowser's Fury): the queue waits for the texture on the GPU and no sync object is handed out. The host replays in submission order, so later commands already come after earlier presents; the same as WindowAcquireTexture without a sync object
NVN(nvnWindowFinalize, void, NVNwindow *w) {
    win_t *o=(win_t *)w; uint64_t drop[9]; int nd=0;
    pthread_mutex_lock(&g_win_tk_mu);
    acq_defer_t *aw=o->pending_acq; o->pending_acq=NULL;
    for(int i=0;i<4;i++) { drop[nd++]=o->ticket[i]; drop[nd++]=o->next_ticket[i]; o->ticket[i]=0; o->next_ticket[i]=0; }
    o->last_pres=0;
    pthread_mutex_unlock(&g_win_tk_mu);
    if(aw) {   // a deferred acquire not waited for: let go of it (one running finishes first); a wait on its sync later finds it done
        pthread_mutex_lock(&g_acq_mu);
        while(aw->state==1) pthread_cond_wait(&g_acq_cv,&g_acq_mu);
        if(aw->state==0) { aw->state=2; aw->win=NULL; aw->want_next=0; drop[nd++]=aw->tk; aw->tk=0; pthread_cond_broadcast(&g_acq_cv); }
        pthread_mutex_unlock(&g_acq_mu);
        acq_defer_unref(aw);
    }
    for(int i=0;i<nd;i++) nvn_queue_present_release(drop[i]);
}
NVN(nvnQueueAcquireTexture, NVNqueueAcquireTextureResult, NVNqueue *q, NVNwindow *w, int *idx) {
    (void)q; return h_nvnWindowAcquireTexture(w, NULL, idx) == NVN_WINDOW_ACQUIRE_TEXTURE_RESULT_SUCCESS ? (NVNqueueAcquireTextureResult)0 : (NVNqueueAcquireTextureResult)1;
}

// Frame boundary: on each present, print / write to disk the call count of each NVN function for this frame
static uint64_t g_prev[NVN_NFUNC];
static FILE *g_tsv;
static void dump_frame(void) {
    static int inited, nframes = 3, calls = 1;
    if (!inited) {
        inited = 1;
        const char *e = getenv("DM_NVN_FRAMES"); if (e) nframes = atoi(e);
        const char *c = getenv("DM_NVN_TSV_CALLS"); if (c) calls = atoi(c);   // 0 = write only the @ timing rows (pulling files from a real device has a size limit, and the call-count rows take about 2/3)
        const char *t = getenv("DM_NVN_TSV"); if (t && *t && !(g_tsv = fopen(t, "w"))) LOG("[RED] cannot open %s", t);   // an empty value (set but empty) is off: no fopen("") attempt
        if (g_tsv) fprintf(g_tsv, "# kind: nvn-per-frame  value = call count when name is an NVN function name; names starting with @ are timing probes (ms / count)\nframe\tname\tvalue\n");
    }
    uint64_t total = 0; unsigned nfn = 0;
    char line[8192]; size_t o = 0; line[0] = 0;
    if (!nvn_counting()) { if (!g_frame) LOG("[nvn] call counts off (DM_NVN_COUNT=1 turns them on)"); g_frame++; cs_dump(); goto counts_done; }
    for (unsigned i = 0; i < NVN_NFUNC; i++) {
        uint64_t c = atomic_load(&nvn_slot[i].cnt), d = c - g_prev[i];
        g_prev[i] = c;
        if (!d) continue;
        total += d; nfn++;
        if (g_tsv && calls) fprintf(g_tsv, "%llu\t%s\t%llu\n", g_frame, nvn_names[i], d);
        if (g_frame <= (uint64_t)nframes && o < sizeof line - 96) o += snprintf(line + o, sizeof line - o, " %s=%llu", nvn_names[i] + 3, d);
    }
    if (g_tsv) fflush(g_tsv);
    if (g_frame <= (uint64_t)nframes) LOG("[nvn] %s %llu: %u functions %llu calls |%s", g_frame ? "frame" : "init", g_frame, nfn, total, line);
    else if (g_frame % 300 == 0) LOG("[nvn] frame %llu: %u functions %llu calls", g_frame, nfn, total);
    g_frame++; cs_dump();
counts_done:
    // Every 300 frames read resident memory and hand it to the graphics layer to print the memory readout line (mtl_mem_stat, low frequency, capped). Memory watchdog: when resident memory exceeds the cap, log a failure and exit on its own. On by default only on the Mac host (24 GB: runaway host memory
    // drags the whole machine into a kernel panic, which happened twice with other programs on the same machine), or set for tests with DM_MEM_CAP_GB=<integer>; the player's iOS app has no cap (exiting before the system kills it is pointless and only adds another kind of crash)
    if (g_frame % 300 == 0) {
        static long cap = -1; if (cap < 0) { const char *e = getenv("DM_MEM_CAP_GB"); cap = e ? atol(e) : DM_MEM_CAP_DEFAULT_GB; }
        if (hle_diag_on() || cap > 0) {
            task_vm_info_data_t vi; mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
            if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &cnt) == KERN_SUCCESS) {
                unsigned long long mb = (unsigned long long)(vi.phys_footprint >> 20);
                if (hle_diag_on()) { void mtl_mem_stat(unsigned long long, unsigned long long); mtl_mem_stat(g_frame, mb); }
                if (cap > 0 && mb > (unsigned long long)cap * 1024) { LOG("[RED] memory watchdog: resident %llu MB over the limit of %ld GB (frame %llu), exiting", mb, cap, (unsigned long long)g_frame); _exit(86); }
            }
        }
        if (hle_diag_on()) { void mtl_ghost_stat(unsigned long long); mtl_ghost_stat(g_frame); }   // the finalized-texture table's line beside it (nvn_mtl.m): puts, thrash, evictions and their cost per frame
    }
    dm_guest_frame_tick();   // Deterministic guest clock (DM_DETCLOCK, host hle_os.c): each present advances a fixed step; a no-op when not enabled
    dm_cheats_present();   // Atmosphère cheat files (hle_cheats.c): enabled cheats apply once per presented frame; the ~60 Hz idle thread only covers gaps
}
// ---------- Timing instrumentation (per-frame rows written to DM_NVN_TSV: frame / @metric / value; every 300 frames a summary of p50 / p95 / max) ----------
#define TWIN 300
static double g_tw[6][TWIN]; static unsigned g_tn[6];
static double g_pres_iv[TWIN]; static unsigned g_presn;   // Present interval (ms; -1 = dropped by the system, 0 = no reading)
static double g_pres_exp[TWIN], g_pres_exp_last;   // how long that frame should have stayed on screen (ms, pres_expect_ms); the last one for slow_emit
// The hold (60 Hz vsyncs) each present was given, by physical present-queue ticket (g_pq_in, set when nq_worker calls mtl_present). On-screen intervals are read 8 tickets late,
// so each is judged against the holds of its own tickets even across window recreations (multi-NRO) or background discard: with the frame step at 2 vsyncs every frame stays 33.3 ms, which is not a dropped frame
#define HOLD_RING 64
static _Atomic uint8_t g_hold_ring[HOLD_RING];
static uint8_t g_prev_hold;   // previous present's hold on the game thread (long-frame log)
static void nvn_hold_ring_set(uint64_t ticket, uint8_t hold) { atomic_store_explicit(&g_hold_ring[ticket % HOLD_RING], hold, memory_order_relaxed); }
static int fstep_hz(void);
static int fstep_t120(void), fstep_kv(void);   // below: a frame step in ticks of 1/120 s (40 fps)
static const char *fps40_refused(void);       // below: why 40 fps cannot be shown now (NULL = it can)
static _Atomic int g_heat_40;   // the heat ladder's 40 fps rung (R3) is on (heat_sample, after each sample; fps_step_cap reads it)
static _Atomic int g_fs_cap;    // the frame step's cap the last present took (fps_step_cap): a cap of 40 is the clock rescue's and the GPU headroom's target
static double pres_expect_ms(uint64_t n) {   // the interval between presents n - 1 and n shows frame n - 1: the display link holds it for its own present's hold, the Mac pacer spaces present n by n's, so the larger of the two
    int a = atomic_load_explicit(&g_hold_ring[n % HOLD_RING], memory_order_relaxed);
    int b = atomic_load_explicit(&g_hold_ring[(n - 1) % HOLD_RING], memory_order_relaxed);
    int k = a > b ? a : b;
    double held = (k ? k : 1) * 1000.0 / fstep_hz(), tgt = 1000.0 / mtl_fps_target();   // at least one frame period of the target (33.3 ms when the game itself asks for 30)
    return held > tgt ? held : tgt;
}
// The on-screen interval between presents n - 1 and n (ms), from their presented times a and b (both > 0). With frame generation (DM_FRAMEGEN) a real frame whose generated frame
// took its tick is shown one tick later (mtl_presented_shift, nvn_framegen.inc), which comes out here: a switch between generated and real frames reads as the two ticks the game
// held, not as a late frame of three and a short one of one, though a picture was on screen at every tick. The same as a - b while frame generation is off (nvn_obj.h; t_framegen_dlss
// checks it on a shifted ticket, the one after it, an unshifted pair and with frame generation off)
double pres_shifted_ms(uint64_t n, double a, double b) { return ((a - mtl_presented_shift(n)) - (b - mtl_presented_shift(n - 1))) * 1e3; }
__attribute__((weak)) double dm_brightness_now(void) { return -1; }
__attribute__((weak)) void dm_perf_present(double iv_ms) { (void)iv_ms; }   // Default (unit tests); strong definition in the host's diag.c: always-on performance record perf.txt
uint64_t dm_nvn_sub_cpu_ns(void) { return atomic_load(&g_cum_sub_cpu_ns); }   // Cumulative CPU nanoseconds of submit (excluding present)
__attribute__((weak)) int dm_thermal_now(void) { return -1; }   // Default (Mac); overridden by iOS front_ios.m   // default (Mac); the strong definition in the iOS front end front_ios.m overrides it
__attribute__((weak)) int dm_low_power_now(void) { return 0; }
__attribute__((weak)) void dm_state_report(int domain, const char *label) { (void)domain; (void)label; }   // the host's state_report.m (StateReporting); nothing in the graphics tests   // Low Power Mode (iOS front_ios.m); off on the Mac
// The power state for the power detail line (nvn_power.h nvn_pd_power_text): battery level and charging state, Low Power Mode; → bit 1 when the battery is known, bit 2 Low Power Mode.
// Strong definitions in front_ios.m (UIDevice, cached on the main thread) and front_mac.m (IOPowerSources); this default (unit tests) knows neither
__attribute__((weak)) int dm_power_source(int *pct, int *state, int *lpm) { *pct = -1; *state = 0; *lpm = 0; return 0; }
// DM_POWER_DETAIL: the power detail line after each power line, on unless =0 (front_ios.m turns battery monitoring on only then)
int dm_power_detail_on(void) { static int on = -1; if (on < 0) { const char *e = getenv("DM_POWER_DETAIL"); on = !(e && *e == '0'); } return on; }
// Per-frame ring for the long-frame log (GPU time only arrives 8 frames late, so store first and judge later)
#define LFN 16
typedef struct { uint64_t f; double fr, nv, t_s, make_ms, up_mb, up_ms, bg_ms; unsigned pso, lib, up, rup, hy, hold, ui; nvn_lft lft; double sw[2], sc[2], ss[2]; uint64_t pin[2], flt[2], fpin, fflt, pf[PF_N]; char sop[720]; } lf_rec;   // pin / flt: page-ins and faults during the scopes; fpin / fflt: the process's in the frame   // sw / sc / ss: the submit scopes' wall, CPU and kernel ms, [0] replay [1] game thread (g_lfs)   // hy: draws with a hybrid (pulling) pipeline; hold: the vsyncs the frame was made under; bg_ms: of fr, the time suspended (away_ns); ui: front_ui then; lft: the replay's split (nvn_lft.h)
static lf_rec g_lf[LFN];
// What the front end had over the game when a frame was made (diagnostics only: nothing is decided on it). FRONT_MENU: its own menu was open or still closing (the iPhone's
// in-game menu, a menu of the Mac's menu bar: front.h dm_front_menu_now); FRONT_AWAY: the app was not in focus (dm_focus_now() != 1: Control Center, a notification pulled
// down, another window key on the Mac, on the way to the background). On the iPhone the system draws over the game on the same GPU in both (on the Mac out of focus another
// window is in front, which may draw or not: the tag says only what the state was, scripts/devlog.py words it so): 13 Sentinels on an iPhone 18 Pro Max had
// game frames at 19-56 ms of GPU time against about 7 ms, and bursts of dropped frames, while the player used the in-game menu, and 17-23 ms after losing focus, and nothing in the
// log told those frames from the game's own. The long-frame line of such a frame ends with "(in-game menu open)", "(not in focus)" or both, and the 300-frame timing and
// on-screen lines say how many of their frames were made so (front_ui_note); scripts/devlog.py keeps them apart. A long frame is judged 8 frames after it was made (its GPU
// time is back by then), and the state of both moments counts: the system's drawing lands on the frames around a change, not on one. Two or three atomic loads a frame while nothing is over
// the game (hle_oe.c keeps the menu's half-second tail without a clock read once it is over). The weak default is for the graphics unit tests, which link no host; dm_focus_now's
// is in nvn_mtl.m
enum { FRONT_MENU = 1, FRONT_AWAY = 2 };
__attribute__((weak)) int dm_front_menu_now(void) { return 0; }
int dm_focus_now(void);
static unsigned front_ui(void) { return (dm_front_menu_now() ? FRONT_MENU : 0u) | (dm_focus_now() != 1 ? FRONT_AWAY : 0u); }
static unsigned g_ui_tw[2], g_ui_pw[2];   // frames of the current timing window / presents of the current on-screen window made under FRONT_MENU, FRONT_AWAY
static void front_ui_count(unsigned n[2], unsigned ui) { n[0] += (ui & FRONT_MENU) != 0; n[1] += (ui & FRONT_AWAY) != 0; }
static const char *front_ui_tag(unsigned ui) { return (ui & 3) == 3 ? " (in-game menu open, not in focus)" : ui & FRONT_MENU ? " (in-game menu open)" : ui & FRONT_AWAY ? " (not in focus)" : ""; }
static void front_ui_note(char *b, size_t cap, const unsigned n[2]) {   // a window line's tail: nothing when no frame of it was made under either (scripts/devlog.py RX_UI)
    if (n[0] || n[1]) snprintf(b, cap, "; in-game menu open %u frames, not in focus %u frames", n[0], n[1]); else if (cap) *b = 0;
}
__attribute__((weak)) void dm_longframe_note(const char *what) { LOG("[longframe] %s", what); }   // Default (graphics unit tests); the strong definition in the host's diag.c adds scene context and writes perf.txt
extern void mtl_create_ns(uint64_t *lib_ns, uint64_t *pso_ns); extern void mtl_hybrid_stats(uint64_t *draws, uint64_t *made, uint64_t *none); extern uint64_t mtl_upload_bytes(void); extern void mtl_pkg_stats(uint64_t *uploads, uint64_t *reuploads);
static const char *const g_tname[6] = {"frame time", "frame work", "NVN submit+present", "GPU", "translation layer recording", "translation layer submit"};
static void tpush(int k, double v) { g_tw[k][g_tn[k]++ % TWIN] = v; }
// Thermal attribution (iOS DM_HEAT): per-frame GPU milliseconds are kept in a separate ring, taking the mean / p95 "since the last read" (at most the last HRN frames), without interfering with the timing summary's 300-frame window
#define HRN 1024
static double g_hr[HRN]; static uint64_t g_hn, g_hn_read;
static int dcmp(const void *a, const void *b);
void nvn_gpu_recent(double *avg, double *p95, unsigned *n) {
    uint64_t hi = g_hn, lo = g_hn_read > hi ? hi : g_hn_read; if (hi - lo > HRN) lo = hi - HRN; g_hn_read = hi;
    unsigned c = (unsigned)(hi - lo); static double v[HRN]; double s = 0;
    for (unsigned i = 0; i < c; i++) { v[i] = g_hr[(lo + i) % HRN]; s += v[i]; }
    qsort(v, c, sizeof *v, dcmp); *n = c; *avg = c ? s / c : -1; *p95 = c ? v[(c * 95) / 100 < c ? (c * 95) / 100 : c - 1] : -1;
}
static int dcmp(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return (x > y) - (x < y); }
// Power over the window since the last summary, for the whole process: CPU energy (task_energy in nJ, Apple silicon), CPU time (100% = one core) and the share of it on performance cores,
// wakeups per second (interrupt / out of platform idle), GPU time per second, thermal state, and the guest threads that yielded most (hle_thread.c);
// GPU: the host's own count first, how long per second the Metal 4 queue's command buffers (the game's submissions and segments, uploads, presents, one-off command buffers)
// kept the GPU busy, their GPU start-to-end intervals with overlaps counted once (nvn_mtl.m mtl_gpu_busy_ns). The line used to give only task_power_info's
// gpu_energy.task_gpu_utilisation, which iOS leaves at 0 for an app: 'GPU 0.0 ms/s' in every window of the iPhone 18 Pro Max's logs (13 Sentinels, Luigi's Mansion 3), so a
// GPU-bound window could not be told from an idle one. The system's count follows only where it moved in the window (the Mac fills it). The busy time is about 1000 ms/s at
// most, not exactly: an interval counts in the window its feedback handler ran in, so a long command buffer across the window's edge can put a window a little over. The timing line's GPU is another
// measure: per frame, the sum of that frame's game command buffers' intervals (mtl_gpu_ms), without presents and uploads;
// then render-target traffic per frame (attachment load / store bytes, passes that load and store everything, stores saved by DM_NVN_UNWRITTEN_DC) and guest-thread CPU by Switch priority
// The power detail line (DM_POWER_DETAIL, on unless =0), after the power line of the same window (secs long): CPU energy, clock and time by core type, the time threads waited for a
// core (nvn_power.h), the battery and Low Power Mode (the thermal state is on the power line). show 0 (the power line's first call) only takes the baseline; a part the platform lacks is said once
static void power_detail(uint64_t frame, double secs, int show) {
    static nvn_pd prev; static int have, told, rus_told;
    if (!dm_power_detail_on()) return;
    nvn_pd cur; int ok = nvn_pd_read(&cur);
    if (!show) { have = ok; if (ok) prev = cur; return; }
    char cs[256] = "", ps[160] = "";
    if (ok && have) nvn_pd_text(cs, sizeof cs, &prev, &cur, secs);
    else if (!ok && !rus_told) { rus_told = 1; snprintf(cs, sizeof cs, "CPU by core type: not on this platform"); }
    have = ok; if (ok) prev = cur;
    int pct, st, lpm, known = dm_power_source(&pct, &st, &lpm);
    nvn_pd_power_text(ps, sizeof ps, known, pct, st, lpm, &told);
    if (*cs || *ps) LOG("[nvn] power detail up to frame %llu: %s%s%s", (unsigned long long)frame, cs, *cs && *ps ? "; " : "", ps);
}
// The power tick (DM_POWER_DETAIL, on unless =0; logging only): a short line each second of presenting for the whole session, to time a drop of the clocks the 300-frame power line
// spreads over 5 to 10 s: CPU energy, CPU time, its share on performance cores and each cluster's clock (nvn_power.h nvn_pd_tick_text), the frame rate, GPU time per second two ways,
// and the acquiring thread's demoted frames (acq_demote_check). GPU time: the sum of each frame's command buffers' GPU time (mtl_gpu_ms, which counts overlapping command buffers twice
// and arrives about 8 frames late), and the union of the frames' spans from first GPU start to last GPU end (mtl_gpu_span, which counts gaps inside a frame): both approximate, and
// both of the game's frames only, beside the power line's busy time (mtl_gpu_busy_ns: every command buffer of its window merged, uploads and presents too). A frame whose GPU time was not in 8 frames later is left out of both, and a frame whose GPU start
// or end is unset or whose span is over 1 s is left out of the union (nvn_power.h nvn_pd_span_add; the first tick of Ocarina of Time's iPhone test 3 read 42,556,079 ms/s there)
static double g_tick_gpu_ms, g_tick_span_ms; static uint64_t g_tick_span_end;   // the present thread's, since the last tick
static void tick_gpu(double ms, int span, uint64_t g0, uint64_t g1) {
    if (ms >= 0) g_tick_gpu_ms += ms;
    if (span) nvn_pd_span_add(&g_tick_span_ms, &g_tick_span_end, g0, g1);
}
void mtl_perf_profile_watch(void);   // nvn_mtl.m: the performance profile line, and again on each change
void mtl_gpu_probe_tick(void); int mtl_gpu_probe_line(char *out, size_t n);   // nvn_mtl.m: a GPU probe every other tick; the power window's probes (0: none)
// The render scale's live setter (heat ladder step 4, NX18-X2.0 heat-ladder.md §8.1; nvn_heat.h nvn_scale): the player's Render scale (DM_RENDER_SCALE as the loader wrote it to
// state +0x10), the heat ladder's resolution factor (85%, 70%) and the GPU clock rescue's (0.75 for 3 s), each set by its owner alone and composed by nvn_heat_scale with its
// 0.5 floor, so the two never write over each other. The game's lever, worked out once:
//   SCALE_LIVE     a build whose render-scale stubs also read the host's factor at state +0x14 (LIVE_SCALE in its fixups table, loader.c dm_live_scale_stub: Breath of the Wild,
//                  Tears of the Kingdom): +0x14 = the composed scale over the player's (nvn_scale_live). Under a fixed Render scale the stubs multiply it in; at Render scale
//                  1.0 they take the lower of it and the game's own dynamic scale, so a heat step never raises the resolution; a factor back at 1.0 gives the game's own
//                  scale again at the stubs' next run (Breath of the Wild's apply block runs every time its dynamic-resolution method does). 0 until the first change: the
//                  stubs as before. This lever takes both the resolution rungs (85% and 70%, those that lower the player's scale: heat_sample) and the GPU clock rescue
//   SCALE_FIXED    a build whose render-scale stub reads +0x10 alone (no LIVE_SCALE in its fixups table: a Breath of the Wild or Tears of the Kingdom build from before it, or a
//                  stub with no live factor, such as Hades II's size set once at layer creation): +0x10 = the composed scale, for the rescue alone (as before this step), which
//                  only a stub that reads +0x10 every frame follows; no resolution rung (dm_heat_can: below 1.0 it replaces the game's own dynamic scale, heat-ladder.md §12)
//   SCALE_STRETCH  the Mario Kart World engine family (profile heat_gpu_stretch on: Mario Kart World, Donkey Kong Bananza, Splatoon Raiders): no game patch, the GPU time its own
//                  dynamic resolution reads from its counter reports stretched by 1 / scale² of the heat and rescue factors (nvn_scale_stretch; nvn_mtl.m post_run, anchored at
//                  each submission's end, never before the submissions before it nor later than it was), so the game lowers its own resolution. DM_HEAT_GPU_STRETCH=k85,k70[,k_rescue] sets the stretches
//                  (nvn_heat_stretch_parse). This lever takes both the resolution rungs (85% and 70%) and the GPU clock rescue
// Each change of the composed scale is a [heat] render scale line. Lock order: g_heat_mu (heat_sample calls it under it) before g_scale_mu
__attribute__((weak)) int dm_render_scale_stub(void) { return 0; }   // loader.c; the graphics unit tests have no game
__attribute__((weak)) int dm_live_scale_stub(void) { return 0; }   // loader.c: the stubs also read state +0x14 (LIVE_SCALE)
void mtl_gpu_stretch_set(double k);   // nvn_mtl.m: the stretch of the GPU time the counter reports read (0: none in this game, 1: none now)
void mtl_render_scale_note(double v);   // nvn_mtl.m: the composed scale for its present crop line
enum { SCALE_NONE, SCALE_FIXED, SCALE_LIVE, SCALE_STRETCH };
static pthread_mutex_t g_scale_mu = PTHREAD_MUTEX_INITIALIZER;
static nvn_scale g_scale;   // under g_scale_mu
static int g_scale_set;   // under g_scale_mu: the composed scale has changed once (the crop line says it from then on)
static double g_stretch_k[3];   // DM_HEAT_GPU_STRETCH (0: the defaults, 1 / scale²)
// The GPU time scale (profile gpu_time_scale, DM_GPU_TIME_SCALE; nvn_heat.h nvn_scale_stretch_at): the stretch family's base factor under the heat and rescue stretch, so
// post_run's k is it times theirs. 1 everywhere but a profile with the key (Donkey Kong Bananza 0.6144: its spans read as before NVN2 timestamps were nanoseconds). Set once by
// scale_lever before the lever is published, read under g_scale_mu or after the lever's acquire
static double g_time_scale = 1;
static int g_time_scale_env;   // DM_GPU_TIME_SCALE set (and taken): it stands under the Battery Saver hold too
__attribute__((weak)) int dm_fctl_hold30(void) { return 0; }   // hle_fctl.c: the Battery Saver hold (DM_FPS_CTL=hold30), read again once a second
// The scale in force: the profile's (or DM_GPU_TIME_SCALE's), and under the Battery Saver hold the true times (1), so the game's dynamic resolution has the whole 33 ms at 30
static double time_scale_now(void) { return g_time_scale != 1 && !g_time_scale_env && dm_fctl_hold30() ? 1 : g_time_scale; }
static int scale_lever(void) {
    static _Atomic int lever = -1;
    int v = atomic_load_explicit(&lever, memory_order_acquire);
    if (v >= 0) return v;
    pthread_mutex_lock(&g_scale_mu);
    v = atomic_load_explicit(&lever, memory_order_relaxed);
    if (v < 0) {
        v = DM_GAME_HEAT_GPU_STRETCH ? SCALE_STRETCH : dm_fps_state && dm_render_scale_stub() ? (dm_live_scale_stub() ? SCALE_LIVE : SCALE_FIXED) : SCALE_NONE;
        float p = 1; if (dm_fps_state && (v == SCALE_LIVE || v == SCALE_FIXED)) { uint32_t b = __atomic_load_n((uint32_t *)(dm_fps_state + 0x10), __ATOMIC_RELAXED); memcpy(&p, &b, 4); }
        nvn_scale_init(&g_scale, p > 0 ? p : 1);
        const char *e = getenv("DM_HEAT_GPU_STRETCH");
        if (e && v != SCALE_STRETCH) LOG("[RED] [heat] DM_HEAT_GPU_STRETCH=%s: this game's profile has no heat_gpu_stretch (its dynamic resolution is not known to follow the GPU time it reads): ignored", e);
        else if (e && nvn_heat_stretch_parse(e, g_stretch_k) < 0) LOG("[RED] [heat] DM_HEAT_GPU_STRETCH=%s: refused (k85,k70[,k_rescue], each 1 to 4, k70 at least k85); the defaults, 1 / scale²", e);
        const char *ts = getenv("DM_GPU_TIME_SCALE"); double tv = 1;
        if (ts && v != SCALE_STRETCH) LOG("[RED] [nvn] DM_GPU_TIME_SCALE=%s: this game's profile has no heat_gpu_stretch (the scale rides on its GPU time stretch): ignored", ts);
        else if (ts && nvn_gpu_time_scale_parse(ts, &tv) < 0) { LOG("[RED] [nvn] DM_GPU_TIME_SCALE=%s: refused (%.2f to 1; 1: the reports' true times); the profile's %.4f", ts, NVN_TIME_SCALE_MIN, (double)DM_GAME_GPU_TIME_SCALE); ts = NULL; }
        if (v == SCALE_STRETCH) {
            g_time_scale = ts ? tv : DM_GAME_GPU_TIME_SCALE; g_time_scale_env = ts != NULL;
            if (time_scale_now() != g_time_scale) LOG("[nvn] GPU time scale off under the Battery Saver hold (DM_FPS_CTL=hold30): the game's counter reports read their true times, not the profile's ×%.4f", g_time_scale);
            else if (g_time_scale != 1) LOG("[nvn] GPU time scale ×%.4f: the GPU time between the game's counter reports reads %.4f of its length (%s), each submission's reports moved toward its end, which stays; the heat ladder's and the clock rescue's stretch multiply it; DM_GPU_TIME_SCALE=1 gives the true times",
                                       g_time_scale, g_time_scale, ts ? "DM_GPU_TIME_SCALE" : "the profile's gpu_time_scale");
            else if (DM_GAME_GPU_TIME_SCALE != 1) LOG("[nvn] GPU time scale off (DM_GPU_TIME_SCALE=%s): the game's counter reports read their true times, not the profile's ×%.4f", ts, (double)DM_GAME_GPU_TIME_SCALE);
            mtl_gpu_stretch_set(time_scale_now());   // the floor follows the reports from here on, before any stretch; the scale alone until a rung or the rescue
        }
        if (v == SCALE_LIVE) LOG("[heat] render scale lever: the render-scale stubs' factor at state +0x14, under the player's %.2f; the heat ladder's 85%% and 70%% and the GPU clock rescue compose there, floor 0.5", g_scale.f[NVN_SCALE_PLAYER]);
        else if (v == SCALE_FIXED)   // a repack helps only a game whose patches.py gives its stubs the live factor (game.py DM_GAME_LIVE_SCALE_PATCH: Breath of the Wild, Tears of the Kingdom)
            LOG("[heat] render scale lever: the render-scale stub's +0x10 alone (no LIVE_SCALE in this build's fixups table): no heat ladder resolution rung; the GPU clock rescue writes +0x10, which only a stub that reads it every frame follows%s",
                DM_GAME_LIVE_SCALE_PATCH ? " (this build is from before LIVE_SCALE: a repack gives the 85% and 70% rungs)" : "");
        else if (v == SCALE_STRETCH) {
            if (g_stretch_k[0] >= 1) LOG("[heat] render scale lever: the GPU time the game's own dynamic resolution reads, stretched ×%.2f at 85%%, ×%.2f at 70%%, ×%.2f for the GPU clock rescue (DM_HEAT_GPU_STRETCH=%s), at most ×4 together",
                                         g_stretch_k[0], g_stretch_k[1], g_stretch_k[2] >= 1 ? g_stretch_k[2] : 1 / (RESCUE_SCALE * RESCUE_SCALE), e);
            else LOG("[heat] render scale lever: the GPU time the game's own dynamic resolution reads, stretched by 1 / scale² (85%% ×1.38, 70%% ×2.04, the GPU clock rescue ×1.78), at most ×4 together");
        }
        atomic_store_explicit(&lever, v, memory_order_release);
    }
    pthread_mutex_unlock(&g_scale_mu);
    return v;
}
static void scale_float_set(size_t off, float f) { uint32_t v; memcpy(&v, &f, 4); __atomic_store_n((uint32_t *)(dm_fps_state + off), v, __ATOMIC_RELAXED); }
// One owner's factor (NVN_SCALE_HEAT, NVN_SCALE_RESCUE; 1 = none) into the game's lever; why: the owner's words for the line. Returns 1 when the composed scale changed
static int scale_set(int who, double f, const char *why) {
    const int lever = scale_lever();
    if (lever == SCALE_NONE || (lever == SCALE_FIXED && who != NVN_SCALE_RESCUE)) return 0;
    pthread_mutex_lock(&g_scale_mu);
    const int changed = nvn_scale_set(&g_scale, who, f);
    if (changed) {
        const double v = nvn_scale_now(&g_scale); char to[128];
        g_scale_set = 1;
        if (lever == SCALE_LIVE) { float lf = nvn_scale_live(&g_scale); scale_float_set(0x14, lf); snprintf(to, sizeof to, "state +0x14 %.3f", lf); }
        else if (lever == SCALE_FIXED) { scale_float_set(0x10, (float)v); snprintf(to, sizeof to, "state +0x10 %.3f", v); }
        else { double k = nvn_scale_stretch(&g_scale), kt = nvn_scale_stretch_at(&g_scale, time_scale_now()); mtl_gpu_stretch_set(kt);
               if (kt != k) snprintf(to, sizeof to, "the GPU time its dynamic resolution reads ×%.2f over its scale (×%.2f of the GPU's)", k, kt);
               else snprintf(to, sizeof to, "the GPU time its dynamic resolution reads ×%.2f", k); }
        LOG("[heat] render scale %.2f = player %.2f × heat %.2f × clock rescue %.2f (%s): %s", v, g_scale.f[NVN_SCALE_PLAYER], g_scale.f[NVN_SCALE_HEAT], g_scale.f[NVN_SCALE_RESCUE], why, to);
        mtl_render_scale_note(v);
    }
    pthread_mutex_unlock(&g_scale_mu);
    return changed;
}
// DM_CTL "scale <factor>" (Mac, hle_hid.c): the GPU headroom owner's factor set by hand, for measuring what a game's lever does with the game running (Tears of the Kingdom's
// +0x14, 2026-11-24); the controller, if on, may change it again at its next step
void dm_ctl_scale(double f) {
    if (!(f >= 0.5 && f <= 1)) { LOG("DM_CTL: scale %.3f: a factor from 0.5 to 1", f); return; }
    if (!scale_set(NVN_SCALE_HEADROOM, f, "DM_CTL scale")) LOG("DM_CTL: scale %.2f changed nothing (lever %d: none, or the factor already)", f, scale_lever());
}
// The composed scale (t_thermal's view of the lever): 0 until it first changed or with no lever; *stretch: the GPU time's stretch over the GPU time scale (1 where the lever is
// not the stretch; post_run applies it times nvn_gpu_time_scale)
double nvn_render_scale_now(double *stretch) {
    double v = 0, k = 1; const int lever = scale_lever();
    if (lever != SCALE_NONE) {
        pthread_mutex_lock(&g_scale_mu);
        if (g_scale_set) { v = nvn_scale_now(&g_scale); if (lever == SCALE_STRETCH) k = nvn_scale_stretch(&g_scale); }
        pthread_mutex_unlock(&g_scale_mu);
    }
    if (stretch) *stretch = k;
    return v;
}
double nvn_gpu_time_scale(void) { return scale_lever() == SCALE_STRETCH ? time_scale_now() : 1; }   // the GPU time scale in force (t_thermal)
// The Battery Saver hold changed (hle_fctl.c fctl_mode_poll, the in-game menu's preset): the stretch post_run applies follows the scale now in force
void nvn_gpu_time_scale_refresh(void) {
    if (scale_lever() != SCALE_STRETCH || g_time_scale == 1) return;
    pthread_mutex_lock(&g_scale_mu);
    const double b = time_scale_now(), kt = nvn_scale_stretch_at(&g_scale, b); mtl_gpu_stretch_set(kt);
    pthread_mutex_unlock(&g_scale_mu);
    LOG("[nvn] GPU time scale ×%.4f now (%s): the GPU time its dynamic resolution reads ×%.2f of the GPU's", b, b == 1 ? "the Battery Saver hold: true times" : "the profile's", kt);
}
// The GPU clock rescue (nvn_rescue.h): once a second on this thread. A game with a render scale lever (above) that is stuck below its 60 fps target with the GPU probe at
// about a third of the session's fastest gets its 3D views at 0.75 of their scale for 3 s (the rescue's factor through scale_set), then its factor goes back to 1: light frames
// at 60 for a moment, as the pause menu gave, so iOS raises the GPU's clock again. DM_CLOCK_RESCUE=0 turns it off. The target: the frame step's (DM_FPS_TARGET), and for a
// game of the stretch family without one, its own frame-rate controller's top rate (hle_fctl.c dm_fctl_top_fps: 60 over its lowest interval, so a cutscene's fixed 20 is not
// rescued; 60 where no controller was seen). There a rescue also lets that controller probe back to interval 1 at once (dm_fctl_rescue): Bananza's tries from 30 failed
// because their frames were late at full size, and the rescue's smaller frames are what such a try needs. A step the game fixes itself (state +0x24: Mario Kart World's own
// 30 fps mode, Breath of the Wild's VFR override at 2) is the game's choice, not a stuck clock: the target follows it (60 / step) and it holds the rescue off, ending one under
// way at once (nvn_rescue_target, nvn_rescue_held). So does thermal state 2 or worse as the heat ladder last read it (heat_state: DM_HEAT_FORCE's too; DM_THERMAL_CAP=0 none):
// iOS lowers the clock for the heat there, and while the 30 fps hold waits 15 s behind 70% the rescue would stack its 0.75 under it. Below state 2 the rescue runs as before
__attribute__((weak)) int dm_fctl_top_fps(void) { return 0; }   // hle_fctl.c: 60 over the game's frame-rate controller's lowest interval (0: none seen)
__attribute__((weak)) void dm_fctl_rescue(void) {}   // hle_fctl.c: the controller's next judged frame at a longer interval may start a probe at once
__attribute__((weak)) void dm_fctl_cadence_reset(void) {}   // hle_fctl.c: Arm 1 cadence reset (clears backoff & starts un-gated interval-1 probe without GPU freeze)
__attribute__((weak)) int dm_fctl_interval_now(void) { return 0; }   // hle_fctl.c: latest observed game frame-rate controller interval
#ifndef DM_MTL_PACE_CADENCE_RESET_DEFINED
__attribute__((weak)) void mtl_pace_cadence_reset(void) {}   // nvn_mtl.m: clears display-link hold debt without dropping or freezing presents
#endif
__attribute__((weak)) void dm_fctl_cool(int on) { (void)on; }   // hle_fctl.c: while a cool-down is under way the controller is held at interval 2 (30 fps), no probe
// DM_CLOCK_RESCUE_S=<s> (3 to 20; nvn_rescue_hold_parse): the rescue's hold, and while a rescue is under way the game's frame-rate controller is kept at interval 1 (its steps up
// to 2 blocked; hle_fctl.c dm_fctl_pin, nvn_fctl.h pin), then released as usual. Unset: 3 s and no pin, as before. Only where the rescue calls dm_fctl_rescue (no frame step);
// under DM_FPS_CTL=hold30 the rescue stays off (held), so it pins nothing. The phone's GPU clock came back only after about 5 s of unbroken 60 a step (gpu-clock-collapse.md)
__attribute__((weak)) int dm_fctl_pin(int hold_s) { (void)hold_s; return 0; }   // hle_fctl.c: 0 releases; returns whether a controller is gated by the host's rule
__attribute__((weak)) void dm_fctl_pin_counts(uint64_t *frames, uint64_t *steps) { *frames = *steps = 0; }   // hle_fctl.c: frames handed interval 1's band, steps up blocked (since the start)
uint64_t mtl_gpu_probe_last(double *ratio);   // nvn_mtl.m
uint64_t mtl_gpu_busy_ns(void);   // nvn_mtl.m: the queue's GPU busy time so far
static int thermal_capped(void); static int heat_state(void);
// DM_CLOCK_KICK=<ms> (20 to 300; the profile's clock_kick sets the default, Bananza's 120 ms; =0 turns it off): Bananza's stuck GPU clock comes back after even an instant pause (owner, 2026-11-18): a frame or two of almost no GPU
// work, then the game's heavy frames again, and iOS raises the clock within a frame (runs 10 and 11: the first frame after the menu 17-19 ms of GPU, the next about 10 ms). Load
// shed over seconds never did. So once the clock is stuck (the last two probe readings 2.3x or more its fastest, the GPU at least 45% busy, the frame rate under 90% of the
// game's top rate for 2 s, nothing holding it: a movie, critical heat (thermal 3), Low Power Mode, Battery Saver's hold), the next present holds the game for that many ms, the GPU drains to idle,
// and the game's frame-rate controller may try 60 at once (dm_fctl_rescue). One kick, then no sooner than 10 s after, doubling to 160 s while kicks fail; a minute at the top
// rate starts again from 10 s (the doubling starts after three kicks in one stuck stretch). After each kick the frame-rate controller is pinned at interval 1 for
// DM_CLOCK_KICK_PIN s (0, off, by default: run 17 showed it does not help). At the game's 30 fps step the hold is DM_CLOCK_KICK_SLOW ms (250) instead. Lines: "GPU clock kick #N ..." at each kick. At thermal 2 too (owner, 2026-11-18): run 13's clock stuck again at 3.2x
// after the heat ladder's rung 2, where the kick stood back, and an instant pause brought 60 back there (NX18-X2.0 gpu-clock-collapse.md). It needs the present repeat
// (the profile's present_repeat): with presents through the hold it lifted the clock (run 13, 2 of 4 at once, 2 in part); without them none of 4 did (run 14), nor the 60 ms version (run 12)
static _Atomic int g_kick_ms;   // a kick for the next present (hle present path), in ms
DM_LINE(_Atomic int, g_slowdown_eval_active, 0);
#define g_slowdown_eval_active (g_slowdown_eval_active_line_.g_slowdown_eval_active)
DM_LINE(_Atomic uint64_t, g_cadence_reset_req, 0);
#define g_cadence_reset_req (g_cadence_reset_req_line_.g_cadence_reset_req)
static uint64_t g_cadence_reset_seen;
static uint32_t g_sd_late_pres;
static double g_sd_max_gap_ms;
static int g_sd_kick_inhibit;
#ifndef DM_MTL_KICK_REPEAT_ARM_DEFINED
__attribute__((weak)) void mtl_kick_repeat_arm(int hold_ms) { (void)hold_ms; }
#endif
int nvn_game_base_fps(void);
int nvn_game_fps(void);
static int g_clock_kick_ms_cfg = -1;
static int clock_kick_ms_cfg(void) {
    int ms = g_clock_kick_ms_cfg;
    if (ms < 0) {
        const char *e = getenv("DM_CLOCK_KICK");
        int dflt = DM_GAME_CLOCK_KICK;
#if TARGET_OS_IPHONE
        if (!dflt) dflt = 120;   // conservative automatic stuck-clock recovery on iOS (DM_CLOCK_KICK=0 turns it off)
#endif
        ms = e ? atoi(e) : dflt;
        if (ms && (ms < 20 || ms > 300)) { LOG("[RED] [nvn] DM_CLOCK_KICK=%s: refused (20 to 300 ms)", e); ms = 0; }
        if (ms) LOG("[nvn] GPU clock kick on (%s %d ms; DM_CLOCK_KICK=0 turns it off): once the clock is stuck, the game is held %d ms at a present so the GPU goes idle, then may try 60 at once", e ? "DM_CLOCK_KICK" : (DM_GAME_CLOCK_KICK ? "profile clock_kick" : "iOS default"), ms, ms);
        g_clock_kick_ms_cfg = ms;
    }
    return ms;
}
static void clock_kick_tick(uint64_t frame) {
    static int below, wait = 10, n, streak, pin_s = -1, slow_ms = -1; static uint64_t t0, f0, pn, busy0; static double pr[2], next_ok, last_good, pin_until;
    if (atomic_load_explicit(&g_slowdown_eval_active, memory_order_relaxed)) { below = 0; return; }   // never inject a 120-250 ms GPU freeze during a C1 single-arm evaluation window
    if (pin_s < 0) { const char *e = getenv("DM_CLOCK_KICK_PIN"); pin_s = e ? atoi(e) : 0; if (pin_s < 0 || pin_s > 10) pin_s = 0; }   // off by default: run 17's pin held 60 for ~4 s and the clock stayed down
    if (slow_ms < 0) { const char *e = getenv("DM_CLOCK_KICK_SLOW"); slow_ms = e ? atoi(e) : 250; if (slow_ms < 20 || slow_ms > 300) slow_ms = 250; }
    const int ms = clock_kick_ms_cfg();
    if (!ms) return;
    const uint64_t t = now_ns();
    if (!t0) { t0 = t; f0 = frame; return; }
    if (t - t0 < 1000000000ull) return;
    const double dt = (t - t0) / 1e9, now = (t - g_t0_ns) / 1e9; const uint64_t df = frame - f0; t0 = t; f0 = frame;
    if (pin_until > 0 && now >= pin_until) { dm_fctl_pin(0); pin_until = 0; }   // the kick's hold of interval 1 over
    double r1 = 0; const uint64_t pnn = mtl_gpu_probe_last(&r1), busy = mtl_gpu_busy_ns();
    if (pnn && pnn != pn) { pn = pnn; pr[0] = pr[1]; pr[1] = r1; }
    const double share = busy0 && busy > busy0 ? (busy - busy0) / 1e9 / dt : 0; busy0 = busy;
    if (dt > 2.0) { below = 0; return; }   // after a pause or the background
    // The frame step's cap counts as the top rate: Battery Saver's 30 (DM_FPS_TARGET) and the 40 fps rung are a chosen rate, not a stuck clock. Without it Tears of the Kingdom
    // on Battery Saver was measured against 60 and kicked 7 times in 4 minutes at a steady 30.0 fps, each a 250 ms freeze for nothing (owner's iPhone run, 13c62f60c, 2026-12-01)
    int ftop = dm_fctl_top_fps();
    int top = ftop > 0 ? ftop : nvn_game_base_fps();
    if (top <= 0) top = 60;
    const double fps = df / dt;
    { const int fc = atomic_load_explicit(&g_fs_cap, memory_order_relaxed); if (fc > 0 && fc < top) top = fc; }
    const int hs = heat_state();
    const uint32_t sf = dm_gov_shield_flags();
    const uint32_t sf_block = hs < 2 ? (sf & ~(uint32_t)(NX_GOV_SHIELD_BURST_BOOST | NX_GOV_SHIELD_PRE_RAMP | NX_GOV_SHIELD_DEFER_SWEEPS)) : sf;
    const int held = dm_movie_playing() || hs >= 3 || dm_fctl_hold30() || dm_low_power_now() || sf_block != 0u || (hs >= 2 && dm_gov_is_precooling());   // heat_state only reads the ladder (thermal_capped samples it)
    if (fps >= 0.9 * top) { if (now - last_good >= 60) wait = 10; if (!last_good) last_good = now; below = 0; streak = 0; return; }
    last_good = last_good ? last_good : now;
    const int stuck = !held && top >= 60 && pr[0] >= 2.3 && pr[1] >= 2.3 && share >= 0.45;
    if (!stuck) { below = 0; return; }
    if (++below < 2 || now < next_ok) return;
    below = 0; n++; next_ok = now + wait; if (++streak >= 3) wait = wait * 2 > 160 ? 160 : wait * 2;   // three kicks 10 s apart in a stuck stretch before the wait doubles (run 16: 10/20/40 s left it at 30 fps 70 s)
    // At the game's 30 fps step a 120 ms hold rarely lifted the clock (runs 16-17: 2 of 14) and 250 ms did (run 19); at the 60 cadence 120 ms nearly always did (15 of 17)
    const int at30 = fps <= top / 2.0 + 2, hold = at30 && slow_ms > ms ? slow_ms : ms;
    const int pinned = pin_s > 0 && dm_fctl_pin(pin_s);   // interval 1 held through the kick and pin_s s after it: at 30 the game stepped back to 2 within ~1 s, before the clock rose (run 16's kicks 1-3)
    if (pinned) pin_until = now + pin_s + hold / 1e3;
    mtl_kick_repeat_arm(hold);
    dm_gov_note_clock_kick();
    g_sd_kick_inhibit = 1;
    atomic_store_explicit(&g_kick_ms, hold, memory_order_relaxed);
    LOG("[nvn] GPU clock kick #%d at frame %llu: %.1f fps against %d, the GPU probe at %.2fx and %.2fx its fastest, %.0f%% busy: the game is held %d ms at its next present%s (next no sooner than %d s after)",
        n, (unsigned long long)frame, fps, top, pr[0], pr[1], share * 100, hold, pinned ? ", then interval 1 held for the next few seconds (DM_CLOCK_KICK_PIN)" : "", (int)(next_ok - now));
}
static void clock_rescue_tick(uint64_t frame) {
    static int on = -1, pin, pinned; static nvn_rescue r; static uint64_t t0, f0, pf0, ps0;   // pin: DM_CLOCK_RESCUE_S set; pinned: the rescue under way holds a gated controller
    if (on < 0) { const char *e = getenv("DM_CLOCK_RESCUE"); on = scale_lever() != SCALE_NONE && !(e && *e == '0'); nvn_rescue_init(&r);
        const char *hs = getenv("DM_CLOCK_RESCUE_S"); const int h = nvn_rescue_hold_parse(hs);
        if (h > 0) { r.hold = h; pin = 1; }
        // the cool-down (nvn_rescue.h): the default in the stretch family, whose views can go to the floor; DM_CLOCK_RESCUE=classic keeps the rescue that holds 60, =cool asks for it elsewhere
        if (on && !(e && !strcmp(e, "classic")) && (scale_lever() == SCALE_STRETCH || (e && !strcmp(e, "cool")))) { nvn_rescue_cool(&r); pin = 0; }
        // Off by default in the stretch family (owner, 2026-11-18): four load-shedding versions on Bananza (0.75 size at 60, the floor at the game's rate, at 30, at 20 with the GPU
        // at the pause menu's 22-33% busy) never brought the clock back, and each costs its seconds of a softer or slower picture. DM_CLOCK_RESCUE=cool or =classic turns one on
        if (on && scale_lever() == SCALE_STRETCH && !(e && (!strcmp(e, "cool") || !strcmp(e, "classic")))) {
            on = 0; LOG("[nvn] GPU clock rescue off in this game (none of its versions brought the clock back on the iPhone; DM_CLOCK_RESCUE=cool or =classic turns one on)"); }
        // Off where the clock kick is on and DM_CLOCK_RESCUE is not set (owner, 2026-11-20): Tears of the Kingdom's rescue (its 3D views at 0.75 for 3 s) fired 8 times
        // in a 23-minute run and never lifted the stuck clock, while the kick and present repeat brought Bananza's back (NX18-X2.0 gpu-clock-collapse.md)
        if (on && !e) { const char *ke = getenv("DM_CLOCK_KICK"); int kick = ke ? atoi(ke) : DM_GAME_CLOCK_KICK;
            if (kick > 0) { on = 0; LOG("[nvn] GPU clock rescue off: the clock kick is on in this game (DM_CLOCK_RESCUE=1, =cool or =classic turns the rescue on as well)"); } }
        if (on && h < 0) LOG("[RED] [nvn] DM_CLOCK_RESCUE_S=%s: refused (whole seconds, %d to 20): the rescue holds %d s and the game's interval is not held", hs, RESCUE_HOLD_S, RESCUE_HOLD_S);
        if (on && r.cool) LOG("[nvn] GPU clock cool-down on: stuck below 60 fps with the GPU at about a third of its clock, the game's views go to their smallest for %d s with the game held at 20 (no probe back to 60), "
                              "a light load as the pause menu gave, then it probes back to 60 itself (DM_CLOCK_RESCUE=classic for the rescue that holds 60, =0 off)", r.hold);
        else if (on) LOG("[nvn] GPU clock rescue on: stuck below 60 fps with the GPU at about a third of its clock, %s for %d s%s (DM_CLOCK_RESCUE=0 turns it off)",
                    scale_lever() == SCALE_STRETCH ? "the GPU time the game's dynamic resolution reads is stretched as for 3D views at 0.75 of their scale" : "the 3D views drop to 0.75 of their scale", r.hold,
                    pin ? " (DM_CLOCK_RESCUE_S), the game's frame-rate controller held at interval 1 through it" : ""); }
    if (!on) return;
    uint64_t t = now_ns();
    if (!t0) { t0 = t; f0 = frame; return; }
    if (t - t0 < 1000000000ull) return;
    double dt = (t - t0) / 1e9; uint64_t df = frame - f0; t0 = t; f0 = frame;
    if (dt > 2.0) { r.below = 0; return; }   // after a pause or the background: no rate to judge
    float page = 0; int fixed = 0;   // the frame step's target; a step the game fixes itself (vsyncs, 0: none), read as fstep_tick reads it
    if (dm_fps_state) { memcpy(&page, dm_fps_state, sizeof page); fixed = (int)__atomic_load_n((uint32_t *)(dm_fps_state + 0x24), __ATOMIC_RELAXED); }
    if (atomic_load_explicit(&g_fs_cap, memory_order_relaxed) == 40 && page > 40) page = 40;   // the frame step's 40 fps (the heat ladder's rung, DM_FPS_40): 40 is not stuck below 60
    const double tgt = nvn_rescue_target(dm_fps_state ? &page : NULL, fixed, dm_fps_state ? 0 : dm_fctl_top_fps());
    // A stuck clock, not a moment: the last two probe readings both slow and the GPU busy at least 45% of the second. A single reading caught a load spike, and a light stretch
    // (the pause menu, a cool-down) reads slow on the probe while the clock is fine (Bananza runs 10 and 11; NX18-X2.0 bananza-alldata-analysis.md): the rescue then fired for nothing
    double ratio = 0; { static uint64_t pn, busy0; static double pr[2]; double r1 = 0; const uint64_t n = mtl_gpu_probe_last(&r1), busy = mtl_gpu_busy_ns();
        if (n && n != pn) { pn = n; pr[0] = pr[1]; pr[1] = r1; }
        const double share = busy0 && busy > busy0 ? (busy - busy0) / 1e9 / dt : 0; busy0 = busy;
        ratio = share >= 0.45 ? (pr[0] < pr[1] ? pr[0] : pr[1]) : 0; }
    const int capped = thermal_capped();   // the heat ladder's sample first, so the state below is this second's
    nvn_rescue_in in = { .now = (t - g_t0_ns) / 1e9, .fps = df / dt, .target = tgt, .ratio = ratio, .held = nvn_rescue_held(dm_movie_playing(), capped, fixed, heat_state()) || dm_fctl_hold30() || dm_gov_is_precooling() || dm_gov_shield_flags() != 0u };
    const int step = nvn_rescue_step(&r, &in);
    if (step == RESCUE_NONE) return;
    double f = nvn_rescue_factor(&r);
    if (f < 1 && !r.cool && scale_lever() == SCALE_STRETCH && g_stretch_k[2] >= 1) f = 1 / sqrt(g_stretch_k[2]);   // DM_HEAT_GPU_STRETCH's third value: the rescue's own stretch
    (void)scale_set(NVN_SCALE_RESCUE, f, step == RESCUE_START ? "the GPU clock rescue" : "the GPU clock rescue over");
    pthread_mutex_lock(&g_scale_mu); const double v = nvn_scale_now(&g_scale), k = nvn_scale_stretch(&g_scale); pthread_mutex_unlock(&g_scale_mu);
    const double tsn = time_scale_now();
    char what[128]; if (scale_lever() == SCALE_STRETCH && tsn != 1) snprintf(what, sizeof what, "the GPU time its dynamic resolution reads ×%.2f over its scale (×%.2f of the GPU's)", k, k * tsn);
    else if (scale_lever() == SCALE_STRETCH) snprintf(what, sizeof what, "the GPU time its dynamic resolution reads ×%.2f", k); else snprintf(what, sizeof what, "3D views at %.2f of the game's size", v);
    if (step == RESCUE_START) {
        if (!dm_fps_state && !r.cool) dm_fctl_rescue();
        if (r.cool) mtl_gpu_keep_hold(GK_HOLD_COOL, 1);   // the cool-down wants the GPU light: the Mac's GPU clock keeper stands down for it (nvn_gpu_keep.inc)
        if (!dm_fps_state && r.cool) dm_fctl_cool(1);   // the cool-down holds the game at 20 (the load drops by rate too: run 7's cool-downs at the game's own 48-60 fps kept the GPU 50-80% busy)
        pinned = pin && !dm_fps_state && dm_fctl_pin(r.hold);
        if (pinned) dm_fctl_pin_counts(&pf0, &ps0); else if (pin) dm_fctl_pin(0);   // nothing gated to hold: no pin left set for a controller that comes later
        LOG("[nvn] GPU clock %s #%u at frame %llu: %.1f fps against %.0f with the GPU probe at %.2fx its fastest: %s for %d s%s (next no sooner than %d s after)",
            r.cool ? "cool-down" : "rescue", r.count, (unsigned long long)frame, in.fps, in.target, ratio, what, r.hold,
            pinned ? ", the game's controller held at interval 1 for it" : pin ? ", no game frame-rate controller gated by the host to hold at interval 1" : "", r.wait);
    } else {
        char ph[160] = "";
        if (r.cool) mtl_gpu_keep_hold(GK_HOLD_COOL, 0);
        if (r.cool) dm_fctl_cool(0);   // the controller back to the host's rule: it probes back to 60 when its frames are light
        if (pinned) { uint64_t pf, ps; dm_fctl_pin(0); dm_fctl_pin_counts(&pf, &ps); pinned = 0;
            snprintf(ph, sizeof ph, "; interval 1 released: %llu steps to interval 2 blocked (%llu frames handed interval 1's band)", (unsigned long long)(ps - ps0), (unsigned long long)(pf - pf0)); }
        LOG("[nvn] GPU clock %s #%u over at frame %llu: %.1f fps, GPU probe %.2fx; %s%s%s", r.cool ? "cool-down" : "rescue", r.count, (unsigned long long)frame, in.fps, ratio, what, !in.held ? "" : fixed >= 2 ? " (the game fixed its own step)" : !capped && !dm_movie_playing() ? " (thermal state 2 or worse)" : " (a hold or a movie began)", ph);
    }
}
// The Mac's GPU clock keeper (nvn_gpu_keep.inc gk_allowed, its thread): the host's own 30 fps holds are chosen rates, not a clock the longer hold lowered, so it does not probe them
const char *dm_gfx_keep_held(void) {
    if (dm_fctl_hold30()) return "Battery Saver holds the game at 30 fps";
    const int fc = atomic_load_explicit(&g_fs_cap, memory_order_relaxed);
    if (fc > 0 && fc <= 30) return "the frame step's cap holds 30 fps";
    if (dm_movie_playing()) return "a movie is playing";
    return NULL;
}
// Vitals (nvn_vitals.h, NX18-X2.0 vitals.md): the present thread publishes once a second what the front ends show, and nothing at all while Vitals is off and the in-game
// menu is closed (one relaxed load per present and per tick). Public sources only: task_info's CPU energy and time, the display's presented times (taken 8 presents late at the
// site that already reads them), the Metal queue's GPU busy time, and the frame step's cap and hold. The level is the front end's: DM_SHOW_FPS at Play (0 off, 1 Standard,
// 2 Detailed), then the in-game menu's Vitals tile; the menu flag keeps the figures coming while the menu's header shows them with Vitals off
static _Atomic int g_vit_level, g_vit_menu;
void dm_vitals_level_set(int level) { atomic_store_explicit(&g_vit_level, level < 0 ? 0 : level > 2 ? 2 : level, memory_order_relaxed); }
int dm_vitals_level(void) { return atomic_load_explicit(&g_vit_level, memory_order_relaxed); }
void dm_vitals_menu_set(int open) { atomic_store_explicit(&g_vit_menu, open ? 1 : 0, memory_order_relaxed); }
static inline int vit_on(void) { return atomic_load_explicit(&g_vit_level, memory_order_relaxed) || atomic_load_explicit(&g_vit_menu, memory_order_relaxed); }
static nvn_vitals_pub g_vit_pub;
int dm_vitals_read(nvn_vitals *out) { return nvn_vitals_read(&g_vit_pub, out); }
static uint32_t g_vit_frames, g_vit_gap_us10;   // the present thread's, since the last tick: frames on screen, the longest gap between two
static int g_vit_hold;                          // the last present's hold, in vsyncs
static int movie_30(void); static int thermal_capped(void);
uint64_t mtl_framegen_frames(void);   // nvn_framegen.inc: generated pictures shown so far (0 while frame generation is off)
static void vitals_present(int hold, int shown, double iv_ms) {   // shown: ticket reached the screen (presentedTime > 0); iv_ms: on-screen gap since the previous shown frame (> 0 if known)
    if (!vit_on()) return;
    g_vit_hold = hold;
    if (shown) {
        g_vit_frames++;
        if (iv_ms > 0 && iv_ms < 2000.0) { uint32_t g = (uint32_t)(iv_ms * 10 + 0.5); if (g > g_vit_gap_us10) g_vit_gap_us10 = g; }
    }
}
static void vitals_tick(void) {
    static uint64_t t0, e0, cpu0, p0, g0, fg0; static int ok0;
    if (!vit_on()) { t0 = 0; return; }   // off: a new window when it comes back
    uint64_t t = now_ns();
    if (t0 && t - t0 < 1000000000ull) return;
    static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb);
    task_power_info_v2_data_t pw; mach_msg_type_number_t n = TASK_POWER_INFO_V2_COUNT;
    int ok = task_info(mach_task_self(), TASK_POWER_INFO_V2, (task_info_t)&pw, &n) == KERN_SUCCESS;
    uint64_t cpu = ok ? (pw.cpu_energy.total_user + pw.cpu_energy.total_system) * tb.numer / tb.denom : 0, p = ok ? pw.task_ptime * tb.numer / tb.denom : 0, g = mtl_gpu_busy_ns(), fg = mtl_framegen_frames();
#if defined(__arm64__)
    uint64_t e = ok ? pw.task_energy : 0;
#else
    uint64_t e = 0;
#endif
    if (t0 && t - t0 <= 2000000000ull) {   // a longer gap (a load with no presents, the background) starts a new window: no figure averaged over it
        double s = (t - t0) / 1e9;
        nvn_vitals v = {0};
        v.stamp_ns = t;
        v.cpu_mw = ok && ok0 && e >= e0 && e ? (int32_t)((e - e0) / 1e6 / s) : -1;
        v.pshare_pm = ok && ok0 && cpu > cpu0 ? (int16_t)(1000.0 * (double)(p - p0) / (double)(cpu - cpu0)) : -1;
        v.gpu_busy_pm = g >= g0 ? (int16_t)(1000.0 * (double)(g - g0) / (double)(t - t0) > 1000 ? 1000 : 1000.0 * (double)(g - g0) / (double)(t - t0)) : -1;
        v.fps10 = (int32_t)(g_vit_frames * 10.0 / s + 0.5);
        v.max_gap_100us = (int32_t)g_vit_gap_us10;
        v.gen10 = fg >= fg0 ? (int32_t)((fg - fg0) * 10.0 / s + 0.5) : 0;   // frame generation's pictures, counted from their own presented handlers
        v.shown10 = nvn_vitals_shown10(v.fps10, v.gen10, mtl_link_rate());   // with the frames rendered, at most the link's ticks: the fps field says "60 fps, 30 rendered" (nvn_vitals_fps_text)
        float target = 0;
        if (dm_fps_state) { uint32_t b = __atomic_load_n((uint32_t *)dm_fps_state, __ATOMIC_RELAXED); memcpy(&target, &b, sizeof target); }
        int cause = target > 30.5f ? thermal_capped() : 0;
        v.capped = (int8_t)nvn_vitals_capped(target, movie_30(), cause, g_vit_hold, fstep_hz(), 0);
        v.cause = (int8_t)(v.capped ? cause : 0);
        if (&dm_gov_ctrl_line_) {
            uint32_t ev = atomic_load_explicit(&dm_gov_ctrl_line_.evals, memory_order_relaxed);
            if (ev == 0u) v.gov_state = 0;
            else if (atomic_load_explicit(&dm_gov_ctrl_line_.cold_sleep, memory_order_relaxed)) v.gov_state = 1;
            else if (atomic_load_explicit(&dm_gov_ctrl_line_.ane_used, memory_order_relaxed)) v.gov_state = 3;
            else v.gov_state = 2;
            v.gov_rails = (uint8_t)dm_gov_rail_flags();
        }
        nvn_vitals_publish(&g_vit_pub, &v);
    }
    t0 = t; e0 = e; cpu0 = cpu; p0 = p; g0 = g; fg0 = fg; ok0 = ok; g_vit_frames = 0; g_vit_gap_us10 = 0;
}
static void bowser_log_tick(uint64_t t) {
    if (!&dm_gov_ctrl_line_) return;
    if (!hle_diag_on() && !dm_power_detail_on()) return;
    static uint64_t bt0;
    if (bt0 && t >= bt0 && t - bt0 < 5000000000ull) return;
    uint32_t ev = atomic_load_explicit(&dm_gov_ctrl_line_.evals, memory_order_relaxed);
    if (ev == 0u) return;
    bt0 = t;
    uint32_t ane = atomic_load_explicit(&dm_gov_ctrl_line_.ane_evals, memory_order_relaxed);
    uint32_t cpu = atomic_load_explicit(&dm_gov_ctrl_line_.cpu_evals, memory_order_relaxed);
    uint32_t slp = atomic_load_explicit(&dm_gov_ctrl_line_.cold_evals, memory_order_relaxed);
    int32_t  spn = atomic_load_explicit(&dm_gov_ctrl_line_.spin_q8, memory_order_relaxed);
    int32_t  drs = atomic_load_explicit(&dm_gov_ctrl_line_.drs_target_delta_pm, memory_order_relaxed);
    int32_t  rt  = atomic_load_explicit(&dm_gov_ctrl_line_.rt_budget_delta_pct, memory_order_relaxed);
    uint32_t rls = atomic_load_explicit(&dm_gov_ctrl_line_.rail_flags, memory_order_relaxed);
    uint32_t trm = atomic_load_explicit(&dm_gov_ctrl_line_.trims_fired, memory_order_relaxed);
    uint32_t rbk = atomic_load_explicit(&dm_gov_ctrl_line_.rollbacks, memory_order_relaxed);
    int32_t  rq  = atomic_load_explicit(&dm_gov_ctrl_line_.reward_q10, memory_order_relaxed);
    uint32_t wq  = atomic_load_explicit(&dm_gov_ctrl_line_.online_norm_q10, memory_order_relaxed);
    uint32_t shf = atomic_load_explicit(&dm_gov_ctrl_line_.shields_fired, memory_order_relaxed);
    uint32_t sh  = atomic_load_explicit(&dm_gov_ctrl_line_.shield_flags, memory_order_relaxed);
    uint32_t ph  = atomic_load_explicit(&dm_gov_ctrl_line_.phase, memory_order_relaxed);
    uint32_t hb  = atomic_load_explicit(&dm_gov_ctrl_line_.heartbeats, memory_order_relaxed);
    uint32_t adm = atomic_load_explicit(&dm_gov_ctrl_line_.ane_admit_mask, memory_order_relaxed);
    uint32_t pr  = atomic_load_explicit(&dm_gov_ctrl_line_.pre_ramps, memory_order_relaxed);
    uint32_t ahc = dm_gov_autohdr_cadence();
    uint32_t bkt = atomic_load_explicit(&dm_gov_ctrl_line_.scene_bucket, memory_order_relaxed);
    int32_t  tp  = atomic_load_explicit(&dm_gov_ctrl_line_.therm_pressure_q10, memory_order_relaxed);
    uint32_t cad = dm_gov_cadence_target_hz();
    uint32_t hs  = dm_gov_host_scale_step();
    LOG("[bowser] evals=%u(ane=%u cpu=%u sleep=%u) spin=%d/256 drs=%+dpm rt=%+d%% rails=0x%x trims=%u rb=%u r=%+.2f w=%.3f sh=%u(0x%x) ph=%u hb=%u adm=0x%x pr=%u ahc=%u bkt=%u tp=%d cad=%u hs=%u",
        (unsigned)ev, (unsigned)ane, (unsigned)cpu, (unsigned)slp,
        (int)spn, (int)drs, (int)rt, (unsigned)rls, (unsigned)trm, (unsigned)rbk,
        (double)rq / 1024.0, (double)wq / 1024.0, (unsigned)shf, (unsigned)sh,
        (unsigned)ph, (unsigned)hb, (unsigned)adm,
        (unsigned)pr, (unsigned)ahc, (unsigned)bkt, (int)tp, (unsigned)cad, (unsigned)hs);
}
static int drs_gpu_wanted(void);
static int clock_kick_wanted(void) {
    static int v = -1;
    if (v < 0) { const char *e = getenv("DM_CLOCK_KICK"); int ms = e ? atoi(e) : DM_GAME_CLOCK_KICK; v = (ms >= 20 && ms <= 300); }
    return v;
}
static int clock_rescue_wanted(void) {
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("DM_CLOCK_RESCUE");
        int l = scale_lever(), on = l != SCALE_NONE && !(e && *e == '0');
        if (on && l == SCALE_STRETCH && !(e && (!strcmp(e, "cool") || !strcmp(e, "classic")))) on = 0;
        if (on && !e) { const char *ke = getenv("DM_CLOCK_KICK"); int kick = ke ? atoi(ke) : DM_GAME_CLOCK_KICK; if (kick > 0) on = 0; }
        v = on;
    }
    return v;
}
static int gpu_probe_wanted(void) {
    static int env = -2;   // -2 unread, -1 unset, 0 explicit off, 1 explicit on
    if (env == -2) {
        const char *e = getenv("DM_GPU_PROBE");
        if (!e || !*e) env = -1;
        else env = (strcmp(e, "0") != 0 && strcmp(e, "off") != 0) ? 1 : 0;
    }
    if (env >= 0) return env;
    if (hle_diag_on() || dm_power_detail_on() || clock_kick_wanted() || clock_rescue_wanted() || drs_gpu_wanted()) return 1;
    return dm_gov_linked() ? 2 : 0;
}
static void power_tick(uint64_t frame) {
    vitals_tick();   // its own window and gate (Vitals or the in-game menu), whatever the power detail
    uint64_t t = now_ns();
    bowser_log_tick(t);
    { static uint64_t pt0;
      int pw = gpu_probe_wanted();
      uint64_t iv = (pw == 2 && dm_gov_is_cold_sleeping()) ? 4000000000ull : 1000000000ull;
      if (pw && (!pt0 || t < pt0 || t - pt0 >= iv)) { pt0 = t; mtl_gpu_probe_tick(); } }   // decoupled from DM_POWER_DETAIL: feeds active consumers/Bowser at 1 Hz (4 s while cold-sleeping)
    if (!dm_power_detail_on()) return;
    static uint64_t t0, f0, c0, d0; static nvn_pd p0; static int ok0;
    uint64_t chk = atomic_load_explicit(&g_acq_chk, memory_order_relaxed), dem = atomic_load_explicit(&g_acq_dem, memory_order_relaxed);
    if (t0 && t - t0 < 1000000000ull) return;
    nvn_pd p; int ok = nvn_pd_read(&p);
    if (!t0) { mtl_perf_profile_watch(); g_tick_span_end = 0; }   // the first tick: the union starts afresh, with no end left from frames before the baseline
    else if (t - t0 > 2000000000ull) {}   // after a pause or a stay in the background with no presents: a new baseline, not one line averaged over the gap
    else {
        char b[640]; nvn_pd_tick_text(b, sizeof b, ok && ok0 ? &p0 : NULL, &p, (t - t0) / 1e9, frame - f0, g_tick_gpu_ms, g_tick_span_ms, chk - c0, dem - d0);
        LOG("[nvn] power tick at %.1f s, frame %llu: %s", (t - g_t0_ns) / 1e9, (unsigned long long)frame, b);
    }
    t0 = t; f0 = frame; c0 = chk; d0 = dem; p0 = p; ok0 = ok; g_tick_gpu_ms = g_tick_span_ms = 0;
}
static _Atomic uint64_t g_discard_color, g_discard_ds; static _Atomic uint32_t g_discard_cmask;   // nvnCommandBufferDiscard* calls so far, and the colour targets named (bit i: target i; an index out of range in bit 31)
static void power_line(uint64_t frame) {
    static uint64_t pt, pe, pcpu, pp, piw, ppw, pg, pf, pld, pst, pfu, pudc, pnqp, prw; static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb);
    task_power_info_v2_data_t pw; mach_msg_type_number_t n = TASK_POWER_INFO_V2_COUNT;
    if (task_info(mach_task_self(), TASK_POWER_INFO_V2, (task_info_t)&pw, &n) != KERN_SUCCESS) return;
    uint64_t t = now_ns(), cpu = (pw.cpu_energy.total_user + pw.cpu_energy.total_system) * tb.numer / tb.denom, p = pw.task_ptime * tb.numer / tb.denom;
#if defined(__arm64__)
    uint64_t e = pw.task_energy;
#else
    uint64_t e = 0;
#endif
    uint64_t iw = pw.cpu_energy.task_interrupt_wakeups, idw = pw.cpu_energy.task_platform_idle_wakeups, g = pw.gpu_energy.task_gpu_utilisation;
    static uint64_t pgbusy; uint64_t gbusy = mtl_gpu_busy_ns();   // the host's own GPU busy time (nvn_mtl.m)
    if (pt && t > pt) { double s = (t - pt) / 1e9; char yt[3072]; dm_yield_top(yt, sizeof yt);   // 3072: with DM_YIELD_SITES each row adds its 4 sites
        double nf = frame > pf ? (double)(frame - pf) : 1;   // per frame: the fair comparison when one build holds the frame rate better than another
        char gt[96] = ""; if (g > pg) snprintf(gt, sizeof gt, ", %.1f ms/s by the system's count (task_gpu_utilisation)", (g - pg) / 1e6 / s);
        LOG("[nvn] power up to frame %llu: CPU energy %.2f W, %.1f mJ per frame (%.1f fps); CPU %.0f%% (100 = one core), %.0f%% of it on performance cores; wakeups %.0f/s (out of platform idle %.0f); GPU %.1f ms/s busy (the host's command buffers, overlaps merged)%s; thermal %d; top yielders: %s", frame,
            (e - pe) / 1e9 / s, (e - pe) / 1e6 / nf, nf / s, (cpu - pcpu) / 1e7 / s, cpu > pcpu ? 100.0 * (double)(p - pp) / (double)(cpu - pcpu) : 0, (iw - piw) / s, (idw - ppw) / s, gbusy > pgbusy ? (gbusy - pgbusy) / 1e6 / s : 0.0, gt, dm_thermal_now(), yt);
        power_detail(frame, s, 1);
        { char sw[1024]; if (nvn_sws_text(sw, sizeof sw)) LOG("[nvn] sync waits up to frame %llu: %s", frame, sw); }
        { char bc[512]; if (dm_copy_big_text(bc, sizeof bc)) LOG("[nvn] big copies up to frame %llu: %s", frame, bc); }   // dm_copy_big (dm_copy.c), the DM_SSVE_COPY A/B
        { char sh[160]; if (nvn_ssw_text(sh, sizeof sh)) LOG("[nvn] sync poll holds up to frame %llu: %s", frame, sh); }   // DM_NVN_SYNCSPIN_WAKE: bare poll loops held on their fence (nvn_ssw_text)   // DM_NVN_SYNCWAIT_SITES, DM_NVN_SYNCSPIN_TRACE: nvnSyncWait's sites (nvn_sws_text)
        { char gp[240]; if (mtl_gpu_probe_line(gp, sizeof gp)) LOG("[nvn] GPU probe up to frame %llu: %s", frame, gp); }   // a GPU-clock signal (nvn_mtl.m mtl_gpu_probe_tick, DM_GPU_PROBE)
        { char fw[512]; if (mtl_fwire_stats(fw, sizeof fw)) LOG("[nvn] residency page-ins up to frame %llu: %s", frame, fw); }   // its own line: the residency line is cut at 512 bytes
        char rs[512]; mtl_res_stats(rs, sizeof rs); static uint64_t pbs, pbf; uint64_t bs, bf; mtl_barrier_stats(&bs, &bf);
        uint64_t mtl_cut_count(void), mtl_copy_cut_count(void), mtl_blit_splits(void); void mtl_ubd_stats(uint64_t *, uint64_t *), mtl_ubd_lazy_stats(uint64_t *); static uint64_t pcut, pccut, pbsp, pud, puc, pull_; uint64_t cut = mtl_cut_count(), ccut = mtl_copy_cut_count(), bsp = mtl_blit_splits(), ud, uc, ull; mtl_ubd_stats(&ud, &uc); mtl_ubd_lazy_stats(&ull);
        void mtl_ubp_stats(uint64_t *, uint64_t *, uint64_t *); static uint64_t ppm, ppr, ppf; uint64_t pm, pr, pf_; mtl_ubp_stats(&pm, &pr, &pf_);
        void mtl_lc_stats(uint64_t *, uint64_t *); static uint64_t plt, pll; uint64_t lt, ll; mtl_lc_stats(&lt, &ll);
        void mtl_ubp_why(uint64_t w[6]); static uint64_t pw5[6]; uint64_t w5[6]; mtl_ubp_why(w5);
        uint64_t ld, st, fu, udc = mtl_udc_saved_bytes(); mtl_bw(&ld, &st, &fu);
        void mtl_sc_stats(uint64_t *, uint64_t *, uint64_t *); static uint64_t psca, pscp, pscb; uint64_t sca, scp, scb; mtl_sc_stats(&sca, &scp, &scb);   // clears a texture already held (nvn_mtl.m sc_note)
        void mtl_sct_stats(uint64_t *, uint64_t *); static uint64_t psctp, psctb; uint64_t sctp, sctb; mtl_sct_stats(&sctp, &sctb);   // of those passes, the ones with a stencil clear triangle (DM_NVN_SAME_CLEAR_TRI)
        void mtl_ldc_stats(uint64_t *, uint64_t *, uint64_t *); static uint64_t pldn, pldb, plds; uint64_t ldn, ldb, lds; mtl_ldc_stats(&ldn, &ldb, &lds);   // colour loads no draw of the pass needs (nvn_mtl.m ldc_plan)
        void mtl_fb_dsnap_stats(uint64_t s[5]); static uint64_t pds[5]; uint64_t ds[5]; mtl_fb_dsnap_stats(ds);   // depth reads from the barrier interval's snapshot (nvn_mtl.m fb_depth_rule)
        static uint64_t pdc, pdd; uint64_t dc = atomic_load_explicit(&g_discard_color, memory_order_relaxed), dd = atomic_load_explicit(&g_discard_ds, memory_order_relaxed);   // nvnCommandBufferDiscard* calls
        void mtl_sm_stats(uint64_t *, uint64_t *, uint64_t *); static uint64_t psmp, psmc, psmw; uint64_t smp, smc, smw; mtl_sm_stats(&smp, &smc, &smw);
        void mtl_cshoist_stats(uint64_t *, uint64_t *, uint64_t *); static uint64_t pchm, pchd, pchs[8]; uint64_t chm, chd, chs[8]; mtl_cshoist_stats(&chm, &chd, chs);
        LOG("[nvn] residency set up to frame %llu: %s; draw-pass entry barriers full %llu / saved %llu; split submits %llu (%llu after buffer -> texture copies); passes broken by copies / buffer updates %llu; in-pass uniform updates deferred %llu, passes ended to land them for a read %llu (between passes %llu), partly covered blocks read from memory %llu (cached %llu, refused %llu: other GPU writes %llu, earlier submission running %llu, a report still to land %llu, copy or fill queued %llu, size %llu, unreadable %llu); waiting clears taken by a later pass %llu, landed in passes of their own %llu; slice-merged passes %llu (layer switches taken in %llu, waits for an amplified pipeline %llu); compute dispatches moved ahead of their pass %llu (sampling its depth %llu; "
            "scans stopped by a draw %llu, a dispatch %llu, a read of its writes %llu, depth written before it %llu, another op %llu); attachments per frame load %.0f MB / store %.0f MB, load-all store-all passes %.0f, saved by not storing unwritten attachments %.1f MB; clears the target already held left out %.2f (%.1f MB of stores), clear-only passes not opened %.2f (with a stencil clear triangle %.2f, %.1f MB of loads and stores); depth reads from the barrier interval's snapshot: pass ends saved %.2f (%.0f MB of stores and reloads), reads kept off the attachment %.2f, copies %.2f (%.1f MB); colour loads skipped (no draw of the pass writes them) %.2f (%.1f MB), pass ends for a draw that did %.2f; "
            "discards (no-ops, the content kept) per frame colour %.2f (targets %#x so far), depth / stencil %.2f", frame, rs, (unsigned long long)(bf - pbf), (unsigned long long)(bs - pbs),
            (unsigned long long)(cut - pcut), (unsigned long long)(ccut - pccut), (unsigned long long)(bsp - pbsp), (unsigned long long)(ud - pud), (unsigned long long)(uc - puc), (unsigned long long)(ull - pull_), (unsigned long long)(pm - ppm), (unsigned long long)(pr - ppr), (unsigned long long)(pf_ - ppf), (unsigned long long)(w5[1] - pw5[1]), (unsigned long long)(w5[2] - pw5[2]), (unsigned long long)(w5[5] - pw5[5]), (unsigned long long)(w5[3] - pw5[3]), (unsigned long long)(w5[0] - pw5[0]), (unsigned long long)(w5[4] - pw5[4]), (unsigned long long)(lt - plt), (unsigned long long)(ll - pll), (unsigned long long)(smp - psmp), (unsigned long long)(smc - psmc), (unsigned long long)(smw - psmw), (unsigned long long)(chm - pchm), (unsigned long long)(chd - pchd),
            (unsigned long long)(chs[1] - pchs[1]), (unsigned long long)(chs[2] - pchs[2]), (unsigned long long)(chs[3] - pchs[3]), (unsigned long long)(chs[7] - pchs[7]), (unsigned long long)(chs[5] - pchs[5]),
            (ld - pld) / 1048576.0 / nf, (st - pst) / 1048576.0 / nf, (fu - pfu) / nf, (udc - pudc) / 1048576.0 / nf, (sca - psca) / nf, (scb - pscb) / 1048576.0 / nf, (scp - pscp) / nf, (sctp - psctp) / nf, (sctb - psctb) / 1048576.0 / nf, (ds[0] - pds[0]) / nf, (ds[1] - pds[1]) / 1048576.0 / nf, (ds[2] - pds[2]) / nf, (ds[3] - pds[3]) / nf, (ds[4] - pds[4]) / 1048576.0 / nf, (ldn - pldn) / nf, (ldb - pldb) / 1048576.0 / nf, (lds - plds) / nf, (dc - pdc) / nf, atomic_load_explicit(&g_discard_cmask, memory_order_relaxed), (dd - pdd) / nf); psca = sca; pscp = scp; pscb = scb; psctp = sctp; psctb = sctb; memcpy(pds, ds, sizeof pds); pldn = ldn; pldb = ldb; plds = lds; pdc = dc; pdd = dd; pbs = bs; pbf = bf; pcut = cut; pccut = ccut; pbsp = bsp; pud = ud; puc = uc; pull_ = ull; ppm = pm; ppr = pr; ppf = pf_; memcpy(pw5, w5, sizeof pw5); plt = lt; pll = ll; psmp = smp; psmc = smc; psmw = smw; pchm = chm; pchd = chd; memcpy(pchs, chs, sizeof pchs);
        { void mtl_lsr_stats(uint64_t v[9]); static uint64_t plr[9]; uint64_t lr[9]; mtl_lsr_stats(lr);   // attachment traffic the replay proves unneeded (nvn_mtl.m: DM_NVN_CLEARED_LOAD, DM_NVN_COVERED_LOAD, DM_NVN_DS_DEAD_STORE, DM_NVN_MSAA_RESOLVE_ONLY; DM_NVN_HOST_BARRIER)
          void mtl_lcv_stats(uint64_t v[4]); static uint64_t plc[4]; uint64_t lc[4]; mtl_lcv_stats(lc);   // colour loads the pass's first draw covers whole (nvn_mtl.m lcv_confirm): attachments, bytes, passes, planned but not confirmed
          if (memcmp(lr, plr, sizeof lr) || memcmp(lc, plc, sizeof lc)) LOG("[nvn] attachment traffic proven unneeded up to frame %llu, per frame: colour loads of targets cleared whole %.2f (%.2f MB), colour loads the first draw covers whole %.2f (%.2f MB, in %.2f passes; planned, not confirmed at the draw %.2f), depth / stencil stores %.2f (%.2f MB; scans %.1f over %.0f ops), multisample sample stores %.2f (%.2f MB); host encoders with narrowed barriers %.1f",
              frame, (lr[0] - plr[0]) / nf, (lr[1] - plr[1]) / 1048576.0 / nf, (lc[0] - plc[0]) / nf, (lc[1] - plc[1]) / 1048576.0 / nf, (lc[2] - plc[2]) / nf, (lc[3] - plc[3]) / nf,
              (lr[2] - plr[2]) / nf, (lr[3] - plr[3]) / 1048576.0 / nf, (lr[6] - plr[6]) / nf, (lr[7] - plr[7]) / nf, (lr[4] - plr[4]) / nf, (lr[5] - plr[5]) / 1048576.0 / nf, (lr[8] - plr[8]) / nf);
          memcpy(plr, lr, sizeof plr); memcpy(plc, lc, sizeof plc); }
        { void mtl_cut_stats(uint64_t v[4]); static uint64_t pcs[4]; uint64_t cs[4]; mtl_cut_stats(cs);   // segment cuts (nvn_mtl.m sub_cut, DM_NVN_CUT_EVENT, DM_NVN_CUT_HOLD)
          if (cs[0] != pcs[0] || cs[2] != pcs[2]) LOG("[nvn] segment cuts up to frame %llu, per frame: made %.2f (%.2f of them with earlier work running, handed to the encode thread to hold: DM_NVN_CUT_HOLD; %.2f while the commit feedback still counted work and the GPU's event said it had run out: DM_NVN_CUT_EVENT), boundaries kept open with work running %.2f",
              frame, (cs[0] - pcs[0]) / nf, (cs[3] - pcs[3]) / nf, (cs[1] - pcs[1]) / nf, (cs[2] - pcs[2]) / nf);
          memcpy(pcs, cs, sizeof pcs); }
        void mtl_geohoist_stats(uint64_t *, uint64_t *, uint64_t *); static uint64_t pgh, pgr, pgs[6]; uint64_t gh, gr, gs[6]; mtl_geohoist_stats(&gh, &gr, gs);
        if (gh != pgh || gr != pgr) LOG("[nvn] geometry hoist up to frame %llu: %llu draws prepared ahead of their pass in %llu runs; runs ended by a raster read %llu, a draw that cannot be passed %llu, the table %llu, a kernel or capture hazard %llu, a draw not lean %llu, another op %llu",
            frame, (unsigned long long)(gh - pgh), (unsigned long long)(gr - pgr), (unsigned long long)(gs[0] - pgs[0]), (unsigned long long)(gs[1] - pgs[1]), (unsigned long long)(gs[2] - pgs[2]),
            (unsigned long long)(gs[3] - pgs[3]), (unsigned long long)(gs[4] - pgs[4]), (unsigned long long)(gs[5] - pgs[5]));
        pgh = gh; pgr = gr; memcpy(pgs, gs, sizeof pgs);
        { void mtl_passx_stats(uint64_t v[5]); static uint64_t ppx[5]; uint64_t px[5]; mtl_passx_stats(px);   // pass-count rules of upstream PR #3374 (nvn_mtl.m sm_plan, rg_plan, OP_BARRIER, rt_prefix)
          if (memcmp(px, ppx, sizeof px)) LOG("[nvn] pass merges up to frame %llu, per frame: slice-merged passes over several targets or 3D planes %.2f (DM_NVN_SLICE_MRT); level-grouped runs %.2f, one-draw passes they reordered %.2f (DM_NVN_LEVEL_GROUP); game barriers kept in the pass %.2f (DM_NVN_VBAR_PASS); leading-target continuations %.2f (DM_NVN_RT_SUBSET)",
              frame, (px[0] - ppx[0]) / nf, (px[1] - ppx[1]) / nf, (px[2] - ppx[2]) / nf, (px[3] - ppx[3]) / nf, (px[4] - ppx[4]) / nf);
          memcpy(ppx, px, sizeof ppx); }
        void mtl_geomesh_stats(uint64_t *, uint64_t *, uint64_t *, uint64_t *, uint64_t *); static uint64_t pmn, pmw, prd, prn, pre[5]; uint64_t mn, mw, rd, rn, re[5]; mtl_geomesh_stats(&mn, &mw, &rd, &rn, re);
        if (mn != pmn || mw != pmw) LOG("[nvn] geometry mesh draws up to frame %llu: %llu, and %llu through the compute path while their pipelines were built; %llu of them in %llu runs (one dispatch each), ended by an operation %llu, another draw %llu, the pass end %llu, a full table %llu, a fragment binding change %llu",
            frame, (unsigned long long)(mn - pmn), (unsigned long long)(mw - pmw), (unsigned long long)(rd - prd), (unsigned long long)(rn - prn),
            (unsigned long long)(re[0] - pre[0]), (unsigned long long)(re[1] - pre[1]), (unsigned long long)(re[2] - pre[2]), (unsigned long long)(re[3] - pre[3]), (unsigned long long)(re[4] - pre[4]));
        pmn = mn; pmw = mw; prd = rd; prn = rn; memcpy(pre, re, sizeof pre);
        uint64_t mtl_geocomp_stats(char *, size_t); char gc[768]; uint64_t gcn = mtl_geocomp_stats(gc, sizeof gc);   // why geometry draws took the compute path (nvn_geometry.inc GCP_*)
        if (gcn) LOG("[nvn] geometry compute path up to frame %llu: %s", frame, gc);
        void mtl_fb_stats(uint64_t *, uint64_t *, uint64_t *, uint64_t *); static uint64_t pfs, pfr, pft, pfw; uint64_t fs_, fr, ft, fw; mtl_fb_stats(&fs_, &fr, &ft, &fw);   // same-pass feedback (nvn_mtl.m fb_prepare)
        if (fs_ != pfs || fr != pfr || ft != pft) LOG("[nvn] same-pass feedback up to frame %llu, per frame: %.1f snapshots taken, %.1f draws reused one, %.1f read the tile (%.1f waited for their pipeline)",
            frame, (fs_ - pfs) / nf, (fr - pfr) / nf, (ft - pft) / nf, (fw - pfw) / nf);
        pfs = fs_; pfr = fr; pft = ft; pfw = fw;
        { void mtl_rfp_stats(uint64_t v[16]); static uint64_t prf[16]; uint64_t rf[16]; mtl_rfp_stats(rf);   // the replay's per-draw fast paths (nvn_mtl.m: DM_NVN_FB_STOR, DM_NVN_PSO_MEMO, DM_NVN_MTK_KEEP, DM_NVN_HTAB_ARENA, DM_NVN_PC_LAST), both sides of each A/B
          if (memcmp(rf, prf, sizeof rf)) LOG("[nvn] replay fast paths up to frame %llu, per frame: feedback storage checks lock-free %.1f, under the lock %.1f (DM_NVN_FB_STOR); pipeline lookups from the program's slot %.1f, hashed %.1f (DM_NVN_PSO_MEMO); task / mesh draws that kept their fragment block %.1f (DM_NVN_MTK_KEEP); "
              "handle tables built %.1f, written again into a new submission's arena %.1f (DM_NVN_HTAB_ARENA); pool lookups the last entry answered %.1f (DM_NVN_PC_LAST); feedback depth looks %.1f and walks %.1f answered by a kept finding (DM_NVN_FB_SCAN_CACHE); uniform size tables reused %.1f (DM_NVN_CBSIZE_REUSE)",
              frame, (rf[0] - prf[0]) / nf, (rf[1] - prf[1]) / nf, (rf[2] - prf[2]) / nf, (rf[3] - prf[3]) / nf, (rf[4] - prf[4]) / nf, (rf[5] - prf[5]) / nf, (rf[6] - prf[6]) / nf, (rf[7] - prf[7]) / nf, (rf[8] - prf[8]) / nf, (rf[9] - prf[9]) / nf, (rf[10] - prf[10]) / nf);
          memcpy(prf, rf, sizeof prf); }
        static uint64_t pps[POOL_STATS]; uint64_t ps[POOL_STATS]; mtl_pool_stats(ps);   // the tables of handles traced to no slot (nvn_mtl.m pool_gpu)
        void mtl_pool_spare_stats(uint64_t s[5]); static uint64_t pss[5]; uint64_t ss[5] = {0}; char psp[160] = "";   // the tables made and reused, the spares (nvn_mtl.m pool_table_give), for a profile with replay_spares (on or turned off, so both sides of the A/B have it) or DM_REPLAY_SPARES=1; every other game's line as before
        if (DM_GAME_REPLAY_SPARES || nvn_replay_spares()) { mtl_pool_spare_stats(ss); snprintf(psp, sizeof psp, "; tables made %.2f, reused %.2f (spares kept %llu of %llu, let go %llu)", (ss[0] - pss[0]) / nf, (ss[1] - pss[1]) / nf,
            (unsigned long long)ss[2], (unsigned long long)ss[3], (unsigned long long)(ss[4] - pss[4])); }
        if (ps[0] != pps[0] || ps[2] != pps[2] || ps[3] != pps[3]) {
            uint64_t into = ps[6] - pps[6], whole = ps[8] - pps[8] + ps[9] - pps[9] + ps[10] - pps[10];
            LOG("[nvn] pool tables up to frame %llu, per frame: %.2f built whole (%.2f ms), %.2f patched, %.2f kept; of these two %.2f over memory pool changes, %.2f over a new submission; "
                "patches into a spare of their table %.2f (%.0f entries written each), copied whole %.2f (no spare of the table %.2f, none finished %.2f, the log past them %.2f), %.3f ms; buffers %.1f MB in tables, %.1f MB spare%s",
                frame, (ps[0] - pps[0]) / nf, (ps[1] - pps[1]) / 1e3 / nf, (ps[2] - pps[2]) / nf, (ps[3] - pps[3]) / nf, (ps[4] - pps[4]) / nf, (ps[5] - pps[5]) / nf,
                into / nf, into ? (double)(ps[7] - pps[7]) / (double)into : 0.0, whole / nf, (ps[8] - pps[8]) / nf, (ps[9] - pps[9]) / nf, (ps[10] - pps[10]) / nf, (ps[11] - pps[11]) / 1e3 / nf, ps[12] / 1048576.0, ps[13] / 1048576.0, psp); }
        memcpy(pps, ps, sizeof pps); memcpy(pss, ss, sizeof pss);
        void mtl_gsb_stats(uint64_t *, uint64_t *); static uint64_t pgn, pgb; uint64_t gn, gb; mtl_gsb_stats(&gn, &gb);   // GPU textures' writes stored into their storage (nvn_mtl.m gsb_store)
        if (gn != pgn) LOG("[nvn] GPU texture storage up to frame %llu: %llu regions, %.1f MB written into their storage on the GPU (%.2f regions, %.2f MB per frame)",
            frame, (unsigned long long)(gn - pgn), (gb - pgb) / 1048576.0, (gn - pgn) / nf, (gb - pgb) / 1048576.0 / nf);
        pgn = gn; pgb = gb;
        char tc[400]; dm_thread_cpu(tc, sizeof tc, s);
        // Then the wake sources per second, to tell what drives the power line's wakeups: the host's sleeps and handoff polls (dm_wake_stats), the queue replay's 1 ms event polls
        // (nvn_queue.inc nq_worker) and the encode thread's wakes (nvn_rec.h rec_thread)
        char wk[4096]; dm_wake_stats(wk, sizeof wk, s); uint64_t nqp = atomic_load_explicit(&nq_event_polls, memory_order_relaxed), rw = mtl_rec_wakes();   // wk 4096: the event polls' and the GPU sync polls' parts after the rest, and with DM_YIELD_SITES the top sleepers' 1-5 ms sleep sites
        static uint64_t pab, pgwb; uint64_t ab = atomic_load_explicit(&g_acq_blocks, memory_order_relaxed), gwb = atomic_load_explicit(&g_gpu_wait_blocks, memory_order_relaxed);   // acquires that blocked for the display, the game's queue finishes and sync waits that blocked for the GPU (nvn_acquire_block)
        char tcr[400] = ""; if (dm_power_detail_on()) dm_tcore_text(tcr, sizeof tcr, s);   // the frame chain's threads by core type (dm_tcore_sample)
        LOG("[nvn] threads up to frame %llu: CPU %s; wake sources per second: %s; NVN queue event polls of 1 ms %.0f; encode thread wakes %.0f; acquires blocked for the display %.0f; queue finishes and sync waits blocked for the GPU %.0f%s",
            frame, tc, wk, (nqp - pnqp) / s, (rw - prw) / s, (ab - pab) / s, (gwb - pgwb) / s, tcr);
        pab = ab; pgwb = gwb; }
    else { char yt[1024], rs[512], tc[400], wk[2048], tcr[400]; dm_yield_top(yt, sizeof yt); mtl_res_stats(rs, sizeof rs); { char fw[512]; mtl_fwire_stats(fw, sizeof fw); } dm_thread_cpu(tc, sizeof tc, 1); dm_wake_stats(wk, sizeof wk, 1); dm_tcore_text(tcr, sizeof tcr, 1); power_detail(frame, 0, 0); }   // the first call only takes the baselines
    pt = t; pe = e; pcpu = cpu; pp = p; piw = iw; ppw = idw; pg = g; pgbusy = gbusy; pf = frame; mtl_bw(&pld, &pst, &pfu); pudc = mtl_udc_saved_bytes(); pnqp = atomic_load_explicit(&nq_event_polls, memory_order_relaxed); prw = mtl_rec_wakes();
}
// The thread policy line, every 300 frames from the present path. The time-constraint policy is set on the thread that acquires the window texture (nvnWindowAcquireTexture),
// and X1.0 read it back on the thread writing this line, the one that presents. Super Mario Odyssey acquires and presents on one thread ('in effect, current priority 97');
// Ocarina of Time acquires on its main thread and presents on 'Presentation Thread', so every window read 'not in effect, current priority 47' (a user-interactive thread's
// priority) of a thread that never had the policy. The line now reads the thread the policy was set on (g_rt_port, a send right of our own so that a thread that ended reads
// as ended, not as whatever thread reuses its name) and gives the presenting thread's class beside it. It also tells a policy the kernel still holds but runs as a standard
// thread (policy 1: demoted, as its fail-safe does to a real-time thread that runs too long without blocking) from one in effect (policy 2), and counts the acquires made on
// another thread than the one before (rt_comp_tick measures the per-frame CPU time of whichever thread acquires: across two threads its declaration means nothing).
// DM_FIELD_LOG=0 reads the presenting thread as X1.0 did. Logging only: the policy itself is set as before
static void rtw_states(char *out, size_t n);
static void rt_policy_line(unsigned wn, uint32_t wq) {
    const int fl = field_log(); mach_port_t self = pthread_mach_thread_np(pthread_self());
    pthread_mutex_lock(&g_rt_mu);
    mach_port_t q = fl && g_rt_port ? g_rt_port : self;   // the thread described
    thread_extended_info_data_t xi; mach_msg_type_number_t xc = THREAD_EXTENDED_INFO_COUNT; int okx = thread_info(q, THREAD_EXTENDED_INFO, (thread_info_t)&xi, &xc) == KERN_SUCCESS;
    thread_time_constraint_policy_data_t tp; mach_msg_type_number_t tc = THREAD_TIME_CONSTRAINT_POLICY_COUNT; boolean_t def = 0;
    int okp = thread_policy_get(q, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&tp, &tc, &def) == KERN_SUCCESS, rt_live = okp && !def;   // def = 1: the real-time policy is not in effect (never set / revoked)
    pthread_mutex_unlock(&g_rt_mu);
    const char *st = rt_live ? "in effect" : "not in effect";
    if (fl && q != self && !okx && !okp) st = "unknown (the thread it was set on has ended)";
    else if (fl && rt_live && okx && xi.pth_policy != POLICY_RR) st = "set, but run as a standard thread (demoted)";
    char who[768] = "";
    if (fl) {
        char me[64]; th_name(pthread_self(), me, sizeof me); int w;
        if (q == self) w = snprintf(who, sizeof who, "; read on %s, which presents%s%s", me, !(g_rt_comp_ms > 0) ? (rt_on() ? " (no policy set yet)" : " (no policy: DM_RT=0)")
                                    : pthread_equal(g_rt_th, pthread_self()) ? " and acquires the window texture: the thread the policy was set on" : "; the policy was set on ", g_rt_comp_ms > 0 && !pthread_equal(g_rt_th, pthread_self()) ? g_rt_name : "");
        else {
            thread_extended_info_data_t pi; mach_msg_type_number_t pc = THREAD_EXTENDED_INFO_COUNT; int okm = thread_info(self, THREAD_EXTENDED_INFO, (thread_info_t)&pi, &pc) == KERN_SUCCESS;
            qos_class_t qc = QOS_CLASS_UNSPECIFIED; int rp = 0; pthread_get_qos_class_np(pthread_self(), &qc, &rp);
            w = snprintf(who, sizeof who, "; read on %s, the thread it was set on (it acquires the window texture); the thread presenting is %s, QoS %#x at priority %d", g_rt_name, me, (unsigned)qc, okm ? pi.pth_curpri : -1);
        }
        static uint64_t pmv; uint64_t mv = atomic_load_explicit(&g_acq_moves, memory_order_relaxed);
        if (mv != pmv && w > 0 && (size_t)w < sizeof who) w += snprintf(who + w, sizeof who - (size_t)w, "; acquired on another thread than the acquire before %llu times in this window", (unsigned long long)(mv - pmv));
        pmv = mv;
        static uint64_t pchk, pdem; uint64_t chk = atomic_load_explicit(&g_acq_chk, memory_order_relaxed), dem = atomic_load_explicit(&g_acq_dem, memory_order_relaxed);   // acq_demote_check (DM_POWER_DETAIL)
        if (chk != pchk && w > 0 && (size_t)w < sizeof who) w += snprintf(who + w, sizeof who - (size_t)w, "; the acquiring thread checked in %llu frames, in %llu of them run as a standard thread or below priority 97 (demoted)", (unsigned long long)(chk - pchk), (unsigned long long)(dem - pdem));
        pchk = chk; pdem = dem;
        if (nvn_replay_rt() && w > 0 && (size_t)w < sizeof who) rtw_states(who + w, sizeof who - (size_t)w);
    }
    char wqs[96];
    if (wq == UINT32_MAX && wn) {
        unsigned q_ui = 0, q_in = 0, q_ut = 0, q_oth = 0;
        dm_guest_work_qos_counts(&q_ui, &q_in, &q_ut, &q_oth);
        if (q_oth) snprintf(wqs, sizeof wqs, "mixed (UI %u / IN %u / UT %u / other %u)", q_ui, q_in, q_ut, q_oth);
        else snprintf(wqs, sizeof wqs, "mixed (UI %u / IN %u / UT %u)", q_ui, q_in, q_ut);
    } else snprintf(wqs, sizeof wqs, "%#x", wq);
    static uint64_t prt_over; uint64_t rto = atomic_load_explicit(&g_rt_over, memory_order_relaxed), rto_d = rto - prt_over; prt_over = rto;
    char ovs[64] = ""; if (rto_d) snprintf(ovs, sizeof ovs, ", %llu frames past it", (unsigned long long)rto_d);
    LOG("[nvn] thread policy: main thread real-time computation %.2f ms / period %.2f ms, real-time policy %s, current priority %d (base %d, policy %d)%s; %u worker threads QoS %s; present QoS %#x%s", g_rt_comp_ms, g_rt_period_ms, st, okx ? xi.pth_curpri : -1, okx ? xi.pth_priority : -1, okx ? xi.pth_policy : -1, ovs, wn, wqs, mtl_present_qos(), who);
}
// The translation detail line's split of the submit cost and its waits (DM_FIELD_LOG on; logging only), per frame of the window: the game threads' command copy (nvn_queue_submit) and the
// rest, the replay's (nq_worker's nodes and presents), in CPU and wall time, which add up to the line's own CPU and wall; then the wall time waited for g_sub_mu by the game's submits
// (behind a replayed node) and by the replay (behind a submit's copy), for g_rmu by the replay and by the other threads together (texture and sampler registrations), and for the encode
// thread by the replay's drains (rec_drain, about 20 a frame in Ocarina of Time), and for the residency commit lock (g_res_commit_mu: the set's commit and the queue commits kept apart
// from it) by the replay and by the other threads together. The waits are not part of the CPU time; a replay's g_sub_mu wait is outside its cost scope too, the others inside it. The replay's
// g_sub_mu waits include its lends of the lock to a submit mid-node (nvn_queue.inc nq_sub_yield: the handoff, the submit's copy and taking it back), which its node's cost scope leaves out.
// q, m: nq_wait_stats / mtl_wait_stats now, pq, pm at the last line
static void wait_split(char *out, size_t n, const uint64_t q[7], const uint64_t pq[7], const uint64_t m[11], const uint64_t pm[11], double nf, double wall_ns, double cpu_ns) {
    double cw = (double)(q[1] - pq[1]), cc = (double)(q[2] - pq[2]);
    snprintf(out, n, "; of the submit per frame, the game threads' command copy CPU %.3f ms / wall %.3f ms (%.1f submits) and the replay CPU %.3f ms / wall %.3f ms; waits per frame: "
             "the game's submits for g_sub_mu %.3f ms (%.1f waits), the replay for g_sub_mu %.3f ms (%.1f), for g_rmu %.3f ms (%.1f), other threads for g_rmu %.3f ms (%.1f), "
             "the replay for the encode thread %.3f ms (%.1f of %.1f drains blocked), the replay for the residency commit lock %.3f ms (%.1f), other threads for it %.3f ms (%.1f)",
             cc / 1e6 / nf, cw / 1e6 / nf, (double)(q[0] - pq[0]) / nf, (cpu_ns - cc) / 1e6 / nf, (wall_ns - cw) / 1e6 / nf,
             (double)(q[3] - pq[3]) / 1e6 / nf, (double)(q[4] - pq[4]) / nf, (double)(q[5] - pq[5]) / 1e6 / nf, (double)(q[6] - pq[6]) / nf,
             (double)(m[0] - pm[0]) / 1e6 / nf, (double)(m[1] - pm[1]) / nf, (double)(m[2] - pm[2]) / 1e6 / nf, (double)(m[3] - pm[3]) / nf,
             (double)(m[6] - pm[6]) / 1e6 / nf, (double)(m[5] - pm[5]) / nf, (double)(m[4] - pm[4]) / nf,
             (double)(m[7] - pm[7]) / 1e6 / nf, (double)(m[8] - pm[8]) / nf, (double)(m[9] - pm[9]) / 1e6 / nf, (double)(m[10] - pm[10]) / nf);
}
static void tsummary(uint64_t frame) {
    char line[1024]; size_t o = 0;
    for (int k = 0; k < 6; k++) {
        unsigned n = g_tn[k] < TWIN ? g_tn[k] : TWIN; if (!n) continue;
        double v[TWIN]; memcpy(v, g_tw[k], n * sizeof *v); qsort(v, n, sizeof *v, dcmp);
        o += snprintf(line + o, sizeof line - o, " %s p50 %.2f / p95 %.2f / max %.2f ms (%u frames);", g_tname[k], v[n / 2], v[(n * 95) / 100 < n ? (n * 95) / 100 : n - 1], v[n - 1], n);
    }
    char uin[96]; front_ui_note(uin, sizeof uin, g_ui_tw); memset(g_ui_tw, 0, sizeof g_ui_tw);
    LOG("[nvn] timing up to frame %llu:%s%s", frame, line, uin + (*uin ? 1 : 0));   // the timing items end with ";": the note follows after one space
    { static uint64_t pic; uint64_t ic = atomic_load(&g_itv_changes);   // the game's own pacing at work: a game that drops to its half rate and back does it here
      if (ic != pic) LOG("[nvn] present interval up to frame %llu: the game changed it %llu times (%llu since the start)", frame, (unsigned long long)(ic - pic), (unsigned long long)ic); pic = ic; }
    if (wa_log()) { static uint64_t pa[5], pc; uint64_t a[5], c = atomic_load(&g_wa_changes); for (int i = 1; i < 5; i++) a[i] = atomic_load_explicit(&g_wa_at[i], memory_order_relaxed);   // DM_NVN_WIN_ACTIVE_LOG
      LOG("[nvn] window active textures up to frame %llu: presents at 1 %llu / at 2 %llu / at 3 %llu / at 4 or more %llu; changes %llu (%llu since the start)", frame, (unsigned long long)(a[1] - pa[1]),
          (unsigned long long)(a[2] - pa[2]), (unsigned long long)(a[3] - pa[3]), (unsigned long long)(a[4] - pa[4]), (unsigned long long)(c - pc), (unsigned long long)c);
      memcpy(pa, a, sizeof pa); pc = c; }
    { void mtl_pso_line(char *, size_t); char pl[1536]; mtl_pso_line(pl, sizeof pl); LOG("[nvn] pipelines up to frame %llu: %s", frame, pl); }   // 1536: with every wait reason, the compute part and the pulling-base kick counts the line is about 900 characters at five-digit counts and times, and about 980 at seven-digit ones, too near the old 1024
    double tgt = 1000.0 / mtl_fps_target();   // milliseconds one frame should take: 16.7 at 60 fps, 33.3 when the game itself asks for 30 (the over-time / dropped-frame counts below use it)
    { unsigned n = g_tn[0] < TWIN ? g_tn[0] : TWIN, over = 0; double v[TWIN];   // frame interval gets its own line (M1 baseline): number of frames longer than one frame period in this window and p99
      if (n) { memcpy(v, g_tw[0], n * sizeof *v); qsort(v, n, sizeof *v, dcmp); for (unsigned i = 0; i < n; i++) over += v[i] > tgt;
        LOG("[nvn] frame interval up to frame %llu: >%.1fms %u / %u frames, p99 %.2f ms", frame, tgt, over, n, v[(n * 99) / 100 < n ? (n * 99) / 100 : n - 1]); } }
    { unsigned n = g_presn < TWIN ? g_presn : TWIN, k = 0, drop = 0, discard = 0; double v[TWIN];   // on-screen present: dropped frame = on screen longer than its hold × 1.5 (pres_expect_ms) or discarded
      for (unsigned i = 0; i < n; i++) { double x = g_pres_iv[i]; if (x < 0) { drop++; discard++; } else if (x > 0) { v[k++] = x; drop += x > g_pres_exp[i] * 1.5; } }
      task_vm_info_data_t vi; mach_msg_type_number_t vc = TASK_VM_INFO_COUNT; double fp = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &vc) == KERN_SUCCESS ? vi.phys_footprint / 1048576.0 : -1;
      double br = dm_brightness_now();   // footprint / brightness are carried on the on-screen present row: does not depend on the tick-entry observation gate (camp runs have it too)
      char pun[96]; front_ui_note(pun, sizeof pun, g_ui_pw);   // presents of this window made with the front end's menu over the game or out of focus: their drops may be the system's drawing
      if (k) { qsort(v, k, sizeof *v, dcmp); LOG("[nvn] on-screen up to frame %llu: %u frames, dropped %u (discarded %u), p99 %.2f ms; footprint %.0f MiB; brightness %.2f; thermal %d%s", frame, k + discard, drop, discard, v[(k * 99) / 100 < k ? (k * 99) / 100 : k - 1], fp, br, dm_thermal_now(), pun); }
      g_presn = 0; memset(g_ui_pw, 0, sizeof g_ui_pw); }
    power_line(frame);
    dr_line(frame);
    if (frame_wg_on()) frame_wg_line(frame);
    { static uint64_t prev[8], pf; uint64_t v[8]; mtl_vbuf_stats(&v[0], &v[1], &v[2], &v[3], &v[4], &v[5]); mtl_ft_stats(&v[6], &v[7]);
      if (pf && frame > pf) { double nf = (double)(frame - pf);
          LOG("[nvn] vertex bindings up to frame %llu: per frame address lookups %.0f / reused %.0f, vertex table writes %.0f / skipped %.0f, streams not 4-byte aligned copied %.1f (%.2f MB); fragment table writes %.0f / skipped %.0f", frame,
              (v[0] - prev[0]) / nf, (v[1] - prev[1]) / nf, (v[2] - prev[2]) / nf, (v[3] - prev[3]) / nf, (v[4] - prev[4]) / nf, (v[5] - prev[5]) / nf / 1048576.0, (v[6] - prev[6]) / nf, (v[7] - prev[7]) / nf); }
      memcpy(prev, v, sizeof prev); pf = frame; }
    { static uint64_t pi, pc, pd, pf; uint64_t ci = atomic_load(&g_cum_sub_instr), cc = atomic_load(&g_cum_sub_cpu_ns), ps_, dr_; mtl_stats(&ps_, &dr_);   // translation layer
      if (pf && frame > pf && dr_ > pd) LOG("[nvn] translation up to frame %llu: %.0f instructions per draw, submit per frame %.2f M instructions / CPU %.3f ms, %.0f draws per frame", frame,
          (double)(ci - pi) / (double)(dr_ - pd), (ci - pi) / 1e6 / (double)(frame - pf), (cc - pc) / 1e6 / (double)(frame - pf), (double)(dr_ - pd) / (double)(frame - pf));
      { static uint64_t py, pk, pw; uint64_t cy = atomic_load(&g_cum_sub_cyc), ck = atomic_load(&g_cum_sub_sys_ns), cw = atomic_load(&g_cum_sub_wall_ns);
        static uint64_t pq[7], pm[11]; uint64_t q[7], m[11]; nq_wait_stats(q); mtl_wait_stats(m);   // the split and the waits (wait_split)
        if (pf && frame > pf && ci > pi && cy > py) { double nf = (double)(frame - pf), cyc = (double)(cy - py), cpu = (double)(cc - pc);
          char wx[1024] = ""; if (field_log()) wait_split(wx, sizeof wx, q, pq, m, pm, nf, (double)(cw - pw), cpu);
          qos_class_t qc = QOS_CLASS_UNSPECIFIED; int rp = 0; pthread_get_qos_class_np(pthread_self(), &qc, &rp);
          uint64_t aw = 0, ag = 0; int an = 0; void mtl_alloc_stats(uint64_t *, uint64_t *, int *); mtl_alloc_stats(&aw, &ag, &an);
          static uint64_t pyn, pyns; uint64_t yn = 0, yns = 0; dm_main_yield_stats(&yn, &yns);
          LOG("[nvn] translation detail up to frame %llu: submit per frame %.2f M cycles (%.2f cycles per instruction), CPU %.3f ms of which kernel %.3f ms, wall clock %.3f ms; mean clock %.2f GHz (cycles / CPU time); this thread's QoS %#x; allocator pools %d, GPU waits so far %llu; real-time declared computation %.2f ms; main thread yields per frame %.0f / %.3f ms%s", frame,
              cyc / 1e6 / nf, cyc / (double)(ci - pi), cpu / 1e6 / nf, (double)(ck - pk) / 1e6 / nf, (double)(cw - pw) / 1e6 / nf, cpu > 0 ? cyc / cpu : 0, (unsigned)qc, an, (unsigned long long)aw, g_rt_comp_ms, (double)(yn - pyn) / nf, (double)(yns - pyns) / 1e6 / nf, wx); pyn = yn; pyns = yns; }
        if (frame % 300 == 0) { unsigned wn = 0; uint32_t wq = dm_guest_work_qos(&wn); rt_policy_line(wn, wq); }
        { static uint64_t le, lr, lp, lx, lq; uint64_t ae, ar, ap, ax = mtl_args_xpass_stat(), aq = mtl_args_partial_stat(); mtl_args_stats(&ae, &ar, &ap);   // argument blocks per frame: encoded, reused, patched (of them partial: DM_NVN_ARGS_PARTIAL), and of those the reuses across passes or programs (DM_NVN_ARGS_XPASS)
          const double fn = frame > pf ? (double)(frame - pf) : 1;
          if (le || lr) LOG("[nvn] argument blocks per frame: encoded %.0f, reused %.0f, patched %.0f (partial %.0f); of reuse and patch, across passes or programs %.0f", (ae - le) / fn, (ar - lr) / fn, (ap - lp) / fn, (aq - lq) / fn, (ax - lx) / fn);
          mtl_args_stats_log(frame, fn);   // DM_NVN_ARGS_STATS: why blocks were encoded and where the time went, the same window
          le = ae; lr = ar; lp = ap; lx = ax; lq = aq; }
        py = cy; pk = ck; pw = cw; memcpy(pq, q, sizeof pq); memcpy(pm, m, sizeof pm); }
      pi = ci; pc = cc; pd = dr_; pf = frame; }
    uint64_t up, re, es = mtl_pkg_edge_skips(), fa, pr, op, oc, uhc, uhp; mtl_pkg_stats(&up, &re); nvn_dirty_stats(&fa, &pr); nvn_dirty_open_stats(&op, &oc); nvn_dirty_unhold_stats(&uhc, &uhp);
    uint64_t ptn, ptk, ptu, ptb, ptw; void mtl_part_reupload_stats(uint64_t *, uint64_t *, uint64_t *, uint64_t *, uint64_t *); mtl_part_reupload_stats(&ptn, &ptk, &ptu, &ptb, &ptw);
    // The page-fault hook's own cost since the previous line (two clock reads a fault): write faults a second, the hook's time a second and per fault (its range lookup and mprotect),
    // and whether it finds ranges through the address index (DM_NVN_DIRTY_INDEX) or scans every one; Ocarina of Time's item 9 in NX18-X2.0 oot-alldata-analysis.md
    char fh[160]; { static uint64_t pfc, pfn, pft; uint64_t fc, fn, ft = now_ns(); nvn_dirty_fault_stats(&fc, &fn);
      double ws = pft && ft > pft ? (ft - pft) / 1e9 : 0;
      if (ws > 0) snprintf(fh, sizeof fh, "; fault hook %.0f/s, %.3f ms/s, %.2f us each (%s)", (fc - pfc) / ws, (fn - pfn) / 1e6 / ws, fc > pfc ? (fn - pfn) / 1e3 / (fc - pfc) : 0.0, nvn_dirty_index_on() ? "index" : "scan");
      else fh[0] = 0;
      pfc = fc; pfn = fn; pft = ft; }
    uint64_t cdn, cdb, cbn, cbi, cbk, epl = 0, epc = 0; void mtl_reup_coalesce_stats(uint64_t *, uint64_t *, uint64_t *, uint64_t *, uint64_t *); mtl_reup_coalesce_stats(&cdn, &cdb, &cbn, &cbi, &cbk); mtl_pkg_edge_poll_stats(&epl, &epc);
    size_t ft_live = 0, ft_ep = 0; uint64_t ft_es = 0;
    pthread_mutex_lock(&g_ft_mu); ft_live = g_nft; ft_ep = g_ft_edge_poll_n; ft_es = g_ft_edge_skips; pthread_mutex_unlock(&g_ft_mu);
    char fby[220]; fby[0] = 0;
    { uint64_t fb[NVN_WP_N], pb[NVN_WP_N]; nvn_dirty_fault_by(fb, pb);
      static const char *const nm[NVN_WP_N] = {"other", "pkg", "edge", "ft", "gws", "sp", "vc"};
      size_t o = 0; int any = 0;
      for (int i = 0; i < NVN_WP_N; i++) if (fb[i] || pb[i]) {
          o += (size_t)snprintf(fby + o, sizeof fby - o, "%s%s %llu/%llup", any++ ? ", " : " [by: ", nm[i], (unsigned long long)fb[i], (unsigned long long)pb[i]);
          if (o + 2 >= sizeof fby) break;
      }
      if (any && o + 2 <= sizeof fby) snprintf(fby + o, sizeof fby - o, "]"); }
    LOG("[nvn] packaged textures: first uploads %llu, re-uploads on pool content change %llu, writes beside a texture only (not re-uploaded) %llu (registered %llu); edge-polled %llu pkg (%llu checks) / %zu reg (registered alive %zu); write-protection faults %llu%s%s, pages unprotected before host writes %llu, on texture release %llu (%llu calls), opened for pool buffers %llu (changed while open %llu); missed %llu (cumulative); CPU-written textures alive %u; partial re-uploads %llu (levels of layers kept %llu, deswizzled %llu; %.1f MB kept), made whole as what they would keep was not known good (its upload still running or dropped) %llu; coalesced: re-uploads deferred to a later submission %llu (%.1f MB not read then), banded re-uploads %llu (%llu images, %.1f MB of their bands kept)", up, re, es, (unsigned long long)ft_es, (unsigned long long)epl, (unsigned long long)epc, ft_ep, ft_live, fa, fby, fh, pr, (unsigned long long)uhp, (unsigned long long)uhc, op, oc, mtl_pkg_miss(), mtl_cpu_tex_count(), ptn, ptk, ptu, ptb / 1048576.0, ptw, cdn, cdb / 1048576.0, cbn, cbi, cbk / 1048576.0);
    {   // Whole sparse textures' content checks since the previous line (nvn_mtl.m pkg_sparse_clean): page-table walks, and checks the pool's change log and kept runs answered (DM_NVN_SPARSE_LOG)
        static uint64_t pw, pl; uint64_t w, l; int on; void mtl_sparse_check_stats(uint64_t *, uint64_t *, int *); mtl_sparse_check_stats(&w, &l, &on);
        if (w != pw || l != pl) LOG("[nvn] sparse texture checks: page-table walks %llu, from the change log %llu (DM_NVN_SPARSE_LOG %s)", (unsigned long long)(w - pw), (unsigned long long)(l - pl), on ? "on" : "off");
        pw = w; pl = l; }
    memset(g_tn, 0, sizeof g_tn);
}
static void lean_summary(uint64_t frame, int force) {
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    static uint64_t last_ns, last_f;
    static unsigned win_drop;
    static double win_p99;
    pthread_mutex_lock(&mu);
    if (!force) {
        unsigned n = g_presn < TWIN ? g_presn : TWIN, k = 0, drop = 0; double v[TWIN];
        for (unsigned i = 0; i < n; i++) {
            double x = g_pres_iv[i];
            if (x < 0) drop++;
            else if (x > 0) { v[k++] = x; drop += x > g_pres_exp[i] * 1.5; }
        }
        double p99 = 0;
        if (k) { qsort(v, k, sizeof *v, dcmp); p99 = v[(k * 99) / 100 < k ? (k * 99) / 100 : k - 1]; }
        else {
            unsigned tn = g_tn[0] < TWIN ? g_tn[0] : TWIN;
            if (tn) { memcpy(v, g_tw[0], tn * sizeof *v); qsort(v, tn, sizeof *v, dcmp); p99 = v[(tn * 99) / 100 < tn ? (tn * 99) / 100 : tn - 1]; }
        }
        win_drop += drop;
        if (p99 > win_p99) win_p99 = p99;
        g_presn = 0; memset(g_ui_pw, 0, sizeof g_ui_pw); memset(g_ui_tw, 0, sizeof g_ui_tw); memset(g_tn, 0, sizeof g_tn);
    }
    uint64_t now = now_ns();
    if (!last_ns) last_ns = g_t0_ns ? g_t0_ns : now;
    uint64_t dt_ns = now > last_ns ? now - last_ns : 0;
    if ((!force && dt_ns < 60000000000ull) || (force && frame <= last_f)) { pthread_mutex_unlock(&mu); return; }
    double dt_s = dt_ns > 0 ? dt_ns / 1e9 : 0.0;
    double fps = dt_s > 0.0 && frame > last_f ? (double)(frame - last_f) / dt_s : 0.0;
    double elapsed = g_t0_ns && now > g_t0_ns ? (now - g_t0_ns) / 1e9 : 0.0;
    unsigned drop_out = win_drop; double p99_out = win_p99;
    last_ns = now; last_f = frame; win_drop = 0; win_p99 = 0;
    pthread_mutex_unlock(&mu);
    task_vm_info_data_t vi; mach_msg_type_number_t vc = TASK_VM_INFO_COUNT;
    double fp = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &vc) == KERN_SUCCESS ? vi.phys_footprint / 1048576.0 : -1;
    LOG("[nvn] summary at %.0f s, frame %llu: %.1f fps, p99 %.2f ms, dropped %u; footprint %.0f MiB; thermal %d",
        elapsed, (unsigned long long)frame, fps, p99_out, drop_out, fp, dm_thermal_now());
    if (&dm_gov_ctrl_line_) {
        uint32_t ev = atomic_load_explicit(&dm_gov_ctrl_line_.evals, memory_order_relaxed);
        if (ev > 0u) {
            uint32_t ane = atomic_load_explicit(&dm_gov_ctrl_line_.ane_evals, memory_order_relaxed);
            uint32_t cpu = atomic_load_explicit(&dm_gov_ctrl_line_.cpu_evals, memory_order_relaxed);
            uint32_t slp = atomic_load_explicit(&dm_gov_ctrl_line_.cold_evals, memory_order_relaxed);
            uint32_t ph  = atomic_load_explicit(&dm_gov_ctrl_line_.phase, memory_order_relaxed);
            uint32_t pr  = atomic_load_explicit(&dm_gov_ctrl_line_.pre_ramps, memory_order_relaxed);
            uint32_t sh  = atomic_load_explicit(&dm_gov_ctrl_line_.shields_fired, memory_order_relaxed);
            uint32_t trm = atomic_load_explicit(&dm_gov_ctrl_line_.trims_fired, memory_order_relaxed);
            uint32_t rbk = atomic_load_explicit(&dm_gov_ctrl_line_.rollbacks, memory_order_relaxed);
            uint32_t ahc = dm_gov_autohdr_cadence();
            int32_t  rq  = atomic_load_explicit(&dm_gov_ctrl_line_.reward_q10, memory_order_relaxed);
            uint32_t wq  = atomic_load_explicit(&dm_gov_ctrl_line_.online_norm_q10, memory_order_relaxed);
            uint32_t adm = atomic_load_explicit(&dm_gov_ctrl_line_.ane_admit_mask, memory_order_relaxed);
            uint32_t gr  = dm_gov_gpu_res_permille();
            uint32_t grt = dm_gov_gpu_res_trims();
            char gr_buf[48] = "";
            if (gr > 0u || grt > 0u) {
                snprintf(gr_buf, sizeof gr_buf, " gr=%u\xE2\x80\xB0 gr_trims=%u", (unsigned)gr, (unsigned)grt);
            }
            LOG("[bowser] summary at %.0f s: evals=%u(ane=%u cpu=%u sleep=%u) ph=%u pr=%u sh=%u trims=%u rb=%u ahc=1/%u r=%+.2f w=%.3f adm=0x%x%s",
                elapsed, (unsigned)ev, (unsigned)ane, (unsigned)cpu, (unsigned)slp,
                (unsigned)ph, (unsigned)pr, (unsigned)sh, (unsigned)trm, (unsigned)rbk,
                (unsigned)ahc, (double)rq / 1024.0, (double)wq / 1024.0, (unsigned)adm, gr_buf);
        }
    }
}
// DM_SLOWFRAME=1 (test switch, read over the log port on a real device): per-frame timings are first stored in a ring of the last 16 frames; dropped frames are judged 8 frames late (GPU / on-screen present times are back by then),
// and only for dropped frames is one line "[slowframe]\t<frame number>\t@<name>=<value>..." written to the log, plus one denominator line every 300 frames. No per-frame file is written: the log tee fsyncs every line, and writing line by line would disturb the readings
#define SRN 16
static struct { uint64_t f; int n; const char *k[64]; double v[64]; } g_sr[SRN];
static int g_slow = -1;
static int slow_on(void) {
    if (g_slow < 0) { const char *e = getenv("DM_SLOWFRAME"); g_slow = e && *e && strcmp(e, "0") && strcmp(e, "off"); }
    return g_slow;
}
static int frame_rec(void) { return g_tsv || slow_on(); }
static void trow(uint64_t f, const char *name, double v) {
    if (g_tsv) fprintf(g_tsv, "%llu\t%s\t%.3f\n", f, name, v);
    if (slow_on()) { __typeof__(g_sr[0]) *r = &g_sr[f % SRN]; if (r->f != f) { r->f = f; r->n = 0; } if (r->n < 64) { r->k[r->n] = name; r->v[r->n++] = v; } }
}
static double srow(uint64_t f, const char *name, double dflt) {
    __typeof__(g_sr[0]) *r = &g_sr[f % SRN];
    if (r->f == f) for (int i = 0; i < r->n; i++) if (!strcmp(r->k[i], name)) return r->v[i];
    return dflt;
}
// Dropped-frame definition: on-screen present interval > the frame's hold (pres_expect_ms: 16.7 ms at 60 fps, 33.3 ms at 30 or with the frame step at 2 vsyncs) ×1.5 or −1; without a window (no on-screen present time) fall back to the present call interval
static void slow_emit(uint64_t f) {
    static uint64_t judged, slow;
    double pm = srow(f, "@presented_ms", 0), fr = srow(f, "@frame_ms", 0), lim = (g_pres_exp_last > 0 ? g_pres_exp_last : 1000.0 / mtl_fps_target()) * 1.5;   // called right after that frame's interval was recorded
    int has = mtl_has_window(), bad = has ? (pm > lim || pm < 0) : fr > lim;
    if (has ? pm != 0 : fr != 0) judged++;
    if (bad) {
        slow++;
        char b[4096]; size_t o = snprintf(b, sizeof b, "[slowframe]\t%llu", f);
        __typeof__(g_sr[0]) *r = &g_sr[f % SRN];
        for (int i = 0; i < r->n && o < sizeof b - 64; i++) o += snprintf(b + o, sizeof b - o, "\t%s=%.3f", r->k[i], r->v[i]);
        double m = 0; for (uint64_t p = f >= 3 ? f - 3 : 0; p < f; p++) { double x = srow(p, "@frame_ms", 0); if (x > m) m = x; }
        snprintf(b + o, sizeof b - o, "\t@prev3_max_frame_ms=%.3f", m);
        fprintf(stderr, "%s\n", b);
    }
    if (f % 300 == 0) fprintf(stderr, "[slowframe]\t#\tup to frame %llu\tjudged=%llu\tslow=%llu\tcriterion=%s\n", f, judged, slow, has ? "on-screen interval" : "present call interval (no window)");
}
// Declaration for the time-constraint (real-time) thread: period = present period, constraint = period, computation = the CPU time this thread actually needs per frame.
// The computation used to be hard-coded at 2 ms, while the game main thread (game logic + recording + submit replay) takes about 10 ms per frame when hot - a 5× gap between declared and actual:
// a real-time thread that exceeds its declared computation gets demoted by the system, and the performance controller also sets frequency from the declaration (this declaration is how the system learns the frame deadline and the workload).
// DM_RT_COMP=<ms> fixes the declaration; default auto = every 120 frames take the larger of 1.25 × the p90 and 1.1 × the peak of this thread's per-frame CPU time and re-declare if it differs from the declared value by > 15% (capped at 0.9 × period).
// DM_RT=0 leaves the acquire thread on the standard policy (its QoS only), for power A/B: the real-time declaration is how the performance controller learns the frame deadline, and it may hold the clock up for it
static _Atomic uint32_t g_rt_decl_us[3];   // currently declared RT computation (us): 0=main, 1=replay, 2=encode
static _Atomic uint32_t g_rt_want_us[3];   // latest unclamped RT computation demand (us): 0=main, 1=replay, 2=encode
static int nvn_host_pcores(void) {
    static _Atomic int cached = 0;
    int c = atomic_load_explicit(&cached, memory_order_relaxed);
    if (c > 0) return c;
#ifdef __APPLE__
    int sum = 0;
    int levels = 0; size_t lsz = sizeof levels;
    if (sysctlbyname("hw.nperflevels", &levels, &lsz, NULL, 0) == 0 && levels > 0) {
        if (levels > 8) levels = 8;
        for (int i = 0; i < levels; i++) {
            if (i > 0) {
                char key[48], name[64];
                snprintf(key, sizeof key, "hw.perflevel%d.name", i);
                size_t nsz = sizeof name;
                if (sysctlbyname(key, name, &nsz, NULL, 0) != 0 || nsz == 0) continue;
                name[nsz < sizeof name ? nsz : sizeof name - 1] = '\0';
                if (strcasecmp(name, "Efficiency") == 0) continue;
            }
            char key[48];
            snprintf(key, sizeof key, "hw.perflevel%d.logicalcpu", i);
            uint32_t v = 0; size_t sz = sizeof v;
            if (sysctlbyname(key, &v, &sz, NULL, 0) == 0 && v > 0) sum += (int)v;
        }
    }
    if (sum > 0) c = sum;
    else {
        uint32_t v = 0; size_t sz = sizeof v;
        if (sysctlbyname("hw.perflevel0.logicalcpu", &v, &sz, NULL, 0) == 0 && v > 0) c = (int)v;
        else if ((sz = sizeof v, sysctlbyname("hw.logicalcpu", &v, &sz, NULL, 0) == 0) && v > 0) c = (int)v;
        else {
#if TARGET_OS_IPHONE
            c = 2;
#else
            c = 4;
#endif
        }
    }
#else
    c = 4;
#endif
    atomic_store_explicit(&cached, c, memory_order_relaxed);
    return c;
}
DM_LINE(_Atomic int, g_rt_budget_pinned);
#define g_rt_budget_pinned (g_rt_budget_pinned_line_.g_rt_budget_pinned)
static int nvn_rt_budget_pct(int pcores) {
    static _Atomic int cached = -1;
    int c = atomic_load_explicit(&cached, memory_order_relaxed);
    if (c >= 0) return c;
    const char *e = getenv("DM_RT_BUDGET_PCT");
    atomic_store_explicit(&g_rt_budget_pinned, (e && *e) ? 1 : 0, memory_order_relaxed);
    int v = nvn_rt_budget_pct_parse(e, pcores);
    int was = -1;
    if (atomic_compare_exchange_strong(&cached, &was, v) && v > 0)
        LOG("[nvn] RT aggregate budget: %d%% of frame period across main+replay+encode (%d P-cores, %s)",
            v, pcores, e && *e ? "DM_RT_BUDGET_PCT" : "2-P-core default");
    return atomic_load_explicit(&cached, memory_order_relaxed);
}
static void nvn_rt_load_active(int slot, double active[3]) {
    for (int i = 0; i < 3; i++)
        active[i] = (double)atomic_load_explicit(&g_rt_decl_us[i], memory_order_relaxed) / 1000.0;
    // When main or replay computes its budget clamp, reserve dm-encode's unclamped demand (bounded to enc_cap inside
    // nvn_rt_budget_clamp_ms) whenever dm-encode is active, so a low prior clamp on dm-encode cannot starve it permanently.
    if (slot != NVN_RT_SLOT_ENCODE && active[NVN_RT_SLOT_ENCODE] > 0.0) {
        double w = (double)atomic_load_explicit(&g_rt_want_us[NVN_RT_SLOT_ENCODE], memory_order_relaxed) / 1000.0;
        if (w > active[NVN_RT_SLOT_ENCODE]) active[NVN_RT_SLOT_ENCODE] = w;
    }
}
static double nvn_rt_clamp_slot_ex(int slot, uint64_t period_ns, double want_ms, int record_want) {
    if (record_want && slot >= 0 && slot <= 2 && want_ms > 0.0)
        atomic_store_explicit(&g_rt_want_us[slot], (uint32_t)(want_ms * 1000.0), memory_order_relaxed);
    int pcores = nvn_host_pcores();
    int base_pct = nvn_rt_budget_pct(pcores);
    int pct = dm_gov_rt_budget_pct(base_pct, pcores, atomic_load_explicit(&g_rt_budget_pinned, memory_order_relaxed), dm_thermal_fast());
    if (pct <= 0 || !period_ns) return want_ms;
    double active[3];
    nvn_rt_load_active(slot, active);
    double clamped = nvn_rt_budget_clamp_ms(slot, (double)period_ns / 1e6, want_ms, active, pcores, pct);
    if (record_want && clamped < want_ms - 0.05) {
        static _Atomic int logged;
        if (!atomic_exchange_explicit(&logged, 1, memory_order_relaxed))
            LOG("[nvn] RT aggregate budget clamp: slot %d %.2f -> %.2f ms (active main=%.2f replay=%.2f encode=%.2f ms, budget %.2f ms @ %d%%)",
                slot, want_ms, clamped, active[0], active[1], active[2],
                ((double)period_ns / 1e6) * (double)pct / 100.0, pct);
    }
    return clamped;
}
static double nvn_rt_clamp_slot(int slot, uint64_t period_ns, double want_ms) {
    return nvn_rt_clamp_slot_ex(slot, period_ns, want_ms, 1);
}
static int nvn_rt_enc_needs_room(uint64_t period_ns) {
    if (!period_ns || nvn_rt_budget_pct(nvn_host_pcores()) <= 0) return 0;
    double decl = (double)atomic_load_explicit(&g_rt_decl_us[NVN_RT_SLOT_ENCODE], memory_order_relaxed) / 1000.0;
    double want = (double)atomic_load_explicit(&g_rt_want_us[NVN_RT_SLOT_ENCODE], memory_order_relaxed) / 1000.0;
    return nvn_rt_enc_starved((double)period_ns / 1e6, decl, want);
}
static int nvn_enc_frame_wg_on(void) {
    static _Atomic int v = -1;
    int c = atomic_load_explicit(&v, memory_order_relaxed);
    if (c >= 0) return c;
    const char *e = getenv("DM_ENC_FRAME_WG");
    int pcores = nvn_host_pcores();
    int on = (e && *e) ? atoi(e) != 0 : (pcores > 2);
    int was = -1;
    if (atomic_compare_exchange_strong(&v, &was, on) && !on && pcores <= 2)
        LOG("[nvn] frame workgroup: 'dm-encode' skipped on %d-P-core host (set DM_ENC_FRAME_WG=1 to join)", pcores);
    return atomic_load_explicit(&v, memory_order_relaxed);
}
static int nvn_frame_wg_allow_worker(const char *who) {
    if (who && !strcmp(who, "dm-encode")) return nvn_enc_frame_wg_on();
    return 1;
}
// Join the frame workgroup from dedicated NVN worker threads (NVN queue replay, dm-encode) independent of replay_rt.
void nvn_frame_wg_join_worker(const char *who) {
    if (!t_fwg_joined && frame_wg_on() && nvn_frame_wg_allow_worker(who)) { t_fwg_joined = 1; dm_frame_wg_join(who); }
}
static int rt_on(void) { static int v = -1; if (v < 0) { const char *e = getenv("DM_RT"); v = !(e && !strcmp(e, "0")); if (!v) LOG("[nvn] DM_RT=0: the present thread gets no time-constraint policy (QoS only)"); } return v; }
static void rt_port_restore_standard_locked(void) {
    if (!g_rt_port) return;
    thread_standard_policy_data_t st = {0};
    (void)thread_policy_set(g_rt_port, THREAD_STANDARD_POLICY, (thread_policy_t)&st, THREAD_STANDARD_POLICY_COUNT);
    mach_port_deallocate(mach_task_self(), g_rt_port);
    g_rt_port = 0;
}
static void rt_release_orphaned_main(void) {
    if (!atomic_load_explicit(&g_rt_decl_us[NVN_RT_SLOT_MAIN], memory_order_relaxed) && !g_rt_port) return;
    int released = 0;
    pthread_mutex_lock(&g_rt_mu);
    if (g_rt_port || g_rt_comp_ms > 0.0) {
        rt_port_restore_standard_locked();
        g_rt_th = (pthread_t)0;
        g_rt_comp_ms = 0.0;
        g_rt_period_ms = 0.0;
        g_rt_name[0] = 0;
        atomic_store_explicit(&g_rt_decl_us[NVN_RT_SLOT_MAIN], 0, memory_order_relaxed);
        released = 1;
    }
    pthread_mutex_unlock(&g_rt_mu);
    if (released) {
        static _Atomic int logged;
        if (!atomic_exchange_explicit(&logged, 1, memory_order_relaxed))
            LOG("[nvn] present thread time-constraint policy released: window acquires moved to generic job-pool workers");
    }
}
static void set_time_constraint_comp_ex(uint64_t period_ns, uint64_t comp_ns, int force) {
    if (!rt_on()) return;
    static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb);
    if (comp_ns < 1000000ull) comp_ns = 1000000ull; if (comp_ns > period_ns * 9 / 10) comp_ns = period_ns * 9 / 10;
    double raw_ms = (double)comp_ns / 1e6;
    double clamped_ms = nvn_rt_clamp_slot(NVN_RT_SLOT_MAIN, period_ns, raw_ms);
    if (clamped_ms < raw_ms) {
        comp_ns = (uint64_t)(clamped_ms * 1e6);
        if (comp_ns < 1000000ull) comp_ns = 1000000ull;
    }
    if (!force && pthread_equal(g_rt_th, pthread_self()) && g_rt_comp_ms > 0.0 &&
        fabs((double)comp_ns / 1e6 - g_rt_comp_ms) < 0.05 &&
        fabs((double)period_ns / 1e6 - g_rt_period_ms) < 0.05) return;
    thread_time_constraint_policy_data_t p = {
        .period = (uint32_t)(period_ns * tb.denom / tb.numer), .computation = (uint32_t)(comp_ns * tb.denom / tb.numer),
        .constraint = (uint32_t)(period_ns * tb.denom / tb.numer), .preemptible = 1};
    kern_return_t kr = thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    if (kr == KERN_SUCCESS) {
        if (force) atomic_fetch_add_explicit(&g_rt_reapply_cnt, 1, memory_order_relaxed);
        g_rt_comp_ms = comp_ns / 1e6; g_rt_period_ms = period_ns / 1e6;
        atomic_store_explicit(&g_rt_decl_us[NVN_RT_SLOT_MAIN], (uint32_t)(comp_ns / 1000ull), memory_order_relaxed);
        if (!pthread_equal(g_rt_th, pthread_self())) {   // another thread: restore THREAD_STANDARD_POLICY on the old owner before dropping its port, then record the new owner
            mach_port_t p = pthread_mach_thread_np(pthread_self());
            pthread_mutex_lock(&g_rt_mu);
            rt_port_restore_standard_locked();
            g_rt_port = mach_port_mod_refs(mach_task_self(), p, MACH_PORT_RIGHT_SEND, 1) == KERN_SUCCESS ? p : 0;
            g_rt_th = pthread_self(); th_name(g_rt_th, g_rt_name, sizeof g_rt_name);
            pthread_mutex_unlock(&g_rt_mu);
            if (frame_wg_on() && !t_fwg_joined) { t_fwg_joined = 1; char nm[64]; th_name(pthread_self(), nm, sizeof nm); dm_frame_wg_join(nm); }   // once per thread
        }
    }
    // The first 20 declarations, then each whose count is a power of two: a game that changes its present interval every frame changes the period with it, and this line came with
    // each change (upstream NXNative 5cf87e305 relies on its rt_declare limit for this; the 300-frame thread policy line still says what is in effect)
    static _Atomic uint64_t decl; uint64_t n = atomic_fetch_add(&decl, 1) + 1;
    if (n <= 20 || !(n & (n - 1)))
        LOG("[nvn] present thread time-constraint policy (period %.3f ms, computation %.3f ms) %s%s", period_ns / 1e6, comp_ns / 1e6, kr == KERN_SUCCESS ? "set" : "failed to set",
            n > 20 ? " (declarations past the 20th are written at powers of two)" : "");
}
static void set_time_constraint_comp(uint64_t period_ns, uint64_t comp_ns) { set_time_constraint_comp_ex(period_ns, comp_ns, 0); }
static int rt_comp_fixed_ms(void) { static int v = -2; if (v == -2) { const char *e = getenv("DM_RT_COMP"); v = e && *e && strcmp(e, "auto") ? atoi(e) : -1; } return v; }   // -1 = auto
// The fixed value, or in auto mode the computation declared so far (auto's starting value of 2 ms only the first time): a reset to 2 ms at each period change under-declared the thread until the next p90
static void set_time_constraint(uint64_t period_ns) { int f = rt_comp_fixed_ms(); set_time_constraint_comp(period_ns, f > 0 ? (uint64_t)f * 1000000ull : g_rt_comp_ms > 0 ? (uint64_t)(g_rt_comp_ms * 1e6) : 2000000ull); }
// Immediate overrun boost for the acquiring thread (matches nvn_rtw_tick): returns the raised computation in ms (> cur_ms), or 0 if no immediate raise is needed.
static double rt_comp_overrun_ms(double frame_ms, double cur_ms, double period_ms) {
    if (frame_ms <= cur_ms || period_ms <= 0.0) return 0.0;
    double cap = period_ms * 0.9, c = frame_ms * 1.1;
    if (c < 1.0) c = 1.0;
    if (c > cap) c = cap;
    return c > cur_ms ? c : 0.0;
}
// Called every frame at acquire: records this thread's CPU time since the last call; in auto mode raises on sustained overrun and re-declares based on p90/p99
static void rt_comp_tick(uint64_t period_ns) {
    if (rt_comp_fixed_ms() > 0 || !period_ns || !g_rt_comp_ms) return;
    static pthread_t last_th; static uint64_t last, last_wall; static double win[120], recent_ema_ms; static int n, over_streak;
    pthread_t self = pthread_self();
    uint64_t c = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    uint64_t wnow = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!last || !pthread_equal(last_th, self)) { last_th = self; last = c; last_wall = wnow; n = 0; over_streak = 0; recent_ema_ms = 0.0; return; }
    double frame_ms = c > last ? (double)(c - last) / 1e6 : 0.0;
    double wall_ms = wnow > last_wall ? (double)(wnow - last_wall) / 1e6 : 0.0;
    last = c; last_wall = wnow;
    double period_ms = period_ns / 1e6;
    // Ignore multi-frame stalls (area loads, transitions, background resume): CPU accumulated over a loading pause is not a 60 Hz frame budget and must not latch RT to 15 ms.
    if (wall_ms > period_ms * 2.5 || frame_ms > period_ms) { over_streak = 0; return; }
    // Raise on 2 consecutive overruns (rejects 1-frame spikes) capped at 0.6 x period so main never over-commits both P-cores alongside replay RT; full window still covers sustained heavy scenes.
    if (frame_ms > g_rt_comp_ms && pthread_equal(g_rt_th, self)) {
        atomic_fetch_add_explicit(&g_rt_over, 1, memory_order_relaxed);
        if (++over_streak >= 2) {
            double boost = rt_comp_overrun_ms(frame_ms, g_rt_comp_ms, period_ms);
            double imm_cap = period_ms * 0.6;
            if (boost > imm_cap) boost = imm_cap;
            if (boost > g_rt_comp_ms) set_time_constraint_comp(period_ns, (uint64_t)(boost * 1e6));
            over_streak = 0;
        }
    } else {
        over_streak = 0;
    }
    if (pthread_equal(g_rt_th, self) && nvn_rt_enc_needs_room(period_ns)) {
        uint32_t wu = atomic_load_explicit(&g_rt_want_us[NVN_RT_SLOT_MAIN], memory_order_relaxed);
        double want = wu ? (double)wu / 1000.0 : g_rt_comp_ms;
        double lim = nvn_rt_clamp_slot_ex(NVN_RT_SLOT_MAIN, period_ns, want, 0);
        if (lim < g_rt_comp_ms - 0.15) set_time_constraint_comp(period_ns, (uint64_t)(want * 1e6));
    }
    {
        static int last_gov_pct;
        int pcores = nvn_host_pcores();
        int cur_gov_pct = dm_gov_rt_budget_pct(nvn_rt_budget_pct(pcores), pcores,
            atomic_load_explicit(&g_rt_budget_pinned, memory_order_relaxed), dm_thermal_fast());
        if (!last_gov_pct) {
            last_gov_pct = cur_gov_pct;
        } else if (abs(cur_gov_pct - last_gov_pct) >= 5 && pthread_equal(g_rt_th, self)) {
            last_gov_pct = cur_gov_pct;
            uint32_t wu = atomic_load_explicit(&g_rt_want_us[NVN_RT_SLOT_MAIN], memory_order_relaxed);
            double want = wu ? (double)wu / 1000.0 : g_rt_comp_ms;
            set_time_constraint_comp(period_ns, (uint64_t)(want * 1e6));
        }
    }
    recent_ema_ms = recent_ema_ms > 0.0 ? (recent_ema_ms * (23.0 / 24.0) + frame_ms * (1.0 / 24.0)) : frame_ms;
    win[n++] = frame_ms;
    // Decay down faster when currently declared high (> 0.5 x period) or when the 24-frame rolling EMA drops meaningfully below comp_ms.
    int target_n = g_rt_comp_ms > period_ms * 0.5 ? 30 : 120;
    if (n >= 24 && recent_ema_ms * 1.35 < g_rt_comp_ms) target_n = 24;
    if (n < target_n) return;
    double v[120]; memcpy(v, win, (size_t)n * sizeof *v); qsort(v, (size_t)n, sizeof *v, dcmp);
    int cnt = n; n = 0;
    // Use p90 x 1.20 and 2nd-highest x 1.08 (p99 on 120 frames, rejecting a single outlier while covering recurring spikes) with 1.0 ms floor.
    double p90 = v[(cnt - 1) * 9 / 10], peak = cnt >= 4 ? v[cnt - 2] : v[cnt - 1];
    double comp = fmax(p90 * 1.20, peak * 1.08), cap = period_ms * 0.9; if (comp > cap) comp = cap; if (comp < 1.0) comp = 1.0;
    atomic_store_explicit(&g_rt_want_us[NVN_RT_SLOT_MAIN], (uint32_t)(comp * 1000.0), memory_order_relaxed);
    double eff = nvn_rt_clamp_slot_ex(NVN_RT_SLOT_MAIN, period_ns, comp, 0);
    if (comp > g_rt_comp_ms * 1.15 || comp < g_rt_comp_ms * 0.90 || (eff < comp - 0.05 && eff < g_rt_comp_ms - 0.15))
        set_time_constraint_comp(period_ns, (uint64_t)(comp * 1e6));
}
// ---------- The replay threads' time-constraint policy (nvn_rt.h; the profile's replay_rt, DM_REPLAY_RT) ----------
// In Ocarina of Time's slow windows on an iPhone 18 Pro Max (X1.0) the 'NVN queue replay' thread ran the same ~60 M instructions a frame at 1.6-2.0 GHz (12-13 ms of CPU) that took 5-6 ms
// at 3.9-4.3 GHz in the fast ones, while only the thread that acquires the window declared a frame deadline; the replay and encode threads had QoS user-interactive alone
// (docs/reference/frame-rate.md, The replay threads declared no frame deadline)
static int replay_rt_mode(const char *e, int dflt) { return e && *e ? *e != '0' : dflt; }   // DM_REPLAY_RT: 1 on, 0 off; unset or empty, the profile's
static int replay_rt_pick(const char *e, int profile, int explicit_key, int is_ios, const char **src) {
    if (e && *e) { if (src) *src = "DM_REPLAY_RT"; return *e != '0'; }
    if (explicit_key) { if (src) *src = "game profile replay_rt"; return profile != 0; }
    if (is_ios) { if (src) *src = "the iOS default"; return 1; }
    if (src) *src = "game profile replay_rt";
    return profile != 0;
}
int nvn_replay_rt(void) {
    static _Atomic int v = -1; int c = atomic_load_explicit(&v, memory_order_relaxed); if (c >= 0) return c;
    const char *e = getenv("DM_REPLAY_RT"), *src = NULL;
    int on = replay_rt_pick(e, DM_GAME_REPLAY_RT, DM_GAME_RRT_EXPLICIT, TARGET_OS_IPHONE, &src), was = -1;
    if (atomic_compare_exchange_strong(&v, &was, on) && on)
        LOG("[nvn] replay threads: 'NVN queue replay' and 'dm-encode' declare a time-constraint policy sized to their own CPU time per frame (%s)", src);
    return on;
}
double nvn_rtw_size_ms(const double *v, int n, double period_ms) {
    double floor_ms = fmin(1.25, fmax(0.65, period_ms * 0.04));
    double hi = period_ms * NVN_RTW_CAP, comp = period_ms * NVN_RTW_START;
    if (n > NVN_RTW_WIN) n = NVN_RTW_WIN;
    if (v && n > 0) {
        double s[NVN_RTW_WIN];
        memcpy(s, v, (size_t)n * sizeof *s);
        qsort(s, (size_t)n, sizeof *s, dcmp);
        double p90 = s[(n - 1) * 9 / 10];
        double peak = s[n >= 16 ? n - 2 : n - 1];
        comp = fmax(p90 * 1.20, peak * 1.08);
    }
    return comp < floor_ms ? floor_ms : comp > hi ? hi : comp;
}
static void rtw_declare_ex(nvn_rtw *w, uint64_t period_ns, double comp_ms, int force) {
    static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb);
    int slot = (w->name && !strcmp(w->name, "dm-encode")) ? NVN_RT_SLOT_ENCODE : NVN_RT_SLOT_REPLAY;
    comp_ms = nvn_rt_clamp_slot(slot, period_ns, comp_ms);
    if (comp_ms > 50.0) comp_ms = 50.0;   // XNU refuses a computation over its largest real-time quantum (50 ms): a present period over 62.5 ms (15 fps) would ask for more
    if (!force && w->comp_ms > 0.0 &&
        fabs(comp_ms - w->comp_ms) < 0.05 &&
        fabs((double)period_ns / 1e6 - w->period_ms) < 0.05) return;
    uint64_t comp_ns = (uint64_t)(comp_ms * 1e6);
    thread_time_constraint_policy_data_t p = {
        .period = (uint32_t)(period_ns * tb.denom / tb.numer), .computation = (uint32_t)(comp_ns * tb.denom / tb.numer),
        .constraint = (uint32_t)(period_ns * tb.denom / tb.numer), .preemptible = 1};
    mach_port_t self = pthread_mach_thread_np(pthread_self());
    kern_return_t kr = thread_policy_set(self, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    // Only a first declaration that fails ends the policy for good (the thread keeps its QoS). A later one that fails keeps the declaration in effect and its size, and the
    // next tick tries again; its line is logged within the same 16
    if (kr != KERN_SUCCESS) { int first = !(w->comp_ms > 0); if (first) w->failed = 1;
        if (first || w->logged < 16) { if (!first) w->logged++; LOG("[nvn] replay threads: '%s' time-constraint policy (period %.3f ms, computation %.3f ms) failed to set (%d): %s", w->name, period_ns / 1e6, comp_ms, kr, first ? "it keeps its QoS" : "the previous one stays"); }
        return; }
    if (force) atomic_fetch_add_explicit(&g_rt_reapply_cnt, 1, memory_order_relaxed);
    pthread_mutex_lock(&g_rt_mu);   // rtw_states reads these from the thread writing the policy line
    int first = !(w->comp_ms > 0); w->comp_ms = comp_ms; w->period_ms = period_ns / 1e6;
    atomic_store_explicit(&g_rt_decl_us[slot], (uint32_t)(comp_ms * 1000.0), memory_order_relaxed);
    if (first) {   // a send right of our own, so that the line reads this thread and a thread that ended reads as ended
        w->port = mach_port_mod_refs(mach_task_self(), self, MACH_PORT_RIGHT_SEND, 1) == KERN_SUCCESS ? self : 0;
        if (g_nrtw < (int)(sizeof g_rtw / sizeof *g_rtw)) g_rtw[g_nrtw++] = w;
    }
    pthread_mutex_unlock(&g_rt_mu);
    if (first && frame_wg_on() && !t_fwg_joined && nvn_frame_wg_allow_worker(w->name)) { t_fwg_joined = 1; dm_frame_wg_join(w->name); }   // the frame workgroup: each replay thread joins at its first declaration if not already joined
    if (w->logged < 16) { w->logged++; LOG("[nvn] replay threads: '%s' time-constraint policy (period %.3f ms, computation %.3f ms) set%s", w->name, period_ns / 1e6, comp_ms, first ? " (the thread's first)" : w->logged == 16 ? "; later changes are not logged" : ""); }
}
static void rtw_declare(nvn_rtw *w, uint64_t period_ns, double comp_ms) { rtw_declare_ex(w, period_ns, comp_ms, 0); }
static _Atomic uint64_t g_rtw_wg_frame = UINT64_MAX;
void nvn_rtw_tick(nvn_rtw *w, uint64_t frame) {
    if (w->failed || frame == UINT64_MAX) return;
    uint64_t period = atomic_load_explicit(&g_rt_frame_ns, memory_order_relaxed);
    if (!period) return;   // no window texture acquired yet
    if (t_fwg_joined) dm_frame_wg_poll_rearm();
    int slot = (w->name && !strcmp(w->name, "dm-encode")) ? NVN_RT_SLOT_ENCODE : NVN_RT_SLOT_REPLAY;
    if (w->started && w->comp_ms > 0.0) {
        static __thread uint64_t t_rtw_reapply_seen;
        uint64_t rgen = atomic_load_explicit(&g_rt_reapply_gen, memory_order_acquire);
        if (t_rtw_reapply_seen != rgen) {
            t_rtw_reapply_seen = rgen;
            uint32_t wu = atomic_load_explicit(&g_rt_want_us[slot], memory_order_relaxed);
            double want = wu ? (double)wu / 1000.0 : w->comp_ms;
            rtw_declare_ex(w, period, want, 1);
        }
    }
    uint64_t cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    uint64_t wnow = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!w->started) {
        w->started = 1; w->frame = frame; w->cpu = cpu; w->wall = wnow; w->over_streak = 0; w->settled = 0; w->recent_ema_ms = 0.0;
        double pms = period / 1e6;
        double init_ms = pms * (slot == NVN_RT_SLOT_ENCODE ? NVN_RTW_ENCODE_START : NVN_RTW_START);
        double lo = nvn_rtw_floor_ms(pms), hi = pms * (slot == NVN_RT_SLOT_ENCODE ? NVN_RTW_ENCODE_CAP : NVN_RTW_CAP);
        if (init_ms < lo) init_ms = lo;
        if (init_ms > hi) init_ms = hi;
        rtw_declare(w, period, init_ms);
        if (slot == NVN_RT_SLOT_REPLAY && frame_wg_on() && t_fwg_joined && atomic_load_explicit(&g_acq_wg_replay, memory_order_relaxed)) {
            if (atomic_exchange_explicit(&g_rtw_wg_frame, frame, memory_order_relaxed) != frame) {
                dm_frame_wg_end();
                dm_frame_wg_begin(period);
            }
        }
        return;
    }
    if (frame <= w->frame) return;   // the replay's frame goes back when jobs of two queues interleave (nq_report_due)
    if (slot == NVN_RT_SLOT_REPLAY && frame_wg_on() && t_fwg_joined && atomic_load_explicit(&g_acq_wg_replay, memory_order_relaxed)) {
        if (atomic_exchange_explicit(&g_rtw_wg_frame, frame, memory_order_relaxed) != frame) {
            dm_frame_wg_end();
            dm_frame_wg_begin(period);
        }
    }
    uint64_t df = frame - w->frame;
    double per = (double)(cpu - w->cpu) / 1e6 / (double)df;
    double wall_ms = wnow > w->wall ? (double)(wnow - w->wall) / 1e6 : 0.0;
    w->frame = frame; w->cpu = cpu; w->wall = wnow;
    double pms = period / 1e6;
    if (fabs(pms - w->period_ms) > w->period_ms * 0.01) { double c = w->comp_ms, lo = nvn_rtw_floor_ms(pms), hi = pms * NVN_RTW_CAP; rtw_declare(w, period, c < lo ? lo : c > hi ? hi : c); }   // the present period changed: the computation kept, within the new bounds
    // Ignore single-frame area-load / texture-upload burst stalls so one transition frame does not latch replay RT to 15 ms for 120-239 frames.
    if (df == 1 && wall_ms > pms * 2.5 && per > pms * 0.9) { w->over_streak = 0; return; }
    if (per > w->comp_ms) {
        __atomic_fetch_add(&w->over, 1, __ATOMIC_RELAXED);
        if (++w->over_streak >= 2) {
            double c = fmin(pms * NVN_RTW_CAP, per * 1.1); if (c > w->comp_ms) rtw_declare(w, period, c);
            w->over_streak = 0;
        }
    } else {
        w->over_streak = 0;
    }
    if (slot != NVN_RT_SLOT_ENCODE && nvn_rt_enc_needs_room(period)) {
        uint32_t wu = atomic_load_explicit(&g_rt_want_us[slot], memory_order_relaxed);
        double want = wu ? (double)wu / 1000.0 : w->comp_ms;
        double lim = nvn_rt_clamp_slot_ex(slot, period, want, 0);
        if (lim < w->comp_ms - 0.15) rtw_declare(w, period, want);
    }
    {
        static _Thread_local int t_last_gov_pct;
        int pcores = nvn_host_pcores();
        int cur_gov_pct = dm_gov_rt_budget_pct(nvn_rt_budget_pct(pcores), pcores,
            atomic_load_explicit(&g_rt_budget_pinned, memory_order_relaxed), dm_thermal_fast());
        if (!t_last_gov_pct) {
            t_last_gov_pct = cur_gov_pct;
        } else if (abs(cur_gov_pct - t_last_gov_pct) >= 5 && w->comp_ms > 0.0) {
            t_last_gov_pct = cur_gov_pct;
            uint32_t wu = atomic_load_explicit(&g_rt_want_us[slot], memory_order_relaxed);
            double want = wu ? (double)wu / 1000.0 : w->comp_ms;
            rtw_declare(w, period, want);
        }
    }
    w->recent_ema_ms = w->recent_ema_ms > 0.0 ? (w->recent_ema_ms * (23.0 / 24.0) + per * (1.0 / 24.0)) : per;
    w->win[w->n++] = per;
    int target_n = !w->settled ? 16 : (w->comp_ms > pms * 0.6 ? 30 : NVN_RTW_WIN);
    if (w->n >= 24 && w->recent_ema_ms * 1.35 < w->comp_ms) target_n = 24;
    if (w->n < target_n) return;
    double comp = nvn_rtw_size_ms(w->win, w->n, pms); w->n = 0; w->settled = 1;
    atomic_store_explicit(&g_rt_want_us[slot], (uint32_t)(comp * 1000.0), memory_order_relaxed);
    double eff = nvn_rt_clamp_slot_ex(slot, period, comp, 0);
    if (comp > w->comp_ms * 1.15 || comp < w->comp_ms * 0.90 || (eff < comp - 0.05 && eff < w->comp_ms - 0.15))
        rtw_declare(w, period, comp);
}
// For the thread policy line (rt_policy_line, DM_FIELD_LOG on): each replay thread's declaration, read on that thread's own port: in effect (policy 2), demoted (still set, run as a
// standard thread), not in effect, or ended
static void rtw_states(char *out, size_t n) {
    size_t o = 0; out[0] = 0;
    pthread_mutex_lock(&g_rt_mu);
    if (!g_nrtw) o += (size_t)snprintf(out, n, "; replay threads: no time-constraint policy set yet");
    for (int i = 0; i < g_nrtw && o < n; i++) {
        nvn_rtw *w = g_rtw[i]; thread_extended_info_data_t xi; mach_msg_type_number_t xc = THREAD_EXTENDED_INFO_COUNT; thread_time_constraint_policy_data_t tp; mach_msg_type_number_t tc = THREAD_TIME_CONSTRAINT_POLICY_COUNT; boolean_t def = 0;
        int okx = w->port && thread_info(w->port, THREAD_EXTENDED_INFO, (thread_info_t)&xi, &xc) == KERN_SUCCESS, okp = w->port && thread_policy_get(w->port, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&tp, &tc, &def) == KERN_SUCCESS, live = okp && !def;
        const char *st = !okx && !okp ? "unknown (the thread has ended)" : live && okx && xi.pth_policy != POLICY_RR ? "set, but run as a standard thread (demoted)" : live ? "in effect" : "not in effect";
        uint64_t over = __atomic_load_n(&w->over, __ATOMIC_RELAXED), since = over - w->over_shown; w->over_shown = over;   // frames whose CPU time ran past the computation declared, since the line before
        o += (size_t)snprintf(out + o, n - o, "; %s real-time computation %.2f ms / period %.2f ms, %s, current priority %d (policy %d), %llu frames past it since the last line", w->name, w->comp_ms, w->period_ms, st, okx ? xi.pth_curpri : -1, okx ? xi.pth_policy : -1, (unsigned long long)since);
    }
    pthread_mutex_unlock(&g_rt_mu);
}
static void sleep_until_ns(uint64_t dl) {   // absolute time on the monotonic clock
    static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb);
    if (dl <= now_ns()) return;
    nvn_acquire_block();   // every caller is the acquire's pacing. It can wait for the thread lock (dm_thread_display_wait takes it), so the time left is read after it: read
                           // before, that wait was added to the sleep and the wake overshot dl by it
    uint64_t now = now_ns(); if (dl <= now) return;
    mach_wait_until(mach_absolute_time() + (dl - now) * tb.denom / tb.numer);
}
// Present is fixed at 60 Hz: the adaptive mechanism stepped down at frame 60 in 24/24 real-device logs and never came back up, so for this phase 60 fps is the hard floor.
// DM_PRESENT_HZ=0 (uncapped frame rate) serves only as an explicit performance profiling switch: some of the game's UI logic counts frames (with the same save, uncapped gives
// 4181 SaveIndicatorPanel entries and capped at 60 fps gives 0, which matches the ground truth), so uncapped is a semantically wrong way to run and must not be used as a criterion / cross-check / default. Unit tests set it directly with nvn_present_config
static int g_hz = -1, g_display_mode;
static _Atomic int g_game_itv = 1;   // when pacing by the game's interval, the interval the game currently sets (in game mode 2 = 30 fps; nvn_game_fps reports it to the graphics layer, which sets the display link from it)
void nvn_present_config(int hz, int display_mode) { g_hz = hz; g_display_mode = display_mode; }
static _Atomic uint64_t g_itv2_since;   // start of the game's current run of even intervals >= 2 (now_ns; 0 = it is 1 or odd now)
// The frame rate the game itself asks for: 30 in game mode when the present interval has been 2 (or another even interval) for a full second (the display link follows at 30 Hz, mtl_fps_target), otherwise 60; back to 60 at once when the interval returns to 1 or turns odd.
// An odd interval has no whole number of 30 Hz ticks: interval 3 took (3 + 1) / 2 = 2 ticks (mtl_link_wait_tick), 66.7 ms a frame where the game asked for 50 (Donkey Kong Bananza, which steps 2 → 3 when its GPU
// time passes 33 ms, ran at 15 fps for 20). On the 60 Hz link it takes its 3 ticks.
// The one-second hold: Mario 1.2.1 picks the interval from the previous frame's time (main+0xcfd24), setting 2 for the frame after a slow one and then 1 again (123 times in two minutes on an iPhone). Following that frame by frame would flap the display-link mode;
//   a single interval-2 frame is instead kept on screen for its own period by the display-link callback, and the next acquire waits as many ticks (mtl_link_wait_tick, nvn_mtl.m), without changing the mode
// Frame step (patch_nso.py FRAME_STEP: Tears of the Kingdom 1.4.3, Breath of the Wild 1.9.0): the game no longer picks an interval. The host hands it each frame's step in whole vsyncs
// (fstep_tick, nvn_fstep.h) and presents follow the hold k it decides with it
__attribute__((weak)) uint8_t *dm_fps_state;   // loader.c; graphics unit tests have no loader
__attribute__((weak)) void dm_state_env_tick(uint64_t presents) { (void)presents; }   // loader.c: the build's game switches in the state page again (ENV rows, state_env_apply), about once a second
__attribute__((weak)) _Atomic(uint32_t *) dm_interval_floor;   // loader.c: the interval floor's word (patch_nso.py "Interval floor"); graphics unit tests have no loader
__attribute__((weak)) int dm_fps_step_max;   // loader.c: the largest step the stubs give the game (0 = FSTEP_MAX; upstream 1e3fd031)
__attribute__((weak)) void dm_fps_lock_tick(void) {}   // hle_fpslock.c: engine frame limits in game memory (Monster Hunter Rise); graphics unit tests have no host
static int g_engine_stub = 1;   // the weak dm_fps_lock_engine's answer, for graphics unit tests (t_nvn sets it)
__attribute__((weak)) int dm_fps_lock_engine(void) { return g_engine_stub; }   // hle_fpslock.c: the host writes fps_target into an engine limiter of this main
__attribute__((weak)) void dm_ue_cvar_tick(void) {}   // hle_uecvar.c: Unreal's texture streaming pool (profile ue_texture_pool)
__attribute__((weak)) int dm_movie_playing(void) { return 0; }   // hle_movie.c: a movie's pictures are being handed out; graphics unit tests have no movie decoder
__attribute__((weak)) int dm_movie_fps(void) { return 0; }   // hle_movie.c: the playing movie's pictures a second (0 = none, or not known: the movie::Decoder path's 30)
// A movie above 30 pictures a second (Ocarina of Time's 60 fps nn::codec movies, whose pictures the host hands out by their times: hle_codec_video.c CV_PACE) is not held at 30:
// the frame step holds the fastest hold the cap allows while it plays (nvn_fstep.pin). A movie of 30 or of a rate not known (the movie::Decoder path) holds 30, as before
static int movie_fast(void) { return dm_movie_fps() > 30; }
static int movie_30(void) { return dm_movie_playing() && !movie_fast(); }
// Thermal cap (iOS): while the device is thermally serious or worse (NSProcessInfo thermalState >= 2) the game holds 30 fps, and it goes back to the cap after the device
// has been fair or better for the hold's calm wait, so it does not flap. At "serious" iOS caps the GPU clock to about a third: Breath of the Wild's vistas (about 3,000 G-buffer draws)
// then took 17-26 ms a frame and dropped a frame in most windows; a steady 30 instead also lets the device cool. DM_THERMAL_CAP=0 turns the heat cause off (a diagnostic switch);
// the Mac reports no thermal state.
// The calm wait backs off: 30 s (nvn_heat.h r4_wait0) for a heat hold that starts 10 min (rearm) or more after the last one ended (or is the first), twice the last one's
// for one that comes back sooner, up to 240 s (r4_wait_max): 30, 60, 120, 240 s. 30 s at fair is too short for a phone that heats again at 60: Ocarina of Time's 55-minute
// run on an iPhone 18 Pro Max went back to 60 exactly 30 s after state 1 each time and was at state 2 again 50-390 s later, eight holds and a 60/30 switch every 2-6 min, 38% of
// the run at 30. Heat during the calm restarts the calm at the same wait; only a new heat hold doubles it, one that starts after the last heat hold ended, whether 60 came back
// in between or Low Power Mode kept 30 (a phone that heats again at 30 is hot). Both lines log the wait.
// The timers are on now_cont_ns, which counts the device's sleep (now_ns, mach_absolute_time, stops in it): a break with the phone locked counts toward the 10 min.
// Away (dm_gfx_suspend; heat ladder §3.4): nothing is sampled, so the heat's calm pauses and goes on from where it was; but the first sample after a stay of the longest calm
// wait (r4_wait_max) or more that reads thermal state 0 ends the heat hold at once, dated to the stay's start (the phone cooled while away, and the 10 min run from there).
// Without it a 30-minute break on a 240 s wait came back to 4 min at 30 on a cold phone.
// Low Power Mode (iOS, NSProcessInfo lowPowerModeEnabled) is a second cause of the same hold, the player's choice: the launcher's Low Power Mode at 30 fps row (settings.tsv
// DM_LOW_POWER_CAP, off by default, on in the Battery preset; the in-game menu sets it while the game runs, dm_low_power_cap_set). The player asked for battery over speed, Apple's
// energy guide asks apps to lower their frame rate in it, and it already lowers the CPU and GPU clocks, so a scene that still held 60 now does half the frames with the game's speed
// unchanged. Scope, for both causes: the frame-step games (their stubs keep game time equal to real time at 30, as for movies), the 120 → 60 step of a host-written engine
// limiter at 120 fps (high_cap_tick), and an engine limiter the host writes at a 60 fps target (nvn_engine_hold_tick: the limiter and the present cap go to 30 together, the value
// the launcher's 30 fps choice writes), or a display-mode 60 fps cap without one (the present cap alone, as that game's 30 fps choice). A game the host does not pace (Persona 5 Royal's present interval) is
// sampled too (nvn_heat_tick: the ladder's later rungs and hot-dim act there), but nothing holds it, so neither cause logs a hold or reports one (g_heat_paced). Same 1 s sample;
// each cause keeps its own calm, and the hold ends when both have: Low Power Mode's is always THERMAL_LP_CALM (30 s) after it ends, the heat's is the backed-off wait above.
// The Mac front end reports no Low Power Mode (the weak dm_low_power_now above returns 0)
enum { CAP_HEAT = 1, CAP_LOW_POWER = 2 };   // thermal_capped's causes
static _Atomic int g_lp_cap = -1;   // Low Power Mode at 30 fps: -1 = not read yet (DM_LOW_POWER_CAP at the first sample), 0 off, 1 on
// The in-game menu's pick (front_ios.m dm_setting_live): on takes effect at the next sample (within a second); off ends a hold Low Power Mode alone set at the next present, without the calm interval
void dm_low_power_cap_set(int on) {
    int was = atomic_exchange(&g_lp_cap, on ? 1 : 0);
    if (was != (on ? 1 : 0)) LOG("[nvn] Low Power Mode at 30 fps %s (in-game menu)", on ? "on" : "off");
}
// The heat ladder (nvn_heat.h, NX18-X2.0 heat-ladder.md): the controller above the heat hold. thermal_capped is a reader of its R4 output (the 30 fps hold and its causes);
// nvn_heat_tick samples it once per present for every game, and the front end's 1 s timer (dm_heat_timer_tick) while no frames come (loads, the progress screen). One sample a
// second under this lock and its clock, from whichever caller asks first; a thermal-state notification (dm_heat_poke) makes the next call sample at once.
// DM_HEAT_STEPS=0: only the 30 fps hold and Low Power Mode (today's behaviour with the back-off); unset or 1, the ladder (Auto scaling, on by default). The resolution rungs
// (85%, 70%) where the game has a live lever (dm_heat_can, step 4: the render scale's setter above, scale_set, through a build's +0x14 stubs, only the rungs that lower the
// player's scale (nvn_heat_can_res), or the Mario Kart World family's GPU time stretch); no game can take the effects or 40 fps rungs yet (step 5) and nothing dims (front_heat_dim_ok, step 3), so elsewhere the ladder comes to the hold alone,
// at once at state 2 as before. DM_HEAT_FORCE: a forced thermal state (0-3) or a timeline (state:from_s,...; the Mac's test bench). DM_HEAT_TUNE: the placeholders (nvn_heat_tune).
// Logging: [heat] lines for each ladder rung and dim change, the forced state, the flap count, each render scale change; the heat hold's own lines unchanged (scripts/devlog.py reads them)
int nvn_heat_can_lever(int rung) {   // the resolution rungs (R1, R2) where the render scale changes live (not static: t_thermal's dm_heat_can asks it)
    const int l = scale_lever();
    return (rung == HEAT_R1 || rung == HEAT_R2) && (l == SCALE_LIVE || l == SCALE_STRETCH);
}
// 40 fps where the game is checked at it (its profile's fps_40 on: Ocarina of Time) and its frame step counts ticks of 1/120 s at a target above 40 (the rung lowers 60 to 40);
// whether the screen shows it now is the sample's ok40 (fps40_refused). heat-ladder.md D12: with Auto scaling on the ladder decides 40 (R3), so DM_FPS_40 is not read
static int fps40_ok(void) { return DM_GAME_FPS_40 && fstep_t120() && nvn_fstep_target(dm_fps_state) > 40; }
// DM_FPS_40 (heat-ladder.md D12, the owner's 40 fps toggle; no Gate row until Auto scaling has one): 1 turns a 60 target into 40, where fps40_ok, with Auto scaling off
// (DM_HEAT_STEPS=0); with it on the heat ladder's 40 fps rung decides and the switch is ignored with a line. Read once (env.txt, the launcher)
static int dm_fps_40_on(void) {
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("DM_FPS_40"), *st = getenv("DM_HEAT_STEPS"); int on = e && !strcmp(e, "1"), ladder = !(st && !strcmp(st, "0"));
        v = on && !ladder && fps40_ok();
        if (on && ladder) LOG("[nvn] DM_FPS_40=1 not taken: Auto scaling is on (DM_HEAT_STEPS), where the heat ladder's 40 fps rung decides 40 (heat-ladder.md D12)");
        else if (on && !v) LOG("[nvn] DM_FPS_40=1 not taken: %s", !DM_GAME_FPS_40 ? "this game is not checked at 40 fps (its profile's fps_40)" : !fstep_t120() ? "this build's frame step takes whole vsyncs of 1/60 s only" : "the target is 40 or less already");
        else if (v) LOG("[nvn] DM_FPS_40=1: the frame step caps 60 at 40 (3 ticks of 1/120 s) where the screen shows it, else 30");
    }
    return v;
}
static int fps_high(void);
static int cadence_screen_120_ok(void);
static int display_mode(void);
static int present_cap_base(void);
static int vrr40_display_ok(void) {
    return !dm_fps_state && !fps_high() && display_mode() && present_cap_base() != 30;
}
static int dm_vrr_40_user_on(void) {
    static int v = -1;
    if (v < 0) {
        const char *te = getenv("DM_FPS_TARGET");
        if (te && atoi(te) == 40) { v = 1; return v; }
        const char *e = getenv("DM_FPS_40"), *st = getenv("DM_HEAT_STEPS");
        int on = e && !strcmp(e, "1"), ladder = !(st && !strcmp(st, "0"));
        v = on && !ladder;
    }
    return v && vrr40_display_ok();
}
__attribute__((weak)) int dm_heat_can(int rung) { return nvn_heat_can_lever(rung) || (rung == HEAT_RE) || (rung == HEAT_R3 && (fps40_ok() || vrr40_display_ok())); }   // a game's resolution (R1, R2), effects (RE) and 40 fps (R3) levers
__attribute__((weak)) int front_heat_dim_ok(void) { return 0; }   // the front end can dim the screen (hot-dim, step 3)
__attribute__((weak)) void front_heat_dim(int level) { (void)level; }   // and dims it to level 0-2 (it applies it on the main thread); no-op on the Mac
__attribute__((weak)) int dm_heat_charging_now(void) { return 0; }   // front_ios.m: 0 strictly when unplugged, 1 when charging/full/unknown
uint64_t mtl_gpu_probe_last(double *ratio);   // nvn_mtl.m
static pthread_mutex_t g_heat_mu = PTHREAD_MUTEX_INITIALIZER;
static nvn_heat g_heat; static nvn_heat_win g_heat_win;   // under g_heat_mu
static _Atomic int g_heat_poke, g_heat_fit60, g_heat_paced = 1; static _Atomic uint64_t g_heat_present;
void dm_heat_poke(void) { atomic_store(&g_heat_poke, 1); }   // front_ios.m: the thermal state changed
// The ladder's rung in force for frame generation (nvn_framegen.inc fg_power_why, which steps aside while it is not 0; defined here only, not as a weak stand-in there):
// the rungs on (h->depth, the B of the "[heat] rung A → B" lines), stored under g_heat_mu after each sample. Every rung counts: 85%, 70%, effects, 40 fps and the 30 fps heat
// hold (R4), through each one's restore wait, so frame generation stays aside until the heat hold's backed-off calm (30-240 s) has passed, not only its own 30 s after the
// state falls below serious; and also in a game the host does not pace (the hold holds nothing there, but the phone is hot). Low Power Mode's 30 fps cause is not a rung (it
// sits in capped, apart from the ladder) and does not count: frame generation reads Low Power Mode itself, whatever the Low Power Mode at 30 fps setting, with the same 30 s
// calm. Hot-dim is not a rung either. A relaxed load: fg_power_why asks it at every frame the display link takes and at every link_sync, so it takes no lock
static _Atomic int g_heat_rung;
int nvn_heat_rung(void) { return atomic_load_explicit(&g_heat_rung, memory_order_relaxed); }
static _Atomic int g_heat_fx_off;
int dm_heat_fx_off(void) {
    return atomic_load_explicit(&g_heat_fx_off, memory_order_relaxed) ||
           (dm_thermal_fast() >= 2 && (dm_gov_rail_flags() & NX_GOV_RAIL_SUPPRESS_GPU_ML) != 0u);
}
static const char *const heat_rung_name[HEAT_NR] = {"resolution 85%", "resolution 70%", "effects off", "40 fps", "30 fps"};
static void heat_log_rung(const nvn_heat *h, const nvn_heat_ev *e, uint64_t now, double share, int gb) {
    double ratio = 0; (void)mtl_gpu_probe_last(&ratio);
    int depth_after = e->depth, before = e->on ? depth_after - 1 : depth_after + 1;   // each event's own: a sample can change several rungs (a warm start to state 2)
    unsigned long long hot = h->since1 ? (now - h->since1) / HEAT_S : 0, calm = h->calm0 ? (now - h->calm0) / HEAT_S : 0;
    if (e->on) LOG("[heat] rung %d → %d (%s): thermal %d%s%llu s, 60 not holding (%s%.0f%%%s), present %llu; scale %.2f, cap %d, probe %.2f, restore wait %llu s, re-entries %u, flaps %u",
                   before, depth_after, heat_rung_name[e->rung], h->th, h->th >= 1 ? " for " : ", calm ", h->th >= 1 ? hot : calm, share < 0 ? "not known, " : "", share < 0 ? 0 : 100 * share,
                   share < 0 ? "" : gb ? ", GPU-bound" : ", CPU-bound", (unsigned long long)atomic_load(&g_heat_present), e->res, e->cap ? e->cap : 60, ratio,
                   (unsigned long long)(h->wait[e->rung] / HEAT_S), h->entries[e->rung], h->flaps);
    else LOG("[heat] rung %d → %d (%s back): thermal %d%s%llu s (wait %llu s, re-entries %u, flaps %u)%s", before, depth_after, heat_rung_name[e->rung], h->th,
             h->th <= 0 ? " for " : ", ", h->th <= 0 ? calm : (unsigned long long)((now - h->on_at[e->rung]) / HEAT_S), (unsigned long long)(h->wait[e->rung] / HEAT_S),
             h->entries[e->rung], h->flaps, h->ended_away ? " after a long stay away" : h->th == 1 ? ", 60 would fit again" : "");
}
// One sample a second (or at once after dm_heat_poke); returns the 30 fps hold's causes. Its lines say "the game holds 30 fps" only where the host holds a frame rate the hold acts
// on (g_heat_paced, set by nvn_heat_tick: a frame step at a target, the 120 fps limiter, the engine hold; 1 before the first present, for thermal_capped's own callers)
static int heat_sample(void) {
    static int heat_on = -1, said = -1; static uint64_t last, t0; static nvn_heat_force force; static uint64_t stay_seen; static int forced_was = -2;
    pthread_mutex_t *mu = &g_heat_mu;
    pthread_mutex_lock(mu);
    nvn_heat *h = &g_heat;
    if (heat_on < 0) {
        const char *e = getenv("DM_THERMAL_CAP"); heat_on = !(e && !strcmp(e, "0"));
        const char *st = getenv("DM_HEAT_STEPS"); int steps = !(st && !strcmp(st, "0"));
        nvn_heat_init(h, steps, heat_on);
        const char *tu = getenv("DM_HEAT_TUNE");
        if (tu && nvn_heat_tune(&h->c, tu) < 0) LOG("[RED] [heat] DM_HEAT_TUNE=%s: refused, none of its pairs taken (keys r1 evid gap s2 s2_40 wait wait_max r4_wait r4_wait_max rearm min_on exit dim2_off share res1 res2: seconds up to a day, the waits above 0 and each at most its _max; share 0-100; res 0.5-1)", tu);
        for (int r = HEAT_R1; r <= HEAT_R3; r++) h->can[r] = steps && dm_heat_can(r);
        // A lever under the player's Render scale (the +0x14 stubs): only the resolution rungs that lower this player's scale (nvn_heat_can_res; the player's scale is the
        // session's). The stretch's scale has no player in it (1), so its rungs stay as dm_heat_can gave them
        const int res_lever = h->can[HEAT_R1] || h->can[HEAT_R2], can1 = h->can[HEAT_R1], can2 = h->can[HEAT_R2]; double player = 1;
        if (res_lever && scale_lever() == SCALE_LIVE) {
            pthread_mutex_lock(&g_scale_mu); player = g_scale.f[NVN_SCALE_PLAYER]; pthread_mutex_unlock(&g_scale_mu);   // g_heat_mu before g_scale_mu (scale_set's order)
            nvn_heat_can_res(h->can, player, h->c.res1, h->c.res2);
        }
        h->dim_ok = steps && front_heat_dim_ok();
        for (int r = 0; r < HEAT_NR; r++) h->wait[r] = r == HEAT_R4 ? h->c.r4_wait0 : h->c.wait0;
        h->dim1_wait = h->c.wait0;
        const char *fo = getenv("DM_HEAT_FORCE");
        if (fo && nvn_heat_force_parse(&force, fo) <= 0) LOG("[RED] [heat] DM_HEAT_FORCE=%s: neither a state 0-3 nor a timeline state:from_s,... (at most %d entries, times in order); the device's own state", fo, HEAT_FORCE_N);
        if (heat_on) LOG("[heat] %s (DM_HEAT_STEPS%s): rungs this game can take: %s%s%s%s30 fps%s; hot-dim %s; R1 after %llu s at state 1, R4 at state 2 %s%llu s behind 70%% (%llu s behind 40)%s; restore waits %llu-%llu s (30 fps: %llu-%llu s), doubled within %llu s%s%s",
                         steps ? "heat ladder on" : "heat ladder off, only the 30 fps hold", steps ? "" : "=0", h->can[HEAT_R1] ? "85% " : "", h->can[HEAT_R2] ? "70% " : "", h->can[HEAT_RE] ? "effects " : "",
                         h->can[HEAT_R3] ? "40 fps " : "", steps && !res_lever && !h->can[HEAT_RE] && !h->can[HEAT_R3] ? " (no resolution, effects or 40 fps lever yet)" : "",
                         h->dim_ok ? "on" : "not in this build", (unsigned long long)(h->c.r1_on / HEAT_S), steps ? "after " : "at once (", (unsigned long long)(h->c.s2_r4 / HEAT_S), (unsigned long long)(h->c.s2_r4_40 / HEAT_S),
                         steps ? ", at once without either" : " with the ladder)",
                         (unsigned long long)(h->c.wait0 / HEAT_S), (unsigned long long)(h->c.wait_max / HEAT_S), (unsigned long long)(h->c.r4_wait0 / HEAT_S), (unsigned long long)(h->c.r4_wait_max / HEAT_S),
                         (unsigned long long)(h->c.rearm / HEAT_S), force.n ? "; DM_HEAT_FORCE " : "", force.n ? fo : "");
        if (heat_on && (can1 != h->can[HEAT_R1] || can2 != h->can[HEAT_R2]))
            LOG("[heat] Render scale %.2f: %s not offered (with the 0.5 floor it would lower the scale by less than %.2f; the 30 fps hold does not wait behind a rung that changes nothing)", player,
                can1 != h->can[HEAT_R1] && can2 != h->can[HEAT_R2] ? "resolution 85% and 70%" : can1 != h->can[HEAT_R1] ? "resolution 85%" : "resolution 70%", HEAT_RES_STEP);
    }
    int lp_on = atomic_load(&g_lp_cap);
    if (lp_on < 0) {   // read under the in-game menu's lock (front.h front_env_copy): the menu may set it on the main thread
        char e[8]; int v = front_env_copy("DM_LOW_POWER_CAP", e, sizeof e) && !strcmp(e, "1"), expect = -1;
        atomic_compare_exchange_strong(&g_lp_cap, &expect, v); lp_on = atomic_load(&g_lp_cap);
    }
    const int paced = atomic_load(&g_heat_paced);   // the host holds a frame rate the hold acts on: only then do its lines say the game holds 30 fps, and its state a hold
    if (!lp_on && (h->capped & CAP_LOW_POWER)) {
        h->capped &= ~CAP_LOW_POWER; h->lp_calm = 0;
        if (!h->capped && paced) LOG("[nvn] Low Power Mode at 30 fps turned off: back to the frame rate cap");
        else if (!h->capped) LOG("[heat] Low Power Mode at 30 fps turned off: its hold is over (nothing was held in this game)");
    }
    if (heat_on || lp_on) {
        uint64_t now = now_cont_ns();   // with the device's sleep: the 10 min of the restore waits span a break with the phone locked
        if (now - last >= 1000000000ull || atomic_exchange(&g_heat_poke, 0)) {   // the thermal state and Low Power Mode are read once a second (and at once after a thermal-state change)
            last = now; if (!t0) t0 = now;
            int th = heat_on ? dm_thermal_now() : -1, lp = lp_on && dm_low_power_now();
            if (heat_on && force.n) {
                int f = nvn_heat_force_at(&force, (now - t0) / 1e9);
                if (f != forced_was) { LOG("[heat] DM_HEAT_FORCE: thermal state %s at %.0f s (the device reads %d)", f >= 0 ? (char[2]){(char)('0' + f), 0} : "the device's own", (now - t0) / 1e9, th); forced_was = f; }
                if (f >= 0) th = f;
            }
            uint64_t away = stay_ns(now) - stay_seen; stay_seen += away;   // the app's time away since the last sample, when nothing was sampled
            if (away) nvn_heat_win_reset(&g_heat_win); else nvn_heat_win_close(&g_heat_win);
            int gb = 0; double share = nvn_heat_win_share(&g_heat_win, &gb);
            nvn_heat_in in = { .now = now, .away = away, .th = th, .lp = lp, .lp_set = lp_on, .nothold = share, .gpu_bound = gb, .fit60 = atomic_load(&g_heat_fit60), .ok40 = h->can[HEAT_R3] && (dm_fps_state ? !fps40_refused() : cadence_screen_120_ok()), .charging = dm_heat_charging_now() };
            const int was_capped = h->capped; const uint64_t r4_off0 = h->off_at[HEAT_R4], r4_wait0 = h->wait[HEAT_R4];
            nvn_heat_sample(h, &in);
            atomic_store_explicit(&g_heat_rung, h->depth, memory_order_relaxed);   // the rungs on, for frame generation (nvn_heat_rung)
            atomic_store_explicit(&g_heat_40, nvn_heat_on(h, HEAT_R3), memory_order_relaxed);   // the 40 fps rung, for the frame step's cap (fps_step_cap)
            atomic_store_explicit(&g_heat_fx_off, nvn_heat_fx_off(h), memory_order_relaxed);   // the effects-off rung (HEAT_RE), for dm_heat_fx_off()
            // A rung or cap change (resolution, effects, 40, 30, Low Power Mode's 30): "60 not holding" starts again on the frames at it, so frames late at 70% or 40 are
            // frames drawn there (D15 (a), D1), and each state-1 step's evidence is its own. nvn_heat_frame resets it at the frame step's other cap changes (a movie, the target)
            for (int i = 0; i < h->nev; i++) if (h->ev[i].rung <= HEAT_R4 || h->ev[i].rung == HEAT_NR + 3) { nvn_heat_win_reset(&g_heat_win); break; }
            // The heat hold ended in this sample (R4 cannot end and start again in one: a pop or removal needs state < 2, a push state >= 2), so its line alone says the game is
            // back to the frame rate cap, also when Low Power Mode's calm ends in the same sample (its event comes first in h->ev)
            const int r4_ended = (was_capped & CAP_HEAT) && !(h->capped & CAP_HEAT);
            // The heat hold's lines, as before the ladder (devlog.py's heat_hold / heat_end)
            unsigned long long ws = h->wait[HEAT_R4] / HEAT_S, nx = (h->wait[HEAT_R4] * 2 < h->c.r4_wait_max ? h->wait[HEAT_R4] * 2 : h->c.r4_wait_max) / HEAT_S, max_s = h->c.r4_wait_max / HEAT_S;
            for (int i = 0; i < h->nev; i++) {
                const nvn_heat_ev *e = &h->ev[i];
                if (e->rung == HEAT_R4 && e->on) {
                    uint64_t ago = r4_off0 ? now - r4_off0 : 0; int back = r4_off0 && ago < h->c.rearm; unsigned long long ago_s = ago / HEAT_S;
                    char why[200];
                    if (back) snprintf(why, sizeof why, "the heat hold came back %llu s after the last one ended: calm wait %s", ago_s, h->wait[HEAT_R4] > r4_wait0 ? "doubled" : "at its ceiling");
                    else if (r4_off0) snprintf(why, sizeof why, "the last heat hold ended %llu s ago, 10 min or more: calm wait %s%llu s", ago_s, r4_wait0 > h->c.r4_wait0 ? "back to " : "", ws);
                    else snprintf(why, sizeof why, "the first heat hold: calm wait %llu s, doubled up to %llu s for each hold that comes back within 10 min", ws, max_s);
                    if (paced) LOG("[nvn] thermal state %d: the game holds 30 fps until the device is fair again for %llu s (%s%s; DM_THERMAL_CAP=0 turns this off)", th, ws, why, was_capped & CAP_LOW_POWER ? "; Low Power Mode already held it" : "");
                    else LOG("[heat] thermal state %d: the heat hold is on for %llu s of calm (%s), but the host holds no frame rate in this game: nothing goes to 30 fps", th, ws, why);
                } else if (e->rung == HEAT_R4) {
                    int cooled = h->off_at[HEAT_R4] != now;   // a long stay ended it, dated to the stay's start
                    if (!paced) LOG("[heat] thermal state %d: the heat hold is over (nothing was held in this game)", th);
                    else if (cooled) {
                        uint64_t left = h->c.rearm > away ? h->c.rearm - away : 0; char next[96];
                        if (left) snprintf(next, sizeof next, "a heat hold within the next %llu s waits %llu s", (unsigned long long)(left / HEAT_S), nx);
                        else snprintf(next, sizeof next, "the next heat hold waits %llu s", (unsigned long long)(h->c.r4_wait0 / HEAT_S));
                        if (!h->capped) LOG("[nvn] thermal state %d after %llu s away, the longest calm wait (%llu s) or more: back to the frame rate cap (%s)", th, (unsigned long long)(away / HEAT_S), max_s, next);
                        else LOG("[nvn] thermal state %d after %llu s away, the longest calm wait (%llu s) or more: the heat hold ends, Low Power Mode still holds 30 fps (%s)", th, (unsigned long long)(away / HEAT_S), max_s, next);
                    }
                    else if (!h->capped) LOG("[nvn] thermal state %d for %llu s, this heat hold's calm wait: back to the frame rate cap (a heat hold within the next 10 min waits %llu s)", th, ws, nx);
                    else LOG("[nvn] thermal state %d for %llu s, this heat hold's calm wait: the heat hold ends, Low Power Mode still holds 30 fps (a heat hold within the next 10 min waits %llu s)", th, ws, nx);
                } else if (e->rung == HEAT_NR + 3) {   // Low Power Mode; where nothing is paced its [heat] lines say so (devlog.py's cap events read only the [nvn] ones)
                    if (e->on && !(was_capped & CAP_HEAT) && !(h->capped & CAP_HEAT)) {
                        if (paced) LOG("[nvn] Low Power Mode: the game holds 30 fps until it has been off for %llu s (the Low Power Mode at 30 fps setting, DM_LOW_POWER_CAP)", THERMAL_LP_CALM / HEAT_S);
                        else LOG("[heat] Low Power Mode: its hold is on (the Low Power Mode at 30 fps setting, DM_LOW_POWER_CAP), but the host holds no frame rate in this game: nothing goes to 30 fps");
                    } else if (!e->on && !h->capped && !r4_ended) {
                        if (paced) LOG("[nvn] Low Power Mode off for %llu s: back to the frame rate cap", THERMAL_LP_CALM / HEAT_S);
                        else LOG("[heat] Low Power Mode off for %llu s: its hold is over (nothing was held in this game)", THERMAL_LP_CALM / HEAT_S);
                    }
                } else if (e->rung > HEAT_NR) {   // hot-dim: the front end applies it on the main thread
                    LOG("[heat] dim %d (thermal %d)", h->dim, th); front_heat_dim(h->dim);
                } else heat_log_rung(h, e, now, share, gb);
            }
            // A resolution rung on or back: its factor to the game's lever (scale_set; its own line), composed with the player's Render scale and the clock rescue's
            int res_ev = 0; for (int i = 0; i < h->nev; i++) res_ev |= h->ev[i].rung == HEAT_R1 || h->ev[i].rung == HEAT_R2;
            if (res_ev) {
                char why[48]; double r = nvn_heat_res(h);
                if (r < 1) snprintf(why, sizeof why, "heat ladder: resolution %.0f%%", 100 * r); else snprintf(why, sizeof why, "heat ladder: resolution back");
                (void)scale_set(NVN_SCALE_HEAT, nvn_heat_lever(h, scale_lever() == SCALE_STRETCH && g_stretch_k[0] >= 1 ? g_stretch_k : NULL), why);
            }
        }
    }
    int result = h->capped;   // the causes, for thermal_capped's callers (each a paced path)
    // The hold, for the system's performance traces (state_report.h), on a change only: what holds the game, so a game the host does not pace reports none (before the heat
    // ladder sampled every game, nothing asked for it there and nothing was reported); one that stops being paced while held reports the cap again
    int shown = paced ? h->capped : 0;
    if (said != shown && (paced || said > 0)) { said = shown; dm_state_report(1, shown & CAP_HEAT ? "Heat hold 30" : shown ? "Low Power hold 30" : "Frame rate cap"); }
    pthread_mutex_unlock(mu);
    return result;   // 0, or the causes (CAP_HEAT, CAP_LOW_POWER) that hold now
}
static int thermal_capped(void) { return heat_sample(); }   // the heat ladder's R4: 0, or the causes of the 30 fps hold
// The thermal state the heat ladder last sampled (DM_HEAT_FORCE's when forced; -1 with DM_THERMAL_CAP=0, the Mac's none, or before its first sample): the GPU clock rescue
// holds off at 2 or worse (nvn_rescue_held)
static int heat_state(void) { pthread_mutex_lock(&g_heat_mu); int th = g_heat.heat_on ? g_heat.th : -1; pthread_mutex_unlock(&g_heat_mu); return th; }
void dm_heat_timer_tick(void) {   // front_ios.m's 1 s main-thread timer: samples while no frames are presented; nothing while the app is away (the sample after it counts the stay)
    // not before the game's first present (the Gate is still setting the env.txt keys the ladder reads once), and then with the paced value stored before it (nvn_heat_tick)
    if (!atomic_load_explicit(&g_heat_present, memory_order_acquire)) return;
    pthread_mutex_lock(&g_susp_mu); int away = g_away_since != 0; pthread_mutex_unlock(&g_susp_mu);
    if (!away) {
        (void)heat_sample();
        if (dm_gov_linked() &&
            atomic_load_explicit(&g_gov_hb_line_.ui_paused, memory_order_acquire) == 0u) {
            uint64_t t = now_ns();
            uint64_t lp_ns = atomic_load_explicit(&g_gov_hb_line_.last_present_ns, memory_order_relaxed);
            if (lp_ns && t > lp_ns && t - lp_ns >= 500000000ull) {
                uint32_t avail_mb =
#if TARGET_OS_IPHONE
                    (uint32_t)(os_proc_available_memory() >> 20);
#else
                    dm_gov_avail_mb();
#endif
                uint32_t fp_mb = 0u;
                task_vm_info_data_t vi;
                mach_msg_type_number_t vc = TASK_VM_INFO_COUNT;
                if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &vc) == KERN_SUCCESS) {
                    fp_mb = (uint32_t)(vi.phys_footprint >> 20);
                }
                dm_gov_note_memory_mb(avail_mb, fp_mb);
                dm_gov_note_movie_active(dm_movie_playing() ? 1u : 0u);
                if (&dm_gov_telem_line_ && atomic_load_explicit(&dm_gov_telem_line_.present_margin_us, memory_order_relaxed) < 0) {
                    atomic_store_explicit(&dm_gov_telem_line_.present_margin_us, 2000, memory_order_relaxed);
                }
                dm_gov_heartbeat_nopresent(t, avail_mb, fp_mb, dm_thermal_fast(), dm_low_power_now());
            }
        }
    }
}
// The frame step's part (fstep_tick, once per frame): the frame that just ended for "60 not holding", and whether 60 would fit again. kmin: the cap's fastest hold; when it
// changes (a movie, the target, a heat or Low Power Mode hold) the frames before it ran at another cap, so the window starts again, without the frame that just ended.
// Not static: t_thermal drives it (T_THERMAL_LADDER=1) beside nvn_heat_tick, so the caller's window resets are tested where they are made
// hitch: the frame made a pipeline or a shader library on the submit thread, or packaged a texture the first time (heat_hitch): a one-off load hitch the window leaves out
// while such frames are few (nvn_heat_win_share, from S2Arm 022b03353)
static void nvn_heat_frame_h(int verdict, double vsyncs, int fit60, int kmin, int hitch) {
    static int kmin_was;   // present thread only (fstep_tick)
    const int cap_changed = kmin_was && kmin != kmin_was; kmin_was = kmin;
    atomic_store_explicit(&g_heat_fit60, fit60, memory_order_relaxed);
    if (verdict < 0 && !cap_changed) return;
    pthread_mutex_lock(&g_heat_mu);
    if (cap_changed) nvn_heat_win_reset(&g_heat_win); else nvn_heat_win_add_h(&g_heat_win, verdict, vsyncs, hitch);
    pthread_mutex_unlock(&g_heat_mu);
}
void nvn_heat_frame(int verdict, double vsyncs, int fit60, int kmin) { nvn_heat_frame_h(verdict, vsyncs, fit60, kmin, 0); }
// Whether the frame just judged had a one-off load hitch: pipelines or shader libraries made on the submit thread (mtl_create_stats), or textures packaged the first time
// (mtl_pkg_stats' uploads, not re-uploads), since the last call. The replay makes them while the next frame is under way too, so a frame that had one marks itself and the
// next (as S2Arm's two presents). Present thread only (fstep_tick)
static int heat_hitch(void) {
    static uint64_t plib, ppso, pup; static int left;
    uint64_t lib, pso, up, re; mtl_create_stats(&lib, &pso); mtl_pkg_stats(&up, &re);
    if (lib != plib || pso != ppso || up != pup) left = 2;
    plib = lib; ppso = pso; pup = up;
    if (left <= 0) return 0;
    left--; return 1;
}
static const char *thermal_why(int c) { return c & CAP_HEAT ? "thermal state serious" : "Low Power Mode"; }   // a nonzero thermal_capped(), for the cap-change lines
// 120 fps (profile fps_max 120, DM_FPS_TARGET=120): an engine limiter the host writes (hle_fpslock.c) follows the frame step, counted here in ticks of 1/120 s: hold 1 is 120 fps, hold 2 is 60.
// A game may step by its target whatever the frames really take (Fire Emblem Fortune's Weave: 60.0 / target a frame), so a target of 120 at 70 frames a second is a game at 58% speed, and
// on a 60 Hz screen at half speed: late frames step the hold up (nvn_fstep.h), the target follows the hold, and the game's step stays what the screen shows. The cap is 60 on a screen
// below 120 Hz, while a movie plays (its pictures are paced for the Switch's 30 and 60) and under the thermal cap. No window (headless): nothing limits the rate but the pacer's clock.
// A game with a frame step state page is out: its stubs hand the game whole vsyncs of 1/60 s
static int g_fps_high = -1;
static _Atomic int g_high_cap = 60;
static int fps_high(void) {
    int v = __atomic_load_n(&g_fps_high, __ATOMIC_RELAXED);
    if (v < 0) {
        const char *e = getenv("DM_FPS_TARGET"); int t = e ? atoi(e) : DM_GAME_FPS_TARGET;
        v = t == 120 && DM_GAME_FPS_MAX >= 120 && !dm_fps_state && dm_fps_lock_engine();
        if (t == 120 && DM_GAME_FPS_MAX >= 120 && !v) LOG("[RED] [nvn] 120 fps: this main has %s, so it runs at 60", dm_fps_state ? "a frame step in whole vsyncs" : "no engine frame limit the host writes");
        __atomic_store_n(&g_fps_high, v, __ATOMIC_RELAXED);
    }
    return v;
}
// Ticks of 1/120 s for a frame step state page in that unit (nvn_fstep.h FSTEP_UNIT_OFF: a FRAME_STEP_120 stub, Ocarina of Time's, written by the loader before the game runs and
// fixed for the run; upstream NXNative 5fc927d5e) while the host steps the game (target above 0): steps and holds are counted in them at every cap, 2 / 3 / 4 at 60 / 40 / 30 fps
// (nvn_fstep.t120), and presentation follows them. At 60 and 30 every decision is the one in vsyncs, each count twice as large (t_fstep's lockstep). At a target of 0 the
// game's own interval logic runs, in vsyncs as before
static int fstep_t120(void) { return dm_fps_state && nvn_fstep_t120(dm_fps_state) && nvn_fstep_target(dm_fps_state) > 0; }
static int fstep_kv(void) { return fstep_t120() ? 2 : 1; }   // the frame step's units in a 1/60 s vsync (the late margin's and the limits' scale)
static int fstep_hz(void) { return fps_high() || fstep_t120() ? 120 : 60; }   // the ticks the frame step counts in
static const char *fstep_unit(void) { return fps_high() || fstep_t120() ? "ticks of 1/120 s" : "vsyncs"; }
// Once per present: what the screen and the game's state allow now, and a display link at the rate the screen can show (DM_PRESENT_LINK keeps its own choice)
// iOS: 120 fps is offered on the Mac only (settings.tsv's DM_FPS_TARGET row, platform:mac) and was never checked on an iPhone or iPad. Their front end reports the screen's rate now
// (front_ios.m front_screen_max_fps, 120 on a ProMotion screen), so an env.txt DM_FPS_TARGET=120 is held at 60 with the 60 Hz link, as it was while the iOS front end reported none:
// the cap is applied (and held at 60 by heat or Low Power Mode) only with no window (the tests) or on a Mac screen of 120 Hz or more
static int high_cap_ok(void) {
    static int win = -1;
    if (win < 0) win = mtl_display_hz() != 0;
    return !win || (front_screen_max_fps() >= 120 && !TARGET_OS_IPHONE);
}
static void high_cap_tick(void) {
    static int link_env = -1;
    if (link_env < 0) link_env = getenv("DM_PRESENT_LINK") != NULL;
    // The movie state is read once, so the cap and the reason it logs agree (a movie that ends between two reads gave 120 with the heat or Low Power Mode cause unread)
    int ok = high_cap_ok(), mv = ok && dm_movie_playing(), th = ok && !mv ? thermal_capped() : 0, cap = ok && !mv && !th ? 120 : 60;
    static int was; if (cap != was) { LOG("[nvn] 120 fps: cap %d → %d fps (%s)", was, cap, cap == 120 ? "the screen shows it" : !ok ? (TARGET_OS_IPHONE ? "120 fps is offered on the Mac only" : "the screen is below 120 Hz") : mv ? "movie playing" : thermal_why(th)); was = cap; }
    atomic_store(&g_high_cap, cap);
    if (!link_env) mtl_link_mode_set(ok ? 2 : 1);
}
// 40 fps (a cap of 40 in a page in ticks of 1/120 s): each frame 3 ticks of a 120 Hz link, 25 ms, which only a screen at a multiple of 120 Hz shows evenly (on a 60 Hz link it would
// be 1 or 2 refreshes, 16.7 or 33.3 ms). Elsewhere the cap is 30, with a line. No window (headless): the pacer's clock holds 25 ms. front_screen_capable_fps: a Mac ProMotion screen
// that front_screen_match switched to a fixed 60 Hz for a movie still comes back to 40. Low Power Mode first: iOS reports the screen at 60 Hz in it (upstream 5fc927d5e). An
// AirPlay or external screen has no row in this host yet (heat-ladder.md D12's "on a TV": iOS reports the device's own screen, front_ios.m screen_cache)
static int dm_fps_40_on(void);   // below: DM_FPS_40 (heat-ladder.md D12)
static int present_link_pinned_60(void) {
    const char *le = getenv("DM_PRESENT_LINK");
    return le && atoi(le) != 0 && atoi(le) != 2;
}
static const char *fps40_refused(void) {
    if (!fstep_t120()) return "this build's frame step takes whole vsyncs of 1/60 s only";
    if (!mtl_has_window()) return NULL;
    if (present_link_pinned_60()) return "DM_PRESENT_LINK=1 pins the display link to 60 Hz";
    if (dm_low_power_now()) return "Low Power Mode limits the screen to 60 Hz";
    int hz = front_screen_capable_fps();
    if (hz <= 0) hz = mtl_display_hz();
    if (hz < 120 || hz % 120) return "the screen does not run at a multiple of 120 Hz";
    return NULL;
}
DM_LINE(_Atomic int, g_cad_committed_fps, 60);
#define g_cad_committed_fps (g_cad_committed_fps_line_.g_cad_committed_fps)
DM_LINE(_Atomic int, g_cad_display_hz, 0);
#define g_cad_display_hz (g_cad_display_hz_line_.g_cad_display_hz)
DM_LINE(_Atomic int, g_cad_source, 0);
#define g_cad_source (g_cad_source_line_.g_cad_source)
static int cadence_screen_120_ok(void) {
    if (!mtl_has_window() || present_link_pinned_60()) return 0;
    int hz = front_screen_capable_fps();
    if (hz <= 0) hz = front_screen_max_fps();
    if (hz <= 0) hz = mtl_display_hz();
    if (hz < 120 || (hz % 120) != 0) return 0;
    if (dm_low_power_now()) return 0;
    return 1;
}
static int gov_vrr_cadence_allowed(void);
static int fps_step_cap(void) {
    if (!dm_fps_state) return fps_high() ? atomic_load(&g_high_cap) : 0;
    float t = nvn_fstep_target(dm_fps_state);
    if (t <= 0) return 0;
    // Movies and a 30 fps target still need thermal samples: heat must reset the
    // calm interval, and cooling during those caps counts towards recovery.
    int thermal = thermal_capped();
    int dmode = g_hz >= 0 ? g_display_mode : DM_GAME_PRESENT_DISPLAY;
    int fg_act = mtl_fg_pacing_active();
    int t120 = fstep_t120();
    int user_40 = (t <= 40) || (t120 && dm_fps_40_on());
    int heat_40 = atomic_load_explicit(&g_heat_40, memory_order_relaxed) != 0;
    int gov_vrr_ok = dmode && !fg_act && !dm_movie_playing() && gov_vrr_cadence_allowed();
    uint32_t gov_raw_hz = gov_vrr_ok ? dm_gov_cadence_target_hz() : 0u;
    int hard_30 = movie_30() || t <= 30 || thermal;
    const char *why40 = (!hard_30 && !fg_act && (user_40 || (t120 && (heat_40 || gov_raw_hz == 40u || gov_raw_hz == 48u)))) ? fps40_refused() : NULL;
    nvn_cadence_in cin = {
        .base_fps = 60,
        .hard_30 = hard_30,
        .fg_active = fg_act,
        .has_fstep = 1,
        .fstep_120 = t120,
        .display_mode = dmode,
        .user_40 = user_40,
        .heat_40 = heat_40,
        .gov_vrr_ok = gov_vrr_ok,
        .gov_raw_hz = gov_raw_hz,
        .screen_120_ok = (!hard_30 && !fg_act && (user_40 || (t120 && (heat_40 || gov_raw_hz == 40u || gov_raw_hz == 48u)))) ? (why40 == NULL) : 0,
        .has_window = mtl_has_window(),
    };
    nvn_cadence_out co = nvn_cadence_arbitrate(&cin);
    if (co.refused_40_to_30 && why40) {
        static _Atomic(const char *) why_was;
        if (why40 != atomic_exchange(&why_was, why40)) LOG("[nvn] 40 fps: %s, so the frame step holds 30", why40);
    }
    atomic_store_explicit(&g_cad_committed_fps, co.committed_fps, memory_order_relaxed);
    atomic_store_explicit(&g_cad_display_hz, co.display_link_hz, memory_order_relaxed);
    atomic_store_explicit(&g_cad_source, co.source, memory_order_relaxed);
    atomic_store_explicit(&g_fs_cap, co.step_cap, memory_order_relaxed);
    return co.step_cap;
}
static int fstep_on(void) { return fps_step_cap() != 0; }   // the host decides the steps in whole vsyncs
// Engine-native frame limiters have no frame-step state page. Their requested
// cap still governs presentation, even when the profile uses display pacing.
// Without a limiter the host writes (dm_fps_lock_engine) nothing makes the game
// follow the cap, so in game mode the game's own present interval stays: a fixed-step
// game presented at a cap it does not step by runs fast or slow. Display mode already
// declares that the game steps by the time that passed (its present interval is its
// only limit), so there the cap is applied as the present interval alone: Red Dead
// Redemption asks for interval 2 once and steps by time, and its 60 needs no limiter.
static int g_present_cap = -1;
static int display_mode(void) {   // present_cfg's choice, also before its first call (the cap can be asked for before the window's first interval)
    if (g_hz >= 0) return g_display_mode;
    const char *m = getenv("DM_PRESENT_INTERVAL"); return m ? !strcmp(m, "display") : DM_GAME_PRESENT_DISPLAY;
}
static int floor_on(void);   // below: a main with an interval floor the host writes
static int present_cap_base(void) {   // the cap the target asks for (fps_present_cap without the engine hold)
    if (dm_fps_state || fps_high()) return fps_step_cap();
    if (g_present_cap < 0) {
        const char *e=getenv("DM_FPS_TARGET");int t=e?atoi(e):DM_GAME_FPS_TARGET;
        g_present_cap=t==30||t==60?t:t==120?60:0;   // 120 here: not this game's (fps_high), so it runs at 60
        if (g_present_cap && !dm_fps_lock_engine() && display_mode())
            LOG("[nvn] present cap %d fps (%s) applied by the present interval alone: display mode, and this main has no engine frame limit the host writes", g_present_cap, e ? "DM_FPS_TARGET" : "game profile fps_target");
        else if (g_present_cap && !dm_fps_lock_engine() && floor_on())
            LOG("[nvn] present cap %d fps (%s) left to the game: it picks its own present interval, held to at least 2 at 30 fps and during a hold by its interval floor", g_present_cap, e ? "DM_FPS_TARGET" : "game profile fps_target"), g_present_cap = 0;
        else if (g_present_cap && !dm_fps_lock_engine()) {
            LOG("[nvn] present cap %d fps (%s) not applied: this main has neither a frame step nor an engine frame limit the host writes, so the game's own present interval stays", g_present_cap, e ? "DM_FPS_TARGET" : "game profile fps_target");
            g_present_cap=0;
        }
    }
    return g_present_cap;
}
// Heat and Low Power Mode (thermal_capped) for an engine limiter the host writes at a 60 fps target (hle_fpslock.c: a build's row, NieR's frame interval, the target a game steps by,
// Frostbite's simulation rate, Unity's vSyncCount, Unreal's variables): the present cap and the engine limit go to 30 together, the values the launcher's 30 fps choice gives, which
// the Frame rate row offers for every such game (its speed at 30 is that choice's). Decided once per present, before dm_fps_lock_tick writes the limiter for the next frame (nvn_engine_hold_tick), and
// read by the acquire and the display link from g_engine_hold, so the game's step and its pacing change on the same frame. Also for a 60 fps cap applied by the present interval alone
// (display mode without a limiter, present_cap_base: Red Dead Redemption): such a game steps by the time that passed, so the hold is the present cap alone, as its 30 fps choice is.
// Not for a frame step (fps_step_cap holds it), a 120 fps target (high_cap_tick's 60) or no cap at all (game mode without a limiter: the game's own present interval, never the host's)
static _Atomic int g_engine_hold;   // 0, or the causes (CAP_HEAT, CAP_LOW_POWER) while the hold is on
// An interval floor (patch_nso.py "Interval floor": the profile's interval_floor, Super Mario Bros. Wonder – Nintendo Switch 2 Edition): the game picks its own present interval and
// steps by it, so the host caps nothing; its controller's minimum is raised to the word the host writes here, 2 (30 fps, the game's own 30 fps path) while the target is 30 or the
// hold is on, 1 otherwise. Such a main is paced by the host for the hold at a target of 60 or 0 (the game's own up to 60): the present cap stays the game's own interval
static int floor_target(void) {   // the target the floor follows: 30, or 60 for any other (0, the game's own choice, also runs up to 60)
    static int t = -1;
    if (t < 0) { const char *e = getenv("DM_FPS_TARGET"); t = (e ? atoi(e) : DM_GAME_FPS_TARGET) == 30 ? 30 : 60; }
    return t;
}
static int floor_on(void) {   // a main with the floor's word, and DM_INTERVAL_FLOOR is not 0 (=0: the word stays 0 and the game's own minimum stands, the off side of its A/B)
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("DM_INTERVAL_FLOOR");
        v = atomic_load_explicit(&dm_interval_floor, memory_order_acquire) && !(e && !strcmp(e, "0"));
        if (!v && e && !strcmp(e, "0") && atomic_load_explicit(&dm_interval_floor, memory_order_acquire)) LOG("[nvn] interval floor off (DM_INTERVAL_FLOOR=0): the game's own interval range, no hold reaches it");
    }
    return v;
}
static int engine_hold_applies(void) {
    static int v = -1;
    if (v < 0) v = !dm_fps_state && !fps_high() && (present_cap_base() == 60 || (floor_on() && floor_target() == 60));   // 60 here: a limiter the host writes, or display mode (present_cap_base keeps no cap otherwise), or an interval floor
    return v;
}
static void interval_floor_tick(uint64_t presents, int hold) {   // before the hold's own work: at a target of 30 the hold does not apply, and the floor is 2 all the same
    uint32_t *at = atomic_load_explicit(&dm_interval_floor, memory_order_acquire);
    if (!at || !floor_on()) return;
    uint32_t want = floor_target() == 30 || hold ? 2 : 1, was = __atomic_load_n(at, __ATOMIC_RELAXED);   // the target is read once: after the first write only the hold changes it, and the hold's line says so
    if (want == was) return;
    __atomic_store_n(at, want, __ATOMIC_RELAXED);
    if (!was) LOG("[nvn] interval floor %u vsync%s at present %llu (the game picks its own interval, at least this; %s): the hold %s", want, want == 1 ? "" : "s", (unsigned long long)presents,
                  floor_target() == 30 ? "30 fps target" : "target 60", floor_target() == 30 ? "is not needed" : "raises it to 2 while heat or Low Power Mode lasts");
}
void nvn_engine_hold_tick(uint64_t presents) {   // once per present (nvnQueuePresentTexture); t_thermal drives it with its own clock
    if (!engine_hold_applies()) { interval_floor_tick(presents, 0); return; }
    int th = thermal_capped(), was = atomic_load(&g_engine_hold);
    if (!th != !was) LOG("[nvn] %s %d → %d fps at present %llu (%s)", dm_fps_lock_engine() ? "engine frame limit" : atomic_load_explicit(&dm_interval_floor, memory_order_relaxed) ? "interval floor's hold" : "present cap", was ? 30 : 60, th ? 30 : 60, (unsigned long long)presents, th ? thermal_why(th) : "the cause has ended");
    atomic_store(&g_engine_hold, th);
    interval_floor_tick(presents, th);
}
// hle_fpslock.c: why the engine limiter holds 30 now (thermal_why), or NULL: the target the profile or the launcher chose
const char *nvn_fps_hold_why(void) { int h = atomic_load(&g_engine_hold); return h ? thermal_why(h) : NULL; }
static int fps_present_cap(void) { int c = present_cap_base(); return c == 60 && atomic_load(&g_engine_hold) ? 30 : c; }
static nvn_fstep g_fs;   // present thread only
static nvn_fstep_screen g_fscr;   // present snapshots' screen verdict: the present the hold changed at (nvn_fstep_screen_verdict)
static nvn_fgpu g_fg;   // the GPU time at kmin and at the current hold (nvn_fstep_gpu_slowed)
static _Atomic int g_fs_k;   // the hold presentation follows (0 = not decided yet)
// The display link runs at 30 Hz at a 30 cap, except while the game fixes its own step at 1 (BotW's VFR override)
int nvn_fps_high_now(void) { return atomic_load(&g_fs_k) == 1 ? 120 : 60; }   // hle_fpslock.c: the target of the next game frame, from the hold in force
// The rate of vi::GetDisplayVsyncEvent (hle_sdk16.c, nvn_mtl.m mtl_link_wait_vsync): the Switch's 60 Hz, or 120 while 120 fps is on and its hold is one tick of 1/120 s. A game that
// waits for the next vblank each frame is held to the event's rate whatever the present cap: Unity's NVN device waits until its vblank time (set from the event) passes
// (The Rogue Prince of Persia: main+0x14f65f0), so at 120 every frame came two ticks late and the hold fell back to 60. The hold's trial at 120 must already have the event at 120
int nvn_vsync_hz(void) { return fps_high() && atomic_load(&g_fs_k) == 1 && atomic_load(&g_high_cap) == 120 ? 120 : 60; }
static _Atomic int g_self_paced_30;
static void sp30_note_present(uint64_t now_t) {
    static uint64_t prev_t, busy_prev;
    static double ring[64];
    static int rpos, rcnt, enter_run, exit_run;
    int elig = (g_hz > 0 && !g_display_mode && !fps_present_cap() &&
                atomic_load_explicit(&g_game_itv, memory_order_relaxed) == 1 && !dm_movie_playing());
    if (!elig) {
        if (atomic_exchange_explicit(&g_self_paced_30, 0, memory_order_relaxed))
            LOG("[nvn] self-paced 30 fps cadence cleared (cap/interval/movie change)");
        prev_t = 0; busy_prev = 0; rpos = rcnt = enter_run = exit_run = 0;
        return;
    }
    if (!prev_t || now_t <= prev_t) { prev_t = now_t; busy_prev = mtl_gpu_busy_ns(); return; }
    double dt_ms = (double)(now_t - prev_t) / 1e6;
    uint64_t bnow = mtl_gpu_busy_ns();
    double gpu_share = (busy_prev && bnow > busy_prev && dt_ms > 1.0) ? ((double)(bnow - busy_prev) / 1e6) / dt_ms : 0.0;
    prev_t = now_t; busy_prev = bnow;
    if (dt_ms < 4.0 || dt_ms > 120.0) { enter_run = 0; return; }   // ignore stalls/pauses
    ring[rpos] = dt_ms; rpos = (rpos + 1) & 63; if (rcnt < 64) rcnt++;
    if (rcnt < 32) return;
    double tmp[64]; memcpy(tmp, ring, (size_t)rcnt * sizeof *tmp); qsort(tmp, (size_t)rcnt, sizeof *tmp, dcmp);
    double med = tmp[rcnt / 2], iqr = tmp[(rcnt * 3) / 4] - tmp[rcnt / 4];
    int cur = atomic_load_explicit(&g_self_paced_30, memory_order_relaxed);
    if (!cur) {
        if (med >= 31.0 && med <= 35.5 && iqr <= 4.5 && gpu_share < 0.82) {
            if (++enter_run >= 60) {
                atomic_store_explicit(&g_self_paced_30, 1, memory_order_relaxed);
                enter_run = exit_run = 0;
                LOG("[nvn] self-paced 30 fps cadence detected on interval-1 window (median %.2f ms, IQR %.2f ms, GPU %.0f%%)", med, iqr, gpu_share * 100.0);
            }
        } else {
            enter_run = 0;
        }
    } else {
        if (med < 27.5) {
            if (++exit_run >= 45) {
                atomic_store_explicit(&g_self_paced_30, 0, memory_order_relaxed);
                enter_run = exit_run = 0;
                LOG("[nvn] self-paced 30 fps cadence ended (median %.2f ms)", med);
            }
        } else {
            exit_run = 0;
        }
    }
}
static int gov_vrr_cadence_allowed(void) {
    if (mtl_fg_pacing_active()) return 0;
    if (!mtl_has_window()) return 0;
    if (!cadence_screen_120_ok()) return 0;
    if (dm_fps_state && !fstep_t120()) return 0;
    if (!display_mode() && (dm_fps_state ? (nvn_fstep_target(dm_fps_state) > 0) : fps_high())) return 0;
    int drs = drs_gpu_wanted();
    if (drs && nvn_render_scale_now(NULL) > 0.62) return 0;
    if (!drs && mtl_native_scale_ceiling() > 1.05f && mtl_native_scale_now() > 1.02f) return 0;
    return 1;
}
int nvn_game_base_fps(void) {
    int c = fps_present_cap();
    if (c) {
        if (c == 40) {
            int src = atomic_load_explicit(&g_cad_source, memory_order_relaxed);
            if (src == NVN_CAD_SRC_GOV40 || src == NVN_CAD_SRC_HEAT40) return 60;
        }
        return (c == 30 && atomic_load(&g_fs_k) == fstep_kv() && fstep_on()) ? 60 : c;
    }
    if (g_hz > 0 && !g_display_mode) {
        if (atomic_load(&g_itv2_since) && now_ns() >= atomic_load(&g_itv2_since) + 1000000000ull) return 30;
        if (atomic_load_explicit(&g_self_paced_30, memory_order_relaxed)) return 30;
    }
    return 60;
}
static nvn_cadence_out cadence_owner_eval(uint32_t gov_raw_override, int use_override) {
    int base = nvn_game_base_fps();
    if (dm_fps_state) {
        int step_cap = atomic_load_explicit(&g_fs_cap, memory_order_relaxed);
        nvn_cadence_out out = {
            .committed_fps = (step_cap == 40) ? 40 : base,
            .step_cap = step_cap,
            .display_link_hz = 0,
            .refused_40_to_30 = 0,
            .source = atomic_load_explicit(&g_cad_source, memory_order_relaxed),
        };
        return out;
    }
    int hard_30 = (base == 30 || dm_movie_playing() || dm_fctl_hold30() || atomic_load(&g_engine_hold) != 0);
    int fg_act = mtl_fg_pacing_active();
    int user_40 = (!hard_30 && base != 120 && !fg_act) ? dm_vrr_40_user_on() : 0;
    int heat_40 = atomic_load_explicit(&g_heat_40, memory_order_relaxed) != 0;
    int has_win = mtl_has_window();
    int vrr_ok = (!hard_30 && base != 120 && !fg_act && has_win) ? gov_vrr_cadence_allowed() : 0;
    uint32_t raw_hz = use_override ? gov_raw_override : (vrr_ok ? dm_gov_cadence_target_hz() : 0u);
    int scr_120_ok = (!hard_30 && base != 120 && !fg_act && has_win && (user_40 || heat_40 || raw_hz == 40u || raw_hz == 48u)) ? cadence_screen_120_ok() : 0;
    nvn_cadence_in cin = {
        .base_fps = base,
        .hard_30 = hard_30,
        .fg_active = fg_act,
        .has_fstep = 0,
        .fstep_120 = 0,
        .display_mode = display_mode(),
        .user_40 = user_40,
        .heat_40 = heat_40,
        .gov_vrr_ok = vrr_ok,
        .gov_raw_hz = raw_hz,
        .screen_120_ok = scr_120_ok,
        .has_window = has_win,
    };
    nvn_cadence_out co = nvn_cadence_arbitrate(&cin);
    atomic_store_explicit(&g_cad_committed_fps, co.committed_fps, memory_order_relaxed);
    atomic_store_explicit(&g_cad_display_hz, co.display_link_hz, memory_order_relaxed);
    atomic_store_explicit(&g_cad_source, co.source, memory_order_relaxed);
    return co;
}
int nvn_cadence_display_hz(void) {
    return cadence_owner_eval(0, 0).display_link_hz;
}
int nvn_gov_vrr_cadence_ok(void) {
    return nvn_game_base_fps() == 60 && !dm_movie_playing() && gov_vrr_cadence_allowed();
}
int nvn_game_fps(void) {
    int base = nvn_game_base_fps();
    if (dm_fps_state && atomic_load_explicit(&g_fs_cap, memory_order_relaxed) == 40 && !dm_movie_playing()) {
        return 40;
    }
    if (base == 60 && !dm_movie_playing() && front_screen_max_fps() >= 120 && gov_vrr_cadence_allowed()) {
        uint32_t cad = dm_gov_cadence_target_hz();
        if (cad == 40u || cad == 48u) {
            nvn_cadence_out co = cadence_owner_eval(cad, 1);
            if (co.committed_fps == 40) return 40;
        }
    }
    if (base == 60 && !dm_fps_state) {
        nvn_cadence_out co = cadence_owner_eval(0, 0);
        if (co.committed_fps == 40) return 40;
    }
    return base;
}
static void present_cfg(const win_t *o) {
    if (g_hz >= 0) return;
    // The interval mode comes from the game profile (present_interval, default game): whether frames follow the present interval the game sets depends on whether the game's logic counts frames, which differs per game. Environment variables override it, and can override the fixed 60 Hz.
    int scr = mtl_display_hz();
    const char *e = getenv("DM_PRESENT_HZ"); g_hz = e ? atoi(e) : fstep_hz();
    if (!g_hz) LOG("[nvn] [WARNING] DM_PRESENT_HZ=0: frame rate uncapped, frame pacing unlike the device, UI logic may drift (for profiling only, not for verdicts / cross-checks)");
    // Cut (intentional deviation from the original game's behavior): with DM_PRESENT_INTERVAL=display the present interval set by the game is not followed and one frame is presented per display-link tick,
    // with a fixed hard floor of 60 fps; the logic stays at 25 ticks, and the client's frame-counted UI logic is unaffected -
    // with the same save and the same input, the UI message streams of the two modes match message by message. Proof (before character select): r9 game / display 60 ×3 / display 120 ×2, 6 groups in total, uicmp consistent
    // (the save indicator is exempted as a timing race), and the timing differences of key messages are within game mode's own noise band; proof after entering a run is still missing, pending action script coverage
    const char *m = getenv("DM_PRESENT_INTERVAL"); g_display_mode = m ? !strcmp(m, "display") : DM_GAME_PRESENT_DISPLAY;
    LOG("[nvn] present tick %d Hz, interval mode %s (%s; present interval set by the game %d; %s)", g_hz, g_display_mode ? "display (one frame per tick, a cut)" : "game (original semantics)",
        m ? "DM_PRESENT_INTERVAL" : "game profile present_interval", o->interval, scr > 0 ? "window" : "no window");
}
DM_LINE(_Atomic int, g_vi_ext_itv_60hz, 0);
#define g_vi_ext_itv_60hz (g_vi_ext_itv_60hz_line_.g_vi_ext_itv_60hz)
void nvn_set_vi_ext_interval_60hz(int itv) { atomic_store_explicit(&g_vi_ext_itv_60hz, itv > 0 ? itv : 0, memory_order_relaxed); }
static inline int win_game_itv(const win_t *o) {
    int ext = atomic_load_explicit(&g_vi_ext_itv_60hz, memory_order_relaxed);
    if (ext > 0) return ext;
    return o && o->interval > 0 ? o->interval : 1;
}
static int present_itv(const win_t *o) { int c = fps_present_cap(), k = atomic_load(&g_fs_k); return c ? (k && fstep_on() ? k : fstep_hz() / c) : g_display_mode ? 1 : win_game_itv(o); }   // vsyncs per frame that presentation follows
// Present interval 0 swaps without waiting for a vsync on Horizon: the window's acquire waits only for a texture the display has let go of, the display shows the newest frame at each
// vsync, and the game paces itself (or runs as fast as it can; the Switch's unlocked-frame-rate mods set interval 0 to go past 60). The acquire took it as 1 and waited a display
// tick each frame. Ori and the Blind Forest: Definitive Edition sets Unity's vSyncCount to 0 only for its shader prewarm behind the first loading screen and back to 1 after it: the
// prewarm draws shaders until a per-frame time budget runs out and waits 15 frames whenever it drew 2 or fewer, and each draw waits for the graphics worker, which sat in that tick
// wait, so the loading screen took about 5 minutes. Presentation keeps one frame per display tick (the display link drops the older frames waiting, nvn_mtl.m: there Ori made
// 446 frames in 315 ticks, 146 dropped), and the acquire's ticket wait still holds a texture until the frame it showed is taken or dropped. A host frame cap (fps_target, the
// frame step) or display mode decides the pacing itself and keeps it
static int present_unpaced(const win_t *o) { present_cfg(o); return o->interval == 0 && !g_display_mode && !fps_present_cap(); }
// The present interval the game reads back (nvnWindowGetPresentInterval): the one it set, except in display mode, where the window presents at the interval above (1, or the cap's)
// whatever the game set, and answering the game's own let it pace for that interval itself. Luigi's Mansion 3 (30 fps on the Switch, interval 2) reads the newest frame-history entry
// and the interval before each present (main+0xb7a4b8): while that frame is not shown it sleeps 16.67 ms per vsync of the interval, and once shown it waits until (interval - 1)
// vsyncs after its present time. At 60 fps (fps_target 60, present_interval display) that held it at about 25 fps once vi::ListFrameHistory listed the presents (issue #1705)
static int window_interval(const win_t *o) { present_cfg(o); return g_display_mode ? present_itv(o) : o->interval; }
// The acquire's wait for the display link: the present interval's vsyncs (60 Hz units), or with present_interval display above 60 Hz (DM_PRESENT_HZ=120 on a 120 Hz link,
// DM_PRESENT_LINK=2) one tick of the present rate, as many link ticks as that takes. Before, a 120 Hz link waited two ticks per frame there, and display mode never went past 60 fps
static int link_wait(const win_t *o, uint64_t timeout_ns) {
    static int hz_was, rate_was, remainder;   // acquire thread only, as with mtl_link_wait_ticks
    if (fps_high()) { int t = present_itv(o) * mtl_link_rate() / 120; return mtl_link_wait_ticks(t < 1 ? 1 : t, timeout_ns); }   // the hold, in ticks of 1/120 s, on a link at 120 or 60 Hz
    // A frame step in ticks of 1/120 s: the hold on a link at 120, 60 or 30 Hz, rounded up, so a hold the link cannot show (3 ticks on a 60 Hz link while it changes to 120) stays
    // longer (2 refreshes), not shorter; whole vsyncs take the link ticks mtl_link_wait_tick gives them
    if (fstep_t120() && fps_present_cap()) { int t = (present_itv(o) * mtl_link_rate() + 119) / 120; return mtl_link_wait_ticks(t < 1 ? 1 : t, timeout_ns); }
    int hz = g_display_mode && !fps_present_cap() && g_hz > 60 ? g_hz : 0, rate = mtl_link_rate();
    if (hz != hz_was || rate != rate_was) { remainder = 0; hz_was = hz; rate_was = rate; }
    if (hz) {
        int ticks = 1;
        // Keep the fractional link tick: 90 fps on a 120 Hz link takes 1, 1, 2 ticks, rather than truncating every wait to 1 (120 fps).
        // A requested rate at or above the link's rate takes one tick; changing the rate or returning from game/step pacing starts a new phase.
        if (rate > hz) { remainder += rate; ticks = remainder / hz; remainder %= hz; }
        return mtl_link_wait_ticks(ticks, timeout_ns);
    }
    return mtl_link_wait_tick(present_itv(o), timeout_ns);
}
static int effective_win_itv_60hz(const win_t *o) {
    present_cfg(o);
    int want = win_game_itv(o);
    if (!g_display_mode && !fps_present_cap()) return want;
    int itv = present_itv(o), hz = g_hz;
    int eff = hz > 60 ? (itv * 60 + hz - 1) / hz : itv;
    return eff > 0 ? eff : 1;
}
static uint64_t present_period(const win_t *o) {
    present_cfg(o);
    int cad_hz = nvn_cadence_display_hz();
    int pcap = fps_present_cap();
    mtl_set_present_cap_fps(cad_hz == 40 ? 40 : pcap);
    int was = atomic_load(&g_game_itv), want = win_game_itv(o);
    if (want != was) {
        atomic_store(&g_game_itv, want);
        if (want < 2 || want % 2) atomic_store(&g_itv2_since, 0);   // an odd interval needs the 60 Hz link: 3 vsyncs on a 30 Hz link were 2 ticks, 15 fps for 20
        else if (was < 2 || was % 2) atomic_store(&g_itv2_since, now_ns() | 1);   // | 1: the start is never 0
    }
    int itv = present_itv(o), hz = g_hz;
    // nvn_game_present_itv() reports 60 Hz vsync units (1 = 60 fps, 2 = 30 fps); convert 120 Hz FRAME_STEP_120 ticks (itv=2 at 60 fps) back to 60 Hz vsyncs.
    int eff_itv = (g_display_mode || pcap) ? (hz > 60 ? (itv * 60 + hz - 1) / hz : itv) : want;
    atomic_store_explicit(&g_last_win_itv, eff_itv > 0 ? eff_itv : 1, memory_order_relaxed);
    if (cad_hz == 40) return 25000000ull;   // authoritative 40 fps VRR ProMotion cadence (3 refreshes of 120 Hz)
    return hz > 0 ? (uint64_t)itv * 1000000000ull / (uint64_t)hz : 0;
}
// The period the acquire thread declares to the scheduler (set_time_constraint / dm_frame_wg_begin): the present period, except during active probes back to kmin
// or the 3-frame pre-probe/pre-fit ramp right before a probe/trial starts. Advertising kmin continuously during steady 30 Hz holds made os_workgroup_interval_start
// mark every 30 Hz frame late and forced XNU CLPC to hold max P-core boost clocks. A step the game fixes itself (BotW's VFR override) is declared as it is.
static uint64_t rt_period_ns(const win_t *o, uint64_t period) {
    int c = fps_step_cap();
    if (!period || !c || !fstep_on() || (dm_fps_state && __atomic_load_n((uint32_t *)(dm_fps_state + 0x24), __ATOMIC_RELAXED))) return period;
    int kmin = fstep_hz() / c;
    int itv = present_itv(o);
    if (itv <= kmin) return period;
    double pv = (double)nvn_fstep_pv(&g_fs);
    double hold_need = g_fs.hold > 0.0 ? g_fs.hold : FSTEP_HOLD0 * pv;
    double probe_wait = fmax(hold_need, g_fs.phold);
    double phold_max = FSTEP_PHOLD_MAX * pv;
    double ramp = 3.0 * (double)itv;
    int pre_probe = nvn_fstep_probe_ok(&g_fs, kmin)
        ? (g_fs.since > 0.0 && g_fs.since < probe_wait && g_fs.since + ramp >= probe_wait)
        : (g_fs.since > 0.0 && g_fs.since < phold_max && g_fs.since + ramp >= phold_max);
    int pre_fit = (g_fs.fit_run + 3 >= FSTEP_RUN) && (g_fs.since + ramp >= hold_need);
    if (g_fs.probe || pre_probe || pre_fit)
        return (uint64_t)kmin * 1000000000ull / (uint64_t)g_hz;
    return period;
}
// Whether the CPU runs below its speed for reasons other than heat (nvn_fstep_next's slow, which allows probes): under 30% of the process's CPU time on performance cores in
// each of the last two windows of 30 presents, on a system with two core types, at thermal state nominal or fair, Low Power Mode off. A game that waits out a long hold is parked
// on the efficiency cores (TOTK on an iPhone: 6% on performance cores at 1.6 GHz, thermal 0), where the cost the frame step measures never fits k − 1 again; one window alone
// dips that low on a Mac at 30 fps now and then (26% once in 70 s, 97% around it)
static int g_fs_pshare = -1;   // the last window's share in percent (−1 = not measured yet)
static int fstep_cpu_slowed(uint64_t presents) {
    static int levels = -1, slowed, low_was; static uint64_t pc, pp;
    if (levels < 0) { size_t n = sizeof levels; if (sysctlbyname("hw.nperflevels", &levels, &n, 0, 0)) levels = 1; }
    if (levels < 2 || presents % 30) return levels >= 2 && slowed;
    task_power_info_v2_data_t pw; mach_msg_type_number_t n = TASK_POWER_INFO_V2_COUNT;
    if (task_info(mach_task_self(), TASK_POWER_INFO_V2, (task_info_t)&pw, &n) != KERN_SUCCESS) return slowed;
    uint64_t c = pw.cpu_energy.total_user + pw.cpu_energy.total_system, p = pw.task_ptime;   // both in mach time units, as in power_line
    if (pc && c > pc) g_fs_pshare = (int)(100 * (p - pp) / (c - pc));
    pc = c; pp = p;
    int low = g_fs_pshare >= 0 && g_fs_pshare < 30;
    slowed = low && low_was && dm_thermal_now() <= 1 && !dm_low_power_now(); low_was = low;
    return slowed;
}
// Whether late frames may raise the hold above the cap's vsyncs (profile fps_hold, DM_FPS_HOLD=on / off). Off for a game whose updates do not wait for the presents and step
// by the cap whatever the hold (Age of Calamity): holding frames there only paces the screen, and an iPhone lowers the GPU clock to the longer hold, so frames got slower and
// the hold never came back (battle GPU 10 → 41 ms at the same draws, 20 fps at thermal state 0); off, each frame is shown as soon as it is ready. The setting applies at 120 too:
// off keeps the hold at the cap's ticks (1 at 120, still 2 when capped to 60), avoiding 120 → 60 drops on delta-time games at the cost of slow motion on games that step by their target
static int fstep_hold(void) {
    static int h = -1;
    if (h < 0) {
        const char *e = getenv("DM_FPS_HOLD"); h = e ? strcmp(e, "off") != 0 : DM_GAME_FPS_HOLD;
        if (!h) LOG("[nvn] frame step: frames are not held longer than the cap's vsyncs (%s)", e ? "DM_FPS_HOLD" : "game profile fps_hold");
    }
    return h;
}
// The longest hold the frame step may give at cap c (nvn_fstep_next's kmax). fps_hold decides first at every target (upstream 0a554d79f): off keeps it at the cap's vsyncs
// (1 tick at 120, 2 when capped to 60); on keeps the 120 rule, where three late frames step down to 60 so games that step by their target keep real speed, and no further
static int fstep_kmax(int c) {
    int kmin = fstep_hz() / c, kv = fstep_kv();   // in ticks of 1/120 s (fstep_t120) the holds of vsyncs twice as large, and 40 falls back to 30 (4 ticks) and no further
    if (!fstep_hold()) return kmin;
    if (fps_high()) return 2;
    if (c == 40 && kv == 2) return 4;
    return kmin >= 2 * kv ? 2 * kv : FSTEP_MAX * kv;
}
// Short bursts on the CPU side at hold 1 (nvn_fstep.h nvn_fstep.backoff, FSTEP_BURST_N): the profile's fps_hold_backoff, double (the default: they step up, and a held probe's
// run at hold 1 they end is a failed probe that doubles the waits up to 8 s) or burst (Ocarina of Time: they are paid back without a step up, so they end no run);
// DM_FPS_HOLD_BACKOFF=double / burst overrides it, also from Documents/env.txt
static int fstep_backoff(void) {
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("DM_FPS_HOLD_BACKOFF"); int ok = e && (!strcmp(e, "double") || !strcmp(e, "burst"));
        if (e && *e && !ok) LOG("[RED] DM_FPS_HOLD_BACKOFF=%s: must be double or burst; keeping the profile's fps_hold_backoff", e);
        v = ok ? !strcmp(e, "burst") : DM_GAME_FPS_HOLD_BACKOFF;
        if (v || ok) LOG("[nvn] frame step: %s (%s)", v ? "a short burst on the CPU side at hold 1 is paid back without a step up"
                                                          : "a held probe's run at hold 1 that ends within 8 s is a failed probe, and the waits double up to 8 s", ok ? "DM_FPS_HOLD_BACKOFF" : "game profile fps_hold_backoff");
    }
    return v;
}
// A return from the background (nvn_fstep.h nvn_fstep.away): the profile's fps_resume, on (Ocarina of Time) or off (the default: the frame across the stay is late and owes up to
// FSTEP_DEBT_MAX vsyncs, which the game runs fast to pay back); DM_FPS_RESUME=1 / 0 overrides it, also from Documents/env.txt
static int fstep_resume(void) {
    static int v = -1;
    if (v < 0) { const char *e = getenv("DM_FPS_RESUME"); v = e && *e ? *e != '0' : DM_GAME_FPS_RESUME;
        if (v) LOG("[nvn] frame step: a frame across a stay in the background is on time and owes nothing, and the 30 frames after it do not step the hold up (%s)", e && *e ? "DM_FPS_RESUME" : "game profile fps_resume"); }
    return v;
}
// The game's dynamic resolution, where a frame step stub runs it (Ocarina of Time's level function, its patches.py): the state page's +0x200 calls, +0x204 the last call's level,
// +0x210 the load measured at each level (16 floats) and +0x250 the call each was measured at (0 = never). Only with DM_DYNAMIC_RESOLUTION=1 (+0x40), and only once the stub has
// counted a call: no other game's stub writes there. dr_tick samples the level at each present, dr_line writes it with the window's tsummary (DM_FIELD_LOG)
static uint32_t g_dr_lo = ~0u, g_dr_hi, g_dr_chg, g_dr_last = ~0u;
static uint32_t dr_u32(unsigned off) { return __atomic_load_n((uint32_t *)(dm_fps_state + off), __ATOMIC_RELAXED); }
static void dr_tick(void) {
    if (!dm_fps_state || dr_u32(0x40) != 1 || !dr_u32(0x200) || !field_log()) return;
    uint32_t lv = dr_u32(0x204);
    if (lv != g_dr_last) { g_dr_chg += g_dr_last != ~0u; g_dr_last = lv; }
    if (lv < g_dr_lo) g_dr_lo = lv;
    if (lv > g_dr_hi) g_dr_hi = lv;
}
static void dr_line(uint64_t frame) {
    static uint32_t pcalls;
    if (!dm_fps_state || dr_u32(0x40) != 1 || !field_log()) return;
    uint32_t calls = dr_u32(0x200);
    if (calls == pcalls || g_dr_lo == ~0u) return;
    char ld[256]; size_t o = 0; ld[0] = 0;
    for (unsigned i = 0; i < 16 && o < sizeof ld - 16; i++) if (dr_u32(0x250 + 4 * i)) { float f; memcpy(&f, dm_fps_state + 0x210 + 4 * i, 4); o += (size_t)snprintf(ld + o, sizeof ld - o, "%s%u %.0f", o ? ", " : "", i, f); }
    char hs[400] = ""; drs_gpu_summary(hs, sizeof hs);
    LOG("[nvn] dynamic resolution up to frame %llu: level %u now (0 = the game's full size), %u–%u in this window with %u changes, %u calls; load measured at each level (about 0.2 ms a unit): %s%s%s",
        (unsigned long long)frame, g_dr_last, g_dr_lo, g_dr_hi, g_dr_chg, calls - pcalls, o ? ld : "none yet", *hs ? "; " : "", hs);
    pcalls = calls; g_dr_lo = ~0u; g_dr_hi = 0; g_dr_chg = 0;
}
// GPU headroom (nvn_drs_gpu.h; DM_DRS_GPU_TARGET=<percent>, 75 by default, 0 / off: the game's dynamic resolution as before): once a window (about 250 ms of presents) the host's
// GPU busy share (mtl_gpu_busy_ns) and the performance cores' clock (nvn_power.h nvn_pd_read: the process's cycles over its time there) go to the controller, which writes its floor
// level at state +0x290; the level stub (Ocarina of Time's patches.py drs_controller) returns no level above it, and writes the game's level count at +0x294 (0: a stub without the
// floor, nothing moves). Only where the game's own dynamic resolution runs (state +0x40 1, DM_DYNAMIC_RESOLUTION=1: Balanced and Battery Saver; Quality holds full size before the
// floor is read). Each change is a line with its reason; the dynamic-resolution line carries the window's summary
static nvn_drs_gpu g_drs; static int g_drs_on = -1;
static int g_drs_target_pinned = 0; static int g_drs_base_target_pm = 750;
static int drs_gpu_on(void) {
    if (g_drs_on < 0) {
        const char *e = getenv("DM_DRS_GPU_TARGET"); int t = nvn_drs_gpu_parse(e);
        if (t < 0) { LOG("[RED] DM_DRS_GPU_TARGET=%s: not 0, off or 50-95; 75", e); t = 75; }
        g_drs_target_pinned = (e && *e) ? 1 : 0; g_drs_base_target_pm = t * 10;
        nvn_drs_gpu_init(&g_drs, t); g_drs_on = t > 0;
        if (t) LOG("[nvn] dynamic resolution GPU headroom: a floor under the game's level while the GPU is busy over %d%% (2 windows of 250 ms) or the performance cores sit at their floor clock with the GPU busy 50%% or more (1 s); one level back up after 2 s under %d%%%s",
                   t, t - NVN_DRS_BAND_PM / 10, e && *e ? " (DM_DRS_GPU_TARGET)" : "");
        else LOG("[nvn] dynamic resolution GPU headroom off (DM_DRS_GPU_TARGET=%s): the game's own steps alone", e);
    }
    return g_drs_on;
}
// Battery Saver's lowest-resolution hold (nvn_drs_gpu.h hold; DM_DRS_LOWEST=1, which the launcher puts into the environment for the Battery Saver preset from a profile's
// preset battery line and clears for the others, unless env.txt sets it): read again each window, so the in-game menu's preset change applies within 250 ms. Only where
// the controller runs: the level stub with the game's dynamic resolution on (Ocarina of Time), or the stretch family's scale path (drs_gpu_scale on, DM_DRS_GPU_SCALE not 0)
static int drs_lowest(void) {
    char e[8]; static int red;
    if (!front_env_copy("DM_DRS_LOWEST", e, sizeof e)) return 0;
    const int v = nvn_drs_lowest_parse(e);
    if (v < 0) { if (!red) { red = 1; LOG("[RED] DM_DRS_LOWEST=%s: not 0, off, 1 or on; no hold", e); } return 0; }
    return v;
}
static void drs_gpu_summary(char *out, size_t n) {
    if (!n) return;
    out[0] = 0;
    if (g_drs_on < 0 || !dm_fps_state || !dr_u32(0x294)) return;   // never ticked, or a stub without the floor
    nvn_drs_gpu_summary(&g_drs, out, n);
}
// The games with a render scale lever the host sets live (profile drs_gpu_scale on): the stretch family (Donkey Kong Bananza, Mario Kart World, Splatoon Raiders: the GPU
// time its own dynamic resolution reads, stretched) and the +0x14 stubs (Breath of the Wild, Tears of the Kingdom: the 3D views' factor, the lower of it and the game's own
// dynamic scale at Render scale 1.0). No level stub there: the controller runs on levels of its own, level L a factor of 1 - 0.1 L on the picture's side (0.9 to 0.5,
// DRS_SCALE_LEVELS), handed to scale_set as NVN_SCALE_HEADROOM and composed with the player's, the heat ladder's and the clock rescue's (floor 0.5). The level is taken as
// reached at once and each check skips 4 windows (1 s) before it measures, as the stretch family follows by its own counters. DM_DRS_GPU_SCALE=0 (Quality's preset line)
// turns it off, read again each window (the in-game menu's preset change): off takes the factor back to 1 at once. A summary line every 80 windows (20 s) that saw a change
// or a check.
// The load handed to the controller (every game here, the level stub's too): the GPU busy share times target / fps (fps at most the target; nvn_drs_gpu.h "Load"), the
// target as the clock rescue reads it (nvn_rescue_target: the frame step's, a step the game fixes itself, or the stretch family's controller's top rate; 30 under the Battery
// Saver hold), so frames late for the GPU read over 100% and a step that lets more frames through counts as a gain
#define DRS_SCALE_LEVELS 6
static double drs_scale_f(int level) { return level <= 0 ? 1 : 1 - 0.1 * (level < DRS_SCALE_LEVELS ? level : DRS_SCALE_LEVELS - 1); }
static int drs_scale_on(void) {
    const int l = scale_lever(); if (l != SCALE_STRETCH && l != SCALE_LIVE) return 0;
    char e[8]; int has_e = front_env_copy("DM_DRS_GPU_SCALE", e, sizeof e);
    if (has_e && !strcmp(e, "0")) return 0;
    if (has_e && !strcmp(e, "1")) return 1;
    return DM_GAME_DRS_GPU_SCALE || (l == SCALE_STRETCH);
}
static int drs_preset_battery(void) {
    char pbuf[32];
    if (front_env_copy("DM_PRESET", pbuf, sizeof pbuf)) return !strcasecmp(pbuf, "battery");
    const char *pe = getenv("DM_PRESET");
    return pe && !strcasecmp(pe, "battery");
}
static int drs_gpu_wanted(void) {
    const int stub = dm_fps_state && dr_u32(0x40) == 1 && dr_u32(0x200);
    if (!stub && !drs_scale_on()) return 0;
    return drs_gpu_on();
}
static double drs_target_fps(void) {
    float page = 0; int fixed = 0;
    const int fc = atomic_load_explicit(&g_fs_cap, memory_order_relaxed);
    const int hc = atomic_load_explicit(&g_high_cap, memory_order_relaxed);
    if (dm_fps_state) {
        memcpy(&page, dm_fps_state, sizeof page);
        fixed = (int)__atomic_load_n((uint32_t *)(dm_fps_state + 0x24), __ATOMIC_RELAXED);
        if (fc > 0 && page > (float)fc) page = (float)fc;
        if (hc > 0 && page > (float)hc) page = (float)hc;
    }
    if (dm_fctl_hold30()) return 30;
    double tgt = nvn_rescue_target(dm_fps_state ? &page : NULL, fixed, dm_fps_state ? 0 : dm_fctl_top_fps());
    if (!dm_fps_state && tgt > 0) {
        if (fc > 0 && tgt > (double)fc) tgt = (double)fc;
        if (hc > 0 && tgt > (double)hc) tgt = (double)hc;
        if (tgt > 30.0 && nvn_game_base_fps() == 30) tgt = 30.0;
    }
    if (atomic_load_explicit(&g_cad_committed_fps, memory_order_relaxed) == 40 && tgt > 40.0) tgt = 40.0;
    return tgt;
}
static uint64_t g_gov_last_drs_ns;
static double gov_gpu_probe_ratio(void) {
    double r1 = 0;
    const uint64_t pn = mtl_gpu_probe_last(&r1);
    static uint64_t pn0;
    static double pr[2];
    if (pn && pn != pn0) { pn0 = pn; pr[0] = pr[1]; pr[1] = r1; }
    return pr[0] > 0 && pr[1] > 0 ? (pr[0] < pr[1] ? pr[0] : pr[1]) : 0;
}
static double gov_current_scale(int stub, int level, int nl) {
    double v = nvn_render_scale_now(NULL);
    if (v >= 0.5 && v <= 1.0) return v;
    if (stub && nl > 1 && level > 0) {
        double s = 1.0 - 0.5 * (double)level / (double)(nl - 1);
        return s < 0.5 ? 0.5 : (s > 1.0 ? 1.0 : s);
    }
    return drs_scale_f(g_drs.floor);
}
static uint64_t g_gov_last_pub_ns;
static uint64_t g_gov_pub_b0, g_gov_pub_f0;
static nvn_pd g_gov_pub_p0;
static int g_gov_pub_ok0;
static int g_gov_pretick_done;
static double g_gov_pclk_peak;
static uint64_t g_gov_early_sync_ns;
static uint32_t g_gov_prev_fg_miss;
static uint32_t g_gov_prev_margin_gen;
static uint64_t g_gov_prev_rto, g_gov_prev_dem;
static uint64_t g_gov_prev_wg_fin, g_gov_prev_wg_late;
static void gov_sample_publish(uint64_t now, double busy, double ratio, double pclk, double pclk_max,
                               const nvn_pd *p0, const nvn_pd *p1, int pd_ok, uint64_t dt_ns,
                               double fps, double tgt, double drs_sc) {
    if (!dm_gov_linked()) return;
    g_gov_last_pub_ns = now;
    g_gov_pretick_done = 0;
    static int tid_sent;
    if (!tid_sent) {
        tid_sent = 1;
#ifdef DM_GAME_PROGRAM_ID
        if (dm_gov_set_title_id) dm_gov_set_title_id((uint64_t)DM_GAME_PROGRAM_ID);
#endif
    }
    if (pclk > g_gov_pclk_peak) g_gov_pclk_peak = pclk;
    if (pclk_max > g_gov_pclk_peak) g_gov_pclk_peak = pclk_max;
    dm_gov_sample_t samp;
    memset(&samp, 0, sizeof samp);
    samp.now_ns = now;
    samp.gpu_busy = (float)busy;
    samp.gpu_dvfs_ratio = (float)ratio;
    samp.pclk_ghz = (float)pclk;
    samp.pclk_max_ghz = (float)g_gov_pclk_peak;
    if (pd_ok && p0 && p1 && dt_ns > 0) {
        uint64_t cpu_d = nvn_pd_d(p0->cpu_ns, p1->cpu_ns);
        uint64_t run_d = nvn_pd_d(p0->run_ns, p1->run_ns);
        uint64_t energy_d = nvn_pd_d(p0->energy_nj, p1->energy_nj);
        samp.cpu_starve = (run_d > cpu_d) ? (float)((double)(run_d - cpu_d) / (double)dt_ns) : 0.0f;
        samp.soc_watts = (float)((double)energy_d / (double)dt_ns);   // nJ / ns == W
    }
    samp.fps = (float)fps;
    samp.target_fps = (atomic_load_explicit(&g_cad_committed_fps, memory_order_relaxed) == 40) ? 40.0f : (float)tgt;
    samp.base_target_fps = (float)nvn_game_base_fps();
    samp.drs_scale = (float)drs_sc;
    float ceil_s = mtl_native_scale_ceiling();
    float cur_s = mtl_native_scale_now();
    int hs_elig = (!drs_gpu_wanted() && ceil_s > 1.05f);
    uint32_t cur_step = 0u;
    if (hs_elig) {
        if (cur_s <= 1.05f) cur_step = 2u;
        else if (cur_s < ceil_s - 0.05f) cur_step = 1u;
        samp.drs_scale = cur_s / ceil_s;
    }
    static uint32_t prev_hs_step;
    int hs_trans = hs_elig && (cur_step != prev_hs_step);
    prev_hs_step = cur_step;
    dm_gov_note_host_scale_state(hs_elig, cur_step, hs_trans);
    dm_gov_note_vrr_inhibit(!gov_vrr_cadence_allowed() || dm_movie_playing() || mtl_fg_pacing_active());
    if (&dm_gov_telem_line_) {
        int32_t m_us = atomic_load_explicit(&dm_gov_telem_line_.present_margin_us, memory_order_relaxed);
#ifdef NX_GOV_PHASE13_API
        uint32_t cur_gen = atomic_load_explicit(&dm_gov_telem_line_.present_margin_gen, memory_order_relaxed);
        if (cur_gen == g_gov_prev_margin_gen && fps > 1.0) {
            m_us = 2000;
            atomic_store_explicit(&dm_gov_telem_line_.present_margin_us, m_us, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_telem_line_.fg_120_active, 0u, memory_order_relaxed);
        } else if (cur_gen != g_gov_prev_margin_gen) {
            g_gov_prev_margin_gen = cur_gen;
            int32_t min_us = atomic_exchange_explicit(&dm_gov_telem_line_.present_margin_min_us, INT32_MAX, memory_order_relaxed);
            if (min_us < 0 && min_us < m_us) m_us = (min_us + m_us) / 2;
        }
#endif
        if (fps <= 0.001 && m_us < 0) {
            m_us = 2000;
            atomic_store_explicit(&dm_gov_telem_line_.present_margin_us, m_us, memory_order_relaxed);
        }
        samp.present_margin_ms = (float)m_us / 1000.0f;
        samp.avail_mb = atomic_load_explicit(&dm_gov_telem_line_.avail_mb, memory_order_relaxed);
        samp.footprint_mb = atomic_load_explicit(&dm_gov_telem_line_.footprint_mb, memory_order_relaxed);
        samp.fg_120_active = atomic_load_explicit(&dm_gov_telem_line_.fg_120_active, memory_order_relaxed) ? 1u : 0u;
        uint32_t fg_miss = atomic_load_explicit(&dm_gov_telem_line_.fg_ane_misses, memory_order_relaxed);
        samp.fg_ane_miss_delta = fg_miss >= g_gov_prev_fg_miss ? fg_miss - g_gov_prev_fg_miss : 0u;
        g_gov_prev_fg_miss = fg_miss;
    }
    uint64_t rto = atomic_load_explicit(&g_rt_over, memory_order_relaxed);
    pthread_mutex_lock(&g_rt_mu);
    for (int i = 0; i < g_nrtw; i++) rto += nvn_rtw_over_count(g_rtw[i]);
    pthread_mutex_unlock(&g_rt_mu);
    uint64_t rto_d = rto >= g_gov_prev_rto ? rto - g_gov_prev_rto : 0;
    g_gov_prev_rto = rto;
    samp.rt_over_delta = rto_d > UINT32_MAX ? UINT32_MAX : (uint32_t)rto_d;
    uint64_t dem = atomic_load_explicit(&g_acq_dem, memory_order_relaxed);
    uint64_t dem_d = dem >= g_gov_prev_dem ? dem - g_gov_prev_dem : 0;
    g_gov_prev_dem = dem;
    samp.acq_dem_delta = dem_d > UINT32_MAX ? UINT32_MAX : (uint32_t)dem_d;
    dm_frame_wg_counts wg;
    dm_frame_wg_counts_read(&wg);
    uint64_t wg_fin_d = wg.finished >= g_gov_prev_wg_fin ? wg.finished - g_gov_prev_wg_fin : 0;
    uint64_t wg_late_d = wg.late >= g_gov_prev_wg_late ? wg.late - g_gov_prev_wg_late : 0;
    g_gov_prev_wg_fin = wg.finished;
    g_gov_prev_wg_late = wg.late;
    uint32_t wg_pm = wg_fin_d ? (uint32_t)((wg_late_d * 1000ull) / wg_fin_d) : 0u;
    if (wg_pm > 1000u) wg_pm = 1000u;
    samp.wg_late_pm = wg_pm;
    if (&dm_gov_telem_line_) {
        atomic_store_explicit(&dm_gov_telem_line_.rt_overruns, (uint32_t)rto, memory_order_relaxed);
        atomic_store_explicit(&dm_gov_telem_line_.acq_demotions, (uint32_t)dem, memory_order_relaxed);
        atomic_store_explicit(&dm_gov_telem_line_.wg_late_pm, wg_pm, memory_order_relaxed);
    }
    int th = dm_thermal_fast();
    samp.thermal_level = (uint8_t)(th < 0 ? 0 : th > 3 ? 3 : th);
    samp.low_power = dm_low_power_now() ? 1u : 0u;
    int pc = nvn_host_pcores();
    samp.pcores = (uint8_t)(pc < 0 ? 0 : pc > 255 ? 255 : pc);
    {
        uint32_t res_pm = mtl_gov_residency_permille();
        uint64_t w11[11] = {0};
        mtl_wait_stats(w11);
        uint64_t sync_tot = w11[1] + w11[3] + w11[5] + w11[8] + w11[10];
        static uint64_t prev_sync_tot;
        uint64_t sync_d = sync_tot >= prev_sync_tot ? sync_tot - prev_sync_tot : 0u;
        prev_sync_tot = sync_tot;
        uint32_t sync_delta = sync_d > 65535u ? 65535u : (uint32_t)sync_d;
        dm_gov_note_gpu_residency(res_pm, sync_delta);
    }
    dm_gov_note_movie_active(dm_movie_playing() ? 1u : 0u);
    dm_gov_tick_250ms(&samp);
    if (hs_elig) {
        uint32_t cmd_step = dm_gov_host_scale_step();
        float want_s = (cmd_step == 0u) ? ceil_s
                     : (cmd_step == 1u) ? (ceil_s >= 1.38f ? 1.25f : 1.00f)
                                        : 1.00f;
        (void)mtl_set_native_scale_target(want_s);
    }
}
static void gov_early_pre_ramp_tick(uint64_t frame) {
    if (!&dm_gov_telem_line_ || !dm_gov_linked()) return;
    if (__builtin_expect((atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_pulse, memory_order_relaxed) & 0x7u) == 0u, 1)) return;
    static uint64_t last_early_ns;
    uint64_t t = now_ns();
    if (g_gov_last_pub_ns && t >= g_gov_last_pub_ns && (t - g_gov_last_pub_ns) < 62500000ull) return;
    if (last_early_ns && t >= last_early_ns && (t - last_early_ns) < 500000000ull) return;
    last_early_ns = t;
    uint64_t dt_ns = (g_gov_last_pub_ns && t > g_gov_last_pub_ns && (t - g_gov_last_pub_ns) <= NVN_DRS_GAP_NS)
                     ? (t - g_gov_last_pub_ns) : 250000000ull;
    uint64_t b = mtl_gpu_busy_ns();
    double busy = (g_gov_last_pub_ns && b >= g_gov_pub_b0 && dt_ns > 0)
                  ? (double)(b - g_gov_pub_b0) / (double)dt_ns : 0.0;
    nvn_pd p;
    int ok = nvn_pd_read(&p);
    double pclk = 0.0;
    if (ok && g_gov_pub_ok0) {
        uint64_t pc = nvn_pd_d(g_gov_pub_p0.pcycles, p.pcycles);
        uint64_t pn = nvn_pd_d(g_gov_pub_p0.pcpu_ns, p.pcpu_ns);
        if (pn > 1000000) pclk = (double)pc / (double)pn;
    }
    double fps = (g_gov_last_pub_ns && frame >= g_gov_pub_f0 && dt_ns > 0)
                 ? (double)(frame - g_gov_pub_f0) * 1e9 / (double)dt_ns : drs_target_fps();
    if (g_gov_last_pub_ns && frame <= g_gov_pub_f0 &&
        atomic_load_explicit(&dm_gov_telem_line_.present_margin_us, memory_order_relaxed) < 0) {
        atomic_store_explicit(&dm_gov_telem_line_.present_margin_us, 2000, memory_order_relaxed);
    }
    double tgt = drs_target_fps();
    double ratio = gov_gpu_probe_ratio();
    gov_sample_publish(t, busy, ratio, pclk, g_drs.clk_max, &g_gov_pub_p0, &p, ok && g_gov_pub_ok0, dt_ns, fps, tgt, gov_current_scale(0, 0, 0));
    g_gov_pub_b0 = b; g_gov_pub_p0 = p; g_gov_pub_ok0 = ok; g_gov_pub_f0 = frame;
    g_gov_early_sync_ns = t;
}
static void gov_pretick_maybe(uint64_t frame) {
    if (!dm_gov_linked() || g_gov_pretick_done || !g_gov_last_pub_ns) return;
    if (dm_gov_is_cold_sleeping()) return;
    if (&dm_gov_telem_line_ &&
        (atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_pulse, memory_order_relaxed) & 0x7u) != 0u) return;
    uint64_t now = now_ns();
    if (now < g_gov_last_pub_ns) return;
    uint64_t dt_ns = now - g_gov_last_pub_ns;
    if (dt_ns < 200000000ull || dt_ns >= NVN_DRS_WIN_NS) return;
    uint64_t b = mtl_gpu_busy_ns();
    double busy = (b >= g_gov_pub_b0 && dt_ns > 0) ? (double)(b - g_gov_pub_b0) / (double)dt_ns : 0.0;
    nvn_pd p;
    int ok = nvn_pd_read(&p);
    double pclk = 0.0;
    if (ok && g_gov_pub_ok0) {
        uint64_t pc = nvn_pd_d(g_gov_pub_p0.pcycles, p.pcycles);
        uint64_t pn = nvn_pd_d(g_gov_pub_p0.pcpu_ns, p.pcpu_ns);
        if (pn > 1000000) pclk = (double)pc / (double)pn;
    }
    dm_gov_sample_t pre_s;
    memset(&pre_s, 0, sizeof pre_s);
    pre_s.now_ns = now;
    pre_s.gpu_busy = (float)busy;
    pre_s.gpu_dvfs_ratio = (float)gov_gpu_probe_ratio();
    pre_s.pclk_ghz = (float)pclk;
    double pk = g_gov_pclk_peak;
    if (g_drs.clk_max > pk) pk = g_drs.clk_max;
    if (pclk > pk) pk = pclk;
    pre_s.pclk_max_ghz = (float)pk;
    if (ok && g_gov_pub_ok0 && dt_ns > 0) {
        uint64_t cpu_d = nvn_pd_d(g_gov_pub_p0.cpu_ns, p.cpu_ns);
        uint64_t run_d = nvn_pd_d(g_gov_pub_p0.run_ns, p.run_ns);
        uint64_t energy_d = nvn_pd_d(g_gov_pub_p0.energy_nj, p.energy_nj);
        pre_s.cpu_starve = (run_d > cpu_d) ? (float)((double)(run_d - cpu_d) / (double)dt_ns) : 0.0f;
        pre_s.soc_watts = (float)((double)energy_d / (double)dt_ns);
    }
    pre_s.fps = (frame >= g_gov_pub_f0 && dt_ns > 0)
                ? (float)((double)(frame - g_gov_pub_f0) * 1e9 / (double)dt_ns) : (float)drs_target_fps();
    pre_s.target_fps = (atomic_load_explicit(&g_cad_committed_fps, memory_order_relaxed) == 40) ? 40.0f : (float)drs_target_fps();
    pre_s.base_target_fps = (float)nvn_game_base_fps();
    {
        float ceil_s = mtl_native_scale_ceiling();
        const int stub = dm_fps_state && dr_u32(0x40) == 1 && dr_u32(0x200);
        const int level = stub ? (int)dr_u32(0x204) : g_drs.floor;
        const int nl = stub ? (int)dr_u32(0x294) : DRS_SCALE_LEVELS;
        pre_s.drs_scale = (!drs_gpu_wanted() && ceil_s > 1.05f)
                          ? (mtl_native_scale_now() / ceil_s)
                          : (float)gov_current_scale(stub, level, nl);
    }
    if (&dm_gov_telem_line_) {
        int32_t m_us = atomic_load_explicit(&dm_gov_telem_line_.present_margin_us, memory_order_relaxed);
#ifdef NX_GOV_PHASE13_API
        uint32_t cur_gen = atomic_load_explicit(&dm_gov_telem_line_.present_margin_gen, memory_order_relaxed);
        if (cur_gen == g_gov_prev_margin_gen && pre_s.fps > 1.0f) {
            m_us = 2000;
        } else if (cur_gen != g_gov_prev_margin_gen) {
            int32_t min_us = atomic_load_explicit(&dm_gov_telem_line_.present_margin_min_us, memory_order_relaxed);
            if (min_us < 0 && min_us < m_us) m_us = (min_us + m_us) / 2;
        }
#endif
        if (pre_s.fps <= 0.001f && m_us < 0) m_us = 2000;
        pre_s.present_margin_ms = (float)m_us / 1000.0f;
        pre_s.avail_mb = atomic_load_explicit(&dm_gov_telem_line_.avail_mb, memory_order_relaxed);
        pre_s.footprint_mb = atomic_load_explicit(&dm_gov_telem_line_.footprint_mb, memory_order_relaxed);
        pre_s.fg_120_active = atomic_load_explicit(&dm_gov_telem_line_.fg_120_active, memory_order_relaxed) ? 1u : 0u;
        uint32_t fg_miss = atomic_load_explicit(&dm_gov_telem_line_.fg_ane_misses, memory_order_relaxed);
        pre_s.fg_ane_miss_delta = fg_miss >= g_gov_prev_fg_miss ? fg_miss - g_gov_prev_fg_miss : 0u;
    }
    {
        dm_frame_wg_counts wg;
        dm_frame_wg_counts_read(&wg);
        uint64_t wg_fin_d = wg.finished >= g_gov_prev_wg_fin ? wg.finished - g_gov_prev_wg_fin : 0u;
        uint64_t wg_late_d = wg.late >= g_gov_prev_wg_late ? wg.late - g_gov_prev_wg_late : 0u;
        uint32_t wg_pm = wg_fin_d ? (uint32_t)((wg_late_d * 1000ull) / wg_fin_d) : 0u;
        if (wg_pm > 1000u) wg_pm = 1000u;
        pre_s.wg_late_pm = wg_pm;
    }
    {
        uint64_t rto = atomic_load_explicit(&g_rt_over, memory_order_relaxed);
        pthread_mutex_lock(&g_rt_mu);
        for (int i = 0; i < g_nrtw; i++) rto += nvn_rtw_over_count(g_rtw[i]);
        pthread_mutex_unlock(&g_rt_mu);
        uint64_t rto_d = rto >= g_gov_prev_rto ? rto - g_gov_prev_rto : 0;
        pre_s.rt_over_delta = rto_d > UINT32_MAX ? UINT32_MAX : (uint32_t)rto_d;
        uint64_t dem = atomic_load_explicit(&g_acq_dem, memory_order_relaxed);
        uint64_t dem_d = dem >= g_gov_prev_dem ? dem - g_gov_prev_dem : 0;
        pre_s.acq_dem_delta = dem_d > UINT32_MAX ? UINT32_MAX : (uint32_t)dem_d;
    }
    int th = dm_thermal_fast();
    pre_s.thermal_level = (uint8_t)(th < 0 ? 0 : th > 3 ? 3 : th);
    pre_s.low_power = dm_low_power_now() ? 1u : 0u;
    int pc = nvn_host_pcores();
    pre_s.pcores = (uint8_t)(pc < 0 ? 0 : pc > 255 ? 255 : pc);
    dm_gov_pretick_250ms(&pre_s);
    g_gov_pretick_done = 1;
}
static void drs_gpu_tick(uint64_t frame) {
    const int stub = dm_fps_state && dr_u32(0x40) == 1 && dr_u32(0x200);
    static uint64_t t0, b0, f0; static nvn_pd p0; static int ok0, sc_was, sc_win, sc_busy;
    if (t0 && g_gov_early_sync_ns > t0) {
        t0 = g_gov_early_sync_ns; b0 = g_gov_pub_b0; p0 = g_gov_pub_p0; ok0 = g_gov_pub_ok0; f0 = g_gov_pub_f0;
    }
    uint64_t t = now_ns();
    if (t0 && t - t0 < NVN_DRS_WIN_NS) return;
    const int sc = !stub && drs_scale_on();
    if (!stub && !sc) {
        g_drs.hold = g_drs.held = 0;
        if (sc_was && g_drs.floor) { int was = g_drs.floor; g_drs.floor = 0; scale_set(NVN_SCALE_HEADROOM, 1, "GPU headroom off");
            LOG("[nvn] GPU headroom scale floor %d → 0 at frame %llu: off (DM_DRS_GPU_SCALE=0)", was, (unsigned long long)frame); }
        sc_was = 0; t0 = 0; return;
    }
    const int hold = drs_lowest();
    if (!drs_gpu_on() && !hold && !g_drs.held) return;   // headroom off (DM_DRS_GPU_TARGET=0): the hold still runs, and its end still takes the floor back
    g_drs.hold = hold;
    if (sc && !sc_was) { g_drs.settle_n = 4; sc_was = 1; t0 = 0;
        LOG("[nvn] GPU headroom through the render scale (%s): levels 0-%d at 1.0 to %.1f of the picture's side; each step checked 1 s after it",
            scale_lever() == SCALE_STRETCH ? "the GPU time the game's dynamic resolution reads, stretched" : "the 3D views' factor at state +0x14", DRS_SCALE_LEVELS - 1, drs_scale_f(DRS_SCALE_LEVELS - 1)); }
    uint64_t b = mtl_gpu_busy_ns(); nvn_pd p; int ok = nvn_pd_read(&p);
    if (t0 && t - t0 <= NVN_DRS_GAP_NS && b >= b0 && frame > f0) {
        double raw_busy = (double)(b - b0) / (double)(t - t0), busy = raw_busy, pclk = 0, fps = (double)(frame - f0) * 1e9 / (double)(t - t0), tgt = drs_target_fps();
        if (ok && ok0) { uint64_t pc = nvn_pd_d(p0.pcycles, p.pcycles), pn = nvn_pd_d(p0.pcpu_ns, p.pcpu_ns); if (pn > 1000000) pclk = (double)pc / (double)pn; }   // at least 1 ms on the performance cores
        // Clock room (nvn_drs_gpu.h): the fastest of the GPU probe's last two readings against the session's fastest; a single reading can catch a load spike
        const double ratio = gov_gpu_probe_ratio();
        busy = nvn_drs_gpu_load(&g_drs, busy, fps, tgt, ratio);   // the load (frames late for 3 s: GPU time per frame over the target's) and gpu_room
        int level = stub ? (int)dr_u32(0x204) : g_drs.floor, nl = stub ? (int)dr_u32(0x294) : DRS_SCALE_LEVELS, was = g_drs.floor;
        gov_sample_publish(t, raw_busy, ratio, pclk, pclk > g_drs.clk_max ? pclk : g_drs.clk_max, &p0, &p, ok && ok0, t - t0, fps, tgt, gov_current_scale(stub, level, nl));
        g_gov_last_drs_ns = t;
        g_gov_pub_b0 = b; g_gov_pub_p0 = p; g_gov_pub_ok0 = ok; g_gov_pub_f0 = frame;
        g_gov_early_sync_ns = t;
        int base_pm = g_drs_base_target_pm;
        if (!g_drs_target_pinned && (dm_low_power_now() || drs_preset_battery()) && base_pm > 680) {
            base_pm = 680;
        }
        g_drs.target_pm = dm_gov_drs_target_pm(base_pm, g_drs_target_pinned);
        if (!g_drs_target_pinned && dm_gov_is_precooling()) g_drs.gpu_room = 0;
        double drs_pclk = nvn_drs_cool_pclk_guard(dm_thermal_fast(), dm_low_power_now(), !g_drs_target_pinned && dm_gov_is_precooling(), raw_busy, g_drs.gpu_room, g_drs.fps_late, pclk);
        char why[160];
        if (nvn_drs_gpu_window(&g_drs, t, busy, drs_pclk, level, nl, why, sizeof why)) {
            if (stub) {
                __atomic_store_n((uint32_t *)(dm_fps_state + 0x290), (uint32_t)g_drs.floor, __ATOMIC_RELAXED);
                LOG("[nvn] dynamic resolution floor %d → %d at frame %llu (the game at level %d of %d): %s", was, g_drs.floor, (unsigned long long)frame, level, nl, why);
            } else {
                scale_set(NVN_SCALE_HEADROOM, drs_scale_f(g_drs.floor), "GPU headroom");
                LOG("[nvn] GPU headroom scale floor %d → %d at frame %llu (%.1f of the picture's side): %s", was, g_drs.floor, (unsigned long long)frame, drs_scale_f(g_drs.floor), why);
                sc_busy = 1;
            }
        }
        if (sc && (g_drs.chk_level >= 0 || g_drs.floor || g_drs.s_room)) sc_busy = 1;   // s_room: windows the clock-room gate left alone, for the summary
        if (sc && ++sc_win >= 80) {
            if (sc_busy) { char hs[400]; nvn_drs_gpu_summary(&g_drs, hs, sizeof hs); LOG("[nvn] GPU headroom scale up to frame %llu: %s", (unsigned long long)frame, hs); }
            else { char hs[8]; nvn_drs_gpu_summary(&g_drs, hs, sizeof hs); }   // a new summary window
            sc_win = sc_busy = 0;
        }
    }
    t0 = t; b0 = b; p0 = p; ok0 = ok; f0 = frame;
}
// The heat ladder's present call site (heat-ladder.md §7.1): once per present, before the 120 fps and frame-step branches, for every game, so a game the host does not pace
// samples the heat too (the later rungs and hot-dim act there). paced: the host holds a frame rate the heat hold acts on (a frame step at a target, the 120 fps limiter where
// high_cap_tick applies its cap, the engine hold); elsewhere the hold logs that it holds nothing and reports no hold state. Not static: t_thermal drives it with its own clock.
// The present count is published after paced (release; dm_heat_timer_tick acquires it): the 1 s timer samples from the first present on, and before, while the first call
// works out paced (its first engine_hold_applies reads the target and may log), it sampled with paced's default of 1 and logged and reported a hold in a game never paced
void nvn_heat_tick(uint64_t presents) {
    int paced = (fps_high() && high_cap_ok()) || engine_hold_applies();
    if (dm_fps_state) { uint32_t b = __atomic_load_n((uint32_t *)dm_fps_state, __ATOMIC_RELAXED); float t; memcpy(&t, &b, sizeof t); paced = t > 0; }
    atomic_store_explicit(&g_heat_paced, paced, memory_order_relaxed);
    atomic_store_explicit(&g_heat_present, presents, memory_order_release);
    (void)heat_sample();
    if (dm_gov_linked()) {
        static uint64_t fb_t0, fb_b0, fb_f0;
        static nvn_pd fb_p0;
        static int fb_ok0, fb_active;
        uint64_t t = now_ns();
        if (g_gov_last_drs_ns && t >= g_gov_last_drs_ns && t - g_gov_last_drs_ns < 300000000ull) {
            fb_t0 = 0;
            fb_active = 0;
        } else {
            if (fb_t0 && g_gov_early_sync_ns > fb_t0) {
                fb_t0 = g_gov_early_sync_ns; fb_b0 = g_gov_pub_b0; fb_p0 = g_gov_pub_p0; fb_ok0 = g_gov_pub_ok0; fb_f0 = g_gov_pub_f0;
            }
            uint64_t min_dt = fb_active ? NVN_DRS_WIN_NS : 300000000ull;
            if (!fb_t0 || (t >= fb_t0 && t - fb_t0 >= min_dt)) {
                uint64_t b = mtl_gpu_busy_ns();
                nvn_pd p;
                int ok = nvn_pd_read(&p);
                if (fb_t0 && t > fb_t0 && t - fb_t0 <= NVN_DRS_GAP_NS && b >= fb_b0 && presents >= fb_f0) {
                    uint64_t dt_ns = t - fb_t0;
                    double busy = (double)(b - fb_b0) / (double)dt_ns;
                    double pclk = 0;
                    if (ok && fb_ok0) {
                        uint64_t pc = nvn_pd_d(fb_p0.pcycles, p.pcycles);
                        uint64_t pn = nvn_pd_d(fb_p0.pcpu_ns, p.pcpu_ns);
                        if (pn > 1000000) pclk = (double)pc / (double)pn;
                    }
                    double fps = (double)(presents - fb_f0) * 1e9 / (double)dt_ns;
                    double tgt = drs_target_fps();
                    double ratio = gov_gpu_probe_ratio();
                    gov_sample_publish(t, busy, ratio, pclk, g_drs.clk_max, &fb_p0, &p, ok && fb_ok0, dt_ns, fps, tgt, gov_current_scale(0, 0, 0));
                    g_gov_pub_b0 = b; g_gov_pub_p0 = p; g_gov_pub_ok0 = ok; g_gov_pub_f0 = presents;
                    g_gov_early_sync_ns = t;
                    fb_active = 1;
                }
                fb_t0 = t; fb_b0 = b; fb_p0 = p; fb_ok0 = ok; fb_f0 = presents;
            }
        }
    }
}
// Once per present, before this frame's period is taken: the time since the previous frame's start (shown) and the frame's cost decide this frame's hold and the next frame's step.
// Cost = max(CPU: the time between the frames' starts without the pacing wait, GPU: the latest finished frame's GPU time), in vsyncs
static void fstep_tick(const win_t *o, int c) {
    static uint64_t prev, t0, v0, fixed_sum, held[FSTEP_HOLD_TOP + 1]; static int nlog;
    const double v = 1e9 / fstep_hz();
    const int t120 = fstep_t120(), kv = t120 ? 2 : 1;   // ticks of 1/120 s (a FRAME_STEP_120 stub): every count below in them, the late margin twice as large
    uint64_t st = g_fs_start ? g_fs_start : now_ns(), pw = g_fs_wait, aw = g_fs_start ? g_fs_away : away_ns(); g_fs_start = g_fs_wait = 0;
    static uint64_t prev_aw; double away_ms = prev ? (aw - prev_aw) / 1e6 : 0; prev_aw = aw;   // of the time since the previous frame's start, the stay in the background
    double shown = prev ? (st - prev) / v : 0, gpu = 0; prev = st;
    for (uint64_t f = g_frame; f-- > 0 && g_frame - f <= 8;) { double g = mtl_gpu_ms(f); if (g >= 0) { gpu = g * 1e6 / v; break; } }
    double cpu = shown - pw / v, cost = cpu > gpu ? cpu : gpu;
    int kmin = fstep_hz() / c, kmax = fstep_kmax(c), k0 = g_fs.k,   // at 120 fps a late frame steps down to 60 while fps_hold allows it, and no further (fstep_kmax)
         kmin0 = g_fs.kmin, probe0 = g_fs.probe, pinned0 = g_fs.pinned;
    int fixed = dm_fps_state ? (int)__atomic_load_n((uint32_t *)(dm_fps_state + 0x24), __ATOMIC_RELAXED) * kv : 0;   // the game writes it in vsyncs
    uint64_t probes0 = g_fs.probes, failed0 = g_fs.failed, late0 = g_fs.late, bursts0 = g_fs.bursts;
    // A screen whose rate is not a multiple of 60 (144, 165 Hz) shows the link's 1/60 s ticks on their nearest refreshes (nvn_mtl.m link_range), so a frame on time can show for one
    // refresh more than its hold: a cheap 50 ms frame shows 54.5 ms at 165 Hz, which counted as late kept the hold at 20 fps for good
    // (the link's 1/60 s ticks, or its 1/120 s ones at 40 fps and 120: in frame-step units fstep_hz() / hz, twice 60 / hz in ticks of 1/120 s at 60 and 30)
    int hz = front_screen_max_fps(), lhz = fps_high() || c == 40 ? 120 : 60; g_fs.shown_slack = hz > lhz && hz % lhz && mtl_link_active() ? (double)fstep_hz() / hz : 0;
    // A movie above 30 fps holds kmin while it plays (nvn_fstep.pin); its frames teach the GPU reference nothing about the game's scenes
    int fast = movie_fast(), mfps = fast ? dm_movie_fps() : 0;
    g_fg.noretry = !mtl_fstep_gpu_retry_on();
    // gslow: nvn_fstep_gpu_slowed's advice (nvn_fstep.h FSTEP_SLOW_*: a probe the GPU fits, one after a probe the CPU failed, the 32 s re-check), under the same gates as the CPU's
    int cslow = fstep_cpu_slowed(o->presents), graw = fast ? FSTEP_SLOW_NONE : nvn_fstep_gpu_slowed(&g_fg, gpu, &g_fs, kmin),
        gslow = dm_thermal_now() <= 1 && !dm_low_power_now() ? graw : FSTEP_SLOW_NONE;
    {
        uint64_t creq = atomic_load_explicit(&g_cadence_reset_req, memory_order_acquire);
        if (creq != g_cadence_reset_seen) {
            g_cadence_reset_seen = creq;
            double h0 = FSTEP_HOLD0 * nvn_fstep_pv(&g_fs);
            nvn_fstep_pforget(&g_fs, h0);
            g_fs.hold = h0;
            if (g_fs.since < h0) g_fs.since = h0;
            if (dm_thermal_now() <= 1 && !dm_low_power_now() && !fast) cslow = 1;
        }
    }
    if (fast != g_fs.pin) {
        static int nmv;
        if (nmv++ < 40) { if (fast) LOG("[nvn] frame step: a %d fps movie plays from present %llu: hold %d %s until it ends (no steps up, trials or probes; its pictures follow their times)", mfps, (unsigned long long)o->presents, kmin, fstep_unit());
                          else LOG("[nvn] frame step: the movie ended at present %llu: steps up and probes from hold %d again", (unsigned long long)o->presents, kmin); }
        g_fs.pin = fast;
    }
    // Present snapshots (nvn_mtl.m snap_take): the game runs up to a frame ahead of the screen, so a frame whose work runs long is absorbed instead of shown late, and its cost is
    // no evidence against the hold (Breath of the Wild in Zora's Domain stepped to 30 at a GPU time of 0.75 vsyncs: the frame's CPU time held its waits on its own GPU work).
    // Lateness is then what the screen shows: the on-screen interval of the frame 8 presents back against its hold (pres_expect_ms), late by a quarter or dropped
    // A game that is slower than its hold frame after frame (not a few long frames: 12 of the last 16 started late) is late too, though the screen misses only every few frames:
    // 18.9 ms frames at hold 1 missed one refresh in 7, never three in a row, and ran at a jittering 53 fps with a payback every few frames instead of a steady 30.
    // The intervals of the 8 presents after a hold change are the old hold's frames: on time (nvn_fstep_screen_verdict, upstream 606b8eda4)
    uint64_t pq = 0, pd = 0; mtl_present_progress(&pq, &pd); (void)pd;
    if (mtl_snap_on() && mtl_link_active() && !mtl_link_stalled() && pq > 9) {   // (frames the stall fallback drops say nothing about the game: judged by cost then)
        uint64_t pn = pq - 8; double a = mtl_presented_time(pn), b = mtl_presented_time(pn - 1); int k = g_fs.k ? g_fs.k : kmin;
        double iv = a < 0 ? -1 : a > 0 && b > 0 ? pres_shifted_ms(pn, a, b) : 0;   // less frame generation's one-tick shift
        g_fs.screen = nvn_fstep_screen_verdict(&g_fscr, pn, iv, pres_expect_ms(pn), shown > k + FSTEP_LATE * kv);
    }
    // A probe's grace lasts while its frames keep getting cheaper (nvn_fstep.h FSTEP_RAMP): macOS raises the GPU clock for the shorter deadline over seconds, not the iPhone's 30 frames
    // (Breath of the Wild on an M5 Pro: the probe's 33 frames took the clock 338 → 432 MHz and its GPU time 24.8 → 18.5 ms, then it failed at 22 ms frames; hold 1 needed about 560 MHz)
    g_fs.ramp = mtl_probe_ramp_on();
    g_fs.per_vsync = fstep_hz() / 60; g_fs.t120 = t120;
    g_fs.smax = dm_fps_step_max;   // the stub's largest step (Mario Kart World: 2): frames held longer than the game steps would play in slow motion (upstream 1e3fd031)
    g_fs.no_payback = fps_high();   // at 120 fps a game may step by its target, not by the step: a late frame is slow motion there, so three raise the hold whatever the average (while fps_hold allows it, fstep_kmax)
    g_fs.backoff = fstep_backoff(); g_fs.gpu = gpu;
    const int away = away_ms > 0 && fstep_resume(); g_fs.away = away;   // fps_resume: the frame across a stay in the background is on time and owes nothing
    const int heat_v = nvn_fstep_nothold(&g_fs, kmin, shown, cost, gpu, away_ms > 0);   // the heat ladder's "60 not holding", judged on the frame that just ended (before the step)
    int n = nvn_fstep_next(&g_fs, shown, cost, kmin, kmax, fixed, cslow || gslow);
    nvn_fstep_screen_note_hold(&g_fscr, g_fs.k, pq + 1);   // the present ticket the new hold takes effect at
    nvn_heat_frame_h(heat_v, shown / kv, nvn_fstep_fit60(&g_fs, fstep_hz() / 60), kmin, heat_hitch());   // the window's frame lengths in vsyncs, as before ticks
    // The last frames' CPU and GPU (vsyncs) and whether each was late, for the reason a step up gives (DM_FIELD_LOG): which side of the frame the late ones ran long on
    static double rc[3], rg[3]; static uint32_t lbits; static unsigned ri;
    lbits = lbits << 1 | (g_fs.late != late0); rc[ri % 3] = cpu; rg[ri % 3] = gpu; ri++;
    if (dm_fps_state) __atomic_store_n((uint32_t *)(dm_fps_state + 0x20), (uint32_t)n, __ATOMIC_RELAXED);
    atomic_store(&g_fs_k, g_fs.k);
    held[g_fs.k]++; if (fixed) fixed_sum += (uint64_t)n;   // the stubs count only the host's steps
    static int fixed_was, nfix;
    if (fixed != fixed_was && nfix < 40) { nfix++; if (fixed) LOG("[nvn] frame step: the game fixes its own step at %d vsyncs at present %llu", fixed / kv, (unsigned long long)o->presents); else LOG("[nvn] frame step: the game hands the step back to the host at present %llu", (unsigned long long)o->presents); }
    fixed_was = fixed;
    // The change lines: 40 in a run (DM_FIELD_LOG=0, as in X1.0), else 40 in each window of 1800 presents, whose game time line counts every change
    const int flog = field_log(); static int nwin; int *nl = flog ? &nwin : &nlog;
    const char *cutm = flog ? "; further changes in this window only counted in its game time line" : "; further changes only counted below";
    if (k0 && g_fs.k != k0 && *nl < 40) {
        char why[224], held[48] = ""; int w = snprintf(why, sizeof why, "probe");
        if (cslow) w += snprintf(why + w, sizeof why - w, ", CPU %d%% on performance cores", g_fs_pshare);
        double gr = nvn_fgpu_ratio(&g_fg);   // the failed probes' ratio: the scene's time at kmin is cur over it
        const char *gnote = gslow == FSTEP_SLOW_BACKOFF ? " (after a probe the CPU failed)" : gslow == FSTEP_SLOW_RETRY ? " (re-check: 32 s since the last step up)" : "";
        if (gslow && gr > 0) w += snprintf(why + w, sizeof why - w, ", GPU %.2f at hold %d, %.2f at hold %d by the failed probes%s", g_fg.cur, g_fg.k, g_fg.cur / gr, kmin, gnote);
        else if (gslow) w += snprintf(why + w, sizeof why - w, ", GPU %.2f× its time at hold %d%s", g_fg.cur / g_fg.ref, kmin, gnote);
        if (w >= (int)sizeof why) w = sizeof why - 1;   // snprintf returns the length it would have written
        if (nvn_fstep_same(&g_fs)) snprintf(why + w, sizeof why - w, ", cost %.2f× the cost that held hold %d", g_fs.ccur / g_fs.cref, kmin);
        if (g_fs.k > k0 && g_fs.cref > 0) snprintf(held, sizeof held, "; hold %d held at %.2f", kmin, g_fs.cref);   // what a probe compares the longer hold's cost with
        // DM_FIELD_LOG: a step up says how many of the last 30 frames were late and on which side the three that stepped it ran long (their CPU, the time between frame starts
        // without the pacing wait, against their GPU; the late line is the hold + FSTEP_LATE); a fit trial says what fitted
        char up[200] = "3 late frames", fit[96] = "trial";
        if (flog) {
            double mc = fmax(rc[0], fmax(rc[1], rc[2])), mg = fmax(rg[0], fmax(rg[1], rg[2])), line = k0 + FSTEP_LATE * kv;
            snprintf(up, sizeof up, "3 late frames in a row, %d of the last 30; their CPU at most %.2f, GPU at most %.2f: %s", __builtin_popcount(lbits & 0x3fffffffu), mc, mg,
                     mg <= line ? "the CPU side" : mc <= line ? "the GPU" : "the CPU and the GPU");
            snprintf(fit, sizeof fit, "fit trial: %d frames in a row costing at most %.2f of hold %d", FSTEP_RUN, FSTEP_FIT, g_fs.k);
        }
        LOG("[nvn] frame step: hold %d → %d %s at present %llu (%s; cost %.2f, GPU %.2f%s)%s", k0, g_fs.k, fstep_unit(), (unsigned long long)o->presents,
            fixed ? "the game's own step" : kmin0 > FSTEP_KMIN_MAX ? "the game's own step ended" : g_fs.pinned && !pinned0 ? "a fast movie" : kmin != kmin0 ? "the cap changed" : g_fs.k > k0 ? up : g_fs.probes != probes0 ? why : fit, cost, gpu, held, ++*nl == 40 ? cutm : "");
    }
    static int pann;   // the failed-probe line said the probes are held off (nvn_fstep_pheld), and no line has said they are allowed again
    if (probe0 == 1 && g_fs.probe != 1 && !fixed && *nl < 40) {   // whether the controller raised the clock for the shorter deadline, and what the probe measured at kmin
        char pm[224] = ""; int w = 0;
        if (g_fs.probe != 2 && g_fs.pk > 0) {
            w = snprintf(pm, sizeof pm, "; cost %.2f at hold %d", g_fs.pk, kmin);
            if (nvn_fstep_pheld(&g_fs, kmin)) {
                w += snprintf(pm + w, sizeof pm - w, ", %d in a row over %.2f: no probe for %.0f s while hold %d costs over %.2f", g_fs.pover, FSTEP_OVER * kmin, FSTEP_PHOLD_MAX / 60, g_fs.k, FSTEP_OVER * kmin * g_fs.pfrom / g_fs.pk);
                pann = 1;
            }
        }
        if (g_fg.pn >= FSTEP_GPU_PN && w < (int)sizeof pm)   // its GPU time at kmin after the first half of its grace, set against the longer hold before and after it (nvn_fgpu.ratio_at)
            snprintf(pm + w, sizeof pm - w, "; GPU %.2f at hold %d after its grace%s", g_fg.post, kmin, g_fs.probe != 2 && g_fg.post <= kmin ? " (fits the hold: the CPU side failed it, no ratio learned)" : "");
        LOG("[nvn] frame step: the probe %s at present %llu (CPU %d%% on performance cores%s)%s", g_fs.probe == 2 ? "held" : "failed", (unsigned long long)o->presents, g_fs_pshare, pm, ++*nl == 40 ? cutm : "");
    }
    else if (probe0 == 2 && !g_fs.probe && g_fs.failed != failed0 && *nl < 40)
        LOG("[nvn] frame step: the run at hold %d after the probe lasted under %.0f s, counted as a failed probe (CPU %d%% on performance cores)%s", kmin, FSTEP_HOLD_MAX / 60, g_fs_pshare,
            ++*nl == 40 ? cutm : "");
    static int nburst;   // fps_hold_backoff burst (nvn_fstep.h FSTEP_BURST_N): the first 8 said here, the rest counted on the DM_FIELD_LOG window line
    if (g_fs.bursts != bursts0 && nburst < 8 && *nl < 40) {
        nburst++;
        LOG("[nvn] frame step: a short burst on the CPU side at hold %d at present %llu (3 late frames, GPU at most %.2f, under the late line): paid back, no step up (fps_hold_backoff burst)%s",
            kmin, (unsigned long long)o->presents, g_fs.lgpu, ++*nl == 40 ? cutm : "");
    }
    if (away && *nl < 40)
        LOG("[nvn] frame step: a frame of %.1f s across %.1f s in the background at present %llu: on time and owing nothing, and the next %d frames' lateness is paid back without a step up (fps_resume)%s",
            shown / fstep_hz(), away_ms / 1e3, (unsigned long long)o->presents, FSTEP_GRACE, ++*nl == 40 ? cutm : "");
    // The end of the hold-off two failed probes over budget put on the probes (nvn_fstep.h FSTEP_OVER), once per hold-off the failed-probe line announced: the cost at the
    // longer hold fell, or the scene changed (a load, a cap change). Not when a probe ended it (its own line says what it measured: the probe held, or failed within the margin)
    // nor at hold kmin already; and the probe FSTEP_PHOLD_MAX after the step up is logged as a probe
    if (pann && (g_fs.probe == 2 || !nvn_fstep_pheld(&g_fs, kmin))) {
        double e = nvn_fstep_pest(&g_fs);
        if (g_fs.probe != 2 && g_fs.k > kmin && (g_fs.pk <= 0 || e > 0) && *nl < 40) {
            char why[64]; if (g_fs.pk > 0) snprintf(why, sizeof why, "about %.2f at hold %d", e, kmin); else snprintf(why, sizeof why, "the measurement forgotten");
            LOG("[nvn] frame step: probes back to hold %d allowed again at present %llu (cost %.2f at hold %d, %s)%s", kmin, (unsigned long long)o->presents,
                g_fs.cn ? g_fs.ccur : cost, g_fs.k, why, ++*nl == 40 ? cutm : "");
        }
        pann = 0;
    }
    // The counters on the game time lines run over the whole run; DM_FIELD_LOG adds this window's own (the change lines stop at 40 in a window)
    char wn[200] = ""; static uint64_t wl, wp, wu, wd, wpr, wf; static double wdr;
    if (flog && o->presents % 1800 == 0) {
        int w = snprintf(wn, sizeof wn, "; in this window %llu late, %llu vsyncs paid back, %.0f dropped, %llu up / %llu down (%llu probes, %llu failed trials)", (unsigned long long)(g_fs.late - wl),
                 (unsigned long long)(g_fs.paid - wp), (g_fs.dropped - wdr) / fstep_kv(), (unsigned long long)(g_fs.ups - wu), (unsigned long long)(g_fs.downs - wd), (unsigned long long)(g_fs.probes - wpr), (unsigned long long)(g_fs.failed - wf));
        static uint64_t wb; if (g_fs.backoff && w > 0 && (size_t)w < sizeof wn) snprintf(wn + w, sizeof wn - (size_t)w, ", %llu short bursts on the CPU side paid back without a step up", (unsigned long long)(g_fs.bursts - wb));
        wl = g_fs.late; wp = g_fs.paid; wdr = g_fs.dropped; wu = g_fs.ups; wd = g_fs.downs; wpr = g_fs.probes; wf = g_fs.failed; wb = g_fs.bursts; nwin = 0;
    }
    if (!dm_fps_state) {   // 120 fps: no game clock to read; the frames at each hold say how much of the time it held 120
        if (o->presents % 1800 == 0) { LOG("[nvn] 120 fps: held 1 / 2 ticks %llu / %llu frames, %llu late, %llu up / %llu down (%llu probes, %llu failed trials)%s", (unsigned long long)held[1], (unsigned long long)held[2], (unsigned long long)g_fs.late, (unsigned long long)g_fs.ups, (unsigned long long)g_fs.downs, (unsigned long long)g_fs.probes, (unsigned long long)g_fs.failed, wn); memset(held, 0, sizeof held); }
    } else if (o->presents % 1800 == 0) {   // game time against real time (1.000 = normal speed; lower when a device cannot hold 20 fps or after long stalls)
        uint64_t vs = __atomic_load_n((uint64_t *)(dm_fps_state + 0x30), __ATOMIC_RELAXED) + fixed_sum, t = now_ns();   // the units stepped: vsyncs, or ticks of 1/120 s
        const double ups = 60.0 * kv;
        // In ticks of 1/120 s with no odd hold in the window (60 and 30 fps), the line in vsyncs as before (scripts/devlog.py reads it): held 1 / 2 / 3 vsyncs are 2 / 4 / 6 ticks;
        // with a hold of 3 (40 fps) the ticks themselves. A paid-back frame counts once either way, and its step is q ticks more than its hold (nvn_fstep.h)
        if (t0 && t120 && (held[3] || held[5])) LOG("[nvn] frame step: game time %.2f s in %.2f s (%.3f of real time); held 2 / 3 / 4 / 6 ticks of 1/120 s %llu / %llu / %llu / %llu frames, %llu late, %llu frames paid back, %.0f ticks dropped, %llu up / %llu down (%llu probes, %llu failed trials)%s",
                    (vs - v0) / ups, (t - t0) / 1e9, (vs - v0) / ups / ((t - t0) / 1e9), (unsigned long long)held[2], (unsigned long long)held[3], (unsigned long long)held[4], (unsigned long long)held[6],
                    (unsigned long long)g_fs.late, (unsigned long long)g_fs.paid, g_fs.dropped, (unsigned long long)g_fs.ups, (unsigned long long)g_fs.downs, (unsigned long long)g_fs.probes, (unsigned long long)g_fs.failed, wn);
        else if (t0) LOG("[nvn] frame step: game time %.2f s in %.2f s (%.3f of real time); held 1 / 2 / 3 vsyncs %llu / %llu / %llu frames, %llu late, %llu vsyncs paid back, %.0f dropped, %llu up / %llu down (%llu probes, %llu failed trials)%s",
                    (vs - v0) / ups, (t - t0) / 1e9, (vs - v0) / ups / ((t - t0) / 1e9), (unsigned long long)held[kv], (unsigned long long)held[2 * kv], (unsigned long long)held[3 * kv],
                    (unsigned long long)g_fs.late, (unsigned long long)g_fs.paid, g_fs.dropped / kv, (unsigned long long)g_fs.ups, (unsigned long long)g_fs.downs, (unsigned long long)g_fs.probes, (unsigned long long)g_fs.failed, wn);
        t0 = t; v0 = vs; memset(held, 0, sizeof held);
    }
}
// The crop a present shows: the window's own (nvnWindowSetCrop), else the vi layer's (vi::SetLayerCrop, hle_vi.c); on the Switch both become the crop of the buffer queued to the layer.
// Link's Awakening crops only its layer: in handheld mode it draws 1280x720 into its 1920x1080 window textures and crops the layer to that. A layer crop that does not fit the
// texture is reported once and the whole texture shown, as before the layer crop was read here. lc receives the layer crop
void dm_vi_layer_crop(int c[4]);   // hle_vi.c: x, y, w, h the game last cropped its layer to (all 0 = none)
static const int *present_crop(const int win[4], int tw, int th, int lc[4]) {
    if (win[2] || win[3]) return win;   // the window's own crop (present_crop_rect checks it)
    dm_vi_layer_crop(lc);
    if (!lc[2] || !lc[3]) return win;   // no layer crop either: the whole texture
    if (lc[0] + lc[2] > tw || lc[1] + lc[3] > th) {
        static int once; if (!once++) LOG("[RED] vi layer crop %d,%d %dx%d does not fit the window texture %dx%d: the present shows the whole texture", lc[0], lc[1], lc[2], lc[3], tw, th);
        return win;
    }
    return lc;
}
static double slowdown_target_fps(void) {
    double tgt = drs_target_fps();
    double gfps = (double)nvn_game_fps();
    if (tgt <= 0.0) return gfps;
    if (!dm_fps_state && dm_fctl_top_fps() <= 0 && gfps > 0.0 && gfps < tgt) return gfps;
    return tgt;
}
static void slowdown_tick(const win_t *o, uint64_t frame) {
    static nvn_slowdown sd;
    static int init;
    static uint64_t t0, f0, pcpu0, cpu0, gbusy0;
    static nvn_pd pd0;
    static int pd_ok0;
    static mach_timebase_info_data_t tb;
    if (!init) { nvn_slowdown_init(&sd); mach_timebase_info(&tb); init = 1; }
    uint64_t t = now_ns();
    if (!t0) {
        t0 = t; f0 = frame; gbusy0 = mtl_gpu_busy_ns();
        pd_ok0 = nvn_pd_read(&pd0);
        task_power_info_v2_data_t pw; mach_msg_type_number_t n = TASK_POWER_INFO_V2_COUNT;
        if (task_info(mach_task_self(), TASK_POWER_INFO_V2, (task_info_t)&pw, &n) == KERN_SUCCESS) {
            cpu0 = (pw.cpu_energy.total_user + pw.cpu_energy.total_system) * tb.numer / tb.denom;
            pcpu0 = pw.task_ptime * tb.numer / tb.denom;
        }
        g_sd_late_pres = 0; g_sd_max_gap_ms = 0.0; g_sd_kick_inhibit = 0;
        return;
    }
    if (t - t0 < 1000000000ull) return;
    double dt = (double)(t - t0) / 1e9;
    uint64_t df = frame >= f0 ? frame - f0 : 0;
    uint64_t gbusy = mtl_gpu_busy_ns();
    double gpu_ns_d = gbusy >= gbusy0 ? (double)(gbusy - gbusy0) : 0.0;
    nvn_pd pd; int pd_ok = nvn_pd_read(&pd);
    double pclk = 0.0;
    if (pd_ok && pd_ok0) {
        uint64_t pc = nvn_pd_d(pd0.pcycles, pd.pcycles), pn = nvn_pd_d(pd0.pcpu_ns, pd.pcpu_ns);
        if (pn > 1000000ull) pclk = (double)pc / (double)pn;
    }
    uint64_t cpu = cpu0, pcpu = pcpu0;
    task_power_info_v2_data_t pw; mach_msg_type_number_t n = TASK_POWER_INFO_V2_COUNT;
    if (task_info(mach_task_self(), TASK_POWER_INFO_V2, (task_info_t)&pw, &n) == KERN_SUCCESS) {
        cpu = (pw.cpu_energy.total_user + pw.cpu_energy.total_system) * tb.numer / tb.denom;
        pcpu = pw.task_ptime * tb.numer / tb.denom;
    }
    double cpu_d = cpu >= cpu0 ? (double)(cpu - cpu0) : 0.0;
    double pcpu_d = pcpu >= pcpu0 ? (double)(pcpu - pcpu0) : 0.0;
    double r1 = 0.0; (void)mtl_gpu_probe_last(&r1);
    uint32_t late_p = g_sd_late_pres; double max_gap = g_sd_max_gap_ms; int kick_inh = g_sd_kick_inhibit;
    g_sd_late_pres = 0; g_sd_max_gap_ms = 0.0; g_sd_kick_inhibit = 0;
    t0 = t; f0 = frame; gbusy0 = gbusy; pd0 = pd; pd_ok0 = pd_ok; cpu0 = cpu; pcpu0 = pcpu;

    double tgt = slowdown_target_fps();
    int th = dm_thermal_now();
    int hs = heat_state();
    int fctl_itv = dm_fctl_interval_now();
    int pace_itv = fctl_itv > 0 ? fctl_itv : (o ? present_itv(o) : 1);
    int cad_hz = atomic_load_explicit(&g_cad_display_hz, memory_order_relaxed);
    int lhz = cad_hz > 0 ? cad_hz : mtl_link_rate();
    double sc = nvn_render_scale_now(NULL);
    double nf = df > 0 ? (double)df : 1.0;

    nvn_slowdown_in in = {
        .now_s = (double)(t - g_t0_ns) / 1e9,
        .frame = frame,
        .fps = dt > 0.0 ? (double)df / dt : 0.0,
        .target_fps = tgt,
        .pcpu_ms_pf = (pcpu_d / 1e6) / nf,
        .pcpu_share_pct = cpu_d > 0.0 ? 100.0 * pcpu_d / cpu_d : 0.0,
        .pclk_ghz = pclk,
        .gpu_ms_pf = (gpu_ns_d / 1e6) / nf,
        .gpu_busy_pct = dt > 0.0 ? 100.0 * (gpu_ns_d / 1e9) / dt : 0.0,
        .gpu_probe_ratio = r1,
        .scale = sc,
        .max_gap_ms = max_gap,
        .late_presents = late_p,
        .thermal = th,
        .link_hz = lhz,
        .pace_itv = pace_itv,
        .inhibited = (dt > 2.0 || th > 1 || hs >= 3 || dm_low_power_now() || dm_movie_playing() ||
                      dm_fctl_hold30() || front_ui() != 0u || kick_inh ||
                      (dm_gov_shield_flags() & NX_GOV_SHIELD_COMPILE_STORM) != 0u ||
                      dm_gov_phase_now() == NX_GOV_PHASE_LOADING_0FPS ||
                      atomic_load_explicit(&g_kick_ms, memory_order_relaxed) > 0 ||
                      (clock_kick_ms_cfg() > 0 && r1 >= 2.3 && dt > 0.0 && (100.0 * (gpu_ns_d / 1e9) / dt) >= 45.0)),
    };
    nvn_slowdown_ev ev;
    int kind = nvn_slowdown_step(&sd, &in, &ev);
    atomic_store_explicit(&g_slowdown_eval_active, nvn_slowdown_active(&sd), memory_order_relaxed);
    if (kind == NVN_SD_EV_START) {
        if (ev.arm == NVN_SD_ARM_CADENCE_RESET) {
            dm_fctl_cadence_reset();
            mtl_pace_cadence_reset();
            atomic_store_explicit(&g_self_paced_30, 0, memory_order_relaxed);
            atomic_fetch_add_explicit(&g_cadence_reset_req, 1, memory_order_acq_rel);
        } else if (ev.arm == NVN_SD_ARM_WG_REARM) {
            dm_frame_wg_request_rearm();
        } else if (ev.arm == NVN_SD_ARM_RT_REAPPLY) {
            nvn_rt_request_reapply();
        }
        LOG("[nvn] slowdown episode #%u start at frame %llu: %.1f/%.0f fps (late %u, max_gap %.1f ms); P-CPU %.2f ms/f (%.0f%% share, %.2f GHz); GPU %.2f ms/f (%.0f%% busy, probe %.2fx); th %d, scale %.2f, link %d Hz, itv %d -> arm %d (%s)",
            ev.episode_id, (unsigned long long)frame, in.fps, in.target_fps, in.late_presents, in.max_gap_ms,
            in.pcpu_ms_pf, in.pcpu_share_pct, in.pclk_ghz, in.gpu_ms_pf, in.gpu_busy_pct, in.gpu_probe_ratio,
            in.thermal, in.scale, in.link_hz, in.pace_itv, ev.arm, nvn_slowdown_arm_name(ev.arm));
    } else if (kind == NVN_SD_EV_TICK) {
        LOG("[nvn] slowdown episode #%u t+%ds arm %d (%s) at frame %llu: %.1f/%.0f fps (late %u, max_gap %.1f ms); P-CPU %.2f ms/f (%.0f%%, %.2f GHz); GPU %.2f ms/f (%.0f%%, probe %.2fx); th %d, scale %.2f, link %d Hz, itv %d",
            ev.episode_id, ev.eval_step, ev.arm, nvn_slowdown_arm_name(ev.arm), (unsigned long long)frame,
            in.fps, in.target_fps, in.late_presents, in.max_gap_ms, in.pcpu_ms_pf, in.pcpu_share_pct, in.pclk_ghz,
            in.gpu_ms_pf, in.gpu_busy_pct, in.gpu_probe_ratio, in.thermal, in.scale, in.link_hz, in.pace_itv);
    } else if (kind == NVN_SD_EV_VERDICT) {
        LOG("[nvn] slowdown episode #%u arm %d (%s) verdict %s at frame %llu: %.1f -> %.1f/%.0f fps (final-3s late %u, max_gap %.1f ms); P-CPU %.2f ms/f, GPU %.2f ms/f (probe %.2fx); scoreboard arm0 %u/%u arm1 %u/%u arm2 %u/%u arm3 %u/%u",
            ev.episode_id, ev.arm, nvn_slowdown_arm_name(ev.arm), nvn_slowdown_verdict_name(ev.verdict), (unsigned long long)frame,
            ev.entry_fps, ev.post_fps, in.target_fps, ev.post_late, ev.post_max_gap_ms, ev.post_pcpu_ms, ev.post_gpu_ms, ev.post_probe,
            sd.arm_recovered[0], sd.arm_trials[0], sd.arm_recovered[1], sd.arm_trials[1],
            sd.arm_recovered[2], sd.arm_trials[2], sd.arm_recovered[3], sd.arm_trials[3]);
    } else if (kind == NVN_SD_EV_ABORT) {
        LOG("[nvn] slowdown episode #%u arm %d (%s) aborted (exogenous) at frame %llu (th %d, ui %#x)",
            ev.episode_id, ev.arm, nvn_slowdown_arm_name(ev.arm), (unsigned long long)frame, in.thermal, front_ui());
    }
}
NVN(nvnQueuePresentTexture, void, NVNqueue *q, NVNwindow *w, int idx) {
    (void)q; win_t *o = (win_t *)w; o->presents++;
    dm_thread_promote_display_qos();
    if (atomic_load_explicit(&g_wa_log, memory_order_relaxed) > 0) { int a = window_active(o); atomic_fetch_add_explicit(&g_wa_at[a < 1 ? 1 : a > 4 ? 4 : a], 1, memory_order_relaxed); }   // DM_NVN_WIN_ACTIVE_LOG
    dm_ue_cvar_tick();
    gov_pretick_maybe(o->presents);
    nvn_heat_tick(o->presents);   // the heat ladder's own call site, for every game (nvn_heat.h)
    if (fps_high()) high_cap_tick();
    if (dm_fps_state) __atomic_store_n((uint32_t *)(dm_fps_state + 4), (uint32_t)movie_30(), __ATOMIC_RELAXED);   // the stubs' copy of the 30 fps movie state (hle.h)
    dm_state_env_tick(o->presents);   // a preset's switch the stubs read (a game switch: loader.c ENV rows of a state or switch page, state_env_apply) applies while the game runs
    int c = fps_step_cap();
    dr_tick();
    gov_early_pre_ramp_tick(o->presents);
    drs_gpu_tick(o->presents);   // GPU headroom under the game's dynamic resolution (DM_DRS_GPU_TARGET)
    if (dm_fps_state) { static int was; int th = 0; if (c != was) {
        const char *why = c == 30 && was > 30 ? (movie_30() ? " (movie playing)" : (th = thermal_capped()) & CAP_HEAT ? " (thermal state serious)" : th ? " (Low Power Mode)" : nvn_fstep_target(dm_fps_state) > 30 ? " (40 fps not shown here: the line above)" : "")
                        : c == 40 ? (nvn_fstep_target(dm_fps_state) <= 40 ? " (DM_FPS_TARGET 40: 3 ticks of 1/120 s a frame)" : atomic_load(&g_heat_40) ? " (heat ladder: 40 fps)" : " (DM_FPS_40)") : "";
        LOG("[nvn] frame step cap %d → %d fps at present %llu%s", was, c, (unsigned long long)o->presents, why); was = c; } }
    if (c) fstep_tick(o, c);
    nvn_engine_hold_tick(o->presents);   // before the limiter is written: it and the present cap flip together
    dm_fps_lock_tick();   // after the frame step: at 120 fps the target follows the hold just decided
    static uint64_t prev_in, prev_out, prev_pass, prev_draw;
    present_cfg(o);
    {
        // Test switch DM_TEST_PRESENT_LAG=every N presents,milliseconds[,presents in a row][;…]: sleep that long before the Nth, 2Nth… present (and the ones after it in the run), imitating an occasional slow frame on a phone (Mario 1.2.1 then sets present interval 2; checks that the display link holds frames by interval),
        // or with a run of 3 a hitch that steps the frame step up ("1,10;1200,30,3": 10 ms more on every frame, and 30 more on three in a row every 1,200). Not set in the product
        static int lag_k = -1, lag_n[4], lag_ms[4], lag_run[4];
        if (lag_k < 0) {
            const char *e = getenv("DM_TEST_PRESENT_LAG"); lag_k = 0;
            while (e && *e && lag_k < 4) {
                int n = 0, ms = 0, r = 1, c = sscanf(e, "%d,%d,%d", &n, &ms, &r);
                if (c < 2 || n <= 0) break;
                lag_n[lag_k] = n; lag_ms[lag_k] = ms; lag_run[lag_k] = c == 3 && r > 1 ? r : 1;
                LOG("DM_TEST_PRESENT_LAG: every %d presents, sleep an extra %d ms (%d presents in a row)", n, ms, lag_run[lag_k]); lag_k++;
                if ((e = strchr(e, ';'))) e++;
            }
        }
        int lag = 0; for (int i = 0; i < lag_k; i++) if (o->presents % (uint64_t)lag_n[i] < (uint64_t)lag_run[i]) lag += lag_ms[i];
        if (lag) usleep((useconds_t)lag * 1000);
    }
    { const int k = atomic_exchange_explicit(&g_kick_ms, 0, memory_order_relaxed);   // DM_CLOCK_KICK: hold the game here, the GPU drains to idle, then let it try 60 at once
      if (k > 0) { mtl_gpu_keep_hold(GK_HOLD_KICK, 1); usleep((useconds_t)k * 1000); mtl_gpu_keep_hold(GK_HOLD_KICK, 0); dm_fctl_rescue(); } }   // the Mac's GPU clock keeper stands down for the hold (nvn_gpu_keep.inc)
    gfx_enter();
    uint64_t t0 = now_ns(), away = away_ns(); static uint64_t prev_away; double bg_ms = (away - prev_away) / 1e6; prev_away = away;   // of the time since the last present, how much the app was away
    if (idx >= 0 && idx < o->ntex && idx < 4) {   // enqueue only, return immediately
        const tex_t *t = CTX(o->tex[idx]); int lc[4]; const int *crop = present_crop(o->crop, (int)t->d.width, (int)t->d.height, lc);
        uint64_t new_tk = nvn_queue_present((queue_t *)q,t,present_period(o) / 1e9,crop,(uint8_t)present_itv(o)), drop[4] = {0}; int nd = 0, next = acq_next_on() && new_tk;
        if (next) nvn_queue_present_ref(new_tk);   // a reference for the image presented before this one: this present is its next (DM_NVN_ACQ_NEXT)
        pthread_mutex_lock(&g_win_tk_mu);
        int prev = o->last_pres - 1;
        if (next && prev >= 0 && prev < 4 && prev != idx && o->ticket[prev]) { drop[nd++] = o->next_ticket[prev]; o->next_ticket[prev] = new_tk; next = 0; }
        // A deferred acquire whose image had no present after its last one (acq_defer_t.want_next; its ticket was taken over, so the rule above cannot see it): this present of
        // another image is that present, while the acquire's waits have not finished
        acq_defer_t *pa = o->pending_acq;
        if (pa && new_tk && acq_next_on()) {
            pthread_mutex_lock(&g_acq_mu); int give = pa->want_next && pa->idx != idx; pthread_mutex_unlock(&g_acq_mu);
            if (give) {
                nvn_queue_present_ref(new_tk);
                pthread_mutex_lock(&g_acq_mu);
                if (pa->want_next && pa->idx != idx) { pa->nx = new_tk; pa->want_next = 0; } else drop[nd++] = new_tk;   // its waits finished meanwhile: the reference goes
                pthread_mutex_unlock(&g_acq_mu);
            }
        }
        drop[nd++] = o->ticket[idx]; drop[nd++] = o->next_ticket[idx];   // the image's own last present and the one after it are history now
        o->ticket[idx] = new_tk; o->next_ticket[idx] = 0; o->last_pres = idx + 1;
        pthread_mutex_unlock(&g_win_tk_mu);
        if (next) nvn_queue_present_release(new_tk);   // no image before it took the reference
        for (int i = 0; i < nd; i++) nvn_queue_present_release(drop[i]);
    }
    gfx_leave();
    // Diagnostic DM_NVN_PRESENT_FINISH=1 (off by default): a present returns once the GPU has run the frame, so the game never runs ahead of the GPU
    { static int fin = -1; if (fin < 0) { const char *e = getenv("DM_NVN_PRESENT_FINISH"); fin = e && atoi(e); if (fin) LOG("DM_NVN_PRESENT_FINISH: every frame waited for at present (diagnostic)"); }
      if (fin) nvn_queue_finish((queue_t *)q); }
    atomic_fetch_add(&g_nvn_ns, now_ns() - t0);
    uint64_t f = g_frame, ps, dr; mtl_stats(&ps, &dr);
    const unsigned fui = front_ui();   // what the front end has over the game at this present (diagnostics: the long-frame tag and the windows' counts)
    if (nvn_real[0] || nvn_real[1]) {   // DM_NVN_PROF: record phase = time of all implemented functions except submit; submit phase = QueueSubmitCommands
        static unsigned isub = ~0u; static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb);
        if (isub == ~0u) for (isub = 0; isub < NVN_NFUNC && strcmp(nvn_names[isub], "nvnQueueSubmitCommands"); isub++) {}
        uint64_t rec = 0, sub = 0;
        static uint64_t acc[NVN_NFUNC];
        for (unsigned i = 0; i < NVN_NFUNC; i++) { uint64_t t = atomic_exchange(&nvn_prof_ticks[i], 0); acc[i] += t; if (i == isub) sub = t; else rec += t; }
        if ((g_frame + 1) % TWIN == 0) {   // every 300 frames list the 5 most time-consuming functions
            char line[1024]; size_t o = 0;
            for (int k = 0; k < 5; k++) { unsigned best = 0; for (unsigned i = 1; i < NVN_NFUNC; i++) if (acc[i] > acc[best]) best = i;
                if (!acc[best]) break; o += snprintf(line + o, sizeof line - o, " %s %.2f ms;", nvn_names[best] + 3, acc[best] * tb.numer / tb.denom / 1e6); acc[best] = 0; }
            LOG("[nvn] translation layer top 5 by time (sum over the last 300 frames):%s", line); memset(acc, 0, sizeof acc);
        }
        trow(g_frame, "@rec_ms", rec * tb.numer / tb.denom / 1e6); trow(g_frame, "@submit_ms", sub * tb.numer / tb.denom / 1e6);
        tpush(4, rec * tb.numer / tb.denom / 1e6); tpush(5, sub * tb.numer / tb.denom / 1e6);
    }
    if (prev_in) {
        double fr = (t0 - prev_in) / 1e6, wk = (t0 - prev_out) / 1e6, nv = atomic_exchange(&g_nvn_ns, 0) / 1e6;
        tpush(0, fr); tpush(1, wk); tpush(2, nv);
        trow(f, "@frame_ms", fr); trow(f, "@work_ms", wk); trow(f, "@nvn_ms", nv); trow(f, "@sync_ms", atomic_exchange(&g_sync_ns, 0) / 1e6); trow(f, "@itv", (double)present_itv(o));
        // Slow-frame attribution (taken only when DM_NVN_TSV is on): this frame's present-thread CPU time (−1 if the thread changed), CPU of all threads in the process, acquire wait accumulated per frame, present call time (same base as the GPU / on-screen present times: ms since process start)
        trow(f, "@wait_ms", g_acq_wait_ns / 1e6); trow(f, "@pq_wait_ms", g_pq_wait_ns / 1e6);
        if (frame_rec()) {
            static pthread_t pth; static uint64_t pcpu, pproc;
            uint64_t c = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID); pthread_t th = pthread_self();
            trow(f, "@cpu_ms", pcpu && pthread_equal(th, pth) ? (c - pcpu) / 1e6 : -1); pth = th; pcpu = c;
            struct rusage ru; getrusage(RUSAGE_SELF, &ru);
            uint64_t pc = (uint64_t)(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) * 1000000000ull + (uint64_t)(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) * 1000ull;
            if (pproc) trow(f, "@proc_cpu_ms", (pc - pproc) / 1e6); pproc = pc;
            trow(f, "@call_ms", (t0 - g_t0_ns) / 1e6);
        }
        trow(f, "@passes", (double)(ps - prev_pass)); trow(f, "@draws", (double)(dr - prev_draw));
        static uint64_t pl, pst, pf, pudc; uint64_t l, st, fu; mtl_bw(&l, &st, &fu);
        trow(f, "@rt_load_mb", (l - pl) / 1048576.0); trow(f, "@rt_store_mb", (st - pst) / 1048576.0); trow(f, "@pass_full_rw", (double)(fu - pf));
        uint64_t udc = mtl_udc_saved_bytes(); trow(f, "@unwritten_dc_mb", (udc - pudc) / 1048576.0);
        pl = l; pst = st; pf = fu; pudc = udc;
        static uint64_t pae, par, pap; uint64_t ae_, ar_, ap_; mtl_args_stats(&ae_, &ar_, &ap_);
        uint64_t f_args_enc = ae_ >= pae ? ae_ - pae : 0;
        trow(f, "@args_enc", (double)f_args_enc); trow(f, "@args_reuse", (double)(ar_ - par)); trow(f, "@args_patch", (double)(ap_ - pap)); pae = ae_; par = ar_; pap = ap_;
        static uint64_t pax; uint64_t ax_ = mtl_args_xpass_stat(); trow(f, "@args_xpass", (double)(ax_ - pax)); pax = ax_;   // of reuse and patch, those across passes or programs
        static uint64_t puc, pus; uint64_t uc_, us_; mtl_use_stats(&uc_, &us_);
        trow(f, "@use_call", (double)(uc_ - puc)); trow(f, "@use_skip", (double)(us_ - pus)); puc = uc_; pus = us_;
        static uint64_t pfa, pre_; uint64_t fa_, pr_, up_, re_; nvn_dirty_stats(&fa_, &pr_); mtl_pkg_stats(&up_, &re_);
        trow(f, "@faults", (double)(fa_ - pfa)); trow(f, "@reuploads", (double)(re_ - pre_)); pfa = fa_; pre_ = re_;
        static uint64_t pmc, pmp, pmn; uint64_t mc_, mpg_, mn_; nvn_dirty_mp_stats(&mc_, &mpg_, &mn_);
        trow(f, "@mprotect_calls", (double)(mc_ - pmc)); trow(f, "@mprotect_pages", (double)(mpg_ - pmp)); trow(f, "@mprotect_ms", (mn_ - pmn) / 1e6); pmc = mc_; pmp = mpg_; pmn = mn_;
        double up_ms = mtl_upload_ns_take() / 1e6; trow(f, "@upload_ms", up_ms);
        trow(f, "@upload_gpu_ms", mtl_upload_gpu_ns_take() / 1e6);
        // Accounting: number of synchronous creations on the submit thread this frame + a timestamp on the same clock as UIMSG (offline, frames are split into front end / loading / in-run by the loading screen intervals)
        static uint64_t plib, ppso; uint64_t lib_, pso_; mtl_create_stats(&lib_, &pso_);
        trow(f, "@lib_new", (double)(lib_ - plib)); trow(f, "@pso_new", (double)(pso_ - ppso));
        {
            static float ema_ps, ema_dr, ema_ae;
            static uint32_t ema_warm;
            uint32_t fp = (ps >= prev_pass) ? (uint32_t)(ps - prev_pass) : 0u;
            uint32_t fd = (dr >= prev_draw) ? (uint32_t)(dr - prev_draw) : 0u;
            uint32_t fa = (uint32_t)f_args_enc;
            uint32_t fn_pso = (pso_ >= ppso) ? (uint32_t)(pso_ - ppso) : 0u;
            int shift_trig = 0;
            if (ema_warm >= 8u) {
                int ps_jump = (fp >= 10u && (float)fp >= ema_ps * 1.60f + 4.0f);
                int dr_jump = (fd >= 250u && (float)fd >= ema_dr * 1.75f + 120.0f);
                int ae_jump = (fa >= 200u && (float)fa >= ema_ae * 1.85f + 100.0f);
                int pso_burst = (fn_pso >= 2u);
                if (ps_jump || dr_jump || ae_jump || pso_burst) shift_trig = 1;
            }
            if (ema_warm == 0u) {
                ema_ps = (float)fp; ema_dr = (float)fd; ema_ae = (float)fa;
            } else {
                ema_ps = 0.875f * ema_ps + 0.125f * (float)fp;
                ema_dr = 0.875f * ema_dr + 0.125f * (float)fd;
                ema_ae = 0.875f * ema_ae + 0.125f * (float)fa;
            }
            if (ema_warm < 16u) ema_warm++;
            dm_gov_note_scene_topology(fp, fd, fa, shift_trig);
        }
        {   // long-frame log: this frame's items are first recorded into the ring; whether to print is decided 8 frames later, once the GPU time has arrived (see below)
            static uint64_t plns, ppns, pup, prup, pub, phy; uint64_t lns, pns, up, rup, ub, hy, hm_, hn_; mtl_create_ns(&lns, &pns); mtl_pkg_stats(&up, &rup); ub = mtl_upload_bytes(); mtl_hybrid_stats(&hy, &hm_, &hn_);
            lf_rec *r = &g_lf[f % LFN]; r->f = f; r->fr = fr; r->nv = nv; r->t_s = (now_ns() - g_t0_ns) / 1e9; r->pso = (unsigned)(pso_ - ppso); r->lib = (unsigned)(lib_ - plib);
            r->make_ms = ((lns - plns) + (pns - ppns)) / 1e6; r->up = (unsigned)(up - pup); r->rup = (unsigned)(rup - prup); r->up_mb = (ub - pub) / 1048576.0; r->up_ms = up_ms;
            r->hy = (unsigned)(hy - phy); plns = lns; ppns = pns; pup = up; prup = rup; pub = ub; phy = hy; r->bg_ms = bg_ms;
            if (longframe_on()) { static uint64_t ppin, pflt; uint64_t a, b; nq_task_events(&a, &b); r->fpin = ppin && a >= ppin ? a - ppin : 0; r->fflt = pflt && b >= pflt ? b - pflt : 0; ppin = a; pflt = b; }
            else { r->fpin = 0; r->fflt = 0; }
            for (int k = 0; k < 2; k++) { r->pin[k] = atomic_exchange(&g_lfs_pin[k], 0); r->flt[k] = atomic_exchange(&g_lfs_flt[k], 0); }
            for (int k = 0; k < 2; k++) { r->sw[k] = atomic_exchange(&g_lfs_wall[k], 0) / 1e6; r->sc[k] = atomic_exchange(&g_lfs_cpu[k], 0) / 1e6; r->ss[k] = atomic_exchange(&g_lfs_sys[k], 0) / 1e6; }
            mtl_pf_take(r->pf); mtl_sop_text(r->sop, sizeof r->sop);   // DM_NVN_PF_PARTS: the replay's page-ins by part and its slow commands (nvn_lft.h)
            mtl_lft_take(&r->lft);   // where the replay's time went: textures made, CPU deswizzle, mip drop, residency, lock waits (nvn_lft.h)
            r->ui = fui; front_ui_count(g_ui_tw, fui);   // the frame is counted in the timing window it is pushed to (tpush above)
            // The hold this frame was made under is the previous present's: the acquire before this frame waited out that present's period (g_prev_hold is updated at the end of each present)
            r->hold = g_prev_hold ? g_prev_hold : 1;
        }
        plib = lib_; ppso = pso_;
        trow(f, "@t_s", (now_ns() - g_t0_ns) / 1e9);
        trow(f, "@drawable_ms", mtl_drawable_ns_take() / 1e6);
        trow(f, "@sub_wall_ms", atomic_exchange(&g_sub_wall_ns, 0) / 1e6); trow(f, "@sub_cpu_ms", atomic_exchange(&g_sub_cpu_ns, 0) / 1e6); trow(f, "@sub_instr", (double)atomic_exchange(&g_sub_instr, 0));
    } else { atomic_store(&g_nvn_ns, 0); for (int k = 0; k < 2; k++) { atomic_store(&g_lfs_wall[k], 0); atomic_store(&g_lfs_cpu[k], 0); atomic_store(&g_lfs_sys[k], 0); atomic_store(&g_lfs_pin[k], 0); atomic_store(&g_lfs_flt[k], 0); } }
    g_acq_wait_ns = g_pq_wait_ns = 0;
    if (f >= 8) { double g = mtl_gpu_ms(f - 8); if (g >= 0) { tpush(3, g); trow(f - 8, "@gpu_ms", g); g_hr[g_hn++ % HRN] = g; }   // GPU time is taken 8 frames late (already completed)
        uint64_t g0 = 0, g1 = 0; int gsp = mtl_gpu_span(f - 8, &g0, &g1); tick_gpu(g, gsp, g0, g1);   // the power tick's GPU time
        { lf_rec *r = &g_lf[(f - 8) % LFN]; if (g >= 0 && r->f == f - 8) mtl_ab_gpu(f - 8, g, r->fr); }   // DM_AB phases
        { lf_rec *r = &g_lf[(f - 8) % LFN];   // long-frame log (on by default, DM_LONGFRAME=0 turns it off): a line is printed only when the whole frame > 20 ms or GPU > 16.7 ms, it is clearly above recent conditions, and longer than its hold asked for
          int on = longframe_on();
          // "Long" is relative to recent conditions: when running steadily at 30 fps (menus / windowless host) or under sustained overload, every frame is > 20 ms; those are not long frames and must not flood the log - a frame has to be 40% above the sliding mean of the last 16 frames to count.
          // The mean lags a step of the hold by 8-9 frames, so a frame of two or three vsyncs that the frame step (or the game's own interval) asked for is judged against its hold as well (nvn_fstep.h nvn_lf_long)
          static nvn_lfmean lm = {16.7, 8};
          double held = r->hold > fstep_kv() ? r->hold * 1000.0 / fstep_hz() : 0;   // longer than one vsync (2 ticks of 1/120 s at 60 in ticks: no hold, as one vsync was)
          int lng = r->f == f - 8 && nvn_lf_long(&lm, r->fr, g, held);
          if (on && lng && f - 8 > 0) { char b[3584]; int n;
              n = snprintf(b, sizeof b, "frame %llu (%.2f s) whole frame %.1f ms, submit+present %.1f ms, GPU %.1f ms; new pipelines %u + shader libraries %u, %.1f ms in all; texture uploads %u first + %u re-uploads, %.1f MB / %.1f ms; draws with a hybrid pipeline %u",
                           (unsigned long long)r->f, r->t_s, r->fr, r->nv, g, r->pso, r->lib, r->make_ms, r->up, r->rup, r->up_mb, r->up_ms, r->hy);
              // Where the replay's time went besides (nvn_lft.h): textures made, the CPU's deswizzle, mip-dropped textures made whole, residency adds and commits, lock and encode-thread waits
              if (n > 0 && (size_t)n < sizeof b && r->sw[0] + r->sw[1] >= 1.0)   // the submit scopes: the replay's against its CPU (a wait shows as wall over CPU), and the game thread's
                  n += snprintf(b + n, sizeof b - (size_t)n, "; submit scopes: replay %.1f ms (CPU %.1f, kernel %.1f), game thread %.1f ms (CPU %.1f, kernel %.1f)", r->sw[0], r->sc[0], r->ss[0], r->sw[1], r->sc[1], r->ss[1]);
              if (n > 0 && (size_t)n < sizeof b && (r->fpin || r->fflt))   // the process's page-ins and faults: during the replay's scopes, the game thread's, and the whole frame
                  n += snprintf(b + n, sizeof b - (size_t)n, "; page-ins during the replay's scopes %llu (faults %llu), the game thread's %llu (%llu), the frame's %llu (%llu)",
                                (unsigned long long)r->pin[0], (unsigned long long)r->flt[0], (unsigned long long)r->pin[1], (unsigned long long)r->flt[1], (unsigned long long)r->fpin, (unsigned long long)r->fflt);
              if (n > 0 && (size_t)n < sizeof b) n += nvn_pf_text(b + n, sizeof b - (size_t)n, r->pf);
              if (n > 0 && (size_t)n < sizeof b && r->sop[0]) n += snprintf(b + n, sizeof b - (size_t)n, "%s", r->sop);
              if (n > 0 && (size_t)n < sizeof b) n += nvn_lft_text(b + n, sizeof b - (size_t)n, &r->lft);
              // A frame made under a longer hold says so, with the length it asked for (scripts/devlog.py reads it): such a frame ran past its hold, not past one vsync. While the
              // frame step runs every line says its hold, 1 too, so devlog reads a line of this host as it is and never guesses holds from runs of long frames, which would hide
              // a frame of hold 1 that took two or three vsyncs on the game's side
              if ((held > 0 || fstep_on()) && n > 0 && (size_t)n < sizeof b) n += snprintf(b + n, sizeof b - (size_t)n, "; hold %u × %.1f ms", r->hold, 1000.0 / fstep_hz());
              // A frame across a stay in the background (the app suspended, dm_gfx_suspend) says how much of it was away: time the game never ran, which scripts/devlog.py does not count as a long frame
              if (field_log() && r->bg_ms >= 1 && n > 0 && (size_t)n < sizeof b) n += snprintf(b + n, sizeof b - (size_t)n, "; %.0f ms of it in the background", r->bg_ms);
              // Made with the front end's menu over the game or out of focus, when it was made or by the time it is judged (front_ui): the line says so last, and devlog keeps it apart
              if (n > 0 && (size_t)n < sizeof b) snprintf(b + n, sizeof b - (size_t)n, "%s", front_ui_tag(r->ui | fui));
              // Visibility: during the time a long frame "comes out late", what stays on screen is the previous frame; if the previous frame was a loading screen (or this frame itself is one), all the player sees is the loading screen staying a bit longer, with no motion interrupted
              dm_longframe_note(b); } }
        if (frame_rec() && gsp) { trow(f - 8, "@gpu_beg_ms", (g0 - g_t0_ns) / 1e6); trow(f - 8, "@gpu_end_ms", (g1 - g_t0_ns) / 1e6); } }
    {
        static uint64_t prev_present_ns;
        uint64_t pnow = now_ns();
        atomic_store_explicit(&g_gov_hb_line_.last_present_ns, pnow, memory_order_relaxed);
        uint32_t paused_now = atomic_load_explicit(&g_gov_hb_line_.ui_paused, memory_order_acquire);
        uint32_t resumed = atomic_exchange_explicit(&g_gov_hb_line_.resume_reset, paused_now ? 1u : 0u, memory_order_acq_rel);
        if (bg_ms <= 0.0 && !paused_now && !resumed && prev_present_ns && pnow > prev_present_ns) {
            uint64_t gap_100us = (pnow - prev_present_ns) / 100000ull;
            if (gap_100us > 60000ull) gap_100us = 60000ull;
            dm_gov_note_present_gap_100us((uint32_t)gap_100us);
            double gap_ms = (double)(pnow - prev_present_ns) / 1e6;
            if (gap_ms > g_sd_max_gap_ms) g_sd_max_gap_ms = gap_ms;
            double sd_tgt = slowdown_target_fps();
            if (sd_tgt >= 20.0 && gap_ms > 1.35 * (1000.0 / sd_tgt)) g_sd_late_pres++;
        }
        prev_present_ns = pnow;
        if (bg_ms <= 0.0 && !paused_now && !resumed) sp30_note_present(pnow);
    }
    power_tick(f);
    clock_rescue_tick(f);
    slowdown_tick(o, f);
    clock_kick_tick(f);
    prev_in = t0; prev_pass = ps; prev_draw = dr;
    dump_frame();
    { void dm_vi_frame_queued(uint64_t); dm_vi_frame_queued(g_frame); }   // the layer's frame history (hle_vi.c), numbered as GetLatestFrameNumber
    if (g_frame % TWIN == 0) { if (hle_diag_on()) tsummary(g_frame); else lean_summary(g_frame, 0); }
    // GPU replay carries the submitted frame, even when a later CPU frame is already queued.
    // Real-device semantics: present only enqueues and returns immediately; this frame's display time is scheduled by the pacer, and the texture can be acquired again only at "display time + one period" (blocking in AcquireTexture)
    uint64_t period = present_period(o), now = dm_detclock_enabled() ? guest_ns() : now_ns();
    g_prev_hold = (uint8_t)present_itv(o);
    nvn_pacer pc = {o->pace};
    uint64_t slot = now;   // a frame the display link paced (or nothing did) is shown from its present on, and the beat follows it (nvn_pace_follow)
    if (o->follow) nvn_pace_follow(&pc, now); else slot += nvn_pace(&pc, now, period);
    o->pace = pc.target;
    if (idx >= 0 && idx < 4) o->avail[idx] = period ? slot + period : 0;
    static uint64_t prev_slot; if (prev_slot && period) trow(f, "@display_ms", (slot - prev_slot) / 1e6); prev_slot = slot;   // display interval between two adjacent frames on screen (this is the one to look at for dropped frames)
    // Actual presentation interval (windowed mode): taken 8 present-queue tickets late (the presented callback has arrived by then), keyed by nvn_mtl.m's
    // monotonic present-queue ticket (g_pq_in) rather than per-window o->presents, which resets to 0 on nvnWindowInitialize (e.g. multi-NRO titles like
    // LEGO Harry Potter or swapchain recreations) and diverges whenever background discard skips a present. A cursor consumes each ticket once even when
    // the async replay worker lags or catches up across frames. −1 = discarded
    { static uint64_t pres_read, last_shown_n; static double last_shown_t;
      uint64_t pq = 0, pd = 0; mtl_present_progress(&pq, &pd); (void)pd;
      if (pq > 9) {
          uint64_t target = pq - 8;
          if (!pres_read) pres_read = 1;
          else if (pres_read + 64 < target) pres_read = target - 64;
          for (uint64_t n = pres_read + 1; n <= target; n++) {
              double a_ = mtl_presented_time(n), b_ = mtl_presented_time(n - 1);
              double iv_ = a_ < 0 ? -1 : (a_ > 0 && b_ > 0 ? pres_shifted_ms(n, a_, b_) : 0);   // less frame generation's one-tick shift (pres_shifted_ms)
              double vit_iv = iv_;
              if (a_ > 0 && !(b_ > 0) && last_shown_t > 0 && n > last_shown_n && n - last_shown_n <= 8)
                  vit_iv = ((a_ - mtl_presented_shift(n)) - (last_shown_t - mtl_presented_shift(last_shown_n))) * 1e3;
              if (a_ > 0) { last_shown_n = n; last_shown_t = a_; }
              uint64_t lag = 8 + (target - n);
              uint64_t f8 = f >= lag ? f - lag : 0;
              if (a_ < 0) trow(f8, "@presented_ms", -1); else if (a_ > 0 && b_ > 0) trow(f8, "@presented_ms", iv_);
              g_pres_exp[g_presn % TWIN] = g_pres_exp_last = pres_expect_ms(n);
              g_pres_iv[g_presn++ % TWIN] = iv_;
              { lf_rec *r = &g_lf[f8 % LFN]; front_ui_count(g_ui_pw, (f >= lag && r->f == f8 ? r->ui : 0) | fui); }   // this interval shows the frame made 8 presents back: its state and now's, as a long frame's
              mtl_ub_present(iv_);   // same-process alternating measurement (DM_NVN_UB) tallies on-screen present intervals per phase; when off it is just one atomic read
              dm_perf_present(iv_);
              if (vit_on()) vitals_present(present_itv(o), a_ > 0, vit_iv);   // Vitals: frames on screen and the longest gap (nothing while off)   // on-screen present intervals are also kept in a separate ring; tsummary reports dropped frames every 300 frames (M1 criterion)
              if (a_ > 0) trow(f8, "@pres_at_ms", a_ * 1e3 - g_t0_ns / 1e6);   // on-screen present time (ms since process start; presentedTime shares a time base with mach_absolute_time)
              // The display-link tick that took this frame (with frame generation, the next one, which showed it after its generated frame): its target display time (same base as @pres_at_ms,
              // so @pres_at_ms − @link_target_ms is how late the system showed it), the callback's lead
              // before that target, the callbacks since the previous frame's (1 = every tick took a frame) and the longest interval between them (33 ms on a 60 Hz link = a refresh the link skipped)
              double lt, ll, lg; int lk;
              if (g_tsv && mtl_link_tick(n, &lt, &ll, &lk, &lg)) { trow(f8, "@link_target_ms", lt * 1e3 - g_t0_ns / 1e6); trow(f8, "@link_lead_ms", ll); trow(f8, "@link_ticks", lk); trow(f8, "@link_gap_ms", lg); }
          }
          if (target > pres_read) pres_read = target;
      } }
    if (f >= 8 && slow_on()) slow_emit(f - 8);
    prev_out = now_ns();
}

// ---------- State-only interfaces used by newer-SDK games (SMBW): buffer objects, pool / sampler / texture queries, views, color state, device and window ----------
// They only read and write the object itself and record no commands. Where the host has no matching capability (texture channel swizzle, depth / stencil sampling mode, sampler reduction, virtual mapping) the first occurrence logs one line and the call returns normally.
#define ONCE_LOG(...) do { static int once_; if (!once_++) LOG("[nvn] " __VA_ARGS__); } while (0)

// Buffer object = pool + offset + size; GPU addresses use the host pointer, while CPU mappings also require a CPU-accessible pool.
typedef struct { NVNdevice *dev; const pool_t *pool; int64_t off; uint64_t size; } buf_builder_t;   FITS(buf_builder_t, NVNbufferBuilder);
// Guest ring allocators write offset/size directly at +0x18/+0x20 (issue #723).
// The intervening driver bytes have no host meaning; keep them reserved.
typedef struct { uint32_t magic; const pool_t *pool; uint8_t reserved[8]; int64_t off; uint64_t size; } buf_t; FITS(buf_t, NVNbuffer);
_Static_assert(offsetof(buf_t, off) == 0x18, "NVNbuffer guest offset");
_Static_assert(offsetof(buf_t, size) == 0x20, "NVNbuffer guest size");
#define BB(b) ((buf_builder_t *)(b))
#define BF(b) ((const buf_t *)(b))
NVN(nvnBufferBuilderSetDefaults, void, NVNbufferBuilder *b) { NVNdevice *d = BB(b)->dev; memset(b, 0, sizeof(buf_builder_t)); BB(b)->dev = d; }
NVN(nvnBufferBuilderSetDevice, void, NVNbufferBuilder *b, NVNdevice *d) { BB(b)->dev = d; }
NVN(nvnBufferBuilderGetDevice, NVNdevice *, const NVNbufferBuilder *b) { return ((const buf_builder_t *)b)->dev; }
NVN(nvnBufferBuilderSetStorage, void, NVNbufferBuilder *b, NVNmemoryPool *p, ptrdiff_t off, size_t n) { BB(b)->pool = (const pool_t *)p; BB(b)->off = off; BB(b)->size = n; }
NVN(nvnBufferInitialize, NVNboolean, NVNbuffer *buf, const NVNbufferBuilder *b) {
    const buf_builder_t *bb = (const buf_builder_t *)b;
    memset(buf, 0, sizeof(buf_t));
    // Physical pools supply pages to virtual pools; buffers must refer to ordinary or virtual pools.
    if (bb->pool && (bb->pool->flags & NVN_MEMORY_POOL_FLAGS_PHYSICAL)) return 0;
    if (!bb->pool || !bb->pool->mem) { uint64_t ra = (uint64_t)(uintptr_t)dm_bigstack_caller(__builtin_return_address(0)); module_t *m = module_of((void *)ra);   // the call site: where a null pool comes from (S2Arm 05b91f86c); through nvn_big_entry, dm_bigstack_caller
        LOG("[RED] BufferInitialize: pool has no storage (pool %p flags %#x offset %#llx size %#llx; called from %s+%#llx)", (const void *)bb->pool, bb->pool ? bb->pool->flags : 0, (unsigned long long)bb->off, (unsigned long long)bb->size,
            m ? m->name : "?", m ? (unsigned long long)(ra - (uint64_t)m->base) : (unsigned long long)ra); return 0; }
    // The NVN driver does not check a buffer's range against its pool, and the host's own GPU access never goes by the buffer: it takes an address and a length from the command (mtl_addr resolves it
    // in the pool's memory and reports a range that leaves the pool as its own red line). Breath of the Wild creates a 256 KB buffer over a 144 KB pool for a screen readback that feeds a
    // compressing encoder (when the pause menu opens, and near a save commit): the buffer's one use is a texture-to-buffer copy of the picture's own extent, which lies inside the pool. Not an error by itself: one line.
    if (bb->off < 0 || bb->size > bb->pool->size || (uint64_t)bb->off > bb->pool->size - bb->size) ONCE_LOG("BufferInitialize: a buffer reaches past the end of its pool (offset %#llx size %#llx pool %#llx); only an access that leaves the pool is an error, and it is reported where it happens", (unsigned long long)bb->off, (unsigned long long)bb->size, (unsigned long long)bb->pool->size);
    *(buf_t *)buf = (buf_t){.magic = MAGIC('B', 'U', 'F', 0), .pool = bb->pool, .off = bb->off, .size = bb->size};
    if (!(bb->pool->flags & (NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | 0x200)) && bb->off >= 0 && (uint64_t)bb->off < bb->pool->size) { uint64_t n = bb->size; if (n > bb->pool->size - (uint64_t)bb->off) n = bb->pool->size - (uint64_t)bb->off; mtl_preread(bb->pool->mem + bb->off, n); }   // DM_NVN_PREREAD
    OLOG("BufferInitialize %p pool=%p off=%#llx size=%#llx", (void *)buf, (const void *)bb->pool, (unsigned long long)bb->off, (unsigned long long)bb->size);
    return 1;
}
NVN(nvnBufferFinalize, void, NVNbuffer *buf) { ((buf_t *)buf)->magic = 0; }
NVN(nvnBufferSetDebugLabel, void, NVNbuffer *buf, const char *s) { (void)buf; (void)s; }
NVN(nvnBufferGetAddress, NVNbufferAddress, const NVNbuffer *buf) {
    const buf_t *bf = BF(buf); const pool_t *o = bf->pool;
    if (!o || !o->mem) return 0;
    vpool_taken(o);
    if (!(o->flags & NVN_MEMORY_POOL_FLAGS_GPU_NO_ACCESS) && bf->off >= 0 && (uint64_t)bf->off < o->size) {
        uint64_t avail = o->size - (uint64_t)bf->off;
        uint64_t len = bf->size ? (bf->size < avail ? bf->size : avail) : 1;
        buf_mark_addressed(o, o->mem + bf->off, len);
    }
    return (NVNbufferAddress)(o->mem + bf->off);
}
// A buffer or pool the CPU has no access to (NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS) maps to NULL, as in NVN, though the host's storage is CPU memory: EA SPORTS FC 27's Frostbite
// renderer takes a buffer's GPU address as GetAddress + (its data pointer − Map), with a null data pointer for such a buffer (OpcodeCopySubresource), so a real pointer made the
// copy's destination address 0 (FATAL buffer copy address is in no memory pool)
NVN(nvnBufferMap, void *, const NVNbuffer *buf) { uint8_t *base = pool_cpu_map(BF(buf)->pool); return base ? base + BF(buf)->off : NULL; }
NVN(nvnBufferGetSize, size_t, const NVNbuffer *buf) { return (size_t)BF(buf)->size; }
NVN(nvnBufferGetMemoryPool, NVNmemoryPool *, const NVNbuffer *buf) { return (NVNmemoryPool *)BF(buf)->pool; }
NVN(nvnBufferGetMemoryOffset, ptrdiff_t, const NVNbuffer *buf) { return (ptrdiff_t)BF(buf)->off; }
NVN(nvnBufferFlushMappedRange, void, const NVNbuffer *buf, ptrdiff_t off, size_t n) {
    // Forward to the pool flush with both offsets. Unified memory still
    // needs the host's flush tracking when a Metal texture mirrors this storage. A buffer not initialized or finalized names no pool to read (S2Arm 120d56ff)
    if (!buf || BF(buf)->magic != MAGIC('B', 'U', 'F', 0) || !BF(buf)->pool) return;
    int64_t total_off = 0;
    if (__builtin_add_overflow(BF(buf)->off, (int64_t)off, &total_off)) return;
    h_nvnMemoryPoolFlushMappedRange((const NVNmemoryPool *)BF(buf)->pool, (ptrdiff_t)total_off, n);
}
#ifndef DM_GAME_INVALIDATE_WAIT
#define DM_GAME_INVALIDATE_WAIT 0
#endif
#ifdef DM_GAME_DYNAMIC
#define DM_POOL_INVALIDATE_WAIT_COMPILE 1
#elif DM_GAME_INVALIDATE_WAIT
#define DM_POOL_INVALIDATE_WAIT_COMPILE 1
#else
#define DM_POOL_INVALIDATE_WAIT_COMPILE 0
#endif
static void pool_invalidate_range(const pool_t *o, ptrdiff_t off, size_t n) {
#if DM_POOL_INVALIDATE_WAIT_COMPILE
#ifdef DM_GAME_DYNAMIC
    if (!DM_GAME_INVALIDATE_WAIT) return;
#endif
    if (!o || !o->mem || !n || off < 0 || (uint64_t)off >= o->size) return;
    // Opt-in GPU write visibility wait for titles whose unsynchronized CPU readbacks via
    // InvalidateMappedRange race nq_worker translation of async compute queues (seedds/nxnative
    // 1567458 / 7515700 / d6e0737, MIT; strictly opt-in via DM_GAME_INVALIDATE_WAIT != 0).
    uint64_t max_fence = 0;
    nq_receipt *need[32];
    unsigned nneed = 0;
    pthread_mutex_lock(&nq_mu);
    for (nq_queue *q = nq_queues; q; q = q->next) {
        if (q->physical > max_fence) max_fence = q->physical;
        nq_receipt *r = q->tail;
        if (!r) continue;
        if (r->published) {
            if (r->fence > max_fence) max_fence = r->fence;
            continue;
        }
        int parked = (q->first && q->first->first && q->first->first->kind == NQ_EVENT && q->first->first->waiting);
        if (!parked && nneed < 32u) {
            r->refs++;
            need[nneed++] = r;
        }
    }
    uint64_t deadline = now_ns() + UINT64_C(50000000);
    for (unsigned i = 0; i < nneed; i++) {
        while (!need[i]->published) {
            int any_runnable = 0;
            for (nq_queue *q = nq_queues; q; q = q->next) {
                if (q->first && !(q->first->first && q->first->first->kind == NQ_EVENT && q->first->first->waiting)) {
                    any_runnable = 1;
                    break;
                }
            }
            uint64_t t = now_ns();
            if (!any_runnable || t >= deadline) break;
            uint64_t left = deadline - t;
            if (left > UINT64_C(2000000)) left = UINT64_C(2000000);
            nq_waiters++;
            struct timespec ts = { (time_t)(left / 1000000000ull), (long)(left % 1000000000ull) };
            pthread_cond_timedwait_relative_np(&nq_cv, &nq_mu, &ts);
            nq_waiters--;
        }
        if (need[i]->published && need[i]->fence > max_fence) max_fence = need[i]->fence;
    }
    for (unsigned i = 0; i < nneed; i++) nq_put(need[i]);
    pthread_mutex_unlock(&nq_mu);
    if (max_fence) mtl_wait(max_fence, UINT64_MAX);
#else
    (void)o; (void)off; (void)n;
#endif
}
NVN(nvnBufferInvalidateMappedRange, void, const NVNbuffer *buf, ptrdiff_t off, size_t n) {
    if (!buf || BF(buf)->magic != MAGIC('B', 'U', 'F', 0) || !BF(buf)->pool) return;
    int64_t total_off = 0;
    if (__builtin_add_overflow(BF(buf)->off, (int64_t)off, &total_off)) return;
    pool_invalidate_range(BF(buf)->pool, (ptrdiff_t)total_off, n);
}

// Memory pool queries
NVN(nvnMemoryPoolGetFlags, NVNmemoryPoolFlags, const NVNmemoryPool *p) { if (pool_null(p, "nvnMemoryPoolGetFlags", (uint64_t)__builtin_return_address(0))) return (NVNmemoryPoolFlags)0; return (NVNmemoryPoolFlags)((const pool_t *)p)->flags; }
NVN(nvnMemoryPoolMap, void *, const NVNmemoryPool *p) { if (pool_null(p, "nvnMemoryPoolMap", (uint64_t)__builtin_return_address(0))) return NULL; return pool_cpu_map((const pool_t *)p); }
NVN(nvnMemoryPoolGetSize, size_t, const NVNmemoryPool *p) { if (pool_null(p, "nvnMemoryPoolGetSize", (uint64_t)__builtin_return_address(0))) return 0; return (size_t)((const pool_t *)p)->size; }
NVN(nvnMemoryPoolInvalidateMappedRange, void, const NVNmemoryPool *p, ptrdiff_t off, size_t n) {
    if (!p) return;
    pool_invalidate_range((const pool_t *)p, off, n);
}
NVN(nvnMemoryPoolSetDebugLabel, void, NVNmemoryPool *p, const char *s) { (void)p; (void)s; }
// Debug labels: only for NVN debugging tools, unused by the host
NVN(nvnWindowSetDebugLabel, void, NVNwindow *w, const char *s) { (void)w; (void)s; }
NVN(nvnTexturePoolSetDebugLabel, void, NVNtexturePool *p, const char *s) { (void)p; (void)s; }
NVN(nvnSamplerPoolSetDebugLabel, void, NVNsamplerPool *p, const char *s) { (void)p; (void)s; }
NVN(nvnQueueSetDebugLabel, void, NVNqueue *q, const char *s) { (void)q; (void)s; }
NVN(nvnProgramSetDebugLabel, void, NVNprogram *p, const char *s) { (void)p; (void)s; }
NVN(nvnCommandBufferSetDebugLabel, void, NVNcommandBuffer *c, const char *s) { (void)c; (void)s; }
// Virtual pool (flags 0x200): a GPU address range with no storage; MapVirtual maps pages of physical pools into it. A request is 0x28 bytes: {physical pool, physical offset, virtual offset, size, storage class}.
// Host approach: if every request can be described by one "base" (same physical pool, same physical offset - virtual offset), the virtual pool's storage points straight at that memory of the physical pool -- the same semantics as one set of physical pages on the real device,
//   and buffer addresses / Metal buffer lookups land on the block the physical pool already registered. SMBW has a single 128 MB virtual pool, mapped whole by one request onto one physical pool at offset 0.
//   Inconsistent mappings (true sparse) are not implemented: reported red, returns failure. It used to always fail: the game treated the pool as unusable, a buffer later carved from it got a null pool, and MemoryPoolGetFlags read NULL+4 and crashed
typedef struct { NVNmemoryPool *phys; int64_t poff, voff; uint64_t size; int32_t storage_class, _pad; } map_req;
_Static_assert(sizeof(map_req) == 0x28, "NVNmappingRequest");
// True sparse virtual pools (Monster Hunter Rise: RE Engine's GPU heap is one 64 GB virtual pool, built from separately allocated 4 MB physical pools mapped at offsets of their own; boot maps 45 of them
// over the first 180 MB). A virtual pool larger than the whole application pool cannot be one alias of a physical pool, so at Initialize it gets an address range of its own (reserved, inaccessible),
// and every mapping request vm_remaps the physical pool's pages over its part of that range: the virtual addresses then read and write the same memory as the physical pool, as the GPU page table does
// on hardware, and buffer / texture addresses stay CPU addresses. Each run of mapped pages is registered with the replay as a pool of its own (mtl_pool_add), rebuilt when a request joins or splits runs.
// Unmapping puts inaccessible pages back. The reservation is the pool's size, at most 64 GB on the Mac and 1 GB on iOS.
// NVN maps at 4 KB, the host aliases at its 16 KB page: a request that is not 16 KB aligned (Monster Hunter Rise's ASTC 6x6 textures, whose mip tail starts 0x81000 into the texture),
// or one beyond the reservation, cannot be aliased. So every request is also kept in a page table at 4 KB (the physical memory behind each virtual page, and the mapping generation
// that set it), and the host reads textures of a sparse pool through it (nvn_sparse_copy): such a texture is uploaded from what the table points at, with unmapped pages read as 0,
// and uploaded again only when a mapping in its range changes or the CPU writes a physical page behind it (nvn_sparse_since; the physical pools are dirty-tracked). The game fills
// its sparse textures (flag 0x20, 32 GB into the pool) that way: it writes the tiles on the CPU into 4 MB physical pools, then maps them; no GPU copy writes them
// Every virtual pool gets that range at Initialize, since the game may create its textures and buffers before mapping anything; its first mapping request then decides (MapVirtual):
// one that maps the whole pool from offset 0 keeps the alias above (Mario's pool: the range is given back, and no object of the pool came before it), anything else makes the pool
// sparse. OCTOPATH TRAVELER (Unreal Engine 4) gives each streamed texture a virtual pool of its own (0x20000 to 0x560000 bytes, flags 0x2a1), creates the texture in it, maps its mip
// tail from a 4 MB physical pool and later the higher mips from other pages of it, after writing their texels there on the CPU: aliased, the texture had no storage (created before any
// mapping) and the later mappings were refused (`[RED] MapVirtual: non-contiguous mapping`). A pool larger than the application pool is sparse from the start
enum { VPT_LEAF = 512 };   // a page-table leaf covers 2 MB
typedef struct { const uint8_t *phys; uint64_t gen; uint32_t live; } vpte;   // live: the page has been mapped and may still be under a zero-copy buffer the GPU uses (see vunmap_defer)
struct vpool { const pool_t *pool; uint8_t *base; uint64_t len, size, top; int nrun; struct vrun { uint64_t lo, hi; } *run; vpte **pt; struct vlog_ent *log; _Atomic uint64_t nlog; uint64_t id; };   // len: reserved; size: the pool's; top: highest mapped end so far (logged per 128 MB)
// id: this reservation's number (counts up, never reused): what a texture keeps of the pool's change log (nvn_sparse_since_runs) holds only for the pool it was read from, not for a later
// pool whose object took the same address after a Finalize, whose log starts again at 0
struct vlog_ent { uint64_t off, len; };   // a mapping request: the pool's change log (nvn_sparse_log_read, nvn_sparse_log_hit), kept once a sparse texture asks for it
enum { VLOG_N = 4096 };
static struct vpool **g_vp; static int g_nvp, g_cvp;   // the pools with a range of their own, under g_vp_mu
static pthread_mutex_t g_vp_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint64_t g_vp_seq;   // even/odd seqlock guarding (g_nvp_any, g_vp_lo, g_vp_hi): odd while updating
static _Atomic int g_nvp_any;   // non-zero while g_nvp > 0: lets nvn_host_readable / nvn_sparse_alias skip g_vp_mu on games without sparse virtual pools
static _Atomic uintptr_t g_vp_lo, g_vp_hi;   // bounding VA span of all live vpools (valid when g_nvp_any != 0)
static void vp_bounds_sync(void) {   // caller holds g_vp_mu
    uint64_t s = atomic_load_explicit(&g_vp_seq, memory_order_relaxed);
    atomic_store_explicit(&g_vp_seq, s + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    if (!g_nvp) {
        atomic_store_explicit(&g_vp_lo, 0, memory_order_relaxed);
        atomic_store_explicit(&g_vp_hi, 0, memory_order_relaxed);
        atomic_store_explicit(&g_nvp_any, 0, memory_order_relaxed);
    } else {
        uintptr_t lo = UINTPTR_MAX, hi = 0;
        for (int k = 0; k < g_nvp; k++) {
            uintptr_t a = (uintptr_t)g_vp[k]->base, b = a + (uintptr_t)g_vp[k]->len;
            if (a < lo) lo = a;
            if (b > hi) hi = b;
        }
        atomic_store_explicit(&g_vp_lo, lo, memory_order_relaxed);
        atomic_store_explicit(&g_vp_hi, hi, memory_order_relaxed);
        atomic_store_explicit(&g_nvp_any, 1, memory_order_relaxed);
    }
    atomic_store_explicit(&g_vp_seq, s + 2, memory_order_release);
}
static inline int vp_bounds_snap(uintptr_t *lo, uintptr_t *hi, int *any) {
    uint64_t s1 = atomic_load_explicit(&g_vp_seq, memory_order_acquire);
    if (s1 & 1) return 0;
    int a = atomic_load_explicit(&g_nvp_any, memory_order_relaxed);
    uintptr_t l = atomic_load_explicit(&g_vp_lo, memory_order_relaxed);
    uintptr_t h = atomic_load_explicit(&g_vp_hi, memory_order_relaxed);
    atomic_thread_fence(memory_order_acquire);
    if (atomic_load_explicit(&g_vp_seq, memory_order_relaxed) != s1) return 0;
    if (a && l >= h) return 0;
    *any = a; *lo = l; *hi = h;
    return 1;
}
static _Atomic uint64_t g_vp_gen;   // bumped per mapping request
_Atomic uint64_t g_nvn_vp_gen;      // bumped on every sparse mapping/backing/vpool change (observed by nvn_mtl.m ubd fast paths)
static uint64_t g_vp_ids;   // the last vpool id handed out, under g_vp_mu
static struct vpool *vpool_of(const pool_t *o) { return o->vp; }
// Once a virtual pool's reserved address has escaped (handed out by GetBufferAddress / BufferGetAddress / TextureGetTextureAddress, or stored in a texture / event / command buffer
// before any MapVirtual), it cannot be dropped to alias a physical pool on a later full-size MapVirtual: keep the reserved range in sparse mode (vmode 2) so physical pages remap
// into it and every previously cached address stays valid.
static void vpool_taken(const pool_t *o) {
    if (!o || !o->vp || o->vmode != 0) return;
    pthread_mutex_lock(&g_vp_mu);
    if (o->vp && o->vmode == 0) ((pool_t *)o)->vmode = 2;
    pthread_mutex_unlock(&g_vp_mu);
}
static uint8_t *vpool_reserve(pool_t *o) {   // → the reserved range, or NULL
    if (!(o->flags & 0x200)) return NULL;
    if (!o->size || o->size > (1ull << 40)) { LOG("[RED] virtual pool %p: invalid size %#llx", (const void *)o, (unsigned long long)o->size); return NULL; }
#if TARGET_OS_IPHONE   // 1 GB: Monster Hunter Rise's buffers stay under 0x20100000 through its opening, its textures (32 GB in) are read through the page table, and 4 GB guest + 1 GB stays near the 5 GB proven on a phone
    uint64_t len = o->size < (1ull << 30) ? o->size : 1ull << 30;
#else
    uint64_t len = o->size < (64ull << 30) ? o->size : 64ull << 30;
#endif
    uint64_t pg = (uint64_t)getpagesize();
    len = (len + pg - 1) & ~(pg - 1);
    void *a = mmap(NULL, len, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (a == MAP_FAILED) { LOG("[RED] virtual pool %p: cannot reserve %#llx bytes of address space (errno %d)", (const void *)o, (unsigned long long)len, errno); return NULL; }
    uint64_t nleaves = (o->size + (2u << 20) - 1) >> 21;
    struct vpool *v = calloc(1, sizeof *v);
    if (!v || !nleaves || !(v->pt = calloc(nleaves, sizeof *v->pt))) die("sparse pool allocation failed");
    v->pool = o; v->base = a; v->len = len; v->size = o->size;
    pthread_mutex_lock(&g_vp_mu);
    if (g_nvp == g_cvp && !(g_vp = realloc(g_vp, (g_cvp = g_cvp ? 2 * g_cvp : 64) * sizeof *g_vp))) die("sparse pool table allocation failed");
    g_vp[g_nvp++] = v; o->vp = v; v->id = ++g_vp_ids;
    o->vmode = o->size > DM_GAME_APP_POOL ? 2 : 0;
    vp_bounds_sync();
    pthread_mutex_unlock(&g_vp_mu);
    if (o->vmode == 2) LOG("[nvn] virtual pool %p (%#llx bytes, flags %#x): sparse, own address range %p+%#llx, physical pages are remapped into it", (const void *)o, (unsigned long long)o->size, o->flags, a, (unsigned long long)len);
    return a;
}
static void vpool_drop(pool_t *o) {   // caller holds g_vp_mu
    struct vpool *v = o->vp; if (!v) return;
    for (int k = 0; k < v->nrun; k++) mtl_pool_del(v->base + v->run[k].lo);
    mtl_pool_unaddress(v->base, v->len);
    munmap(v->base, v->len);
    for (uint64_t l = 0; l < (v->size + (2u << 20) - 1) >> 21; l++) free(v->pt[l]);
    for (int i = 0; i < g_nvp; i++) if (g_vp[i] == v) { g_vp[i] = g_vp[--g_nvp]; break; }
    vp_bounds_sync();
    free(v->pt); free(v->log); free(v->run); free(v); o->vp = NULL;
    mtl_pool_obj_sparse(o, 0);
    atomic_fetch_add_explicit(&g_nvn_vp_gen, 1, memory_order_release);
}
static void vunmap_run(int all); static int g_nvun;   // the deferred unmaps (below)
// Pool finalize: the reservation goes (munmap) with its runs' buffers. The GPU finishes the work submitted so far first: the buffers' deferred release keeps them alive for that
// work, but not the pages under them, and inaccessible pages under a buffer still in submitted work or in the residency set are a GPU page fault (see vunmap_defer)
static void vpool_release(pool_t *o) { if (o->vp && o->vp->nrun) mtl_finish(); pthread_mutex_lock(&g_vp_mu); if (g_nvun) vunmap_run(0); vpool_drop(o); pthread_mutex_unlock(&g_vp_mu); }
// Mapped runs of a sparse pool: [lo, hi) sorted, disjoint, adjacent runs merged, each one a buffer the GPU addresses (mtl_pool_add). Caller holds g_vp_mu. The list grows with the
// pool: it held 1,024 runs, and past that a new run was neither listed nor added, so the GPU did not reach it, and runs past the limit fell off the list while their buffers stayed
// (PRAGMATA's RE Engine maps more in its opening; an indirect dispatch then read its group counts from other memory and the GPU hung). A change touches the runs it overlaps: a map
// joins them into one, an unmap leaves at most a piece on either side, so the new list has at most two more runs. The runs' pools change in one step (mtl_pool_replace): the replay
// looks addresses up on its own thread meanwhile, and an address that stays mapped must stay in a pool
static void vrun_set(struct vpool *v, uint64_t lo, uint64_t hi, int mapped) {
    struct vrun *nl = malloc(((size_t)v->nrun + 2) * sizeof *nl); int nn = 0, nd = 0, na = 0; uint64_t mlo = lo, mhi = hi;
    const void **del = malloc(((size_t)v->nrun + 1) * sizeof *del), *add[2]; uint64_t asz[2];
    if (!nl || !del) die("sparse pool run list allocation failed");
    for (int k = 0; k < v->nrun; k++) {
        uint64_t a = v->run[k].lo, b = v->run[k].hi;
        if (b < lo || a > hi || (!mapped && (b == lo || a == hi))) { nl[nn++] = (struct vrun){a, b}; continue; }   // untouched (an unmap leaves adjacent runs alone)
        del[nd++] = v->base + a;
        if (mapped) { if (a < mlo) mlo = a; if (b > mhi) mhi = b; continue; }   // joins the new run
        // what the unmap leaves on either side: only the first run it touches starts before it and only the last ends after it, so two pieces at most
        if (a < lo) { nl[nn++] = (struct vrun){a, lo}; add[na] = v->base + a; asz[na++] = lo - a; }   // NOLINT(clang-analyzer-security.ArrayBound): two pieces at most (above), which the analyzer cannot derive from the sorted, disjoint runs
        if (b > hi) { nl[nn++] = (struct vrun){hi, b}; add[na] = v->base + hi; asz[na++] = b - hi; }   // NOLINT(clang-analyzer-security.ArrayBound): two pieces at most (above), which the analyzer cannot derive from the sorted, disjoint runs
    }
    if (mapped) { nl[nn++] = (struct vrun){mlo, mhi}; add[na] = v->base + mlo; asz[na++] = mhi - mlo; }
    if (nd || na) mtl_pool_replace(del, nd, add, asz, na);
    free(del);
    for (int a = 1; a < nn; a++) for (int b = a; b > 0 && nl[b].lo < nl[b - 1].lo; b--) { struct vrun t = nl[b]; nl[b] = nl[b - 1]; nl[b - 1] = t; }
    if (nn > v->nrun && nn >= 1024 && !(nn & (nn - 1))) LOG("[nvn] virtual pool %p: %d separate mapped runs", (const void *)v->pool, nn);
    free(v->run); v->run = nl; v->nrun = nn;
}
// Page table of a sparse pool (see above). Caller holds g_vp_mu
static const vpte *vpt_get(const struct vpool *v, uint64_t o) { const vpte *l = v->pt[o >> 21]; return l ? &l[(o >> 12) & (VPT_LEAF - 1)] : NULL; }
// For the address notes (nvn_mtl.m dm_gfx_addr_note, DM_CTL "addr", the crash dump): the sparse pool an address is in, whether its page is mapped, and the mapped run holding it.
// Takes g_vp_mu only if it is free (the crash dump may run with it held)
void nvn_vpool_note(uint64_t a, char *note, size_t n) {
    if (!n) return; note[0] = 0;
    if (pthread_mutex_trylock(&g_vp_mu)) { snprintf(note, n, " (sparse pools busy)"); return; }
    for (int i = 0; i < g_nvp; i++) { const struct vpool *v = g_vp[i]; uint64_t b = (uint64_t)(uintptr_t)v->base;
        if (a < b || a >= b + v->len) continue;
        const vpte *e = vpt_get(v, a - b); int run = -1;
        for (int r = 0; r < v->nrun; r++) if (a - b >= v->run[r].lo && a - b < v->run[r].hi) { run = r; break; }
        if (e && e->phys)
            snprintf(note, n, " sparse pool %p (+%#llx of %#llx reserved, %d runs): page mapped from physical %#llx, %s", (void *)v->pool, (unsigned long long)(a - b), (unsigned long long)v->len, v->nrun,
                     (unsigned long long)(uintptr_t)(e->phys + ((a - b) & 0xfff)), run >= 0 ? "in a mapped run" : "in no run");
        else
            snprintf(note, n, " sparse pool %p (+%#llx of %#llx reserved, %d runs): page not mapped, %s", (void *)v->pool, (unsigned long long)(a - b), (unsigned long long)v->len, v->nrun,
                     run >= 0 ? "in a mapped run" : "in no run");
        break; }
    pthread_mutex_unlock(&g_vp_mu);
}
// An address in a sparse pool's reservation whose page nothing is mapped to: the GPU reads such a page as 0 and drops stores to it (a buffer bound there is the zero buffer, nvn_mtl.m)
int nvn_vpool_unmapped(uint64_t a) {
    uintptr_t vlo = 0, vhi = 0; int any = 0;
    if (vp_bounds_snap(&vlo, &vhi, &any) && (!any || a < vlo || a >= vhi)) return 0;
    int unmapped = 0;
    pthread_mutex_lock(&g_vp_mu);
    for (int i = 0; i < g_nvp; i++) {
        const struct vpool *v = g_vp[i]; uint64_t b = (uint64_t)(uintptr_t)v->base;
        if (a < b || a >= b + v->len) continue;
        const vpte *e = vpt_get(v, a - b);
        unmapped = !(e && e->phys);
        break;
    }
    pthread_mutex_unlock(&g_vp_mu);
    return unmapped;
}
static void vpt_set(struct vpool *v, uint64_t voff, uint64_t size, const uint8_t *phys) {
    uint64_t gen = atomic_fetch_add(&g_vp_gen, 1) + 1;
    atomic_fetch_add_explicit(&g_nvn_vp_gen, 1, memory_order_release);
    if (v->log) { v->log[atomic_load_explicit(&v->nlog, memory_order_relaxed) % VLOG_N] = (struct vlog_ent){voff, size}; atomic_fetch_add_explicit(&v->nlog, 1, memory_order_release); }
    for (uint64_t o = 0; o < size; o += 0x1000) {
        vpte **l = &v->pt[(voff + o) >> 21];
        if (!*l && !phys) continue;   // never mapped: stays unmapped
        if (!*l && !(*l = calloc(VPT_LEAF, sizeof **l))) die("sparse pool page table allocation failed");
        vpte *e = &(*l)[((voff + o) >> 12) & (VPT_LEAF - 1)]; *e = (vpte){phys ? phys + o : NULL, gen, phys ? 1u : e->live};
    }
}
// No page under a live buffer changes. A sparse run is a zero-copy buffer over the pages vm_remap put in its range, and the buffer keeps the pages it was made over, not
// the address: a run's buffer leaves the replay at once (vrun_set) but lives on in submitted work and the residency set until its deferred release, at the fence after the
// last commit. So an unmap keeps its pages until that fence has completed and only then makes them inaccessible (unless a newer request has mapped them since: the page
// table's generation moved on), and a mapping over pages mapped before waits for the GPU first (vpool_overwrites). Before, pages changed at once under live buffers: the GPU
// then read or wrote the old physical pages, which the game may have mapped elsewhere since (PRAGMATA: indirect dispatch counts read as another effect's floats, a hung
// GPU, and a render-command list overwritten under the game). After uncraftablexd's sparse safe mode (PR #1407). Caller holds g_vp_mu; the queue is worked through
// on later MapVirtual calls and at pool finalize
enum { VUNMAP_N = 4096 };
static struct { struct vpool *v; uint64_t off, len, gen, fence; } g_vun[VUNMAP_N];
static _Atomic uint64_t g_vp_kept, g_vp_waits, g_vp_released, g_vp_unmap_lost;
static void vunmap_defer(struct vpool *v, uint64_t off, uint64_t len) {
    if (g_nvun == VUNMAP_N) { atomic_fetch_add(&g_vp_unmap_lost, 1); return; }   // full: these pages stay kept (safe; a later mapping over them waits)
    g_vun[g_nvun++] = (typeof(g_vun[0])){v, off, len, atomic_load(&g_vp_gen), mtl_last_fence() + 1};
}
static void vunmap_run(int all) {   // caller holds g_vp_mu; all: the pool is going (the GPU has finished, see vpool_release)
    uint64_t done = mtl_completed_fence(), pg = (uint64_t)getpagesize();
    for (int i = 0; i < g_nvun; ) {
        if (!all && g_vun[i].fence > done) { i++; continue; }
        struct vpool *v = g_vun[i].v; uint64_t off = g_vun[i].off, len = g_vun[i].len, gen = g_vun[i].gen;
        int alive = 0; for (int k = 0; k < g_nvp && !alive; k++) alive = g_vp[k] == v;
        g_vun[i] = g_vun[--g_nvun];
        if (!alive) continue;
        for (uint64_t a = (off + pg - 1) & ~(pg - 1); a + pg <= off + len && a + pg <= v->len; a += pg) {   // whole host pages only, none mapped since
            int ok = 1; for (uint64_t q = 0; q < pg && ok; q += 0x1000) { const vpte *e = vpt_get(v, a + q); ok = !e || (!e->phys && e->gen <= gen); }
            if (!ok) continue;
            if (mmap(v->base + a, pg, PROT_NONE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0) == MAP_FAILED) continue;
            for (uint64_t q = 0; q < pg; q += 0x1000) { vpte *e = (vpte *)vpt_get(v, a + q); if (e) e->live = 0; }
            atomic_fetch_add(&g_vp_released, 1);
        }
    }
}
static int vpool_overwrites(const struct vpool *v, const map_req *r) {   // does a mapping request put new pages over pages mapped before? Caller holds g_vp_mu
    if (!r->phys || r->voff < 0 || r->size > v->size || (uint64_t)r->voff > v->size - r->size) return 0;
    for (uint64_t o = 0; o < r->size; o += 0x1000) { const vpte *e = vpt_get(v, (uint64_t)r->voff + o); if (e && e->live) return 1; }
    return 0;
}
static int vpool_map(struct vpool *v, const map_req *r) {   // caller holds g_vp_mu; → 0 on failure
    uint64_t pg = (uint64_t)getpagesize();
    if (r->voff < 0 || r->size > v->size || (uint64_t)r->voff > v->size - r->size) { LOG("[RED] virtual pool %p: request at %#llx+%#llx is beyond the pool's %#llx", (const void *)v->pool, (unsigned long long)r->voff, (unsigned long long)r->size, (unsigned long long)v->size); return 0; }
    if (((uint64_t)r->voff | r->size | (uint64_t)r->poff) & 0xFFF) { LOG("[RED] virtual pool %p: request %#llx+%#llx (physical offset %#llx) is not 4 KB aligned", (const void *)v->pool, (unsigned long long)r->voff, (unsigned long long)r->size, (unsigned long long)r->poff); return 0; }
    const pool_t *ph = (const pool_t *)r->phys;
    if (ph && (!ph->mem || r->poff < 0 || r->size > ph->size || (uint64_t)r->poff > ph->size - r->size)) { LOG("[RED] virtual pool %p: physical pool %p (%#llx bytes, storage %p) cannot supply %#llx+%#llx", (const void *)v->pool, (const void *)ph, (unsigned long long)ph->size, (void *)ph->mem, (unsigned long long)r->poff, (unsigned long long)r->size); return 0; }
    if (!r->size) return 1;
    vpt_set(v, (uint64_t)r->voff, r->size, ph ? ph->mem + r->poff : NULL);
    vm_address_t to = (vm_address_t)(v->base + r->voff);
    // Not aliased (see above): only textures read through the page table see it; the GPU cannot address it directly
    if ((uint64_t)r->voff + r->size > v->len || ((uintptr_t)to | r->size | (uint64_t)r->voff) & (pg - 1) || (ph && (((uintptr_t)ph->mem + (uintptr_t)r->poff) & (pg - 1)))) {
        static _Atomic uint64_t n; if (!atomic_fetch_add(&n, 1)) LOG("[nvn] virtual pool %p: a request %s (%s %#llx+%#llx) is kept in the page table only: textures read it, the GPU cannot address it (later cases are not logged)",
                                                                   (const void *)v->pool, (uint64_t)r->voff + r->size > v->len ? "beyond the reservation" : "not aligned to the host page", r->phys ? "map" : "unmap", (unsigned long long)r->voff, (unsigned long long)r->size);
        return 1;
    }
    if (!r->phys) {   // unmap: the pages stay until the work that may use them has completed (see vunmap_defer); the page table says unmapped, so textures read 0 at once
        atomic_fetch_add(&g_vp_kept, 1);
        vrun_set(v, (uint64_t)r->voff, (uint64_t)r->voff + r->size, 0);
        vunmap_defer(v, (uint64_t)r->voff, r->size); return 1;
    }
    uintptr_t from = (uintptr_t)ph->mem + (uintptr_t)r->poff;
    vm_prot_t cur, max;
    kern_return_t kr = vm_remap(mach_task_self(), &to, r->size, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(), (vm_address_t)from, FALSE, &cur, &max, VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS || to != (vm_address_t)(v->base + r->voff)) { LOG("[RED] virtual pool remap %#lx → %p (%#llx bytes) failed: %d", (unsigned long)from, (void *)(v->base + r->voff), (unsigned long long)r->size, kr); return 0; }
    mprotect((void *)to, r->size, PROT_READ | PROT_WRITE);   // the source may be write-protected by the dirty tracker at this moment; the alias itself is plain memory
    vrun_set(v, (uint64_t)r->voff, (uint64_t)r->voff + r->size, 1);
    uint64_t end = (uint64_t)r->voff + r->size;
    if (end >> 27 > v->top >> 27) LOG("[nvn] virtual pool %p: mapped up to %#llx (%d runs)", (const void *)v->pool, (unsigned long long)end, v->nrun);
    if (end > v->top) v->top = end;
    return 1;
}
NVN(nvnMemoryPoolMapVirtual, NVNboolean, NVNmemoryPool *p, int n, const NVNmappingRequest *rq) {
    if (!p || n < 0 || (n > 0 && !rq)) return 0;
    if (!n) return 1;
    pool_t *o = (pool_t *)p; const map_req *r = (const map_req *)rq;
    pthread_mutex_lock(&g_vp_mu);
    if (o->vp && o->vmode == 0 && n > 0) {   // the first mapping decides (see the sparse pools above)
        if (r[0].phys && r[0].voff == 0 && r[0].size == o->size) { vpool_drop(o); o->mem = NULL; o->vmode = 1; }
        else o->vmode = 2;
    }
    struct vpool *v = o->vmode == 2 ? vpool_of(o) : NULL; int ok = 1;
    if (g_nvun) vunmap_run(0);   // pages kept by earlier unmaps whose work has completed
    if (v) {   // new pages over ones mapped before: the GPU may still use the old ones through a buffer made over them, so the submitted work finishes first (see vunmap_defer)
        int over = 0; for (int i = 0; i < n && !over; i++) over = vpool_overwrites(v, &r[i]);
        if (over) {
            pthread_mutex_unlock(&g_vp_mu); mtl_finish(); uint64_t w = atomic_fetch_add(&g_vp_waits, 1) + 1; pthread_mutex_lock(&g_vp_mu); v = o->vmode == 2 ? vpool_of(o) : NULL;
            if (g_nvun) vunmap_run(0);
            if (w == 1 || !(w & (w - 1))) LOG("[nvn] sparse pools: %llu mapping requests over pages that may be under a live buffer waited for the GPU first (%llu unmaps deferred, %llu host pages released after their work, %d still queued, %llu kept for good: queue full)",
                                             (unsigned long long)w, (unsigned long long)atomic_load(&g_vp_kept), (unsigned long long)atomic_load(&g_vp_released), g_nvun, (unsigned long long)atomic_load(&g_vp_unmap_lost));
        }
    }
    for (int i = 0; v && i < n && ok; i++) ok = vpool_map(v, &r[i]);
    pthread_mutex_unlock(&g_vp_mu);
    if (v) return (NVNboolean)ok;
    for (int i = 0; i < n; i++) {
        const pool_t *ph = (const pool_t *)r[i].phys;
        if (!ph) continue;   // Unmapping (null physical pool): the host keeps the storage as is
        if (!ph->mem) { LOG("[RED] MapVirtual: physical pool %p has no storage", (const void *)ph); return 0; }
        if (r[i].voff < 0 || r[i].poff < 0 || r[i].size > o->size || (uint64_t)r[i].voff > o->size - r[i].size || r[i].size > ph->size || (uint64_t)r[i].poff > ph->size - r[i].size) { LOG("[RED] MapVirtual: request out of range (virtual %#llx+%#llx / pool %#llx, physical %#llx / pool %#llx)", (unsigned long long)r[i].voff, (unsigned long long)r[i].size, (unsigned long long)o->size, (unsigned long long)r[i].poff, (unsigned long long)ph->size); return 0; }
        uint8_t *base = ph->mem + ((int64_t)((uint64_t)r[i].poff - (uint64_t)r[i].voff));
        if (o->mem && o->mem != base) { LOG("[RED] MapVirtual: non-contiguous mapping (true sparse) not implemented: virtual pool %p already maps to %p, this request wants %p", (void *)o, (void *)o->mem, (void *)base); return 0; }
        if (!o->mem) LOG("[nvn] MapVirtual: the storage of virtual pool %p (%#llx bytes) points at physical pool %p + %#llx", (void *)o, (unsigned long long)o->size, (const void *)ph, (unsigned long long)(r[i].poff - r[i].voff));
        o->mem = base;
        // An address may have been given out before it had storage (in the pool's own reserved range). Where none was and the CPU cannot reach the pool, it holds only textures whose
        // content Metal keeps apart (tex_bytes_elsewhere), so the mapping does not put the physical pool into the raw pool table; a buffer or the pool's address given out later does
        if (!(o->flags & NVN_MEMORY_POOL_FLAGS_GPU_NO_ACCESS)) {
            if (o->asked) mtl_pool_addressed_k(o->mem, o->size, AK_POOL);
            else if (!(o->flags & NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS)) mtl_pool_addressed_k(o->mem + (uint64_t)r[i].voff, r[i].size, AK_POOL);
        }
    }
    return 1;
}

// Samplers: the getters read the parameters in the object. Reduction (min / max of the texels a filtered sample covers) maps to the Metal 26 sampler reduction mode (nvn_mtl.m samp_by_id)
NVN(nvnSamplerBuilderSetReductionFilter, void, NVNsamplerBuilder *b, NVNsamplerReduction r) { SB(b)->reduction = (uint8_t)r; }
NVN(nvnSamplerSetDebugLabel, void, NVNsampler *s, const char *l) { (void)s; (void)l; }
#define SP(s) (&((const samp_t *)(s))->p)
NVN(nvnSamplerGetMinMagFilter, void, const NVNsampler *s, NVNminFilter *mi, NVNmagFilter *ma) { *mi = (NVNminFilter)SP(s)->minf; *ma = (NVNmagFilter)SP(s)->magf; }
NVN(nvnSamplerGetWrapMode, void, const NVNsampler *s, NVNwrapMode *a, NVNwrapMode *b, NVNwrapMode *c) { *a = (NVNwrapMode)SP(s)->ws; *b = (NVNwrapMode)SP(s)->wt; *c = (NVNwrapMode)SP(s)->wr; }
NVN(nvnSamplerGetLodClamp, void, const NVNsampler *s, float *lo, float *hi) { *lo = SP(s)->lod_min; *hi = SP(s)->lod_max; }
NVN(nvnSamplerGetLodBias, float, const NVNsampler *s) { return SP(s)->lod_bias; }
NVN(nvnSamplerGetCompare, void, const NVNsampler *s, NVNcompareMode *m, NVNcompareFunc *f) { *m = (NVNcompareMode)SP(s)->cmp_mode; *f = (NVNcompareFunc)SP(s)->cmp_func; }
NVN(nvnSamplerGetBorderColor, void, const NVNsampler *s, float *c) { memcpy(c, SP(s)->border, 16); }
NVN(nvnSamplerGetMaxAnisotropy, float, const NVNsampler *s) { return SP(s)->aniso; }
NVN(nvnSamplerGetReductionFilter, NVNsamplerReduction, const NVNsampler *s) { return (NVNsamplerReduction)SP(s)->reduction; }
// whether two samplers have the same state (games use it to deduplicate sampler pool entries)
NVN(nvnSamplerCompare, NVNboolean, const NVNsampler *a, const NVNsampler *b) {
    const samp_par *x = SP(a), *y = SP(b);
    return x->minf == y->minf && x->magf == y->magf && x->ws == y->ws && x->wt == y->wt && x->wr == y->wr && x->cmp_mode == y->cmp_mode && x->cmp_func == y->cmp_func && x->reduction == y->reduction &&
           x->lod_min == y->lod_min && x->lod_max == y->lod_max && x->lod_bias == y->lod_bias && x->aniso == y->aniso && !memcmp(x->border, y->border, sizeof x->border);
}

// Texture builder / texture / view
NVN(nvnTextureBuilderSetSize2D, void, NVNtextureBuilder *b, int w, int h) { TB(b)->d.width = w; TB(b)->d.height = h; TB(b)->d.depth = 1; }
NVN(nvnTextureBuilderSetSize3D, void, NVNtextureBuilder *b, int w, int h, int d) { TB(b)->d.width = w; TB(b)->d.height = h; TB(b)->d.depth = d; }
NVN(nvnTextureBuilderSetSwizzle, void, NVNtextureBuilder *b, NVNtextureSwizzle r, NVNtextureSwizzle g, NVNtextureSwizzle bl, NVNtextureSwizzle a) {
    tex_builder_t *o = (tex_builder_t *)b; o->set_swz = 1; o->swz = (uint16_t)((r & 7) | (g & 7) << 3 | (bl & 7) << 6 | (a & 7) << 9);
    if (r != NVN_TEXTURE_SWIZZLE_R || g != NVN_TEXTURE_SWIZZLE_G || bl != NVN_TEXTURE_SWIZZLE_B || a != NVN_TEXTURE_SWIZZLE_A) ONCE_LOG("TextureBuilderSetSwizzle not identity (%d %d %d %d): remapped with a Metal view when sampling", (int)r, (int)g, (int)bl, (int)a);
}
// STENCIL: the texture reads the stencil of its depth-stencil storage, as a stencil-mode view does (tex_by_id in nvn_mtl.m). Unreal Engine 4.27 makes its stencil shader resources this way: a second texture
// on the depth buffer's storage, built in stencil mode (DRAGON QUEST VII Reimagined's character occlusion mask, edbfc7a088be545e, tests stencil bits 0x1 and 0x84 of two of them; read as depth, the
// bits followed the depth values and the hero was drawn as a dithered silhouette inside a dithered square)
NVN(nvnTextureBuilderSetDepthStencilMode, void, NVNtextureBuilder *b, NVNtextureDepthStencilMode m) { TB(b)->stencil = m == NVN_TEXTURE_DEPTH_STENCIL_MODE_STENCIL; }
NVN(nvnTextureBuilderGetDepthStencilMode, NVNtextureDepthStencilMode, const NVNtextureBuilder *b) { return ((const tex_builder_t *)b)->stencil ? NVN_TEXTURE_DEPTH_STENCIL_MODE_STENCIL : NVN_TEXTURE_DEPTH_STENCIL_MODE_DEPTH; }   // upstream's getter, for fa2ed14d7's builder test
NVN(nvnTextureBuilderGetStorageClass, NVNstorageClass, const NVNtextureBuilder *b) { (void)b; return 0; }
// Used by Bowser's Fury: the texture's channel swizzle (set by TextureBuilderSetSwizzle at build time, identity R G B A when unset) and storage class (the host has none, 0 as for the builder)
NVN(nvnTextureGetSwizzle, void, const NVNtexture *t, NVNtextureSwizzle *r, NVNtextureSwizzle *g, NVNtextureSwizzle *b, NVNtextureSwizzle *a) {
    unsigned w = tex_swz(CTX(t));
    if (r) *r = (NVNtextureSwizzle)(w & 7); if (g) *g = (NVNtextureSwizzle)(w >> 3 & 7); if (b) *b = (NVNtextureSwizzle)(w >> 6 & 7); if (a) *a = (NVNtextureSwizzle)(w >> 9 & 7);
}
NVN(nvnTextureGetStorageClass, NVNstorageClass, const NVNtexture *t) { (void)t; return 0; }
// Metroid Prime 4: Beyond reads a builder's swizzle back before building (identity R G B A when TextureBuilderSetSwizzle was not called, as for the texture)
NVN(nvnTextureBuilderGetSwizzle, void, const NVNtextureBuilder *b, NVNtextureSwizzle *r, NVNtextureSwizzle *g, NVNtextureSwizzle *bl, NVNtextureSwizzle *a) {
    const tex_builder_t *o = (const tex_builder_t *)b; unsigned w = o->set_swz ? o->swz : 2u | 3u << 3 | 4u << 6 | 5u << 9;
    if (r) *r = (NVNtextureSwizzle)(w & 7); if (g) *g = (NVNtextureSwizzle)(w >> 3 & 7); if (bl) *bl = (NVNtextureSwizzle)(w >> 6 & 7); if (a) *a = (NVNtextureSwizzle)(w >> 9 & 7);
}
NVN(nvnTextureBuilderGetZCullStorageSize, size_t, const NVNtextureBuilder *b) { return zcull_size(&TB(b)->d); }   // as for the texture (zcull_size)
// Packaged texture data in CPU memory (not written into the pool by the game): NVN copies it into the texture storage at TextureInitialize (the CPU cannot write a compressible pool; the driver copies). 13 Sentinels creates all its textures this way
NVN(nvnTextureBuilderSetPackagedTextureData, void, NVNtextureBuilder *b, const void *data) { TB(b)->pkg_data = data; }
NVN(nvnTextureGetFormat, NVNformat, const NVNtexture *t) { return (NVNformat)CTX(t)->d.format; }
NVN(nvnTextureGetTarget, NVNtextureTarget, const NVNtexture *t) { return (NVNtextureTarget)CTX(t)->d.target; }
NVN(nvnTextureSetDebugLabel, void, NVNtexture *t, const char *s) { (void)t; (void)s; }
NVN(nvnTextureViewGetLevels, NVNboolean, const NVNtextureView *v, int *base, int *n) { const view_t *w = (const view_t *)v; *base = w->base_level; *n = w->nlevels; return w->set_levels; }
NVN(nvnTextureViewGetTarget, NVNboolean, const NVNtextureView *v, NVNtextureTarget *t) { const view_t *w = (const view_t *)v; *t = (NVNtextureTarget)w->target; return w->set_target; }
NVN(nvnTextureViewSetDepthStencilMode, void, NVNtextureView *v, NVNtextureDepthStencilMode m) { VW(v)->set_dsmode = 1; VW(v)->dsmode = (uint8_t)m; }   // STENCIL: the replay binds a stencil-only view (tex_by_id)
NVN(nvnTextureViewSetSwizzle, void, NVNtextureView *v, NVNtextureSwizzle r, NVNtextureSwizzle g, NVNtextureSwizzle bl, NVNtextureSwizzle a) {
    view_t *w = VW(v); w->set_swizzle = 1; w->swz[0] = (uint8_t)r; w->swz[1] = (uint8_t)g; w->swz[2] = (uint8_t)bl; w->swz[3] = (uint8_t)a;
    if (r != NVN_TEXTURE_SWIZZLE_R || g != NVN_TEXTURE_SWIZZLE_G || bl != NVN_TEXTURE_SWIZZLE_B || a != NVN_TEXTURE_SWIZZLE_A) ONCE_LOG("TextureViewSetSwizzle not identity (%d %d %d %d): remapped with a Metal view when sampling", (int)r, (int)g, (int)bl, (int)a);
}

// Color state: alpha test function, logic op (the fields already exist in color_st)
NVN(nvnColorStateSetAlphaTest, void, NVNcolorState *s, NVNalphaFunc f) { ST(color_st, s)->alpha_func = (uint32_t)f; }
NVN(nvnColorStateSetLogicOp, void, NVNcolorState *s, NVNlogicOp op) { ST(color_st, s)->logic_op = (uint32_t)op; }
// Getters and the rest of the multisample state: Pokémon Legends: Z-A (Trinity, SDK 19) reads its state objects and builders back when it builds its pipeline states; the stub returned
// whatever was left in x0 (the object's address), so a blend enable or depth test read back as true, a texture builder's width as an address
NVN(nvnColorStateGetBlendEnable, NVNboolean, const NVNcolorState *s, int i) { return i >= 0 && i < 8 && (((const color_st *)s)->blend_en >> i & 1); }
NVN(nvnColorStateGetAlphaTest, NVNalphaFunc, const NVNcolorState *s) { return (NVNalphaFunc)((const color_st *)s)->alpha_func; }
NVN(nvnColorStateGetLogicOp, NVNlogicOp, const NVNcolorState *s) { return (NVNlogicOp)((const color_st *)s)->logic_op; }
NVN(nvnChannelMaskStateGetChannelMask, void, const NVNchannelMaskState *s, int i, NVNboolean *r, NVNboolean *g, NVNboolean *b, NVNboolean *a) {
    uint32_t m = i >= 0 && i < 8 ? ((const chmask_st *)s)->mask >> (4 * i) & 0xf : 0;
    if (r) *r = (m & 1) != 0; if (g) *g = (m & 2) != 0; if (b) *b = (m & 4) != 0; if (a) *a = (m & 8) != 0;
}
NVN(nvnBlendStateGetBlendTarget, int, const NVNblendState *s) { return (int)((const blend_st *)s)->target; }
NVN(nvnBlendStateGetBlendFunc, void, const NVNblendState *s, NVNblendFunc *sr, NVNblendFunc *dr, NVNblendFunc *sa, NVNblendFunc *da) {
    const blend_st *o = (const blend_st *)s;
    if (sr) *sr = (NVNblendFunc)o->src_rgb; if (dr) *dr = (NVNblendFunc)o->dst_rgb; if (sa) *sa = (NVNblendFunc)o->src_a; if (da) *da = (NVNblendFunc)o->dst_a;
}
NVN(nvnBlendStateGetBlendEquation, void, const NVNblendState *s, NVNblendEquation *er, NVNblendEquation *ea) {
    const blend_st *o = (const blend_st *)s; if (er) *er = (NVNblendEquation)o->eq_rgb; if (ea) *ea = (NVNblendEquation)o->eq_a;
}
NVN(nvnBlendStateGetAdvancedMode, NVNblendAdvancedMode, const NVNblendState *s) { return (NVNblendAdvancedMode)((const blend_st *)s)->adv; }
NVN(nvnBlendStateGetAdvancedPremultipliedSrc, NVNboolean, const NVNblendState *s) { return !((const blend_st *)s)->adv_npm; }
NVN(nvnBlendStateGetAdvancedNormalizedDst, NVNboolean, const NVNblendState *s) { return !((const blend_st *)s)->adv_dst_free; }
NVN(nvnBlendStateGetAdvancedOverlap, NVNblendAdvancedOverlap, const NVNblendState *s) { return (NVNblendAdvancedOverlap)((const blend_st *)s)->adv_ovl; }
NVN(nvnPolygonStateGetCullFace, NVNface, const NVNpolygonState *s) { return (NVNface)((const poly_st *)s)->cull; }
NVN(nvnPolygonStateGetFrontFace, NVNfrontFace, const NVNpolygonState *s) { return (NVNfrontFace)((const poly_st *)s)->front; }
NVN(nvnPolygonStateGetPolygonMode, NVNpolygonMode, const NVNpolygonState *s) { return (NVNpolygonMode)((const poly_st *)s)->mode; }
NVN(nvnPolygonStateGetPolygonOffsetEnables, NVNpolygonOffsetEnable, const NVNpolygonState *s) { return (NVNpolygonOffsetEnable)((const poly_st *)s)->offset_en; }
NVN(nvnDepthStencilStateGetDepthTestEnable, NVNboolean, const NVNdepthStencilState *s) { return ((const ds_st *)s)->dt; }
NVN(nvnDepthStencilStateGetDepthWriteEnable, NVNboolean, const NVNdepthStencilState *s) { return ((const ds_st *)s)->dw; }
NVN(nvnDepthStencilStateGetDepthFunc, NVNdepthFunc, const NVNdepthStencilState *s) { return (NVNdepthFunc)((const ds_st *)s)->df; }
NVN(nvnDepthStencilStateGetStencilTestEnable, NVNboolean, const NVNdepthStencilState *s) { return ((const ds_st *)s)->st; }
NVN(nvnDepthStencilStateGetStencilFunc, NVNstencilFunc, const NVNdepthStencilState *s, NVNface f) { const ds_st *o = (const ds_st *)s; return (NVNstencilFunc)(f == NVN_FACE_BACK ? o->sf_b : o->sf_f); }
NVN(nvnDepthStencilStateGetStencilOp, void, const NVNdepthStencilState *s, NVNface f, NVNstencilOp *fail, NVNstencilOp *zfail, NVNstencilOp *zpass) {
    const ds_st *o = (const ds_st *)s; int b = f == NVN_FACE_BACK;
    if (fail) *fail = (NVNstencilOp)(b ? o->fail_b : o->fail_f); if (zfail) *zfail = (NVNstencilOp)(b ? o->zfail_b : o->zfail_f); if (zpass) *zpass = (NVNstencilOp)(b ? o->zpass_b : o->zpass_f);
}
// Multisample state: recorded only (the replay uses the sample count, multisample enable and alpha to coverage)
NVN(nvnMultisampleStateSetAlphaToCoverageDither, void, NVNmultisampleState *s, uint32_t e) { ST(ms_st, s)->a2c_dither = B(e) != 0; }
NVN(nvnMultisampleStateSetRasterSamples, void, NVNmultisampleState *s, int n) { ST(ms_st, s)->raster_samples = (uint8_t)n; }
NVN(nvnMultisampleStateSetCoverageModulationMode, void, NVNmultisampleState *s, NVNcoverageModulationMode m) { ST(ms_st, s)->cov_mod = (uint8_t)m; }
NVN(nvnMultisampleStateSetCoverageToColorEnable, void, NVNmultisampleState *s, uint32_t e) { ST(ms_st, s)->cov2color_en = B(e) != 0; }
NVN(nvnMultisampleStateSetCoverageToColorOutput, void, NVNmultisampleState *s, int i) { ST(ms_st, s)->cov2color_out = (uint8_t)i; }
NVN(nvnMultisampleStateSetSampleLocationsGridEnable, void, NVNmultisampleState *s, uint32_t e) { ST(ms_st, s)->sl_grid = B(e) != 0; }
NVN(nvnMultisampleStateGetAlphaToCoverageEnable, NVNboolean, const NVNmultisampleState *s) { return ((const ms_st *)s)->a2c; }
NVN(nvnMultisampleStateGetAlphaToCoverageDither, NVNboolean, const NVNmultisampleState *s) { return ((const ms_st *)s)->a2c_dither; }
NVN(nvnMultisampleStateGetRasterSamples, int, NVNmultisampleState *s) { return ((const ms_st *)s)->raster_samples; }
NVN(nvnMultisampleStateGetCoverageModulationMode, NVNcoverageModulationMode, const NVNmultisampleState *s) { return (NVNcoverageModulationMode)((const ms_st *)s)->cov_mod; }
NVN(nvnMultisampleStateGetCoverageToColorEnable, NVNboolean, const NVNmultisampleState *s) { return ((const ms_st *)s)->cov2color_en; }
NVN(nvnMultisampleStateGetCoverageToColorOutput, int, const NVNmultisampleState *s) { return ((const ms_st *)s)->cov2color_out; }
NVN(nvnMultisampleStateGetSampleLocationsEnable, NVNboolean, const NVNmultisampleState *s) { return ((const ms_st *)s)->sl_en; }
NVN(nvnMultisampleStateGetSampleLocationsGridEnable, NVNboolean, const NVNmultisampleState *s) { return ((const ms_st *)s)->sl_grid; }
// Builder and pool queries
NVN(nvnBufferBuilderGetSize, size_t, const NVNbufferBuilder *b) { return (size_t)((const buf_builder_t *)b)->size; }
NVN(nvnBufferBuilderGetMemoryOffset, ptrdiff_t, const NVNbufferBuilder *b) { return (ptrdiff_t)((const buf_builder_t *)b)->off; }
// The storage set with SetStorage (EA SPORTS FC 27's Frostbite renderer reads it back from its texture builders before it initializes the textures). The pool getters return the
// pool's address, as nvnTextureGetMemoryPool does. The texture/buffer queries return pool pointers.
NVN(nvnBufferBuilderGetMemoryPool, NVNmemoryPool *, const NVNbufferBuilder *b) { return (NVNmemoryPool *)((const buf_builder_t *)b)->pool; }
NVN(nvnTextureBuilderGetMemoryPool, NVNmemoryPool *, const NVNtextureBuilder *b) { return (NVNmemoryPool *)((const tex_builder_t *)b)->pool; }
NVN(nvnTextureBuilderGetMemoryOffset, ptrdiff_t, const NVNtextureBuilder *b) { return (ptrdiff_t)((const tex_builder_t *)b)->off; }
NVN_NOPROTO(nvnEventBuilderGetMemoryPool, NVNmemoryPool *, const NVNeventBuilder *b) { return (NVNmemoryPool *)((const ev_builder_t *)b)->pool; }
NVN_NOPROTO(nvnEventBuilderGetMemoryOffset, int64_t, const NVNeventBuilder *b) { return ((const ev_builder_t *)b)->off; }
NVN(nvnTextureBuilderGetTarget, NVNtextureTarget, const NVNtextureBuilder *b) { return (NVNtextureTarget)((const tex_builder_t *)b)->d.target; }
NVN(nvnTextureBuilderGetWidth, int, const NVNtextureBuilder *b) { return (int)((const tex_builder_t *)b)->d.width; }
NVN(nvnTextureBuilderGetHeight, int, const NVNtextureBuilder *b) { return (int)((const tex_builder_t *)b)->d.height; }
NVN(nvnTextureBuilderGetDepth, int, const NVNtextureBuilder *b) { return (int)((const tex_builder_t *)b)->d.depth; }
NVN(nvnTextureBuilderGetLevels, int, const NVNtextureBuilder *b) { return (int)((const tex_builder_t *)b)->d.levels; }
NVN(nvnTextureBuilderGetFormat, NVNformat, const NVNtextureBuilder *b) { return (NVNformat)((const tex_builder_t *)b)->d.format; }
NVN(nvnTextureBuilderGetSamples, int, const NVNtextureBuilder *b) { return ((const tex_builder_t *)b)->d.samples; }
NVN(nvnTextureBuilderGetStride, ptrdiff_t, const NVNtextureBuilder *b) { return (ptrdiff_t)((const tex_builder_t *)b)->d.stride; }
NVN(nvnTextureBuilderGetPackagedTextureData, const void *, const NVNtextureBuilder *b) { return ((const tex_builder_t *)b)->pkg_data; }
NVN(nvnTextureViewGetFormat, NVNboolean, const NVNtextureView *v, NVNformat *f) { const view_t *w = (const view_t *)v; if (f) *f = (NVNformat)w->format; return w->set_format; }
NVN(nvnTextureViewGetDepthStencilMode, NVNboolean, const NVNtextureView *v, NVNtextureDepthStencilMode *m) { const view_t *w = (const view_t *)v; if (m) *m = (NVNtextureDepthStencilMode)w->dsmode; return w->set_dsmode; }
NVN(nvnTextureViewGetSwizzle, NVNboolean, const NVNtextureView *v, NVNtextureSwizzle *r, NVNtextureSwizzle *g, NVNtextureSwizzle *b, NVNtextureSwizzle *a) {
    const view_t *w = (const view_t *)v; NVNtextureSwizzle *o[4] = {r, g, b, a};
    for (int c = 0; c < 4; c++) if (o[c]) *o[c] = (NVNtextureSwizzle)(w->set_swizzle ? w->swz[c] : NVN_TEXTURE_SWIZZLE_R + c);
    return w->set_swizzle;
}
NVN(nvnTextureGetDepthStencilMode, NVNtextureDepthStencilMode, const NVNtexture *t) { return ((const tex_t *)t)->stencil ? NVN_TEXTURE_DEPTH_STENCIL_MODE_STENCIL : NVN_TEXTURE_DEPTH_STENCIL_MODE_DEPTH; }
// Queue priority: the host has one Metal queue
NVN_NOPROTO(nvnQueueBuilderSetQueuePriority, void, NVNqueueBuilder *b, int prio) { (void)b; (void)prio; }
// The driver's external graphics debugger switch (Nsight / NVN debugger attach): Super Smash Bros. Ultimate fetches it with nvnDeviceGetProcAddress(NULL, …) before creating its device and calls
// it without a null check (main+0x37fe92c); the host has no debugger to attach
NVN_NOPROTO(nvnSetExternalDebuggerEnabledNVX, void, NVNboolean enable) { (void)enable; }
// Transform feedback (vertex outputs captured into buffers): Pokémon Legends: Z-A skins its characters this way. A vertex-only program writes skinned positions and packed normals / tangents
// under rasterizer discard, and the character draws read those buffers as vertex streams. Recorded here and run at replay by the shader's main0_tf entry point, a vertex function that stores the
// captured outputs into the bound buffers (dmsh_build.py vs_tf, the layout from the program's control section; nvn_mtl.m tf_* for the replay)
NVN(nvnCommandBufferBindTransformFeedbackBuffer, void, NVNcommandBuffer *c, int i, NVNbufferAddress a, size_t n) { *REC(c, OP_TF_BIND, p_tf_bind) = (p_tf_bind){i, 0, a, n}; }
NVN(nvnCommandBufferBindTransformFeedbackBuffers, void, NVNcommandBuffer *c, int first, int n, const NVNbufferRange *r) {
    for (int i = 0; i < n; i++) *REC(c, OP_TF_BIND, p_tf_bind) = (p_tf_bind){first + i, 0, r[i].address, r[i].size};
}
NVN(nvnCommandBufferBeginTransformFeedback, void, NVNcommandBuffer *c, NVNbufferAddress a) { *REC(c, OP_TF_STATE, p_tf_state) = (p_tf_state){0, 0, a}; }
NVN(nvnCommandBufferEndTransformFeedback, void, NVNcommandBuffer *c, NVNbufferAddress a) { *REC(c, OP_TF_STATE, p_tf_state) = (p_tf_state){1, 0, a}; }
NVN(nvnCommandBufferPauseTransformFeedback, void, NVNcommandBuffer *c, NVNbufferAddress a) { *REC(c, OP_TF_STATE, p_tf_state) = (p_tf_state){2, 0, a}; }
NVN(nvnCommandBufferResumeTransformFeedback, void, NVNcommandBuffer *c, NVNbufferAddress a) { *REC(c, OP_TF_STATE, p_tf_state) = (p_tf_state){3, 0, a}; }
NVN(nvnCommandBufferDrawTransformFeedback, void, NVNcommandBuffer *c, NVNdrawPrimitive m, NVNbufferAddress a) {
    *REC(c, OP_DRAW, p_draw) = (p_draw){.prim=prim_in(m),.instances=1,.ind=a+16};
}

// Device: combined texture handle = texture id | sampler id << 20 (same encoding as the separate handles)
NVN(nvnDeviceGetTextureHandle, NVNtextureHandle, const NVNdevice *d, int tex, int samp) { (void)d; return (NVNtextureHandle)((uint64_t)(uint32_t)tex | (uint64_t)(uint32_t)samp << 20); }
// Handle for texel fetches only (Monster Hunter Rise): a fetch reads the texture descriptor and no sampler, so the handle is the texture ID with sampler ID 0
NVN(nvnDeviceGetTexelFetchHandle, NVNtextureHandle, const NVNdevice *d, int tex) { (void)d; return (NVNtextureHandle)(uint64_t)(uint32_t)tex; }
// Convert the raw report (614.4 MHz ticks, nanoseconds on NVN2: nvn_timestamp.h) to ns on the same guest clock as GetCurrentTimestampInNanoseconds.
NVN(nvnDeviceGetTimestampInNanoseconds, uint64_t, const NVNdevice *d, const NVNcounterData *c) { (void)d; return nvn_timestamp_to_ns(c->timestamp); }
// Current GPU time (ns): the same clock as the counter timestamps -- the guest clock (guest_ns, nvn_mtl.m gpu_ticks)
NVN(nvnDeviceGetCurrentTimestampInNanoseconds, uint64_t, const NVNdevice *d) { (void)d; return guest_ns(); }
NVN(nvnDeviceRegisterFastClearColor, NVNboolean, NVNdevice *d, const float *c, NVNformat f) { (void)d; (void)c; (void)f; return 1; }
NVN(nvnDeviceRegisterFastClearColori, NVNboolean, NVNdevice *d, const int *c, NVNformat f) { (void)d; (void)c; (void)f; return 1; }
NVN(nvnDeviceRegisterFastClearColorui, NVNboolean, NVNdevice *d, const uint32_t *c, NVNformat f) { (void)d; (void)c; (void)f; return 1; }
// Same as the color one: a fast clear value is only a hint to the Tegra hardware (Tears of the Kingdom registers its depth clear at startup)
NVN(nvnDeviceRegisterFastClearDepth, NVNboolean, NVNdevice *d, float v) { (void)d; (void)v; return 1; }
// NVN2 index-returning siblings of nvnDeviceRegisterFastClear* (SDK 20.5.15 sdk+0x5d5730..0x5d57e0; upstream 6374effa88): return a non-negative cache slot index (or -1 if full).
NVN_NOPROTO(nvnDeviceRegisterFastClearColorIndex, int, NVNdevice *d, const float *c, NVNformat f) { (void)d; (void)c; (void)f; return 0; }
NVN_NOPROTO(nvnDeviceRegisterFastClearColoriIndex, int, NVNdevice *d, const int *c, NVNformat f) { (void)d; (void)c; (void)f; return 0; }
NVN_NOPROTO(nvnDeviceRegisterFastClearColoruiIndex, int, NVNdevice *d, const uint32_t *c, NVNformat f) { (void)d; (void)c; (void)f; return 0; }
NVN_NOPROTO(nvnDeviceRegisterFastClearDepthIndex, int, NVNdevice *d, float v) { (void)d; (void)v; return 0; }
NVN_NOPROTO(nvnDeviceRegisterFastClearStencilIndex, int, NVNdevice *d, int v, NVNformat f) { (void)d; (void)v; (void)f; return 0; }
// The size of the driver's cache for shaders it compiles from intermediate code (The Great Ace Attorney Chronicles sets 10 at startup); the host compiles nothing at run time
NVN(nvnDeviceSetIntermediateShaderCache, void, NVNdevice *d, int n) { (void)d; (void)n; }

// Window: the number of swap chain textures AcquireTexture hands out (window_active); a count outside 1 to the swap chain's own is a red line and means all of them
static int active_count(int n, int ntex, const char *who) {
    if (n < 1 || (ntex && n > ntex)) { LOG("[RED] %s %d of %d textures: all of them stay active", who, n, ntex); return 0; }
    if (hle_diag_on() || wa_log()) {
        if (!ntex) LOG("[nvn] %s %d", who, n); else if (n != ntex) LOG("[nvn] %s %d of %d textures", who, n, ntex);
    } else if (ntex && n != ntex) {
        static _Atomic int once;
        if (!atomic_exchange_explicit(&once, 1, memory_order_relaxed)) LOG("[nvn] %s %d of %d textures", who, n, ntex);
    }
    return n;
}
NVN_NOPROTO(nvnWindowBuilderSetNumActiveTextures, void, NVNwindowBuilder *b, int n) { WB(b)->nactive = active_count(n, WB(b)->ntex, "WindowBuilderSetNumActiveTextures"); }   // SetTextures may come after (ntex 0): window_active checks again
NVN_NOPROTO(nvnWindowBuilderGetNumActiveTextures, int, const NVNwindowBuilder *b) { return WB(b)->nactive > 0 ? WB(b)->nactive : WB(b)->ntex; }
NVN_NOPROTO(nvnWindowSetNumActiveTextures, void, NVNwindow *w, int n) {
    win_t *o = (win_t *)w; int was = window_active(o);
    o->nactive = active_count(n, o->ntex, "WindowSetNumActiveTextures");
    if (wa_log() && window_active(o) != was) wa_change(o, was, window_active(o), (uint64_t)(uintptr_t)dm_bigstack_caller(__builtin_return_address(0)));
}
NVN_NOPROTO(nvnWindowGetNumActiveTextures, int, const NVNwindow *w) { return window_active((const win_t *)w); }

// Command buffer memory usage: record bytes written in this recording (accumulated across segments; control entries are counted by GetControlMemoryUsed); the memory callback switch is ignored.
// It used to be cur - begin: once a recording overflowed into a host segment, cur is in host memory (an address below the guest begin) and it returned 0. SMBW asks for this value after recording each material setup handle,
// and on 0 (with control memory also 0) treats the recording as empty and marks the handle invalid (from main+0x4bb6c it clears bit 0 of the material entry +0x50); later draws no longer CALL it and inherit the previous object's vertex buffers / textures:
// on the iPhone a batch of draws on odd frames of the opening course fetched vertices out of bounds, giving huge triangles and NaN (black band, black-edged glow, grey stripes). Without overflow the accumulated value equals cur - begin.
// As in NVN, the count runs from the start of the command memory the game last added (AddCommandMemory), not from BeginRecording: Fire Emblem: Three Houses adds one 16 MB chunk of a ring to its main
// command buffer and records every frame into it; its memory callback (main+0x9ca960) takes chunk start + used as the position the GPU has reached and frees the ring up to there when the frame's fence
// signals. Counted per recording, the position stayed at one frame's size (about 18 KB), the ring never freed past it, and after the first 16 MB (about 15 s) the callback waited for ring space forever
NVN(nvnCommandBufferGetCommandMemoryUsed, size_t, const NVNcommandBuffer *c) { const cmd_t *m = (const cmd_t *)c;
    return m->begin ? (size_t)m->used : 0; }
// Control memory: the entries written into the last block, and those still waiting to be written (ctl_q)
static size_t ctl_used_now(const cmd_t *o) { size_t u = o->ctl_used + 8u * (size_t)(!!o->ctl_q[0] + !!o->ctl_q[1]); return u < o->ctl_size ? u : o->ctl_size; }
NVN(nvnCommandBufferGetControlMemoryUsed, size_t, const NVNcommandBuffer *c) { return ctl_used_now((const cmd_t *)c); }
NVN(nvnCommandBufferGetControlMemoryFree, size_t, const NVNcommandBuffer *c) { const cmd_t *o = (const cmd_t *)c; return o->ctl_size - ctl_used_now(o); }
NVN(nvnCommandBufferGetControlMemorySize, size_t, const NVNcommandBuffer *c) { return ((const cmd_t *)c)->ctl_size; }
// Free bytes of the command memory (DRAGON QUEST XI S, Unreal Engine 4.18): what is left in the current segment
NVN(nvnCommandBufferGetCommandMemoryFree, size_t, const NVNcommandBuffer *c) { const cmd_t *m = (const cmd_t *)c; return m->cur && m->end > m->cur ? (size_t)(m->end - m->cur) : 0; }
// Size, as in NVN: the bytes the game last passed to AddCommandMemory (cmd_size), which only the game's own AddCommandMemory changes. Super Smash Bros. Ultimate sorts a pool of
// command buffers by it while another thread records into them: it used to be used + free summed per call, which records tore within one sort.
// docs/reference/nvn-objects.md, "GetCommandMemorySize read while another thread records"
NVN(nvnCommandBufferGetCommandMemorySize, size_t, const NVNcommandBuffer *c) { return __atomic_load_n(&((const cmd_t *)c)->cmd_size, __ATOMIC_RELAXED); }
NVN_NOPROTO(nvnCommandBufferSetCommandMemoryCallbackEnabled, void, NVNcommandBuffer *c, uint32_t on) { (void)c; (void)on; }

// nvnProgramSetShadersExt (NVN 55): each stage is 0x18 bytes = NVNshaderData{data, control} + one 8-byte extension field (filled from SMBW main 0x1074ff0).
// The host identifies stages by the control section and does not use the extension field: convert to plain NVNshaderData and hand it to SetShaders.
typedef struct { NVNbufferAddress data; const void *control; uint64_t ext; } shader_data_ext;
NVN_NOPROTO(nvnProgramSetShadersExt, NVNboolean, NVNprogram *p, int n, const shader_data_ext *sd) {
    if (n < 0 || n > 6) { LOG("[RED] ProgramSetShadersExt stage count %d", n); return 0; }
    NVNshaderData plain[6];
    for (int i = 0; i < n; i++) { plain[i].data = sd[i].data; plain[i].control = sd[i].control; if (sd[i].ext) ONCE_LOG("ProgramSetShadersExt extension field nonzero (%#llx): unused by the host", (unsigned long long)sd[i].ext); }
    return h_nvnProgramSetShaders(p, n, plain);
}

// NVN2 (Switch 2) creates programs from a builder: SetDefaults, SetDevice, SetShaders(count, NVNshaderData[]) and then nvnProgramInitializeFromBuilder (Donkey Kong Bananza). The stages are
// 16-byte {data, control} pairs as in NVN, so initializing from the builder is nvnProgramInitialize + nvnProgramSetShaders. The builder only keeps the caller's array, which the game keeps
// until it initializes the program (its stack frame), as other NVN builders keep their pointers
typedef struct { NVNdevice *dev; const NVNshaderData *sd; int n; } prog_builder_t;
NVN_NOPROTO(nvnProgramBuilderSetDefaults, void, void *b) { memset(b, 0, sizeof(prog_builder_t)); }
NVN_NOPROTO(nvnProgramBuilderSetDevice, void, void *b, NVNdevice *d) { ((prog_builder_t *)b)->dev = d; }
NVN_NOPROTO(nvnProgramBuilderSetShaders, void, void *b, int n, const NVNshaderData *sd) { ((prog_builder_t *)b)->n = n; ((prog_builder_t *)b)->sd = sd; }
NVN_NOPROTO(nvnProgramInitializeFromBuilder, NVNboolean, NVNprogram *p, const void *b) {
    const prog_builder_t *o = (const prog_builder_t *)b;
    return h_nvnProgramInitialize(p, o->dev) && (!o->n || h_nvnProgramSetShaders(p, o->n, o->sd));
}
// A queue NVN2 ties to a primary queue (Donkey Kong Bananza's second queue): the host executes every queue's submits in order on its one Metal queue, so the tie needs no work
NVN_NOPROTO(nvnQueueBuilderSetPrimaryQueue, void, NVNqueueBuilder *b, NVNqueue *primary) { (void)b; (void)primary; }

// NVN2's Z-cull compression hint for 32-bit float depth: Metal's depth buffers keep their own compression, so there is nothing to set (Fire Emblem Fortune's Weave)
NVN_NOPROTO(nvnCommandBufferSetZCullZF32CompressionEnable, void, NVNcommandBuffer *c, uint32_t on) { (void)c; (void)on; }

// ---------- Native images ----------
// A decoded video picture as a texture (nn::gs::NativeImageHandle → nvnNativeImage → nvnTextureInitializeFromNativeImage; Fire Emblem Fortune's Weave's movies, main+0x1900da8, RGBA8). These are not in
// the proc table: the game imports them by name from the sdk. The handle comes from nn::codec's pool (hle_codec_video.c), which keeps the picture as RGBA in the game's pool memory: a linear texture
// over a memory pool of that memory then reads each new picture with no upload
__attribute__((weak)) int dm_native_image(uint32_t handle, uint8_t **mem, uint64_t *size, uint32_t *w, uint32_t *h, uint32_t *stride) { (void)handle; (void)mem; (void)size; (void)w; (void)h; (void)stride; return 0; }   // hle_codec_video.c; graphics unit tests have no decoder
typedef struct { NVNdevice *dev; uint32_t handle; NVNformat format; } native_builder_t;   // the game gives the builder 0x100 bytes
typedef struct { NVNdevice *dev; uint32_t handle; NVNformat format; uint32_t has_pool; NVNmemoryPool pool; } native_image_t;   // and the image 0x200 (main+0x1900de0: its texture is 0x200 further on)
_Static_assert(sizeof(native_image_t) <= 0x200, "the game's NVNnativeImage");
HLE_FORCE("_Z32nvnNativeImageBuilderSetDefaultsP21NVNnativeImageBuilder", "native images are the host's", void, h_ni_defaults, native_builder_t *b) { NVNdevice *d = b->dev; memset(b, 0, sizeof *b); b->dev = d; }   // the game sets the device first
HLE_FORCE("_Z30nvnNativeImageBuilderSetDeviceP21NVNnativeImageBuilderP9NVNdevice", "native images are the host's", void, h_ni_device, native_builder_t *b, NVNdevice *d) { b->dev = d; }
HLE_FORCE("_Z41nvnNativeImageBuilderSetNativeImageHandleP21NVNnativeImageBuilderN2nn2gs17NativeImageHandleE", "native images are the host's", void, h_ni_handle, native_builder_t *b, uint32_t h) { b->handle = h; }
HLE_FORCE("_Z40nvnNativeImageBuilderSetMemoryPermissionP21NVNnativeImageBuilder30NVNnativeImageMemoryPermission", "native images are the host's: the permission has no meaning there", void, h_ni_perm, native_builder_t *b, int p) { (void)b; (void)p; }
HLE_FORCE("_Z30nvnNativeImageBuilderSetFormatP21NVNnativeImageBuilder9NVNformat", "native images are the host's", void, h_ni_format, native_builder_t *b, NVNformat f) { b->format = f; }
HLE_FORCE("_Z24nvnNativeImageInitializeP14NVNnativeImagePK21NVNnativeImageBuilder", "native images are the host's", NVNboolean, h_ni_init, native_image_t *i, const native_builder_t *b) {
    i->dev = b->dev; i->handle = b->handle; i->format = b->format; i->has_pool = 0;
    return 1;
}
// The native images' memory pools made and finalized, for the line of the run's first innocent-victim GPU error (nvn_mtl.m victim_note, nvn_native_state): Fire Emblem Fortune's
// Weave's one GPU error of the 2026-11-15 round came as a movie whose pictures go this way stopped
static _Atomic int g_ni_pools; static _Atomic uint64_t g_ni_fin_n, g_ni_fin_ns;
HLE_FORCE("_Z22nvnNativeImageFinalizeP14NVNnativeImage", "native images are the host's", void, h_ni_fini, native_image_t *i) {
    if (i->has_pool) { h_nvnMemoryPoolFinalize(&i->pool); atomic_fetch_sub(&g_ni_pools, 1); atomic_fetch_add(&g_ni_fin_n, 1); atomic_store(&g_ni_fin_ns, now_ns()); }
    i->has_pool = 0;
}
void nvn_native_state(char *out, size_t n) {   // "native-image pools 2 live, 3 finalized, the last 0.42 s before"
    uint64_t f = atomic_load(&g_ni_fin_ns), now = now_ns(); int o = snprintf(out, n, "native-image pools %d live, %llu finalized", atomic_load(&g_ni_pools), (unsigned long long)atomic_load(&g_ni_fin_n));
    if (f && o >= 0 && (size_t)o < n) snprintf(out + o, n - (size_t)o, ", the last %.2f s before", now > f ? (now - f) / 1e9 : 0.0);
}
HLE_FORCE("_Z35nvnTextureInitializeFromNativeImageP10NVNtextureP14NVNnativeImage", "a linear texture over the picture's memory", NVNboolean, h_ni_texture, NVNtexture *t, native_image_t *i) {
    uint8_t *mem; uint64_t size; uint32_t w, h, stride;
    if (!dm_native_image(i->handle, &mem, &size, &w, &h, &stride)) { LOG("[RED] nvnTextureInitializeFromNativeImage: handle %#x names no picture", i->handle); return 0; }
    if (!i->has_pool) {
        NVNmemoryPoolBuilder pb; h_nvnMemoryPoolBuilderSetDefaults(&pb); h_nvnMemoryPoolBuilderSetDevice(&pb, i->dev); h_nvnMemoryPoolBuilderSetStorage(&pb, mem, size);
        h_nvnMemoryPoolBuilderSetFlags(&pb, NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED);
        if (!h_nvnMemoryPoolInitialize(&i->pool, &pb)) return 0;
        i->has_pool = 1; atomic_fetch_add(&g_ni_pools, 1);
    }
    NVNtextureBuilder tb; h_nvnTextureBuilderSetDefaults(&tb); h_nvnTextureBuilderSetDevice(&tb, i->dev);
    h_nvnTextureBuilderSetTarget(&tb, NVN_TEXTURE_TARGET_2D); h_nvnTextureBuilderSetFormat(&tb, i->format); h_nvnTextureBuilderSetSize2D(&tb, (int)w, (int)h); h_nvnTextureBuilderSetLevels(&tb, 1);
    h_nvnTextureBuilderSetFlags(&tb, NVN_TEXTURE_FLAGS_LINEAR); h_nvnTextureBuilderSetStride(&tb, stride); h_nvnTextureBuilderSetStorage(&tb, &i->pool, 0);
    return h_nvnTextureInitialize(t, &tb);
}

// ---------- NVN2's DLSS ----------
// A Switch 2 game calls DLSS through NVN itself (Fire Emblem Fortune's Weave's gfxa::TaskDLSS: main+0x1913b48 makes the network, main+0xb70f00 evaluates it): a neural network on NVIDIA's GPU, with
// no counterpart here. The replay takes MetalFX's temporal scaler (nvn_mtl.m dlss_eval), which wants the same things: colour, depth, motion vectors at the input's size, the jitter and a history reset.
// The builder and the parameters are packed in place: the game's builder is 0x108 bytes of its stack frame, and the parameters hold no more than the driver's own, which keeps the same fields for
// its getters. The network's texture IDs and storage are the driver's own needs, which the scaler does not have, so they are taken and dropped
// The builder and the network (dlss_builder_t, dlss_net_t) are in nvn_obj.h: the network keeps what it was built with and a serial, in the 0x800 bytes the game gives it
typedef struct { const NVNtexture *tex[DLSS_TEXTURES]; int32_t iw, ih, base[DLSS_TEXTURES][2]; float mv[2], jitter[2], pre_exposure; uint32_t reset; } dlss_params_t;
static inline int dlss_ceil_div(int v, int d) { return (v + d - 1) / d; }
// The output is this many times the input, by the builder's method (read from the game's choice at main+0x1913c24: output / input of 2 and under is 0, 3 is 1, 1 is 2)
static int dlss_factor(int method) { return method == 1 ? 3 : method == 2 ? 1 : 2; }
NVN_NOPROTO(nvnDlssNetworkBuilderSetDefaults, void, dlss_builder_t *b) { memset(b, 0, sizeof *b); b->max_entries = 1; }
NVN_NOPROTO(nvnDlssNetworkBuilderSetDevice, void, dlss_builder_t *b, NVNdevice *d) { (void)b; (void)d; }
NVN_NOPROTO(nvnDlssNetworkBuilderSetOutputResolution, void, dlss_builder_t *b, int w, int h) { b->w = w; b->h = h; }
NVN_NOPROTO(nvnDlssNetworkBuilderGetOutputResolution, void, const dlss_builder_t *b, int *w, int *h) {
    if (w) *w = b->w;
    if (h) *h = b->h;
}
NVN_NOPROTO(nvnDlssNetworkBuilderSetMethod, void, dlss_builder_t *b, int m) { b->method = m; }
NVN_NOPROTO(nvnDlssNetworkBuilderGetMethod, int, const dlss_builder_t *b) { return b->method; }
NVN_NOPROTO(nvnDlssNetworkBuilderSetPreset, void, dlss_builder_t *b, int p) { b->preset = p; }
NVN_NOPROTO(nvnDlssNetworkBuilderGetPreset, int, const dlss_builder_t *b) { return b->preset; }
NVN_NOPROTO(nvnDlssNetworkBuilderSetFlags, void, dlss_builder_t *b, uint32_t f) { b->flags = f; }
NVN_NOPROTO(nvnDlssNetworkBuilderGetFlags, uint32_t, const dlss_builder_t *b) { return b->flags; }
NVN_NOPROTO(nvnDlssNetworkBuilderSetMaxEvaluationEntries, void, dlss_builder_t *b, int n) { b->max_entries = n; }
NVN_NOPROTO(nvnDlssNetworkBuilderGetMaxEvaluationEntries, int, const dlss_builder_t *b) { return b->max_entries; }
NVN_NOPROTO(nvnDlssNetworkBuilderSetTextureIDs, void, dlss_builder_t *b, const void *pool, const int *ids, int n) { (void)b; (void)pool; (void)ids; (void)n; }
NVN_NOPROTO(nvnDlssNetworkBuilderSetStorage, void, dlss_builder_t *b, void *mem, size_t n) { (void)b; (void)mem; (void)n; }
NVN_NOPROTO(nvnDlssNetworkBuilderGetStorageSize, size_t, const dlss_builder_t *b) { (void)b; return 0x1000; }   // the scaler keeps its memory on the Mac's side; a page, for a game that allocates what it is told
// The arguments: the optimal input size, then the smallest and the largest input the network takes, then the sharpness (not NGX's NGX_DLSS_GET_OPTIMAL_SETTINGS order, which has the largest
// first). Xenoblade Chronicles 2's Switch 2 program shows it: it stores the fourth and fifth arguments as the lower bound and the sixth and seventh as the upper one, and its evaluation
// (main+0x8ee0e0) returns before nvnCommandBufferEvaluateDlss unless lower <= input <= upper in both axes. Answered one size per method (min = max = optimal), it never evaluated DLSS,
// its upscaler read an output nothing wrote, and every 3D frame reached the window black; Xenoblade Chronicles: Definitive Edition's Switch 2 program the same (1280x720 into its
// 1920x1080 network: only the 2D layer showed, on the Mac and the iPhone). Fire Emblem Fortune's Weave stores the values (main+0x1913cfc) but checks no bound.
// The range is this host's choice from DLSS's modes, not NVIDIA's driver's: down to a third of the output (ultra performance), up to the output itself (DLAA). MetalFX's temporal
// scaler stands in at any scale in it (nvn_mtl.m dlss_scaler_for keys a scaler on the input's content size); the optimal size stays the method's (0: 2x, 1: 3x, 2: 1x).
// Ported from upstream NXNative 0534d04f0 (PR #1256, with capibawa), its host part only
NVN_NOPROTO(nvnDlssNetworkBuilderGetOptimalSettings, NVNboolean, const dlss_builder_t *b, int *ow, int *oh, int *minw, int *minh, int *maxw, int *maxh, float *sharp) {
    int f = dlss_factor(b->method);
    if (ow) *ow = dlss_ceil_div(b->w, f);
    if (oh) *oh = dlss_ceil_div(b->h, f);
    if (minw) *minw = dlss_ceil_div(b->w, 3);
    if (minh) *minh = dlss_ceil_div(b->h, 3);
    if (maxw) *maxw = b->w;
    if (maxh) *maxh = b->h;
    if (sharp) *sharp = 0;
    return 1;
}
NVN_NOPROTO(nvnDlssNetworkInitialize, NVNboolean, dlss_net_t *n, const dlss_builder_t *b) {
    n->b = *b; n->serial = nvn_new_serial();   // a serial of its own: a network made again in the same memory is another network to the replay, with a scaler and a history of its own
    LOG("[nvn] DLSS network %dx%d, method %d (input 1/%d), preset %d, flags %#x: MetalFX's temporal scaler stands in", b->w, b->h, b->method, dlss_factor(b->method), b->preset, b->flags);
    return 1;
}
// Retires every cached MetalFX scaler for this network on the replay thread (behind the next submission's fence, nvn_mtl.m mtl_dlss_forget / dlss_retire_drain)
NVN_NOPROTO(nvnDlssNetworkFinalize, void, dlss_net_t *n) {
    if (n && n->serial) { mtl_dlss_forget(n->serial); n->serial = 0; }
}
// NVN2 resizes a DLSS network's output resolution in place (Star Fox resizes its 1920x1080 network to 768x432 at start). The network keeps the new size, so its evaluations record the
// output rectangle's size (nvn_mtl.m dlss_eval sizes MetalFX to it, not to the output texture, which can be larger). Upstream NXNative dc7767481
NVN_NOPROTO(nvnDlssNetworkResize, NVNboolean, dlss_net_t *n, int w, int h) {
    if (n && w > 0 && h > 0) { n->b.w = w; n->b.h = h; }
    static int once; if (!once++) LOG("[nvn] DLSS network resized to %dx%d", w, h);
    return 1;
}
NVN_NOPROTO(nvnDlssParametersSetDefaults, void, dlss_params_t *p) { memset(p, 0, sizeof *p); p->pre_exposure = 1; p->mv[0] = p->mv[1] = 1; }
static void dlss_set_tex(dlss_params_t *p, int k, const NVNtexture *t, const NVNtextureView *v) {
    p->tex[k] = t;
    if (v) ONCE_LOG("[RED] DLSS parameter %d given a texture view: the whole texture is used", k);
}
NVN_NOPROTO(nvnDlssParametersSetInputColor, void, dlss_params_t *p, const NVNtexture *t, const NVNtextureView *v) { dlss_set_tex(p, DLSS_COLOR, t, v); }
NVN_NOPROTO(nvnDlssParametersSetDepth, void, dlss_params_t *p, const NVNtexture *t, const NVNtextureView *v) { dlss_set_tex(p, DLSS_DEPTH, t, v); }
NVN_NOPROTO(nvnDlssParametersSetMotionVectors, void, dlss_params_t *p, const NVNtexture *t, const NVNtextureView *v) { dlss_set_tex(p, DLSS_MOTION, t, v); }
NVN_NOPROTO(nvnDlssParametersSetOutputColor, void, dlss_params_t *p, const NVNtexture *t, const NVNtextureView *v) { dlss_set_tex(p, DLSS_OUTPUT, t, v); }
NVN_NOPROTO(nvnDlssParametersSetBiasCurrentColorMask, void, dlss_params_t *p, const NVNtexture *t, const NVNtextureView *v) { dlss_set_tex(p, DLSS_BIAS, t, v); }
NVN_NOPROTO(nvnDlssParametersSetExposureTexture, void, dlss_params_t *p, const NVNtexture *t, const NVNtextureView *v) { dlss_set_tex(p, DLSS_EXPOSURE, t, v); }
NVN_NOPROTO(nvnDlssParametersSetInputSubrectangleSize, void, dlss_params_t *p, int w, int h) { p->iw = w; p->ih = h; }
NVN_NOPROTO(nvnDlssParametersSetInputColorSubrectangleBase, void, dlss_params_t *p, int x, int y) { p->base[DLSS_COLOR][0] = x; p->base[DLSS_COLOR][1] = y; }
NVN_NOPROTO(nvnDlssParametersSetDepthSubrectangleBase, void, dlss_params_t *p, int x, int y) { p->base[DLSS_DEPTH][0] = x; p->base[DLSS_DEPTH][1] = y; }
NVN_NOPROTO(nvnDlssParametersSetMotionVectorSubrectangleBase, void, dlss_params_t *p, int x, int y) { p->base[DLSS_MOTION][0] = x; p->base[DLSS_MOTION][1] = y; }
NVN_NOPROTO(nvnDlssParametersSetOutputSubrectangleBase, void, dlss_params_t *p, int x, int y) { p->base[DLSS_OUTPUT][0] = x; p->base[DLSS_OUTPUT][1] = y; }
NVN_NOPROTO(nvnDlssParametersSetBiasCurrentColorSubrectangleBase, void, dlss_params_t *p, int x, int y) { p->base[DLSS_BIAS][0] = x; p->base[DLSS_BIAS][1] = y; }
NVN_NOPROTO(nvnDlssParametersSetMotionVectorScale, void, dlss_params_t *p, float x, float y) { p->mv[0] = x; p->mv[1] = y; }
NVN_NOPROTO(nvnDlssParametersSetJitterOffset, void, dlss_params_t *p, float x, float y) { p->jitter[0] = x; p->jitter[1] = y; }
NVN_NOPROTO(nvnDlssParametersSetPreExposure, void, dlss_params_t *p, float e) { p->pre_exposure = e; }
NVN_NOPROTO(nvnDlssParametersSetHistoryReset, void, dlss_params_t *p, uint32_t on) { p->reset = on & 0xff; }   // an NVNboolean: only its low 8 bits are the guest's
NVN_NOPROTO(nvnDlssParametersSetEvaluationIndex, void, dlss_params_t *p, int i) { (void)p; (void)i; }   // which of the network's frames in flight: the replay runs them in order
NVN_NOPROTO(nvnCommandBufferEvaluateDlss, void, NVNcommandBuffer *c, const dlss_net_t *n, const dlss_params_t *p) {
    p_dlss *o = REC_SNAP(c, OP_DLSS, p_dlss, DLSS_TEXTURES);
    for (int k = 0; k < DLSS_TEXTURES; k++) {
        o->tex[k] = tex_snap(o, SNAP_OFF(p_dlss), k, p->tex[k], (uint64_t)__builtin_return_address(0));
        memcpy(o->base[k], p->base[k], sizeof o->base[k]);
    }
    o->net = n->serial; o->iw = p->iw; o->ih = p->ih; o->ow = n->b.w; o->oh = n->b.h; o->flags = n->b.flags;
    memcpy(o->mv, p->mv, sizeof o->mv); memcpy(o->jitter, p->jitter, sizeof o->jitter); o->pre_exposure = p->pre_exposure; o->reset = p->reset != 0;
}
// NVN2 push constants: (command buffer, block, byte offset, size, data). The bytes form a constant block of the graphics stages or of compute, which their shaders read
// as c[24] (DMSH_PUSH_BANK; NVN2 compute's own c0 layout starts with them, which the translator maps there). Donkey Kong Bananza's upscaler pushes (1 / w, 1 / h, w, h) of its
// target for its graphics passes, and two integer rectangles (source, destination) for its compute network. Block 1 + i holds stage i's buffer entries (dmsh_abi.h DMSH_PUSH_BLOCKS):
// compute's single stage reads block 1 (PRAGMATA: 16-byte {address, size} entries, 1 to 3 at offset 0, before its dispatches), at DMSH_PUSH_SIZE in c[24]; with it taken for
// block 0, PRAGMATA's persistent compute shaders spun on a work counter in the wrong buffer and the GPU never finished its first 3D frame. Graphics stage i reads block 1 + i
// through its own bank: PRAGMATA pushes its vertex stage's entries into block 1, its mesh stage's into block 2 and its pixel stage's into block 5. Blocks 2 to 5 were dropped,
// and the objects of its visibility buffer drew black
static void push_const(NVNcommandBuffer *c, int compute, uint64_t w, uint64_t off, uint64_t n, const void *data) {
    const uint64_t blocks = DMSH_PUSH_BLOCKS;   // NVN2 exposes 8 push constant blocks (0..7) for both graphics and compute
    if (w >= blocks) { static int once; if (!once++) LOG("[RED] %s push constants into block %llu (%#llx + %#llx): the host keeps %llu, dropped", compute ? "compute" : "graphics", (unsigned long long)w, (unsigned long long)off, (unsigned long long)n, (unsigned long long)blocks); return; }
    if (off + n > DMSH_PUSH_SIZE || !data) { static int k; if (k++ < 8) LOG("[RED] push constants at %#llx + %#llx: beyond the host's %#x-byte block, dropped", (unsigned long long)off, (unsigned long long)n, DMSH_PUSH_SIZE); return; }
    p_push_const *r = RECN(c, OP_PUSH_CONST, p_push_const, data, n); r->compute = (uint16_t)compute; r->offset = (uint16_t)(w * DMSH_PUSH_SIZE + off); r->size = (uint32_t)n; memcpy(r->data, data, n);
}
NVN_NOPROTO(nvnCommandBufferPushGraphicsConstants, void, NVNcommandBuffer *c, uint64_t w, uint64_t off, uint64_t n, const void *data) { push_const(c, 0, w, off, n, data); }
NVN_NOPROTO(nvnCommandBufferPushComputeConstants, void, NVNcommandBuffer *c, uint64_t w, uint64_t off, uint64_t n, const void *data) { push_const(c, 1, w, off, n, data); }
// The Deferred variants: the same arguments, data a pointer the driver reads only when it executes the command. NVN2's driver puts a token {block, offset, size, pointer} in the
// command buffer's control memory and reads the bytes when the queue processes the command buffer, at submit, then sends them as the immediate call does (upstream S2Arm's notes
// from Fire Emblem: Fortune's Weave's SDK 22, sdk+0x673810 / +0x673cc0 record, +0x6738a0 reads; the immediate call's arguments in the same order). The pointer is host memory as
// every other address here, so the record keeps it and the queue reads it at submit, on the submitting thread (nvn_queue.inc nq_push_ptr, which turns it into OP_PUSH_CONST): a game
// may record the command once and write the bytes before each submit, and write the next submit's right after this one. A GPU write earlier in the same submission is not seen, as on the console, where the bytes are read before the GPU runs the commands. The driver sends nothing for
// fewer than 4 bytes; here a block past the host's, a size outside 4 to DMSH_PUSH_SIZE, a range past its block or a null pointer is one red line for each call, and no record
static int g_push_ptr_red[2], g_push_ptr_seen[2];   // graphics, compute: refusals and calls, each logged once (t_push_deferred counts them)
static void push_const_ptr(NVNcommandBuffer *c, int compute, uint64_t w, uint64_t off, uint64_t n, const void *data) {
    const char *name = compute ? "nvnCommandBufferPushComputeConstantsDeferred" : "nvnCommandBufferPushGraphicsConstantsDeferred";
    const uint64_t blocks = DMSH_PUSH_BLOCKS;
    if (w >= blocks || n < 4 || n > DMSH_PUSH_SIZE || off > DMSH_PUSH_SIZE - n || !data) {
        if (!g_push_ptr_red[compute]++) LOG("[RED] %s(block %llu, offset %#llx, size %#llx, %p): outside the host's push constant blocks (%llu blocks of %#x bytes, 4 bytes at least), dropped",
            name, (unsigned long long)w, (unsigned long long)off, (unsigned long long)n, data, (unsigned long long)blocks, DMSH_PUSH_SIZE);
        return;
    }
    if (!g_push_ptr_seen[compute]++) LOG("%s: first call: block %llu, offset %#llx, size %#llx, bytes read at submit from %p", name, (unsigned long long)w, (unsigned long long)off, (unsigned long long)n, data);
    p_push_const_ptr *r = REC(c, OP_PUSH_CONST_PTR, p_push_const_ptr);
    r->compute = (uint16_t)compute; r->offset = (uint16_t)(w * DMSH_PUSH_SIZE + off); r->size = (uint32_t)n; r->src = (uint64_t)(uintptr_t)data;
}
NVN_NOPROTO(nvnCommandBufferPushGraphicsConstantsDeferred, void, NVNcommandBuffer *c, uint64_t w, uint64_t off, uint64_t n, const void *data) { push_const_ptr(c, 0, w, off, n, data); }
NVN_NOPROTO(nvnCommandBufferPushComputeConstantsDeferred, void, NVNcommandBuffer *c, uint64_t w, uint64_t off, uint64_t n, const void *data) { push_const_ptr(c, 1, w, off, n, data); }
// NVN2 command buffer modes Donkey Kong Bananza sets on every command buffer it begins: they tune how the GPU's front end runs the commands (whether compute may overlap the next
// work, how geometry is processed, how commands are recorded), not what they produce. The host records and replays every command in order on Metal, so none changes its result.
// Logged once each with the first value; open: what the values select on the console
// NVN2's driver writes the mode into the 3D class's SET_PROVOKING_VERTEX (method 0x1684: 0x800005a1 | mode << 16, PRAGMATA's sdk 0x60b690), where 0 is FIRST and 1 is LAST.
// Metal's flat interpolation takes the first vertex of each primitive, so FIRST is what the host draws; LAST has no Metal setting
NVN_NOPROTO(nvnCommandBufferSetProvokingVertexMode, void, NVNcommandBuffer *c, int mode) {
    (void)c; if (mode) { static int once; if (!once++) LOG("[RED] nvnCommandBufferSetProvokingVertexMode %d (the last vertex): Metal's flat values come from the first vertex", mode); }
}
// NVN2's driver writes the flag into 3D method 0x10b0, which the class headers list as a reserved software method (clb197.h, clc797.h: SET_RESERVED_SW_METHOD03) and the Tegra
// kernel driver handles as SET_BES_CROP_DEBUG4 (nvgpu gr_gp10b_set_bes_crop_debug4): bit 0 selects what a floating-point blend result that overflows becomes, infinity (0,
// CLAMP_FP_BLEND_TO_INF) or the format's largest finite value (1, CLAMP_FP_BLEND_TO_MAXVAL). Metal has no such setting: a blend result above a float target's range is stored
// as infinity, which is mode 0. Mode 1 would take a read of the target in every blending pixel shader to clamp the result there; no frame has been seen to differ (PRAGMATA
// sets 1; upstream 224ecb186)
NVN_NOPROTO(nvnCommandBufferSetFloatBlendClamp, void, NVNcommandBuffer *c, uint32_t to_max) {
    (void)c; if (to_max) { static int once; if (!once++) LOG("[RED] nvnCommandBufferSetFloatBlendClamp %u (a float blend result that overflows becomes the largest finite value): Metal stores infinity", to_max); }
}
NVN_NOPROTO(nvnCommandBufferSetRecordingMode, void, NVNcommandBuffer *c, int mode) { (void)c; ONCE_LOG("nvnCommandBufferSetRecordingMode %d: the host records every command buffer alike", mode); }
NVN_NOPROTO(nvnCommandBufferSetGeometryProcessingMode, void, NVNcommandBuffer *c, int mode) { (void)c; ONCE_LOG("nvnCommandBufferSetGeometryProcessingMode %d: no effect on Metal", mode); }
NVN_NOPROTO(nvnCommandBufferSetComputeWorkloadPriority, void, NVNcommandBuffer *c, int a, int b) { (void)c; ONCE_LOG("nvnCommandBufferSetComputeWorkloadPriority %d %d: Metal runs compute in submission order, with no priority", a, b); }
NVN_NOPROTO(nvnCommandBufferSetComputeOverlapMode, void, NVNcommandBuffer *c, int mode) { (void)c; ONCE_LOG("nvnCommandBufferSetComputeOverlapMode %d: the host runs compute in submission order", mode); }

// nvnProgramSetSampleShading (NVN 53+): whether the program's fragment shader runs once per sample of a multisampled target. Metroid Prime Remastered sets it on its programs
// (modes 0, 1 and 2, from CGraphicsDeviceContext's sample shading state). Metal has no such switch: a fragment function runs per sample when it reads the sample index ([[sample_id]],
// what PIXLD.MYINDEX translates to) or interpolates at a sample, and once per pixel otherwise, so the mode is not applied; on the single-sample targets met so far the two agree
NVN_NOPROTO(nvnProgramSetSampleShading, NVNboolean, NVNprogram *p, int mode) { (void)p; ONCE_LOG("nvnProgramSetSampleShading mode %d: Metal shades per sample only where the shader reads the sample index", mode); return 1; }

// ---------- Commands used by newer-SDK games (SMBW): most map onto existing record formats, the replay layer is unchanged ----------
// Singular / combined forms → plural / separate forms; state the replay layer does not have yet (conditional render, depth bounds, ...) is logged once and drawing continues (better to over-draw than to drop).
#include "../tex/nvn_deswizzle.h"

// Combined texture handle (texture id | sampler id << 20) is recorded into the texture slot as is: the replay layer takes the texture from the low 20 bits and the sampler from the high bits (nvn_mtl.m NVN_RB_SAMPT)
// One combined handle: recorded as the hardware lays the command out, the handle 16 bytes in, where Luigi's Mansion 3 patches it after recording (nvn_obj.h p_bind_tex1)
NVN(nvnCommandBufferBindTexture, void, NVNcommandBuffer *c, NVNshaderStage st, int i, NVNtextureHandle h) { st = st_host(st);
    int32_t tb = CB(c)->tex_base, sb = CB(c)->samp_base;
    if (tb || sb) { *REC(c, OP_BIND_TEX1, p_bind_tex1) = (p_bind_tex1){st, i, (uint64_t)h, tb, sb}; return; }
    p_bind_tex1 *r = rec(c, OP_BIND_TEX1, offsetof(p_bind_tex1, tbase)); r->stage = st | BIND_TEX1_NOBASE; r->slot = i; r->h = (uint64_t)h;   // no bases: the record ends after h
}
_Static_assert(offsetof(p_bind_tex1, h) == 8, "a single texture bind keeps its handle 16 bytes into the record (8 of header)");
NVN(nvnCommandBufferBindTextures, void, NVNcommandBuffer *c, NVNshaderStage st, int first, int n, const NVNtextureHandle *h) { st = st_host(st); bind_handles(c, OP_BIND_TEX, st, first, n, (const uint64_t *)h); }
// "Deferred" binding: the GPU reads the handles h points to when it executes this command, not at recording. The per-texture binding of The Legend of Zelda: Breath of the Wild's engine (main+0xec2e64) always uses it,
//   passing the address of the handle field in the texture sampler object with a count of 1; command blocks are recorded once and submitted repeatedly, and the handle is written / replaced afterwards. The host used to copy the handles at recording (mostly 0),
//   so every texture of the deferred lighting composite became the dummy texture 0 and the whole 3D picture was black. The address is recorded and the replay layer reads it when it reads the record (bh_fresh)
NVN_NOPROTO(nvnCommandBufferBindTexturesDeferred, void, NVNcommandBuffer *c, NVNshaderStage st, int first, int n, const NVNtextureHandle *h) { st = st_host(st);
    p_bind_handles *r = bind_handles_ex(c, OP_BIND_TEX, st, first, n, (const uint64_t *)h, 0);
    if (r && h) { r->defer = 1; r->src = (uint64_t)(uintptr_t)h; }
    if (CB(c)->tex_base || CB(c)->samp_base) ONCE_LOG("[RED] deferred-bound handles are read only at replay: the numbering base of this command buffer's bound descriptor pools is not added (pools %d / %d)", CB(c)->tex_base, CB(c)->samp_base);
}
NVN(nvnCommandBufferBindImage, void, NVNcommandBuffer *c, NVNshaderStage st, int i, NVNimageHandle h) { st = st_host(st); uint64_t v = (uint64_t)h; bind_handles(c, OP_BIND_IMG, st, i, 1, &v); }
NVN(nvnCommandBufferBindVertexBuffer, void, NVNcommandBuffer *c, int i, NVNbufferAddress a, size_t n) { NVNbufferRange r = {a, n}; h_nvnCommandBufferBindVertexBuffers(c, i, 1, &r); }

// Draws
NVN(nvnCommandBufferDrawElements, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, NVNindexType it, int n, NVNbufferAddress ib) { h_nvnCommandBufferDrawElementsInstanced(c, pr, it, n, ib, 0, 0, 1); }
NVN(nvnCommandBufferDrawElementsBaseVertex, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, NVNindexType it, int n, NVNbufferAddress ib, int bv) { h_nvnCommandBufferDrawElementsInstanced(c, pr, it, n, ib, bv, 0, 1); }
NVN(nvnCommandBufferDrawArraysInstanced, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, int first, int n, int bi, int inst) {
    rec_draw(c, (p_draw){pr, first, n, inst, bi});
}
// Indirect, as DrawArraysIndirect: the record at ind is read by the GPU (nvn_mtl.m draw)
// Indirect-count multi-draws (Monster Hunter Rise's GPU-driven scene: compute culling writes the draw records and a u32 count, then up to max draws are made from them; 1–49 per call,
// stride 20, the records and counts in its sparse virtual pool). Metal has no draw count read by the GPU, so small multi-draws become max ordinary indirect draws that carry the count's address
// and their index. A large call records the range once. Replay masks the argument records on the GPU, zeros past the count (nvn_mtl.m mdx_run). Both used to be empty, and the whole scene stayed undrawn
enum { MDI_INLINE = 1024 };  // larger calls keep the range in a single record
NVN(nvnCommandBufferMultiDrawElementsIndirectCount, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, NVNindexType it, NVNbufferAddress ib, NVNbufferAddress ind, NVNbufferAddress cnt, int max, ptrdiff_t stride) {
    if (max > MDI_INLINE) { *REC(c, OP_MULTI_DRAW, p_multi_draw) = (p_multi_draw){ind, cnt, ib, stride, max, pr, it}; return; }
    for (int i = 0; i < max; i++) rec_draw_idx(c, (p_draw_idx){pr, it, 0, 0, 0, 1, ib, ind + (uint64_t)i * (uint64_t)stride, cnt, i});
}
NVN(nvnCommandBufferMultiDrawArraysIndirectCount, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, NVNbufferAddress ind, NVNbufferAddress cnt, int max, ptrdiff_t stride) {
    if (max > MDI_INLINE) { *REC(c, OP_MULTI_DRAW, p_multi_draw) = (p_multi_draw){ind, cnt, 0, stride, max, pr, -1}; return; }
    for (int i = 0; i < max; i++) rec_draw(c, (p_draw){pr, 0, 0, 1, 0, ind + (uint64_t)i * (uint64_t)stride, cnt, i});
}
// Whether the host can read n bytes at a guest address: outside a sparse virtual pool always; inside one only where pages are mapped (nvn_mtl.m reads multi-draw counts there)
int nvn_host_readable(uint64_t a, uint64_t n) {
    if (!n) return 1;
    if (a + n < a) return 0;
    uintptr_t vlo = 0, vhi = 0; int any = 0;
    if (vp_bounds_snap(&vlo, &vhi, &any)) {
        if (!any || a + n <= vlo || a >= vhi) return 1;
    }
    int ok = 1; pthread_mutex_lock(&g_vp_mu);
    for (int k = 0; k < g_nvp && ok; k++) {
        const struct vpool *v = g_vp[k];
        uint64_t base = (uint64_t)(uintptr_t)v->base, end = base + v->len;
        if (a + n <= base || a >= end) continue;
        uint64_t lo_in = a > base ? a - base : 0;
        uint64_t hi_in = (a + n < end ? a + n : end) - base;
        int covered = 0;
        for (int r = 0; r < v->nrun; r++) if (lo_in >= v->run[r].lo && hi_in <= v->run[r].hi) { covered = 1; break; }
        if (!covered) ok = 0;
    }
    pthread_mutex_unlock(&g_vp_mu); return ok;
}
// Sparse virtual addresses alias physical pools, so guest ranges alone cannot
// prove copy independence.
int nvn_sparse_alias(uint64_t lo, uint64_t hi) {
    if (hi <= lo) return 0;
    uintptr_t vlo = 0, vhi = 0; int any = 0;
    if (vp_bounds_snap(&vlo, &vhi, &any)) {
        if (!any || hi <= vlo || lo >= vhi) return 0;
    }
    int r = 0; pthread_mutex_lock(&g_vp_mu);
    for (int k = 0; k < g_nvp && !r; k++) { const struct vpool *v = g_vp[k];
        uint64_t base = (uint64_t)(uintptr_t)v->base;
        r = lo < base + v->len && base < hi;
    }
    pthread_mutex_unlock(&g_vp_mu); return r;
}
// Textures of a sparse pool, read through its page table (see the sparse pools above): whether a pool is one, a copy of a texture's bytes (unmapped pages read as 0; → bytes not mapped),
// whether its content may have changed since an upload (a mapping in its range newer than gen, or a physical page behind it written after the dirty-page stamp), and the write
// protection of the physical pages behind it (taken before an upload, as for any packaged texture)
static struct vpool *vpool_at(const void *pool, uint64_t a) {   // caller holds g_vp_mu
    struct vpool *v = pool ? ((const pool_t *)pool)->vp : NULL;
    return v && a >= (uint64_t)(uintptr_t)v->base && a < (uint64_t)(uintptr_t)v->base + v->size ? v : NULL;
}
int nvn_sparse_pool(const void *pool) { return pool && ((const pool_t *)pool)->vp; }   // no lock: set at Initialize, cleared at the first mapping (an aliased pool) or Finalize; called per texture lookup
uint64_t nvn_sparse_gen(void) { return atomic_load(&g_vp_gen); }
uint64_t nvn_sparse_copy(const void *pool, void *dst, uint64_t a, uint64_t n) {
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_at(pool, a); uint64_t miss = 0;
    if (!v) { pthread_mutex_unlock(&g_vp_mu); memset(dst, 0, n); return n; }
    // Pages whose physical pages follow one another are copied as one run (dm_copy_big: 64 KB and more through the SME unit), not 4 KB at a time
    for (uint64_t p = 0, o = a - (uint64_t)(uintptr_t)v->base; p < n;) {
        uint64_t at = o + p, k = 0x1000 - (at & 0xFFF); if (k > n - p) k = n - p;
        const vpte *e = at < v->size ? vpt_get(v, at) : NULL;
        if (e && e->phys) {
            const uint8_t *s = e->phys + (at & 0xFFF);
            for (uint64_t q; p + k < n && (q = o + p + k) < v->size;) {   // q: page-aligned from the second page on
                const vpte *f = vpt_get(v, q); if (!f || f->phys != s + k) break;
                k += n - p - k < 0x1000 ? n - p - k : 0x1000;
            }
            dm_copy_big((uint8_t *)dst + p, s, k, DMC_SPARSE);
        } else { memset((uint8_t *)dst + p, 0, k); miss += k; }
        p += k;
    }
    pthread_mutex_unlock(&g_vp_mu); return miss;
}
// Runs of consecutive physical pages behind [a, a+n): fn on each (nonzero stops the walk and is returned), or 1 at the first page mapped after gen (gen ~0 = do not look).
// run_buffer_range and run_backing_hits get the bytes of [a, a+n) alone, not the rest of its first and last page
static int run_written(const uint8_t *p, uint64_t n, uint64_t stamp);
static int run_buffer_range(const uint8_t *p, uint64_t n, uint64_t arg) { ((nvn_buffer_range_fn)(uintptr_t)arg)((uint64_t)(uintptr_t)p, n); return 0; }
static int run_backing_hits(const uint8_t *p, uint64_t n, uint64_t arg) { return ((nvn_buffer_range_test)(uintptr_t)arg)((uint64_t)(uintptr_t)p, n); }
static int vpt_walk_locked(const struct vpool *v, uint64_t a, uint64_t n, uint64_t gen, int (*fn)(const uint8_t *, uint64_t, uint64_t), uint64_t arg) {
    int r = 0;
    const uint8_t *rs = NULL, *re = NULL; uint64_t o = a - (uint64_t)(uintptr_t)v->base;
    uint64_t end = n > v->size - o ? v->size : o + n;
    for (uint64_t at = o & ~0xFFFull; at < end && !r; at += 0x1000) {
        const vpte *e = vpt_get(v, at);
        if (!e) { at |= (2u << 20) - 1; at -= 0xFFF; continue; }   // a leaf never mapped: skip its 2 MB
        if (gen != ~0ull && e->gen > gen) { r = 1; break; }
        if (!e->phys) continue;
        uint64_t b = 0, k = 0x1000;
        if (fn == run_buffer_range || fn == run_backing_hits) { if (at < o) b = o - at; if (k > end - at) k = end - at; }
        if (rs && e->phys + b == re) { re += k - b; continue; }
        if (rs) r = fn(rs, (uint64_t)(re - rs), arg);
        rs = e->phys + b; re = e->phys + k;
    }
    if (!r && rs) r = fn(rs, (uint64_t)(re - rs), arg);
    return r;
}
static int vpt_walk(const void *pool, uint64_t a, uint64_t n, uint64_t gen, int (*fn)(const uint8_t *, uint64_t, uint64_t), uint64_t arg) {
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_at(pool, a);
    int r = v ? vpt_walk_locked(v, a, n, gen, fn, arg) : 1;
    pthread_mutex_unlock(&g_vp_mu); return r;
}
// Physical backing ranges written by a GPU copy/fill through [addr, addr+size). Caller does not hold g_vp_mu.
void nvn_buffer_write_ranges(uint64_t addr, uint64_t size, nvn_buffer_range_fn fn) {
    if (!size || !fn) return;
    uintptr_t vlo = 0, vhi = 0; int any = 0;
    if (vp_bounds_snap(&vlo, &vhi, &any) && (!any || addr >= vhi || (size <= UINT64_MAX - addr && addr + size <= vlo))) return;
    uint64_t hi = size > UINT64_MAX - addr ? UINT64_MAX : addr + size;
    pthread_mutex_lock(&g_vp_mu);
    for (int i = 0; i < g_nvp; i++) {
        const struct vpool *v = g_vp[i]; uint64_t base = (uint64_t)(uintptr_t)v->base, end = base + v->len;
        if (addr >= end || hi <= base) continue;
        uint64_t lo_in = addr > base ? addr : base, hi_in = hi < end ? hi : end;
        vpt_walk_locked(v, lo_in, hi_in - lo_in, ~0ull, run_buffer_range, (uint64_t)(uintptr_t)fn);
    }
    pthread_mutex_unlock(&g_vp_mu);
}
// Whether [lo, hi) overlaps any sparse virtual reservation OR any physical backing range mapped into a sparse virtual pool.
int nvn_sparse_read_alias(uint64_t lo, uint64_t hi) {
    if (hi <= lo) return 0;
    uintptr_t vlo = 0, vhi = 0; int any = 0;
    if (vp_bounds_snap(&vlo, &vhi, &any) && !any) return 0;
    int r = 0;
    pthread_mutex_lock(&g_vp_mu);
    for (int k = 0; k < g_nvp && !r; k++) {
        const struct vpool *v = g_vp[k];
        uint64_t base = (uint64_t)(uintptr_t)v->base, end = base + v->len;
        if (lo < end && base < hi) { r = 1; break; }
        // Check mapped physical runs via the page table only when a physical page could intersect [lo, hi)
        if (!v->nrun) continue;
        for (int ri = 0; ri < v->nrun && !r; ri++) {
            uint64_t o0 = v->run[ri].lo & ~0xFFFull, o1 = v->run[ri].hi;
            for (uint64_t at = o0; at < o1 && !r; at += 0x1000) {
                const vpte *e = vpt_get(v, at);
                if (!e) { at |= (2u << 20) - 1; at -= 0xFFF; continue; }
                if (!e->phys) continue;
                uint64_t p0 = (uint64_t)(uintptr_t)e->phys, p1 = p0 + 0x1000;
                if (lo < p1 && p0 < hi) { r = 1; break; }
            }
        }
    }
    pthread_mutex_unlock(&g_vp_mu);
    return r;
}
// If [addr, addr+size) lies wholly inside a single contiguous mapped physical run of one sparse pool, return its physical start; else 0.
uint64_t nvn_sparse_backing_span(uint64_t addr, uint64_t size) {
    if (!addr || !size || size > UINT64_MAX - addr) return 0;
    uintptr_t vlo = 0, vhi = 0; int any = 0;
    if (vp_bounds_snap(&vlo, &vhi, &any) && (!any || addr >= vhi || addr + size <= vlo)) return addr;
    uint64_t out = addr;
    pthread_mutex_lock(&g_vp_mu);
    for (int i = 0; i < g_nvp; i++) {
        const struct vpool *v = g_vp[i]; uint64_t base = (uint64_t)(uintptr_t)v->base, end = base + v->len;
        if (addr >= end || addr + size <= base) continue;
        out = 0;
        if (addr >= base && size <= end - addr && size <= v->size - (addr - base)) {
            uint64_t o = addr - base, off = 0, start = 0; int ok = 1;
            while (off < size) {
                uint64_t at = o + off, k = 0x1000 - (at & 0xFFF); if (k > size - off) k = size - off;
                const vpte *e = vpt_get(v, at);
                if (!e || !e->phys) { ok = 0; break; }
                uint64_t p = (uint64_t)(uintptr_t)(e->phys + (at & 0xFFF));
                if (!off) start = p;
                else if (p != start + off) { ok = 0; break; }
                off += k;
            }
            if (ok) out = start;
        }
        break;
    }
    pthread_mutex_unlock(&g_vp_mu);
    return out;
}
int nvn_sparse_backing_address_hits(uint64_t a, uint64_t n, nvn_buffer_range_test hits) {
    if (!n || !hits) return 0;
    uint64_t hi = n > UINT64_MAX - a ? UINT64_MAX : a + n;
    uintptr_t vlo = 0, vhi = 0; int any = 0;
    if (vp_bounds_snap(&vlo, &vhi, &any) && (!any || a >= vhi || hi <= vlo)) return 0;
    int found = 0;
    pthread_mutex_lock(&g_vp_mu);
    for (int i = 0; i < g_nvp && !found; i++) {
        const struct vpool *v = g_vp[i]; uint64_t base = (uint64_t)(uintptr_t)v->base, end = base + v->len;
        if (a >= end || hi <= base) continue;
        uint64_t lo_in = a > base ? a : base, hi_in = hi < end ? hi : end;
        found = vpt_walk_locked(v, lo_in, hi_in - lo_in, ~0ull, run_backing_hits, (uint64_t)(uintptr_t)hits);
    }
    pthread_mutex_unlock(&g_vp_mu);
    return found;
}
static _Thread_local const void *t_rw_span;   // the dirty tracker's range of the last run (nvn_dirty_since_cached)
static int run_written(const uint8_t *p, uint64_t n, uint64_t stamp) { return nvn_dirty_since_cached(&t_rw_span, p, n, stamp); }
static int run_protect(const uint8_t *p, uint64_t n, uint64_t unused) { (void)unused; nvn_dirty_protect_tag(p, n, NVN_WP_SPARSE); return 0; }
int nvn_sparse_since(const void *pool, uint64_t a, uint64_t n, uint64_t gen, uint64_t stamp) { return vpt_walk(pool, a, n, gen, run_written, stamp); }
int nvn_sparse_mapped(const void *pool, uint64_t a, uint64_t n) {   // every page of [a, a+n) has memory behind it
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_at(pool, a); int ok = v != NULL;
    uint64_t o0 = v ? a - (uint64_t)(uintptr_t)v->base : 0;
    if (ok && (n > v->size - o0)) ok = 0;
    for (uint64_t o = o0 & ~0xFFFull, end = o0 + n; ok && o < end; o += 0x1000) { const vpte *e = o < v->size ? vpt_get(v, o) : NULL; ok = e && e->phys; }
    pthread_mutex_unlock(&g_vp_mu); return ok;
}
void nvn_sparse_protect(const void *pool, uint64_t a, uint64_t n) { vpt_walk(pool, a, n, ~0ull, run_protect, 0); }
static int run_protect_tile(const uint8_t *p, uint64_t n, uint64_t unused) { (void)unused; nvn_dirty_protect_sparse(p, n); return 0; }
void nvn_sparse_protect_tile(const void *pool, uint64_t a, uint64_t n) { vpt_walk(pool, a, n, ~0ull, run_protect_tile, 0); }
// The physical memory behind the 64 KB tile at a: its first page when all 16 are mapped and consecutive, NULL otherwise (nvn_mtl.m keys shared sparse tiles by it, sp_share)
const uint8_t *nvn_sparse_tile_phys(const void *pool, uint64_t a) {
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_at(pool, a); const uint8_t *p = NULL;
    uint64_t o = v ? a - (uint64_t)(uintptr_t)v->base : 0;
    if (v && !(o & 0xFFFF) && o + 65536 <= v->size) {
        const vpte *e = vpt_get(v, o); p = e ? e->phys : NULL;
        for (uint64_t k = 1; p && k < 16; k++) { const vpte *f = vpt_get(v, o + (k << 12)); if (!f || f->phys != p + (k << 12)) p = NULL; }
    }
    pthread_mutex_unlock(&g_vp_mu); return p;
}
// A sparse pool's mapping requests, for a placement sparse texture (nvn_mtl.m sparse_look): walking a texture's pages at each look took half of the submit thread's time in Mario Kart World, held
// g_vp_mu against the game's own mapping calls, and the dirty-page generation it was gated on moves with any guest write. The log starts at the first call. How many requests the pool has had
// (no lock, called at each look of a texture)
uint64_t nvn_sparse_log_seq(const void *pool) {
    struct vpool *v = pool ? ((const pool_t *)pool)->vp : NULL; if (!v) return 0;
    if (!v->log) { pthread_mutex_lock(&g_vp_mu); if (!v->log && !(v->log = calloc(VLOG_N, sizeof *v->log))) die("sparse pool change log allocation failed"); pthread_mutex_unlock(&g_vp_mu); }
    return atomic_load_explicit(&v->nlog, memory_order_acquire);
}
// The requests from number *seq on as guest address ranges (lo, hi pairs, at most max); *seq moves past them. -1 when the log no longer holds them or there are more than max: scan the texture
int nvn_sparse_log_read(const void *pool, uint64_t *seq, uint64_t (*out)[2], int max) {
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = pool ? ((const pool_t *)pool)->vp : NULL; int n = 0;
    uint64_t end = v ? atomic_load_explicit(&v->nlog, memory_order_relaxed) : 0;
    if (!v || !v->log || end - *seq > VLOG_N || end - *seq > (uint64_t)max) n = -1;
    else for (uint64_t k = *seq; k < end; k++, n++) { const struct vlog_ent *e = &v->log[k % VLOG_N]; out[n][0] = (uint64_t)(uintptr_t)v->base + e->off; out[n][1] = out[n][0] + e->len; }
    *seq = end;
    pthread_mutex_unlock(&g_vp_mu); return n;
}
// The change log for a whole sparse texture (nvn_mtl.m pkg_sparse_clean, DM_NVN_SPARSE_LOG; ported from S2Arm de791716, Apache-2.0). Its check walked every page of the texture each
// submission the dirty clock or the mapping generation moved (nvn_sparse_since), and both move every frame in a game that streams: about 1.4 M pages for one of Mario Kart World's
// terrain arrays, about half of the submit thread there in S2Arm's measurement. Now a clean walk also hands back the runs of physical memory behind the texture and where the pool's
// log stood (read in the same hold of g_vp_mu as the walk, so a mapping made after the walk is in the log past that point); while no later request overlaps the texture, the runs are all
// there is to look at: whether the CPU wrote them (nvn_dirty_since_last).
// As nvn_sparse_since (1: a page mapped after gen or a run written after stamp, or not a sparse pool), with the runs in out (at most max; *nout -1 when there are more, or when the walk
// stopped early), and the pool's id and log position in *id and *seq. The log starts here if no texture asked for it before
static _Thread_local const void *t_rl_span;   // as t_rw_span, for nvn_sparse_since_runs
int nvn_sparse_since_runs(const void *pool, uint64_t a, uint64_t n, uint64_t gen, uint64_t stamp, uint64_t (*out)[2], int max, int *nout, uint64_t *id, uint64_t *seq) {
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_at(pool, a); int r = 0, k = 0;
    if (!v) { pthread_mutex_unlock(&g_vp_mu); *nout = -1; *id = 0; *seq = 0; return 1; }
    if (!v->log && !(v->log = calloc(VLOG_N, sizeof *v->log))) die("sparse pool change log allocation failed");
    *id = v->id; *seq = atomic_load_explicit(&v->nlog, memory_order_relaxed);   // vpt_set adds to the log under g_vp_mu too
    const uint8_t *rs = NULL, *re = NULL; uint64_t o = a - (uint64_t)(uintptr_t)v->base;
    uint64_t end = n > v->size - o ? v->size : o + n;
    for (uint64_t at = o & ~0xFFFull; at < end && !r; at += 0x1000) {
        const vpte *e = vpt_get(v, at);
        if (!e) { at |= (2u << 20) - 1; at -= 0xFFF; continue; }   // a leaf never mapped: skip its 2 MB
        if (e->gen > gen) { r = 1; break; }
        if (!e->phys) continue;
        if (rs && e->phys == re) { re += 0x1000; continue; }
        if (rs) { r = nvn_dirty_since_last(&t_rl_span, rs, (uint64_t)(re - rs), stamp); if (k >= 0) { if (k == max) k = -1; else { out[k][0] = (uint64_t)(uintptr_t)rs; out[k][1] = (uint64_t)(re - rs); k++; } } }
        rs = e->phys; re = rs + 0x1000;
    }
    if (!r && rs) { r = nvn_dirty_since_last(&t_rl_span, rs, (uint64_t)(re - rs), stamp); if (k >= 0) { if (k == max) k = -1; else { out[k][0] = (uint64_t)(uintptr_t)rs; out[k][1] = (uint64_t)(re - rs); k++; } } }
    pthread_mutex_unlock(&g_vp_mu); *nout = r ? -1 : k; return r;
}
// Whether a mapping request since *seq overlaps [a, a+n) of the pool the texture's runs were read from (id): 1 = one does, or the log no longer holds them all (more than VLOG_N), or the
// pool is not that one any more (finalized; another pool over the same object, whose log counts again from 0), or a is outside it: walk the texture again. 0 = none, and *seq moves to the
// log's end. Reads the pool object only as nvn_sparse_since does, for a texture being resolved now: nothing here keeps a pool pointer to read later (NXNative 6d0ee04ac's rule)
int nvn_sparse_log_hit(const void *pool, uint64_t id, uint64_t *seq, uint64_t a, uint64_t n) {
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_at(pool, a); int hit = 1;
    if (v && v->id == id && v->log) {
        uint64_t end = atomic_load_explicit(&v->nlog, memory_order_relaxed), lo = a - (uint64_t)(uintptr_t)v->base;
        if (end - *seq <= VLOG_N) { hit = 0;
            for (uint64_t k = *seq; k < end && !hit; k++) { const struct vlog_ent *e = &v->log[k % VLOG_N]; hit = e->off < lo + n && lo < e->off + e->len; }
            if (!hit) *seq = end; }
    }
    pthread_mutex_unlock(&g_vp_mu); return hit;
}
// One tile of a placement sparse texture (nvn_mtl.m sparse_sync) in one walk: bit 0 every page of [a, a+n) has memory behind it, bit 1 a mapping in it is newer than gen or a physical
// page behind it was written after the dirty-page stamp. -1 outside a sparse pool
int nvn_sparse_tile_state(const void *pool, uint64_t a, uint64_t n, uint64_t gen, uint64_t stamp) {
    pthread_mutex_lock(&g_vp_mu); struct vpool *v = vpool_at(pool, a);
    if (!v) { pthread_mutex_unlock(&g_vp_mu); return -1; }
    int all = 1, chg = 0; const uint8_t *rs = NULL, *re = NULL;
    for (uint64_t o = (a - (uint64_t)(uintptr_t)v->base) & ~0xFFFull, end = a - (uint64_t)(uintptr_t)v->base + n; o < end; o += 0x1000) {
        const vpte *e = o < v->size ? vpt_get(v, o) : NULL;
        if (e && e->gen > gen) chg = 1;
        if (!e || !e->phys) { all = 0; continue; }
        if (rs && e->phys == re) { re += 0x1000; continue; }
        if (rs && !chg) chg = nvn_dirty_since(rs, (uint64_t)(re - rs), stamp);
        rs = e->phys; re = rs + 0x1000;
    }
    if (rs && !chg) chg = nvn_dirty_since(rs, (uint64_t)(re - rs), stamp);
    pthread_mutex_unlock(&g_vp_mu); return all | chg << 1;
}
NVN(nvnCommandBufferDrawElementsIndirect, void, NVNcommandBuffer *c, NVNdrawPrimitive pr, NVNindexType it, NVNbufferAddress ib, NVNbufferAddress ind) {
    rec_draw_idx(c, (p_draw_idx){pr, it, 0, 0, 0, 1, ib, ind});
}

// Viewport / scissor / depth range: single and multiple forms
NVN(nvnCommandBufferSetViewport, void, NVNcommandBuffer *c, int x, int y, int w, int h) { float v[4] = {(float)x, (float)y, (float)w, (float)h}; h_nvnCommandBufferSetViewports(c, 0, 1, v); }
NVN(nvnCommandBufferSetScissors, void, NVNcommandBuffer *c, int first, int n, const int *r) {
    if (n <= 0 || !r) return;
    if (first == 0 && n >= 1) h_nvnCommandBufferSetScissor(c, r[0], r[1], r[2], r[3]);
    if (first > 0 || n > 1) ONCE_LOG("SetScissors first=%d n=%d: the host uses only index 0", first, n);
}
NVN(nvnCommandBufferSetDepthRanges, void, NVNcommandBuffer *c, int first, int n, const float *r) {
    if (n <= 0 || !r) return;
    if (first == 0 && n >= 1) h_nvnCommandBufferSetDepthRange(c, r[0], r[1]);
    if (first > 0 || n > 1) ONCE_LOG("SetDepthRanges first=%d n=%d: the host uses only index 0", first, n);
}

// GPU value write: ReportValue = write a 32-bit value to the address when this point is reached (the replay layer's event write, applied on completion)
NVN(nvnCommandBufferReportValue, void, NVNcommandBuffer *c, uint32_t v, NVNbufferAddress a) {
    uint8_t *p = cmd_alloc(CB(c), 24); put_hdr(p, OP_SIGNAL_EVENT, 24);
    volatile uint32_t *val = (volatile uint32_t *)(uintptr_t)a; uint32_t mm = NVN_EVENT_SIGNAL_MODE_WRITE;
    memcpy(p + 8, &val, 8); memcpy(p + 16, &mm, 4); memcpy(p + 20, &v, 4);
}
// Clear a buffer to a 32-bit value: one OP_CLEAR_BUF record, filled in order within the submission at replay (fillBuffer when all bytes match, otherwise copied from a pattern buffer)
NVN(nvnCommandBufferClearBuffer, void, NVNcommandBuffer *c, NVNbufferAddress a, size_t n, uint32_t v) { *REC(c, OP_CLEAR_BUF, p_clear_buf) = (p_clear_buf){a, n, v, 0}; }

// ---------- NVN2's DirtyTileMap (upstream 6374effa88) ----------
// Hardware fast-clear tile compression query (SDK 20.5.15 sdk+0x5d3a30..0x5d4130): Metal exposes no hardware fast-clear
// metadata, so conservatively report every tile in the region as dirty and write the tile count to stats[0].
typedef struct {
    const NVNtexture *tex;
    NVNtextureHandle handle;
    NVNcopyRegion region;
    uint32_t clear_mask;
    uint32_t const_table_size;
    NVNbufferAddress dst_addr;
    uint32_t row_stride;
    uint32_t slice_stride;
    NVNbufferAddress stats_addr;
    NVNbufferAddress const_table_addr;
    NVNbufferAddress const_table_extra;
    uint32_t const_table_count;
    uint32_t tile_w;
    uint32_t tile_h;
    uint32_t input_flags;
    uint32_t depth_mask;
    uint32_t stencil_mask;
    uint8_t expand[4];
} dirty_tile_params_t;
_Static_assert(sizeof(dirty_tile_params_t) <= 128, "dirty_tile_params_t exceeds NVNdirtyTileMapParameters storage");

NVN_NOPROTO(nvnDirtyTileMapParametersSetDefaults, void, dirty_tile_params_t *p) {
    memset(p, 0, sizeof *p);
    p->const_table_count = 1;
    p->tile_w = 16;
    p->tile_h = 16;
}
NVN_NOPROTO(nvnDirtyTileMapParametersSetTexture, void, dirty_tile_params_t *p, const NVNtexture *t, NVNtextureHandle h, const NVNcopyRegion *r) {
    p->tex = t; p->handle = h; if (r) p->region = *r;
}
NVN_NOPROTO(nvnDirtyTileMapParametersGetTexture, void, const dirty_tile_params_t *p, const NVNtexture **t, NVNtextureHandle *h, NVNcopyRegion *r) {
    if (t) *t = p->tex; if (h) *h = p->handle; if (r) *r = p->region;
}
NVN_NOPROTO(nvnDirtyTileMapParametersSetInputs, void, dirty_tile_params_t *p, uint32_t flags, uint32_t clear_mask, uint32_t tw, uint32_t th) {
    p->input_flags = flags; p->clear_mask = clear_mask; p->tile_w = tw; p->tile_h = th;
}
NVN_NOPROTO(nvnDirtyTileMapParametersGetInputs, void, const dirty_tile_params_t *p, uint32_t *flags, uint32_t *clear_mask, uint32_t *tw, uint32_t *th) {
    if (flags) *flags = p->input_flags; if (clear_mask) *clear_mask = p->clear_mask; if (tw) *tw = p->tile_w; if (th) *th = p->tile_h;
}
NVN_NOPROTO(nvnDirtyTileMapParametersSetOutputs, void, dirty_tile_params_t *p, NVNbufferAddress dst, uint32_t row_stride, uint32_t slice_stride, NVNbufferAddress stats) {
    p->dst_addr = dst; p->row_stride = row_stride; p->slice_stride = slice_stride; p->stats_addr = stats;
}
NVN_NOPROTO(nvnDirtyTileMapParametersGetOutputs, void, const dirty_tile_params_t *p, NVNbufferAddress *dst, uint32_t *row_stride, uint32_t *slice_stride, NVNbufferAddress *stats) {
    if (dst) *dst = p->dst_addr; if (row_stride) *row_stride = p->row_stride; if (slice_stride) *slice_stride = p->slice_stride; if (stats) *stats = p->stats_addr;
}
NVN_NOPROTO(nvnDirtyTileMapParametersSetDepthStencilMask, void, dirty_tile_params_t *p, uint32_t dmask, uint32_t smask) {
    p->depth_mask = dmask; p->stencil_mask = smask;
}
NVN_NOPROTO(nvnDirtyTileMapParametersGetDepthStencilMask, void, const dirty_tile_params_t *p, uint32_t *dmask, uint32_t *smask) {
    if (dmask) *dmask = p->depth_mask; if (smask) *smask = p->stencil_mask;
}
NVN_NOPROTO(nvnDirtyTileMapParametersSetExpandFootprint, void, dirty_tile_params_t *p, uint8_t l, uint8_t r, uint8_t t, uint8_t b) {
    p->expand[0] = l; p->expand[1] = r; p->expand[2] = t; p->expand[3] = b;
}
NVN_NOPROTO(nvnDirtyTileMapParametersGetExpandFootprint, void, const dirty_tile_params_t *p, uint8_t *l, uint8_t *r, uint8_t *t, uint8_t *b) {
    if (l) *l = p->expand[0]; if (r) *r = p->expand[1]; if (t) *t = p->expand[2]; if (b) *b = p->expand[3];
}
NVN_NOPROTO(nvnDirtyTileMapParametersSetConstantColorTable, void, dirty_tile_params_t *p, NVNbufferAddress addr, uint32_t sz, uint32_t cnt, NVNbufferAddress extra) {
    p->const_table_addr = addr; p->const_table_size = sz; p->const_table_count = cnt; p->const_table_extra = extra;
}
NVN_NOPROTO(nvnDirtyTileMapParametersGetConstantColorTable, void, const dirty_tile_params_t *p, NVNbufferAddress *addr, uint32_t *sz, uint32_t *cnt, NVNbufferAddress *extra) {
    if (addr) *addr = p->const_table_addr; if (sz) *sz = p->const_table_size; if (cnt) *cnt = p->const_table_count; if (extra) *extra = p->const_table_extra;
}
NVN_NOPROTO(nvnCommandBufferComputeDirtyTileMapEx, void, NVNcommandBuffer *c, const dirty_tile_params_t *p) {
    if (!c || !p) return;
    uint32_t tw = p->tile_w ? p->tile_w : 16, th = p->tile_h ? p->tile_h : 16;
    uint32_t w = p->region.width > 0 ? (uint32_t)p->region.width : 0;
    uint32_t h = p->region.height > 0 ? (uint32_t)p->region.height : 0;
    uint32_t d = p->region.depth > 1 ? (uint32_t)p->region.depth : 1;
    uint32_t tx = w ? (w + tw - 1) / tw : 0, ty = h ? (h + th - 1) / th : 0;
    int bit_packed = (p->input_flags & 1u) != 0;
    uint32_t row_stride = p->row_stride ? p->row_stride : (bit_packed ? (tx + 7) / 8 : tx);
    uint64_t total_bytes = d > 1 ? (uint64_t)(p->slice_stride ? p->slice_stride : row_stride * ty) * d : (uint64_t)row_stride * ty;
    if (p->dst_addr && total_bytes)
        *REC(c, OP_CLEAR_BUF, p_clear_buf) = (p_clear_buf){p->dst_addr, total_bytes, bit_packed ? 0xffffffffu : 0x01010101u, 0};
    if (p->stats_addr) {
        uint32_t count = tx * ty * d;
        *REC(c, OP_CLEAR_BUF, p_clear_buf) = (p_clear_buf){p->stats_addr, 4, count, 0};
        *REC(c, OP_CLEAR_BUF, p_clear_buf) = (p_clear_buf){p->stats_addr + 4, 28, 0, 0};
    }
}
NVN_NOPROTO(nvnCommandBufferComputeDirtyTileMap, void, NVNcommandBuffer *c, const NVNtexture *t, NVNtextureHandle h, const NVNcopyRegion *r, uint32_t clear_mask, NVNbufferAddress dst, uint32_t row_stride, uint32_t slice_stride) {
    dirty_tile_params_t p;
    h_nvnDirtyTileMapParametersSetDefaults(&p);
    h_nvnDirtyTileMapParametersSetTexture(&p, t, h, r);
    p.clear_mask = clear_mask;
    p.input_flags = 0x80000001u;
    h_nvnDirtyTileMapParametersSetOutputs(&p, dst, row_stride, slice_stride, 0);
    h_nvnCommandBufferComputeDirtyTileMapEx(c, &p);
}

// State the replay layer does not have yet: logged once (conditional rendering is treated as "always draw")
// Render enable (profile render_cond, see OP_RENDER_COND in nvn_mtl.m): recorded and evaluated at replay; without the key everything draws, as before
NVN_NOPROTO(nvnCommandBufferSetComputeEnable, void, NVNcommandBuffer *c, uint32_t en) {
    (void)c; if (!(en & 0xff)) { static int once; if (!once++) LOG("[RED] nvnCommandBufferSetComputeEnable 0: dispatches are not skipped"); }
}
NVN(nvnCommandBufferSetRenderEnable, void, NVNcommandBuffer *c, uint32_t en) {
    if (DM_GAME_RENDER_COND) *REC(c, OP_RENDER_COND, p_render_cond) = (p_render_cond){(en & 0xff) ? 2 : 3, 0, 0};
    else if (!(en & 0xff)) ONCE_LOG("[RED] SetRenderEnable(false): the host draws anyway for now");
}
NVN(nvnCommandBufferSetRenderEnableConditional, void, NVNcommandBuffer *c, NVNconditionalRenderMode m, NVNbufferAddress a) {
    if (DM_GAME_RENDER_COND) *REC(c, OP_RENDER_COND, p_render_cond) = (p_render_cond){(int)m & 1, 0, a};
    else ONCE_LOG("[RED] SetRenderEnableConditional: the host draws anyway for now");
}
// Fire Emblem: Three Houses turns depth clamp on for its scenes; ignored, the ground right under its close-up battle cameras was clipped away and the lighting pass painted the sky's fog colour there
NVN(nvnCommandBufferSetDepthClamp, void, NVNcommandBuffer *c, uint32_t en) { REC(c, OP_DEPTH_CLAMP, p_depth_clamp)->on = (en & 0xff) != 0; }
// Breath of the Wild, Tears of the Kingdom and Pokémon Scarlet set depth bounds (their usage.tsv); it used to be an empty function. The replay gives it to Metal's depth bounds test
// where the GPU has one (draw in nvn_mtl.m, the bounds as nvn_dbnd.h reads them)
NVN(nvnCommandBufferSetDepthBounds, void, NVNcommandBuffer *c, uint32_t en, float lo, float hi) { *REC(c, OP_DEPTH_BOUNDS, p_depth_bounds) = (p_depth_bounds){(en & 0xff) != 0, lo, hi}; }
// Absolum (FNA3D's NVN driver) keeps the lower-left window origin and sets viewport 0's swizzle every frame (NEGATIVE_Y: clip y negated, how a GL-heritage renderer flips its picture).
// Ignored, its whole picture came out upside down. The replay applies it to the viewport (draw in nvn_mtl.m)
NVN(nvnCommandBufferSetViewportSwizzles, void, NVNcommandBuffer *c, int first, int n, const NVNviewportSwizzle *s) {
    if (slots_fit(0, first, n, 16) != n) { LOG("[RED] SetViewportSwizzles first=%d n=%d", first, n); return; }
    if (!n || !s) return;
    p_vp_swizzle *r = REC(c, OP_VP_SWIZZLE, p_vp_swizzle); r->first = first; r->n = n;
    for (int i = 0; i < n; i++) for (int k = 0; k < 4; k++) r->sw[i][k] = (uint8_t)((s[4 * i + k] ^ 2 * k) & 7);
}
NVN(nvnCommandBufferSetAlphaRef, void, NVNcommandBuffer *c, float r) { REC(c, OP_ALPHA_REF, p_alpha_ref)->ref = r; }
NVN(nvnCommandBufferSetLineWidth, void, NVNcommandBuffer *c, float w) { REC(c, OP_LINE_WIDTH, p_line_width)->w = w; }   // replayed by nvn_wline.inc
NVN(nvnCommandBufferSetPointSize, void, NVNcommandBuffer *c, float s) { (void)c; (void)s; ONCE_LOG("SetPointSize: the point size comes from the shader"); }
NVN(nvnCommandBufferSetPrimitiveRestart, void, NVNcommandBuffer *c, uint32_t en, int idx) {
    uint32_t on = (en & 0xff) != 0, ix = (uint32_t)idx;
    if (g_rec_compact && (ix == UINT32_MAX || ix < (1u << 22))) { crec(c, OPC_PRIM_RESTART, on | (ix == UINT32_MAX) << 1 | (ix == UINT32_MAX ? 0 : ix << 2), 0); return; }
    *REC(c, OP_PRIM_RESTART, p_prim_restart) = (p_prim_restart){on, ix};
}
// Rasterizer discard: draws run their vertex stage only (with transform feedback, the capture); recorded, and at replay such a draw rasterizes nothing (nvn_mtl.m)
NVN(nvnCommandBufferSetRasterizerDiscard, void, NVNcommandBuffer *c, uint32_t en) { REC(c, OP_RAST_DISCARD, p_rast_discard)->on = (en & 0xff) != 0; }
NVN(nvnCommandBufferSetSampleMask, void, NVNcommandBuffer *c, int m) { (void)c; if ((m & 0xffff) != 0xffff) ONCE_LOG("SetSampleMask %#x: ignored by the host for now", m); }
NVN(nvnCommandBufferSetConservativeRasterEnable, void, NVNcommandBuffer *c, uint32_t en) { (void)c; if (en & 0xff) ONCE_LOG("SetConservativeRasterEnable on: ignored by the host for now"); }
NVN(nvnCommandBufferSetConservativeRasterDilate, void, NVNcommandBuffer *c, float dilate) { (void)c; if (dilate != 0.0f) ONCE_LOG("SetConservativeRasterDilate %g: ignored by the host for now", dilate); }
NVN_NOPROTO(nvnCommandBufferSetConservativeRasterMode, void, NVNcommandBuffer *c, int mode) { (void)c; if (mode) ONCE_LOG("SetConservativeRasterMode %d: ignored by the host for now", mode); }
NVN(nvnCommandBufferSetSubpixelPrecisionBias, void, NVNcommandBuffer *c, int xBits, int yBits) { (void)c; (void)xBits; (void)yBits; }
NVN(nvnCommandBufferSetInnerTessellationLevels, void, NVNcommandBuffer *c, const float *levels) { (void)c; (void)levels; ONCE_LOG("SetInnerTessellationLevels: ignored by the host for now"); }
NVN(nvnCommandBufferSetOuterTessellationLevels, void, NVNcommandBuffer *c, const float *levels) { (void)c; (void)levels; ONCE_LOG("SetOuterTessellationLevels: ignored by the host for now"); }
NVN(nvnCommandBufferSetTiledCacheAction, void, NVNcommandBuffer *c, NVNtiledCacheAction a) { (void)c; (void)a; }        // Tegra tiled cache hint, no Metal equivalent
// A bound target's contents may be discarded: they are undefined afterwards, so keeping them is correct (The Great Ace Attorney Chronicles discards colour target 0)
// Counted for the residency set line's attachment part (power_line): a game that discards could have its store left out (a depth store elision: about 0.05-0.2 ms of GPU
// a frame estimated, the 2026-11-15 round's sweep), which needs a game that calls them first; which ones do is not known. A relaxed add per call, from any recording thread
NVN(nvnCommandBufferDiscardColor, void, NVNcommandBuffer *c, int i) {
    (void)c; atomic_fetch_add_explicit(&g_discard_color, 1, memory_order_relaxed);
    atomic_fetch_or_explicit(&g_discard_cmask, i >= 0 && i < 31 ? 1u << i : 1u << 31, memory_order_relaxed);
}
NVN(nvnCommandBufferDiscardDepthStencil, void, NVNcommandBuffer *c) { (void)c; atomic_fetch_add_explicit(&g_discard_ds, 1, memory_order_relaxed); }
NVN(nvnCommandBufferResolveDepthBuffer, void, NVNcommandBuffer *c) { (void)c; }   // evaluates compressed depth for each sample, by its name and OpenGL's glResolveDepthValuesNV; the host's depth is always per sample
NVN(nvnCommandBufferSetTiledCacheTileSize, void, NVNcommandBuffer *c, int w, int h) { (void)c; (void)w; (void)h; }
NVN_NOPROTO(nvnCommandBufferSetColorReductionEnable, void, NVNcommandBuffer *c, uint32_t en) { (void)c; (void)en; }   // color compression hints
NVN_NOPROTO(nvnCommandBufferSetColorReductionThresholds, void, NVNcommandBuffer *c, int cls, const int *t) { (void)c; (void)cls; (void)t; }
// Resolve a multisample texture into a single-sample one (whole texture): recorded as a texture copy with DM_COPY_RESOLVE; replay uses Metal's multisample resolve (copy_t2t in nvn_mtl.m)
static void rec_downsample(NVNcommandBuffer *c, const NVNtexture *s, const NVNtextureView *sv, const NVNtexture *d, const NVNtextureView *dv, uint64_t ra) {
    p_copy_t2t *o = REC_SNAP(c, OP_COPY_T2T, p_copy_t2t, 2);
    o->src = tex_snap(o, SNAP_OFF(p_copy_t2t), 0, s, ra); o->dst = tex_snap(o, SNAP_OFF(p_copy_t2t), 1, d, ra);
    copy_view(&o->sv, &o->has_sv, sv); copy_view(&o->dv, &o->has_dv, dv);
    if (o->dst) mtl_tex_gpu_written(o->dst);
    if (o->src) o->sr = (NVNcopyRegion){0, 0, 0, (int)o->src->d.width, (int)o->src->d.height, 1};
    if (o->dst) o->dr = (NVNcopyRegion){0, 0, 0, (int)o->dst->d.width, (int)o->dst->d.height, 1};
    o->flags = DM_COPY_RESOLVE;
}
NVN(nvnCommandBufferDownsample, void, NVNcommandBuffer *c, const NVNtexture *s, const NVNtexture *d) { rec_downsample(c, s, NULL, d, NULL, (uint64_t)__builtin_return_address(0)); }
NVN(nvnCommandBufferDownsampleTextureView, void, NVNcommandBuffer *c, const NVNtexture *s, const NVNtextureView *sv, const NVNtexture *d, const NVNtextureView *dv) {
    rec_downsample(c, s, sv, d, dv, (uint64_t)__builtin_return_address(0));
}
// Tiled resolves differ in Tegra cache scheduling, not the destination pixels. The host already treats the tiled-cache actions as hints; both forms keep the ordinary resolve ordering and snapshots.
NVN(nvnCommandBufferTiledDownsample, void, NVNcommandBuffer *c, const NVNtexture *s, const NVNtexture *d) { rec_downsample(c, s, NULL, d, NULL, (uint64_t)__builtin_return_address(0)); }
NVN(nvnCommandBufferTiledDownsampleTextureView, void, NVNcommandBuffer *c, const NVNtexture *s, const NVNtextureView *sv, const NVNtexture *d, const NVNtextureView *dv) {
    rec_downsample(c, s, sv, d, dv, (uint64_t)__builtin_return_address(0));
}

// CPU texture write (NVN WriteTexels): texture storage lives in pool memory in Tegra block-linear layout; decode the whole level → patch the region → re-encode.
// Write protection is lifted and the range marked dirty first, so the replay layer re-uploads it the next time it is used
// Only the bytes inside the region are written, by block-linear address, without decoding the whole level. Metroid Dread's minimap (main+0x160e80) calls WriteTexels once per texel (a 1×1 region);
// previously every call decoded, patched and re-encoded the whole level, and after a few minutes the main thread spent whole frames there (frames stopped from 175 s). Returns −1 when the region is out of range or the format unsupported, falling back to the whole-level path.
// slice: the depth slice of a 3D level (its slices are interleaved by the level's block depth, nvn_bl_offset), 0 for any other target, whose layers have a level each (layer)
static int write_region_bl(const tex_t *t, unsigned level, unsigned layer, unsigned slice, const NVNcopyRegion *r, const uint8_t *src, size_t row, int bw, int bh, int bpb) {
    uint32_t row_bytes, rows, slices, gbpb; uint64_t base; unsigned th, td;
    if (nvn_deswizzle_geom(&t->d, level, layer, &row_bytes, &rows, &slices, &base, &th, &td, &gbpb) || (int)gbpb != bpb || r->xoffset < 0 || r->yoffset < 0 || r->width <= 0 || r->height <= 0 || slice >= slices) return -1;
    uint32_t x0 = (uint32_t)(r->xoffset / bw) * (uint32_t)bpb, y0 = (uint32_t)(r->yoffset / bh);
    size_t wb = (size_t)(((uint64_t)(uint32_t)r->width + (uint64_t)bw - 1) / (uint64_t)bw) * (size_t)bpb;
    size_t hb = (size_t)(((uint64_t)(uint32_t)r->height + (uint64_t)bh - 1) / (uint64_t)bh);
    if (wb > row_bytes || x0 > row_bytes - wb || hb > rows || y0 > rows - hb) return -1;
    uint32_t lb = nvn_tex_level_gobs(&t->d, level) * 64; if (lb < row_bytes) lb = row_bytes;   // the row as laid out (padded in the tiled levels of a sparse texture or a packaged layout with width alignment)
    for (size_t y = 0; y < hb; y++)
        for (size_t x = 0; x < wb;) {   // 16-byte runs are contiguous within a GOB
            uint32_t bx = x0 + (uint32_t)x; size_t n = 16 - bx % 16; if (n > wb - x) n = wb - x;
            memcpy(t->mem + base + nvn_bl_offset(bx, y0 + (uint32_t)y, slice, lb, rows, th, td), src + y * row + x, n); x += n;
        }
    return 0;
}
// The layer and slice a copy region's z-th image lands in: a 3D texture's region steps through the depth slices of its one layer (a view's layers do not apply, as in the Metal copy),
// any other target's through layers from the view's first
static void region_image(const tex_t *t, unsigned layer0, const NVNcopyRegion *r, int z, unsigned *layer, unsigned *slice) {
    if (t->d.target == NVN_TEXTURE_TARGET_3D) { *layer = 0; *slice = (unsigned)(r->zoffset + z); }
    else { *layer = layer0 + (unsigned)(r->zoffset + z); *slice = 0; }
}
// Unprotects (and marks written) the storage of one level of one layer; -1 when that span cannot be computed (kept from the CPU copy mirror upstream removed in ab41d6a1)
static int mirror_prepare(const tex_t *t, unsigned level, unsigned layer) {
    uint64_t lo = nvn_tex_level_offset(&t->d, level), hi = level + 1 < t->d.levels ? nvn_tex_level_offset(&t->d, level + 1) : t->L.layer_size;
    if (hi <= lo || hi > t->L.layer_size || (uint64_t)layer * t->L.layer_size + hi > t->L.size) return -1;
    dm_guest_write_prepare(t->mem + (uint64_t)layer * t->L.layer_size + lo, hi - lo);
    return 0;
}
// Unprotects what a WriteTexels region writes: its level in each layer it touches (a 3D texture's level holds all its slices), or the whole storage where that span cannot be computed.
// The whole storage went for every call: NieR:Automata writes regions of 28x28 to 244x244 into layers 0 and 1 of two 16-layer 512x512 arrays every frame, and all 48 MB counted as written
// (14 calls a frame, 133 MB unprotected), so the next use re-uploaded them whole; now the other layers stay protected and a partial re-upload keeps them (pkg_upload_ in nvn_mtl.m)
static void write_texels_prepare(const tex_t *t, unsigned level, unsigned layer0, const NVNcopyRegion *r, int nz) {
    for (int z = 0; z < nz; z++) {
        unsigned layer, slice; region_image(t, layer0, r, z, &layer, &slice);
        if (level >= t->d.levels || mirror_prepare(t, level, layer)) { dm_guest_write_prepare(t->mem, t->L.size); return; }
        if (t->d.target == NVN_TEXTURE_TARGET_3D) return;
    }
}
static void write_texels(const tex_t *t, const view_t *v, const NVNcopyRegion *r, const uint8_t *src, size_t row, size_t img) {
    if (!t || !r || !src || !t->mem) { LOG("[RED] WriteTexels: texture or region has no storage"); return; }
    if (r->xoffset < 0 || r->yoffset < 0 || r->zoffset < 0 || r->width <= 0 || r->height <= 0 || r->depth < 0) return;
    int bw, bh, bpb = nvn_fmt_bpb(t->d.format, &bw, &bh);
    if (!bpb || bw <= 0 || bh <= 0) { ONCE_LOG("[RED] WriteTexels: unknown format %#x", t->d.format); return; }
    unsigned level = v && v->set_levels ? (unsigned)v->base_level : 0, layer0 = v && v->set_layers ? (unsigned)v->min_layer : 0;
    if (level >= 32 || (t->d.levels && level >= t->d.levels)) return;
    int is3d = t->d.target == NVN_TEXTURE_TARGET_3D, nz = r->depth ? r->depth : 1;
    // A linear texture (LINEAR or LINEAR_RENDER_TARGET) is one 2D level of rows of its stride, written by rows as ReadTexels reads it (mtl_read_texels) and the upload reads it (gsb_geom).
    // The block-linear writes below refuse its layout (nvn_deswizzle_geom), and the whole-level path dropped the write: a movie decoded into a LINEAR | VIDEO_DECODE texture (the host's
    // native-texture output, nvn_host_write_texture) drew black (Tsukihime's title backdrop, 1920x1080 RGBA8, nxnative PR #1983)
    if (t->d.flags & (NVN_TEXTURE_FLAGS_LINEAR | NVN_TEXTURE_FLAGS_LINEAR_RENDER_TARGET)) {
        size_t srow = tex_linear_row(t), wb = (size_t)r->width * (size_t)bpb, hb = (size_t)r->height, x0 = (size_t)r->xoffset * (size_t)bpb, y0 = (size_t)r->yoffset, row0 = row ? row : wb;
        if (t->d.target != NVN_TEXTURE_TARGET_2D || level || layer0 || r->zoffset || nz != 1 || bw != 1 || bh != 1 || r->xoffset < 0 || r->yoffset < 0 || r->width < 0 || r->height < 0
            || x0 + wb > srow || (y0 + hb) * srow > t->L.size) {
            static int once; if (!once++) LOG("[RED] WriteTexels into a linear texture outside its one level of rows (%ux%u format %#x target %d, stride %zu, region %d,%d,%d %dx%dx%d): not written",
                                              t->d.width, t->d.height, t->d.format, t->d.target, srow, r->xoffset, r->yoffset, r->zoffset, r->width, r->height, nz);
            return;
        }
        dm_guest_write_prepare(t->mem, t->L.size);
        for (size_t y = 0; y < hb; y++) memcpy(t->mem + (y0 + y) * srow + x0, src + y * row0, wb);
        mtl_tex_linear_cpu_written(t);
        return;
    }
    {
        size_t wb0 = (size_t)((r->width + bw - 1) / bw) * bpb, row0 = row ? row : wb0, img0 = img ? img : row0 * (size_t)((r->height + bh - 1) / bh);
        write_texels_prepare(t, level, layer0, r, nz);
        int ok = 1;
        for (int z = 0; z < nz && ok; z++) { unsigned layer, slice; region_image(t, layer0, r, z, &layer, &slice); ok = !write_region_bl(t, level, layer, slice, r, src + (size_t)z * img0, row0, bw, bh, bpb); }
        if (ok) { mtl_tex_cpu_written(t); ft_del(t->serial); return; }
    }
    uint32_t lw = t->d.width >> level ? t->d.width >> level : 1, lh = t->d.height >> level ? t->d.height >> level : 1, lz = is3d ? (t->d.depth >> level ? t->d.depth >> level : 1) : 1;
    size_t lp = (size_t)(((uint64_t)lw + (uint64_t)bw - 1) / (uint64_t)bw) * (size_t)bpb, lr = (size_t)(((uint64_t)lh + (uint64_t)bh - 1) / (uint64_t)bh);
    size_t wb = (size_t)(((uint64_t)(uint32_t)r->width + (uint64_t)bw - 1) / (uint64_t)bw) * (size_t)bpb, hb = (size_t)(((uint64_t)(uint32_t)r->height + (uint64_t)bh - 1) / (uint64_t)bh);
    size_t x0b = (size_t)(r->xoffset / bw) * (size_t)bpb, y0b = (size_t)(r->yoffset / bh);
    if (wb > lp || x0b > lp - wb || hb > lr || y0b > lr - hb || (is3d && ((uint64_t)(uint32_t)r->zoffset + (uint64_t)(uint32_t)nz > lz))) {
        static int once; if (!once++) LOG("[RED] WriteTexels region (%d,%d,%d %dx%dx%d) exceeds level %u (%ux%ux%u): not written",
                                          r->xoffset, r->yoffset, r->zoffset, r->width, r->height, nz, level, lw, lh, lz);
        return;
    }
    if (!row) row = wb;
    if (!img) img = row * hb;
    size_t plane_sz = 0, total_sz = 0;
    if (__builtin_mul_overflow(lp, lr, &plane_sz) || __builtin_mul_overflow(plane_sz, (size_t)lz, &total_sz) || !total_sz) return;
    uint8_t *lin = malloc(total_sz); if (!lin) die("WriteTexels allocation failed");
    write_texels_prepare(t, level, layer0, r, nz);
    // when the region is exactly the whole level (2D) every texel is overwritten, so the old content need not be decoded first (movies write whole frames; saves one deswizzle per 1080p frame)
    int whole = !is3d && !r->xoffset && !r->yoffset && (uint32_t)r->width == lw && (uint32_t)r->height == lh;
    for (int z = 0; z < nz; z++) {
        unsigned layer = is3d ? 0 : layer0 + (unsigned)(r->zoffset + z);
        if (((is3d && z == 0) || !is3d) && !whole) if (nvn_deswizzle(&t->d, level, layer, t->mem, lin, lp)) { ONCE_LOG("[RED] WriteTexels deswizzle failed (format %#x target %d)", t->d.format, t->d.target); free(lin); return; }
        uint8_t *dst = lin + (is3d ? (size_t)(r->zoffset + z) * lp * lr : 0) + (size_t)(r->yoffset / bh) * lp + (size_t)(r->xoffset / bw) * bpb;
        for (size_t y = 0; y < hb; y++) memcpy(dst + y * lp, src + (size_t)z * img + y * row, wb);
        if ((!is3d || z == nz - 1) && nvn_swizzle(&t->d, level, layer, lin, lp, t->mem)) {
            static int once; if (!once++) LOG("[RED] WriteTexels swizzle failed (format %#x target %d flags %#x): not written", t->d.format, t->d.target, t->d.flags);
            free(lin); return;
        }
    }
    free(lin);
    mtl_tex_cpu_written(t);
    ft_del(t->serial);
}
NVN(nvnTextureWriteTexels, void, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r, const void *src) { write_texels(CTX(t), (const view_t *)v, r, src, 0, 0); }
// with the source's row and image strides in bytes (0 = tightly packed, as WriteTexels)
NVN(nvnTextureWriteTexelsStrided, void, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r, const void *src, ptrdiff_t row, ptrdiff_t img) {
    write_texels(CTX(t), (const view_t *)v, r, src, (size_t)row, (size_t)img);
}
// The storage of one level of one layer, as offsets into the texture's; −1 out of range
int nvn_tex_level_range(const tex_t *t, unsigned level, unsigned layer, uint64_t *lo, uint64_t *hi) {
    uint64_t a = nvn_tex_level_offset(&t->d, level), b = level + 1 < t->d.levels ? nvn_tex_level_offset(&t->d, level + 1) : t->L.layer_size;
    if (b <= a || b > t->L.layer_size || (uint64_t)layer * t->L.layer_size + b > t->L.size) return -1;
    *lo = (uint64_t)layer * t->L.layer_size + a; *hi = (uint64_t)layer * t->L.layer_size + b;
    return 0;
}
// The movie decoder's native-texture output (DecoderMode 2, hle_movie.c): a whole frame into level 0 of the client texture, as WriteTexels does; returns the texture format, or −1 when the object is not a texture
int nvn_host_write_texture(const void *nvntex, const void *src, int w, int h, size_t row, int *tw, int *th) {
    const tex_t *t = nvntex;
    uint32_t mg = 0; vm_size_t got = 0;   // the value the client gives is not necessarily a pointer: test-read first
    if (!t || (uintptr_t)t & 7 || vm_read_overwrite(mach_task_self(), (vm_address_t)t, 4, (vm_address_t)&mg, &got) != KERN_SUCCESS || got != 4) return -1;
    if (t->magic != MAGIC('T', 'E', 'X', 0)) return -1;
    if (tw) *tw = (int)t->d.width;
    if (th) *th = (int)t->d.height;
    if (src) { NVNcopyRegion r = {0, 0, 0, w, h, 1}; write_texels(t, NULL, &r, src, row, 0); }
    return (int)t->d.format;
}
// work the host finished on the CPU: the sync object counts as signalled at once (fence 0 is always complete)
int nvn_host_signal_sync(void *nvnsync) {
    sync_t *o = nvnsync;
    if (!o || o->magic != MAGIC('S', 'Y', 'N', 'C')) return -1;
    o->fence = 0; o->fenced = 1; return 0;
}
NVN(nvnTextureFlushTexels, void, const NVNtexture *t, const NVNtextureView *v, const NVNcopyRegion *r) { (void)t; (void)v; (void)r; }   // unified memory + dirty page tracking: nothing to flush
