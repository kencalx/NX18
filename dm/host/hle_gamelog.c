// A game's own diagnostic gates: observation gates a game's patches.py places where its code shows something a log line can price (dm.h OBS_ALLOC_RETRY, OBS_DRS_SCALE). Read only:
// the callbacks change no register. Each logs only while its switch is on, at most a few lines, and reads guest memory with vm_read_overwrite, so a bad pointer is no crash.
// The numbers' upper bits carry what the row knows of its build (the function, a register, a field offset), so the host holds no address of its own
#include "hle.h"
#include <mach/mach.h>
#include <stdatomic.h>

static int rd(uint64_t a, void *out, size_t n) { vm_size_t got = 0; return a >= 0x1000 && vm_read_overwrite(mach_task_self(), (vm_address_t)a, n, (vm_address_t)out, &got) == KERN_SUCCESS && got == n; }
static int sw_on(const char *name, int def) { const char *e = getenv(name); return e && *e ? strcmp(e, "0") != 0 : def; }   // unset or empty: def; 0: off; anything else: on

// A null allocation retried (OBS_ALLOC_RETRY; Pokémon Pokopia's six allocator front-ends main+0x13c240..+0x13c600 sleep 1 ms and retry up to 5,000 times, so a full heap shows as
// a freeze of up to 5 s): the gate is the sleep's argument, param = the function's offset / 16 << 5 | the retry count's register. At most 8 lines, then one that says the rest are
// counted only. DM_POKOPIA_ALLOC_RETRY_LOG (on unless 0): its first user's name
static _Atomic unsigned g_ar_n;
static void alloc_retry(uint64_t *regs, int param) {
    static int on = -1;
    if (on < 0) on = sw_on("DM_POKOPIA_ALLOC_RETRY_LOG", 1);
    if (!on) return;
    unsigned n = atomic_fetch_add_explicit(&g_ar_n, 1, memory_order_relaxed) + 1;
    unsigned fn = (unsigned)(param >> 5) << 4, reg = (unsigned)param & 31;
    if (n <= 8) LOG("[RED] [game] allocator main+%#x: a null allocation, retry %llu of its 5,000 after a 1 ms sleep (a full heap freezes the game up to 5 s; DM_POKOPIA_ALLOC_RETRY_LOG)", fn, (unsigned long long)(uint32_t)regs[reg] + 1);
    if (n == 8) LOG("[game] allocator retries: later ones are not logged");
}

// The game's dynamic resolution (OBS_DRS_SCALE; Star Fox's update main+0xb45ae40, its render state in x0, the scale pair at +0x451ea0): every 300th update, the pair the update
// left the frame before. param = the pair's offset / 16. DM_SF_DRS_LOG=1 (off by default): its first user's name
static void drs_scale(uint64_t *regs, int param) {
    static int on = -1;
    if (on < 0) { on = sw_on("DM_SF_DRS_LOG", 0); if (on) LOG("[game] dynamic resolution: its scale every 300 updates (DM_SF_DRS_LOG)"); }
    if (!on) return;
    static uint64_t n;   // the update's own thread only
    if (n++ % 300) return;
    float xy[2];
    if (!rd(regs[0] + (uint64_t)param * 16, xy, sizeof xy)) { LOG("[RED] [game] dynamic resolution: its state at %#llx is not readable", (unsigned long long)regs[0]); return; }
    LOG("[game] dynamic resolution scale %.3f x %.3f at update %llu", xy[0], xy[1], (unsigned long long)n - 1);
}

__attribute__((constructor)) static void gamelog_attach(void) { gate_obs_set(OBS_ALLOC_RETRY, alloc_retry); gate_obs_set(OBS_DRS_SCALE, drs_scale); }
