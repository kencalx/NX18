// A game's own diagnostic gates: observation gates a game's patches.py places where its code shows something a log line can price (dm.h OBS_DRS_SCALE, OBS_DRS_VIEW). Read only:
// the callbacks change no register. Each logs only while its switch is on, at most a few lines, and reads guest memory with vm_read_overwrite, so a bad pointer is no crash.
// The numbers' upper bits carry what the row knows of its build (the function, a register, a field offset), so the host holds no address of its own
#include "hle.h"
#include <mach/mach.h>

static int rd(uint64_t a, void *out, size_t n) { vm_size_t got = 0; return a >= 0x1000 && vm_read_overwrite(mach_task_self(), (vm_address_t)a, n, (vm_address_t)out, &got) == KERN_SUCCESS && got == n; }
static int sw_on(const char *name, int def) { const char *e = getenv(name); return e && *e ? strcmp(e, "0") != 0 : def; }   // unset or empty: def; 0: off; anything else: on

// A null allocation retried was OBS_ALLOC_RETRY (Pokémon Pokopia's six allocator front-ends, 2026-11-28): it is now the profile key alloc_retry_lr for every game, which names
// the retries' sleeps by their return addresses and costs no gate (hle_thread.c alloc_retry_note, DM_ALLOC_RETRY_LOG)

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

// A dynamic resolution controller's views (OBS_DRS_VIEW; Mario Kart 8 Deluxe 4.0.1's gsys controller main+0x71583c, its state in x0: [x0+0x10] its views, 0x580 bytes each, view 0's
// scale at +0x28 and its floor at +0x2c; NX18-X2.0 s1-ghidra-2026-11-29.md P2, E12): every 60th call (about once a second at 60 fps; the controller runs once a frame) view 0's scale
// and the floor after it. param = the views pointer's offset / 8 | the scale's offset / 4 << 8. DM_MK8D_DRS_LOG=1 (off by default): its first user's name
static void drs_view(uint64_t *regs, int param) {
    static int on = -1;
    if (on < 0) { on = sw_on("DM_MK8D_DRS_LOG", 0); if (on) LOG("[game] dynamic resolution: view 0's scale every 60 controller updates (DM_MK8D_DRS_LOG)"); }
    if (!on) return;
    static uint64_t n;   // the controller's own thread only
    if (n++ % 60) return;
    uint64_t views; float sf[2];
    if (!rd(regs[0] + (uint64_t)(param & 0xff) * 8, &views, sizeof views) || !rd(views + (uint64_t)((param >> 8) & 0xff) * 4, sf, sizeof sf)) {
        LOG("[RED] [game] dynamic resolution: its views at %#llx are not readable", (unsigned long long)regs[0]); return; }
    LOG("[game] dynamic resolution view 0 scale %.3f (its floor %.3f) at update %llu", sf[0], sf[1], (unsigned long long)n - 1);
}

__attribute__((constructor)) static void gamelog_attach(void) { gate_obs_set(OBS_DRS_SCALE, drs_scale); gate_obs_set(OBS_DRS_VIEW, drs_view); }
