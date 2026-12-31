// Common header of the native Switch host (multi-module).
#pragma once
#include <pthread.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <TargetConditionals.h>
#include <unistd.h>
#include "game_profile.h"   // constants of the current game profile (generated from dm/games/<id>/game.tsv, chosen by the Makefile's GAME)

// Explicit host work does not occupy a guest core (Metal submission, or a blocked native codec lock). A contended host mutex must count as blocked: a signal's same-core handoff
// can otherwise wait forever for a peer that needs the signaller's native lock. Uncontended locks retain guest ordering; the counter nests inside existing host work.
extern __thread _Atomic int dm_host_work;
static inline int dm_host_mutex_lock(pthread_mutex_t *mutex) {
    int r = pthread_mutex_trylock(mutex);
    if (r != EBUSY) return r;
    dm_host_work++;
    r = pthread_mutex_lock(mutex);
    dm_host_work--;
    return r;
}
// Joining a native helper releases the guest core while that helper finishes; preserve any enclosing host-work scope.
static inline int dm_host_thread_join(pthread_t thread, void **result) {
    dm_host_work++;
    int r = pthread_join(thread, result);
    dm_host_work--;
    return r;
}

// One log line: the message and its newline under one stream lock (written apart, another thread's line could land between them and two messages share a log line).
// The host's dm_log (hle_bigstack.c) writes it on the thread's big host stack when the caller is on a guest stack: formatting one line takes about 2.7 KB of stack, and a take-over
// runs on the stack of the game thread that calls it, which can have less left (memory.md, Log lines on small guest stacks). The definition here is a weak one that writes on the
// caller's stack, for the programs that do not link hle_bigstack.c (unit tests, whose stacks are host stacks); the host's replaces it at link time
__attribute__((format(printf, 1, 2))) void dm_log(const char *fmt, ...);
void dm_log_env_ready(void);
#ifndef DM_LOG_IMPL
#include <stdarg.h>
__attribute__((weak)) void dm_log(const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    flockfile(stderr); vfprintf(stderr, fmt, ap); fputc('\n', stderr); funlockfile(stderr);
    va_end(ap);
}
__attribute__((weak)) void dm_log_env_ready(void) {}
#endif
#define LOG(...) dm_log("[dm] " __VA_ARGS__)
#ifdef DM_PGO_GEN   // the PGO training build (pgo.c): a run that ends in a FATAL keeps its counts too
void dm_pgo_write(const char *why);
#define die(...) do { LOG("FATAL " __VA_ARGS__); dm_pgo_write("fatal"); abort(); } while (0)
#else
#define die(...) do { LOG("FATAL " __VA_ARGS__); abort(); } while (0)
#endif

#define DM_SWITCH_ALIAS  UINT64_C(0x1000000000)   // a Switch's alias region: 64 GB
#define DM_SWITCH2_ALIAS UINT64_C(0x2000000000)   // a Switch 2's alias region on Mac: 128 GB
#define DM_SWITCH_STACK  UINT64_C(0x80000000)     // a Switch's stack region: 2 GB
// The alias region this run gets: at least the console's alias region on the Mac (64 GB Switch 1, 128 GB Switch 2 when ounce is set), the profile's mem_alias on an iPhone, or DM_ALIAS_SIZE when set.
// Shared by mem_init_once (hle_svc.c) and the Mac loader's undo_alias_cuts (loader.c). Not in a test harness whose own game_profile.h names no memory layout (test_glslc_play.py).
#ifdef DM_GAME_MEM_ALIAS
static inline size_t dm_alias_size_for(int ounce) {
    size_t pg = (size_t)getpagesize();
#if TARGET_OS_IPHONE
    (void)ounce;
    size_t alias = DM_GAME_MEM_ALIAS;
#else
    size_t floor = ounce ? DM_SWITCH2_ALIAS : DM_SWITCH_ALIAS;
    size_t alias = DM_GAME_MEM_ALIAS > floor ? DM_GAME_MEM_ALIAS : floor;
#endif
    const char *as = getenv("DM_ALIAS_SIZE");
    if (as && *as) {
        alias = (size_t)strtoull(as, NULL, 0);
        if (alias < 0x10000000 || (alias & (pg - 1))) die("DM_ALIAS_SIZE %s: at least 256 MB, in whole host pages", as);
    }
    return alias;
}
static inline size_t dm_alias_size(void) { return dm_alias_size_for(0); }
#endif
#ifdef DM_GAME_MEM_STACK
static inline size_t dm_stack_size(void) {
    size_t pg = (size_t)getpagesize();
#if TARGET_OS_IPHONE
    size_t stack = DM_GAME_MEM_STACK;
#else
    size_t stack = DM_GAME_MEM_STACK > DM_SWITCH_STACK ? DM_GAME_MEM_STACK : DM_SWITCH_STACK;
#endif
    const char *ss = getenv("DM_STACK_SIZE");
    if (ss && *ss) {
        stack = (size_t)strtoull(ss, NULL, 0);
        if (stack < 0x1000000 || (stack & (pg - 1))) die("DM_STACK_SIZE %s: at least 16 MB, in whole host pages", ss);
    }
    return stack;
}
#endif

typedef struct { uint32_t st_name; uint8_t st_info, st_other; uint16_t st_shndx; uint64_t st_value, st_size; } Elf64_Sym;
typedef struct { int64_t d_tag; union { uint64_t d_val, d_ptr; } d_un; } Elf64_Dyn;
typedef struct { uint64_t r_offset, r_info; int64_t r_addend; } Elf64_Rela;
#define ELF64_R_SYM(i) ((i) >> 32)
#define ELF64_R_TYPE(i) ((i) & 0xffffffff)
enum { DT_INIT = 12, DT_FINI = 13, DT_RELA = 7, DT_RELASZ = 8, DT_JMPREL = 23, DT_PLTRELSZ = 2, DT_SYMTAB = 6, DT_STRTAB = 5,
       DT_INIT_ARRAY = 25, DT_INIT_ARRAYSZ = 27, DT_RELRSZ = 35, DT_RELR = 36 };
enum { R_AARCH64_ABS64 = 257, R_AARCH64_GLOB_DAT = 1025, R_AARCH64_JUMP_SLOT = 1026, R_AARCH64_RELATIVE = 1027 };
#define ELF64_ST_BIND(i) ((i) >> 4)            // symbol binding: 0 = STB_LOCAL, 2 = STB_WEAK
#define ELF64_ST_VISIBILITY(o) ((o) & 3)       // visibility: 0 = STV_DEFAULT
enum { STB_LOCAL = 0, STB_GLOBAL = 1, STB_WEAK = 2, STV_DEFAULT = 0 };

// Run-time state of one NSO module
typedef struct {
    char name[16];
    uint8_t *base;             // Start address of the image (including the patch area) in the host address space
    size_t size;
    uint64_t text_end, ro_off, data_off, key_page_off, key_page_size;   // From the rewriter fixups header
    uint64_t ue_malloc_vt;     // Unreal's FMallocBinned3 vtable, found by the rewriter (patch_nso.py, ue_malloc.py; hle_uemalloc.c); 0 = none
    unsigned ue_malloc_slot;   // the slot of its name getter, which names the slot layout
    struct { char name[48]; uint64_t off; } ue_cvar[8];   // Unreal console variables found by their registered names (patch_nso.py, ue_cvar.py; UE_CVAR:<name>): each one's TAutoConsoleVariable
    int n_ue_cvar;
    struct { char name[40]; uint32_t off, def, lo, hi; } state_env[16];   // a game's own switches its frame step stubs read (patches.py ctx.env; ENV:<name>:<default>:<lo>:<hi>): a u32 at state +off (loader.c)
    int n_state_env;
    uint64_t fps_target_ptr;   // a target frame rate the game steps by, an int32 at [main + fps_target_ptr] + fps_target_field (patch_nso.py, fps_target.py; hle_fpslock.c); 0 = none
    uint64_t fps_mode_u8;       // live 0/1/2 (30/60/120 fps) mode enum byte in main's writable data (Katana, fps_target.py); 0 = none
    uint64_t fps_mode_i32;      // live 1/2/3 (30/60/120 fps) mode enum int32 in main's writable data (Katana 20-byte FPS table, fps_target.py); 0 = none
    uint64_t fromsoft_flipper_table;   // FromSoftware CSFlipper target frame-time table in main's rodata (fps_target.py); 0 = none
    uint32_t fromsoft_flipper_count;
    uint64_t fps_low_rate_flag; // 1-byte <40 fps mode flag in main's writable data paired with fps_target_ptr (Anvil, fps_target.py); 0 = none
    uint32_t fps_target_field;
    uint8_t fps_target_copies; // consecutive float/int32 copies at fps_target_field (0 or 1 = single copy; 2 = active + backup)
    int fps_target_f32;       // the field is a float (RE Engine's MaxFps, Anvil FrameRateTarget, Hedgehog Engine 2's frame clock); otherwise an int32 frame rate
    uint64_t liquid_render_period;   // Liquid Engine's rewritten pre-present wait, a float in milliseconds at main + this (the page after the key page); 0 = none
    uint64_t cry_maxfps;             // CryEngine sys_MaxFPS int32 CVar in main's writable data (fps_target.py); 0 = none
    uint64_t cry_render_period;      // Saber CryEngine render-thread minimum frame period float in seconds (fps_target.py); 0 = none
    struct { uint64_t off; uint8_t len, orig[16], cut[16]; } alias_cut[32];   // iOS-only alias cuts (patch_nso.py ALIAS_CUT rows), undone at load on Mac when alias >= DM_SWITCH_ALIAS
    int n_alias_cut;
    uint64_t ue_fixed_ptr;     // Unreal's GEngine (main's offset of the global) and UEngine::FixedFrameRate in it, a float (patch_nso.py, ue_fixed_rate.py; hle_fpslock.c); 0 = none
    uint32_t ue_fixed_field;
    uint32_t ue_fixed_flag;    // bUseFixedFrameRate in UEngine: byte offset << 8 | bit mask; the rate is written only while it is set
    uint64_t unity_target_fps; // Unity's Application.targetFrameRate, an int32 at main + this (patch_nso.py, unity_fps.py; hle_fpslock.c); 0 = none
    uint32_t unity_nvn_count, unity_nvn_period;   // NVN device vSyncCount and vblank wait in seconds (uint32 and float at main + these offsets)
    int unity_nvn_single_vblank;   // the rewriter verified a separate wait for a fresh vblank even when the duration is zero
    uint64_t unity_qs_ptr;     // Unity's QualitySettings (main's offset of the global pointer); the current level's vSyncCount, an int32, is at
    uint32_t unity_qs_idx, unity_qs_arr, unity_qs_size, unity_qs_vsync;   // [obj + arr] + (int32)[obj + idx] * size + vsync; 0 = none
    uint64_t fps_state_off;    // frame step state page (patch_nso.py FRAME_STEP: Tears of the Kingdom 1.4.3 and Breath of the Wild 1.9.0 main); 0 = none
    uint64_t switch_state_off; // a switch page in its place for a main without a frame step (SWITCH_STATE_OFF: game switches and the interval floor only); 0 = none
    uint32_t interval_floor;   // the interval floor's word in that page (INTERVAL_FLOOR, patch_nso.py "Interval floor"; hle_nvn.c interval_floor_tick); 0 = none
    uint32_t step_max;         // the largest step the frame step stubs give the game (the fixups table's STEP_MAX, patch_nso.py ctx.step_max); 0 = FSTEP_MAX (upstream 1e3fd031)
    int fstep_t120;            // the frame step stub takes its step in ticks of 1/120 s (the FRAME_STEP_120 capability: state +0x38 120, and 40 fps; upstream 5fc927d5e)
    uint32_t render_scale_max; // a render-scale stub's largest scale (the fixups table's RENDER_SCALE, patch_nso.py): DM_RENDER_SCALE is held to it; 0 = no such stub
    uint32_t live_scale;       // 1: the render-scale stubs also read the host's live factor at state +0x14 (the fixups table's LIVE_SCALE, patch_nso.py ctx.live_scale; heat ladder step 4)
    uint32_t camera_aspect;    // 1: the frame step stubs set the camera's aspect from state +0x64 and acknowledge it at +0x68 (the fixups table's CAMERA_ASPECT; loader.c dm_game_aspect)
    int64_t patch_off;         // patch area relative to the base; negative = before the base (image too large, see patch_nso.py FAR), and size does not include it
    uint64_t image_size, file_image_len, patch_len;   // only with the patch area before the base: whole image (with bss and key page), length of the image part of the file, patch area length
    uint64_t back_off, back_len;   // a second patch area after the image (patch_nso.py TWO: a text longer than a B reaches), inside size; 0 = none
    char build_id[33];         // First 16 bytes of the NSO build ID (hex); empty for older build outputs
    unsigned key_idx[4];       // key page index of each thread slot (K18, KTLS, KTLR, KGATE)
    const Elf64_Dyn *dyn;
    const Elf64_Sym *symtab;
    const char *strtab;
    unsigned nsym;
    uint32_t *symh; unsigned symh_mask;   // Name hash table of defined symbols (open addressing, stores symbol indices; for a duplicated name only the smallest index is kept = the first hit of a linear scan)
    uint64_t init, init_array, init_arraysz;   // init = DT_INIT (the module's _init: registers the DSO and runs this module's init_array)
    uint64_t fini;             // DT_FINI (nn::ro::UnloadModule calls it)
    // NRO modules (nn::ro, loader.c "NRO modules"): mapped at start like the others, but they take part in symbol lookups only between LoadModule and UnloadModule
    int nro;
    _Atomic int loaded;        // the profile's modules always; NRO activation also synchronizes with borrowed stack backing
    int alone;                 // loaded alone (a JIT plugin, nro_load_alone): not linked with the game, so no other module's load or unload rebinds its imports
    uint8_t sha256[32];        // an NRO's SHA-256 (what the game's NRR registers; LoadModule finds the module by the image it passes)
    uint32_t nro_size;         // an NRO's file size (header +0x18), the bytes the hash covers
    uint8_t *pristine; size_t pristine_len;   // an NRO's initialized data as rewritten; reload restores this and zeroes its bss
    unsigned loads;            // how many times the game loaded it
} module_t;

extern module_t *g_mod;         // allocated once from the NSO list and NRO manifest; module addresses stay stable
extern int g_nmod;
// main's build ID (empty if none): code with fixed addresses in a game's module runs only on the build they were found in
static inline const char *dm_main_build(void) { for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, "main")) return g_mod[i].build_id; return ""; }
// Four thread-local slots: K18 = the Switch's x18, KTLS = tpidr_el0, KTLR = tpidrro_el0 (ThreadLocalRegion), KGATE = host gate entry; the actual key numbers are written into the key page by the loader
extern pthread_key_t g_key18, g_keytls, g_keytlr, g_keygate;

void load_modules(const char *dir, const char **names, int n);
const char *dm_module_dir(void);   // the folder load_modules read the modules and the rewriter's tables from (the cheat engine reads main.changed.tsv there)
void run_module_inits(void);
module_t *nro_find(const uint8_t sha256[32]);   // the mapped NRO with this hash (loader.c)
int nro_refused(const uint8_t sha256[32]);      // an NRO the pack refused (an online SDK, nro.tsv "refused")
void nro_load(module_t *m);     // relocate an NRO against the loaded modules and bind the earlier modules' imports it defines (the caller runs its init)
void nro_load_alone(module_t *m);   // relocate an NRO against itself only: a JIT plugin, which on Horizon is not linked with the game (hle_jit.c)
void nro_unload_alone(module_t *m); // the end of a load alone (DestroyJitEnvironment): inactive again, after its fini; its memory stays mapped in the layout
const char *dm_jit_serve_dir(void); uint8_t *dm_jit_layout_base(void);   // a served nn::jit image and the layout the modules are mapped in for it (loader.c, hle_jit.c)
void nro_unload(module_t *m);   // take an NRO out of the lookups and bind the imports that pointed into it again
int svc_nro_deactivate(module_t *m);   // mark inactive under the memory map lock, refusing while a stack borrows its data
void dm_device_share(const void *p, uint64_t size, int share);   // guest memory a device maps (share 1) or no longer maps (0): Horizon's DeviceShared attribute, which refuses unmapping it (hle_svc.c)
int dm_guest_file_active(void);   // 1 when the guest's memory reservation or giant module bss is file-backed (DM_GUEST_FILE, hle_svc.c)
int dm_guest_file_map_bss(const char *name, void *base, size_t len);   // map sparse guest files over a front-patch module's bss when DM_GUEST_FILE is active (hle_svc.c); 1 if file-backed, 0 if left anonymous
void *module_sym(module_t *m, const char *name);
int dm_sdk_modules(module_t **out, int max);   // modules holding Nintendo's SDK: sdk first, then subsdk0, subsdk1, ... (loader.c)
int dm_sdk_major(void);   // SDK major version from the SDK modules' version string (loader.c); -1 = unknown
int dm_sdk_ounce(void);   // 1 when an SDK module was built for the Switch 2 (its spec string "spec: Ounce", loader.c)
int dm_sdk_nvn2_item(unsigned item, int *out);   // a constant NVN2's own nvnDeviceGetInteger answers for item, read from the SDK modules (loader.c); 0 when it has none
size_t dm_sdk_swkbd_workbuf_offset(void);   // ShowKeyboardArg.workBuf offset decoded from the SDK's SetInitialText(Utf8), or 0 if unrecognized (loader.c)
#define DM_SDK_OLD(major) ((major) >= 0 && (major) <= 10)   // SDK 10 and older (including 0.x): NVN API 53, the shared-font address points at the TTF itself
int dm_game_imports(const char *prefix);   // main or an NRO imports a symbol whose name starts with prefix (loader.c)
void *guest_sym(const char *name);
module_t *module_of(const void *p);
// Gate dispatch: rewritten svc / timer reads come in through the common entry, ret_addr = the return point of that gate block, regs points to the saved x0..x30
uint64_t gate_dispatch(uint64_t ret_addr, uint64_t *regs);
// Observation gates (rewriter OBS tables in the profiles' patches.py, applied by patch_nso.py; numbering matches): read-only callbacks, called on a gate hit once attached
// IDs 19 / 20 belonged to the removed movie request-ring workaround. Old rewritten modules may still contain them; without callbacks those gates are harmless passes through.
// ID 28 was a game's allocator retries (Pokémon Pokopia), now the profile key alloc_retry_lr (hle_thread.c alloc_retry_note): an old rewrite's gates pass through the same way.
enum { OBS_UE_MALLOC = 21,                                       // Unreal's FMallocBinned3 constructor call, cut: the object in the register its upper bits name (patch_nso.py, hle_uemalloc.c)
       OBS_REGION_ASK = 22, OBS_REGION_GOT = 23, OBS_REGION_FREE = 24,   // the SDK's address regions, gates the rewriter places by symbol in every sdk (patch_nso.py "Address regions", hle_svc.c)
       OBS_STDALLOC_INIT = 25,                                         // StandardAllocator::Initialize's entry, the same way: its callback writes the size (hle_svc.c)
       OBS_UE_REGION = 26,                                             // the store of Unreal's engine region size before nninitStartup reserves it: the register its upper bits name (dm/tools/ue_region.py, hle_svc.c)
       OBS_FPS_CTL = 27,                                               // a game's frame-rate controller, at the test of its off switch: its measure of the frame, which the callback may change (a game's patches.py, hle_fctl.c)
       OBS_DRS_SCALE = 29,                                             // a game's dynamic resolution update: its state in x0, the scale pair's offset / 16 in the number's upper bits (hle_gamelog.c)
       OBS_DRS_VIEW = 30,                                              // a game's dynamic resolution controller: its state in x0, the views' pointer offset / 8 and view 0's scale offset / 4 in the number's upper bits (hle_gamelog.c)
       OBS_SNOWDROP_POOLS = 31,                                        // Snowdrop three-pool allocator's 12 GB reservation load (dm/tools/snowdrop_pools.py, hle_svc.c): param packs xs | xb<<5 | (field>>3)<<10
       OBS_SNOWDROP_PAGES = 32,                                        // Snowdrop large allocator's 64 KB page limit (w5) right before init (dm/tools/snowdrop_pools.py, hle_svc.c)
       OBS_RE_ENGINE_REGION = 33,                                      // Switch 2 RE Engine virtual allocator (32 GB) and QueryMemoryInfo GPU budget cap (16 GB) loads (dm/tools/re_engine_region.py, hle_svc.c): param = reg | (is_gpu_cap << 5)
       OBS_MAX = 34 };
// A gate number's bits from 8 up are a parameter for its callback (OBS_REGION_GOT: the register that holds the address). Callbacks read the registers; a write to x0–x29 takes
// effect when the gate returns (entry.S restores them from the frame), which OBS_STDALLOC_INIT and OBS_UE_REGION do
void gate_obs_set(int id, void (*fn)(uint64_t *regs, int param));
int gate_obs_present(int id);
uint64_t now_ns(void);
void dm_now_ns_config(void);           // hle_os.c: read DM_NOW_MUL again (host start, after the env files)
uint64_t now_cont_ns(void);           // hle_os.c: now_ns counting the device's sleep too (mach_continuous_time), for timers across a break (the heat hold's)
uint64_t guest_ns(void);              // Guest clock (hle_os.c; does not advance while frozen, guest_clock_freeze)
uint64_t guest_ns_at_host_time(uint64_t host_ns);  // Host Mach-absolute ns projected into the current guest clock
int guest_clock_pinned(void);  // the guest clock is frozen or DM_DETCLOCK's: guest_ns_at_host_time maps every host time to one
uint64_t guest_ticks(void);           // The guest's system counter on that clock: 19.2 MHz, or 31.25 MHz for the Switch 2 (hle_os.c)
uint64_t guest_tick_hz(void);         // Its rate: 19200000, or 31250000 for the Switch 2 (hle_os.c)
int dm_detclock_enabled(void);
void guest_clock_freeze(int on);
void dm_movie_active(int active);   // iOS movie decoder recovery waits for activation; Stop / Flush / Finalize cancel the wait
void guest_clock_freeze_for(int reason, int on);   // Freeze by reason (0 tick hold, 1 background, 2 system keyboard, 3 NVN prepare, 4 NVN archive init); see hle_os.c
int guest_clock_frozen(uint64_t *thawed);   // hle_os.c: whether the guest clock stands still now; *thawed: when it last started again (the freeze detector, stall.c)
void guest_clock_read_wait(void);     // A guest read of the system counter: counts it in dm_clock_reads and waits while backgrounded or preparing (hle_os.c)
void dm_clock_poll(uint64_t site, const uint64_t *regs);   // Tight clock-polling spin loop back-off (hle_thread.c)
extern __thread uint64_t dm_clock_reads;   // the calling thread's guest reads of the system counter (hle_os.c; thr_yield tells clock waits by them)
extern __thread uint64_t dm_clock_ticks[4];   // last four guest_ticks() values returned on this thread (hle_os.c; thr_yield masks live tick registers)
void dm_guest_frame_tick(void);        // Called on every present (hle_nvn.c): when DM_DETCLOCK is on, advances the guest clock by one fixed step
uint64_t dm_nvn_frame_count(void);
uint64_t dm_nvn_sub_cpu_ns(void);     // Cumulative CPU nanoseconds of submit (excluding present)
void dm_backtrace(uint64_t fp);
void crash_watch_progress(uint32_t tick, const char *stage);
void crash_watch_frame(void);
void crash_watch_pregame_done(void);
uint64_t crash_watch_progress_count(void);
void crash_dump_now(const char *why);   // Dump state on demand (threads + graphics wait points), without exiting
// The freeze detector (stall.c, DM_STALL_LOG; on by default, logging only): started once by host_preload; the in-game menu's opening and closing (iOS DmGamepad.m) hold it off;
// nvn_mtl.m stamps dm_present_done_ns when a present completes on the GPU (host now_ns)
void dm_stall_start(void);
void dm_stall_menu(int open);
void dm_stall_dump(void);   // stall.c: the detector's dump (the graphics side's state, then the guest thread table, its locks only tried), also after a suspend that did not drain (hle_nvn.c, which has a weak one for builds without stall.c)
extern _Atomic uint64_t dm_present_done_ns;
int svc_thread_dump_try(unsigned wait_ms);   // hle_thread.c: svc_thread_dump under the guest thread lock and the stderr lock, each tried for up to wait_ms; 0 (nothing dumped) if either stays held
int dm_focus_seen(void);   // hle_oe.c: the focus state the game sees (oe focus state: 1 in focus, 2 out of focus or a library applet open, 3 background)
uint64_t dm_focus_in_since(void);   // hle_oe.c: when the front end last entered focus (now_ns)
// Diagnostic switches: read once from environment variables when main starts (getenv takes the libc global environment lock, and on a hot path it would make all guest threads queue up)
extern uint64_t g_t0_ns;   // Host start time (now_ns), used for relative times in the log
extern struct dm_flags { int thr, svc, fs, dbg, imports, bootprof; } g_flag;
// Lean native runtime mode (Wave 26): unless DM_DIAG is enabled (any value other than unset, empty, "0", or "off"), default high-volume diagnostic telemetry switches to "0" without overwriting explicit overrides.
static inline int dm_diag_enabled_str(const char *e) {
    return e && *e && strcmp(e, "0") != 0 && strcmp(e, "off") != 0;
}
static inline int dm_diag_on(void) {
    static int v = -1;
    int x = __atomic_load_n(&v, __ATOMIC_RELAXED);
    if (x < 0) {
        x = dm_diag_enabled_str(getenv("DM_DIAG"));
        __atomic_store_n(&v, x, __ATOMIC_RELAXED);
    }
    return x;
}
static inline void dm_apply_lean_defaults(void) {
    if (dm_diag_enabled_str(getenv("DM_DIAG"))) return;
#if !defined(_WIN32)
    static const char *const keys[] = {
        "DM_NVN_SUBMIT_PROBES",
        "DM_POWER_DETAIL",
        "DM_LONGFRAME",
        "DM_AUDIO_STATS",
    };
    for (size_t i = 0; i < sizeof keys / sizeof *keys; i++) setenv(keys[i], "0", 0);
#endif
}
void *objmap_get(const void *guest); void objmap_put(const void *guest, void *host); void *objmap_del(const void *guest);
void hle_signal_system_event(void *g);   // hle_thread.c: signal a service-layer SystemEvent (any thread)
void hle_bind_system_event(void *g, int autoclear);   // On a guest thread, bind a guest SystemEvent to a kernel event
void hle_clear_system_event(void *g);    // hle_thread.c: clear a bound service-layer SystemEvent (any thread)
int hle_signal_bound_system_event(void *g);   // hle_thread.c: signal a service-layer SystemEvent only if it is bound (any thread); 0 when it is not
uint64_t hle_system_event_binding(void *g);   // Opaque lifetime ID of a binding, 0 if unbound; a rebind gets a new ID even if its address and handle are reused
int hle_signal_system_event_binding(uint64_t binding);   // Signal only this binding lifetime (any thread); 0 after its write handle closes
uint32_t hle_new_event(uint32_t *write_end);   // hle_thread.c: a new kernel event's read end (a service's handle copied to its client); its write end in *write_end, none when NULL (never signaled)
uint32_t hle_dup_readable_handle(uint32_t h);   // hle_thread.c: a second read end of a kernel event (the copy a service hands its client), 0 if h is no read end
int hle_signal_event_handle(uint32_t write_end);   // hle_thread.c: signal a host-made kernel event by its write end (any thread); 0 once that end is closed
// Page fault hook / hook before the host writes guest memory (crash.c; used for write-protect dirty page tracking)
void dm_fault_hook_register(int (*fn)(void *addr, int is_write, void *uc));
void dm_guest_write_prep_register(void (*fn)(void *addr, size_t len));
void dm_res_report_register(void (*fn)(uint32_t tick, const char *why));   // Resource count callback (registered by the graphics layer): called every 250 ticks, when the loading screen has been dismissed, and on exit when the record is full
void (*dm_res_report_cb(void))(uint32_t tick, const char *why);   // Get the registered resource count callback (null if not registered)
void dm_guest_write_prepare(void *addr, size_t len);
void dm_guest_heap_range(uint64_t *base, size_t *open_len);   // hle_svc.c: the guest heap's base and opened length (guest addresses), 0 / 0 when none
int dm_guest_heap_read(uint64_t addr, void *out, size_t len);    // hle_svc.c: hole-free guest heap read for the cheat VM (under the memory lock); 0 = ok, 1 = a byte outside the opened span
int dm_guest_heap_write(uint64_t addr, const void *src, size_t len);   // hle_svc.c: hole-free guest heap write (the dirty tracking sees it first)
// Virtual amiibo (hle_sdk16.c): put a raw NTAG215 dump (.bin) on the host's virtual NFC reader, or remove it
int dm_amiibo_scan(const char *path);            // 1 when loaded onto the reader, 0 when the file is not a raw amiibo dump, -1 when another amiibo is currently active
void dm_amiibo_remove(void);                     // Take the amiibo off the reader (signals deactivate if found/mounted)
int dm_amiibo_name(char *out, size_t cap);       // Copy the scanned amiibo's display name into out; 1 when one is on the reader, 0 when none
// Cheats (hle_cheats.c): Atmosphère-format cheat code files applied to the running game (docs/development.md "Cheats")
void dm_cheats_init(void);            // Called once in host_preload after loading the modules (main.c): reads DM_CHEATS and friends, loads the build's file
void dm_cheats_present(void);         // Per presented frame (hle_nvn.c presents): applies the enabled cheats once
// The Cheats submenu's rows (front_mac.m, Mac window only). Readers of the list of cheats; the front end copies the strings out immediately
int dm_cheats_found(void);            // A cheat file is loaded (this build's, or another build's on DM_CHEATS_ANY_BUILD)
int dm_cheats_ncheats(void);          // The loaded file's cheats, in file order
const char *dm_cheats_build(void);    // This game's build ID, first 16 hex digits ("" when the main NSO has none)
const char *dm_cheats_dir_path(void); // The cheats folder ("", when neither DM_CHEATS nor DM_ROOT is set: the menu's folder action is off)
int dm_cheats_nothers(void);          // The .txt files of other builds in the folder (the menu's disabled "another version" rows)
const char *dm_cheats_other(int i);
const char *dm_cheat_name_at(int i);
const char *dm_cheat_why_at(int i);   // The disabled state's reason (" (unsupported opcode N)", " (off: ...)"); "" when plain
int dm_cheat_kind_at(int i);          // 0 a plain row (click toggles), 1 master (always on, no toggle), 2 disabled (broken or killed at run time), 3 a label (credits, a section marker)
int dm_cheat_on_at(int i);
void dm_cheat_toggle(int i);          // The click on a plain row: flips the cheat (an on / off pair as one switch) and rewrites <build ID>.enabled
void dm_cheats_reload(void);          // "Reload cheats": re-reads the file (the same path), so edits during play need no re-launch
// What the panel shows beyond the menu (hle_cheats.c header: labels and sections, the meta file of scripts/cheat_anchor.py)
enum { DM_CHEAT_LABEL = 1, DM_CHEAT_SECTION_START = 2, DM_CHEAT_SECTION_END = 4, DM_CHEAT_PAIR_ON = 8, DM_CHEAT_PAIR_OFF = 16,
       DM_CHEAT_ONCE = 32, DM_CHEAT_ASK = 64, DM_CHEAT_HOST = 128, DM_CHEAT_WEAK = 256 };   // ONCE: a "set" cheat; HOST: a never-decrease run by this host only
int dm_cheat_flags_at(int i);         // DM_CHEAT_* of entry i
const char *dm_cheat_section_at(int i);   // the section entry i lies in ("" none)
const char *dm_cheat_note_at(int i);  // the meta file's note: how the cheat was compiled, and its own note
const char *dm_cheat_type_at(int i);  // the meta type (u16, s32, f32, …), "" unknown
int dm_cheat_pair_at(int i);          // the other half of an on / off pair, -1 none
int dm_cheat_preview(int i, char *out, size_t cap);   // a dry run: one line per write it would make now ("main+0x… (2 bytes): 37 -> 999"), nothing written; returns the writes
int dm_cheat_value_get(int i, char *out, size_t cap); // an "ask" cheat's value as text: 1, or 0 when it takes none
int dm_cheat_value_set(int i, const char *text);      // set it (its type, its bounds) and keep it in <build ID>.values: 0 done, -1 refused
const char *dm_cheat_value_bounds(int i);             // "min..max" (a side empty when open), "" when it takes none
int dm_cheats_master(void);           // the master switch (off: no cheat runs; kept in the folder's .cheats-off)
void dm_cheats_master_set(int on);
int dm_cheats_safe(void);             // safe mode: the last run ended without a clean exit while cheats were on, so all start off
void dm_cheats_safe_restore(void);    // leave safe mode: the masters and the saved toggles come back
const char *dm_cheats_report(void);   // the load report: counts, duplicate names, ignored lines, carried-over toggles, Atmosphère's limits
const char *dm_cheats_version(void);  // this build's display version ("" unknown)
const char *dm_cheats_other_version(int i);   // the display version of another build's file (its meta file), "" unknown
int dm_cheats_nskipped(void);         // cheats the compiler left out of this build's file (its meta file), with their reasons
const char *dm_cheats_skipped_name(int i);
const char *dm_cheats_skipped_why(int i);
int dm_cheats_nsources(void);         // anchored sources (*.cheats.toml) in the cheats folder
const char *dm_cheats_source(int i);
void dm_cheats_exit(void);            // a clean exit (hle_lifecycle.c, atexit): removes the safe-mode flag
// Graphics lifecycle (hle_nvn.c): on=1 suspends (afterwards submit / present block, and in-flight GPU work is drained before returning), on=0 resumes; called by the iOS front end when entering and leaving the background
void dm_gfx_suspend(int on);
void dm_gfx_inactive(int on);   // hle_nvn.c: the iOS scene resigns active (1) or becomes active (0), for the bundled pipeline archive's crash guard alone (nvn_pso_guard.h)
void dm_gfx_exiting(void);      // hle_nvn.c: the graceful exit begins (hle_lifecycle.c, first), for the crash guard alone: a start that ends there is no crash of the archive
extern void (*dm_mem_ready_hook)(void);   // hle_svc.c: called once the guest's address space is reserved (mem_init_once); main.c sets it (the bundled pipeline archive's early open, nvn_mtl.m)
void dm_gfx_pressure(int level);   // hle_nvn.c: the system's memory pressure (the front ends' dispatch source): 0 back to normal, 1 warning, 2 critical; logged, and idle memory given back (DM_MEMORY_TRIM=0: logged only)
void dm_thermal_set(int level);       // hle_os.c: publish clamped thermal state 0..3 (Nominal..Critical, respecting DM_HEAT_FORCE) to the 128 B global thermal cache line
void dm_heat_poke(void);              // hle_nvn.c: the thermal state changed (the front end's notification): the heat ladder samples at the next call (nvn_heat.h)
void dm_heat_timer_tick(void);        // hle_nvn.c: the front end's 1 s timer: the heat ladder samples while no frames are presented; nothing while the app is away
uint64_t dm_gfx_trim(int level);   // hle_nvn.c: give back the idle graphics caches and sweep the guest's files now; only with no submission open and the GPU drained (dm_gfx_suspend does it going to the background); the bytes
int dm_gfx_save_wait(int wait_ms);   // hle_nvn.c: waits up to wait_ms for the pipeline archive's writes dm_gfx_suspend started (iOS: within the app's background time); 1: all written
void dm_gfx_quit(int wait_ms);   // hle_nvn.c: the process is ending (the graceful exit): what the pipeline archive has not written yet, written, waiting up to wait_ms
void dm_gfx_quit_begin(void);   // hle_nvn.c: the process is about to end (the graceful exit, oe::ExecuteProgram's hand-over): the pipeline prewarm stops and the archive starts writing what it holds, without waiting
enum { DM_QUIT_ARCH_MS = 10000 };   // what any end of the process the host controls gives the pipeline archive's write (atexit, the graceful exit): a file of 900 bases took 1.8-4 s on Macs
void dm_gfx_enter(void); void dm_gfx_leave(void);   // hle_nvn.c: the gate dm_gfx_suspend closes, entered from outside the NVN calls (the tests)
void dm_gfx_shot_at(long k, const char *path);
// The player's screenshot of the next present's game picture, as a HEIC at path, or a PNG for a .png name (nvn_mtl.m capture_present, capture_encode). 0: one is still pending,
// nothing queued. done(ctx, path, ok, thumb) on a background queue; thumb: a CGImageRef of the picture fitted in 208 x 120 pixels for the notice, only for the call (retain to keep), or NULL
int dm_gfx_capture(const char *path, void (*done)(void *ctx, const char *path, int ok, void *thumb), void *ctx);
void dm_shot_written(const char *path, int ok);   // The graphics side finished writing a screenshot to disk (diag.c: DM_TICK_HOLD=E:SHOT unfreezes on this)
void dm_host_shutdown_then(const char *why, void (*then)(void *), void *arg);   // The same, then(arg) in place of the last _exit(0) (oe::ExecuteProgram: execve of the next program)
// The start's timeline (hle_lifecycle.c, start_line.h): the "start: Play at" and "start: first frame N s after Play" lines
void dm_start_game(void);                     // main.c: the host is loaded and runs the game's code from here (reads DM_PLAY_AT, logs the Play line)
void dm_start_prepared(uint64_t ns);          // nvn_mtl.m: the prepare step held the first frame this long
void dm_start_first_frame(uint64_t at_ns);    // nvn_mtl.m: a present completed on the GPU at at_ns (now_ns); the first one logs the first-frame line
void dm_host_shutdown(const char *why);   // Graceful exit (hle_lifecycle.c): stop background threads and audio, stop the pipeline prewarm, drain graphics, write the pipeline archive, then _exit(0); used by SIGTERM and oe::ExecuteProgram
// Lock-free GPU owner byte ledger (nvn_mtl.m -> memstat.m): sub-attributes IOKit private Metal memory (unattributed phys_footprint) by NVN owner
typedef struct {
    uint64_t rt_bytes;
    uint64_t tex_bytes;
    uint64_t tex_ane_bytes;
    uint64_t heap_bytes;
    uint64_t buf_bytes;
    uint64_t defer_bytes;
} dm_gpu_owner_ledger_t;
int dm_gpu_owner_ledger(dm_gpu_owner_ledger_t *out);
