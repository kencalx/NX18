// A game's own diagnostic gates (hle_gamelog.c): OBS_DRS_SCALE (Star Fox's dynamic resolution: off unless DM_SF_DRS_LOG=1, every 300th update, the pair at x0 + offset, an
// unreadable state a red line and no crash) and OBS_DRS_VIEW (Mario Kart 8 Deluxe's controller views: off unless DM_MK8D_DRS_LOG=1). Registers are never changed. A game's
// allocator retries are the profile key alloc_retry_lr now (t_alloc_retry.c)
#define DM_LOG_IMPL
#include "../hle_gamelog.c"
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>

static char g_log[64][512]; static int g_nlog;
void dm_log(const char *fmt, ...) { va_list ap; va_start(ap, fmt); vsnprintf(g_log[g_nlog % 64], sizeof g_log[0], fmt, ap); va_end(ap); g_nlog++; }
static int count(const char *s) { int n = 0; for (int i = 0; i < g_nlog && i < 64; i++) n += strstr(g_log[i], s) != NULL; return n; }
static void (*g_cb[OBS_MAX])(uint64_t *, int);
void gate_obs_set(int id, void (*fn)(uint64_t *regs, int param)) { g_cb[id] = fn; }

static int checks, fails;
#define CHECK(c, s) do { checks++; int ok_ = !!(c); fails += !ok_; printf("%s %s\n", ok_ ? "✓" : "✗", s); } while (0)

int main(void) {
    CHECK(g_cb[OBS_DRS_SCALE] == drs_scale && g_cb[OBS_DRS_VIEW] == drs_view && g_cb[28] == NULL, "the DRS callbacks attached, none at the retired allocator gate (28)");
    // The dynamic resolution: Star Fox's pair at +0x451ea0 of the render state, off by default
    static float state[0x451ea8 / 4]; state[0x451ea0 / 4] = 0.75f; state[0x451ea4 / 4] = 0.8125f;
    int n0 = g_nlog; uint64_t d[32] = {0}; d[0] = (uint64_t)(uintptr_t)state;
    for (int k = 0; k < 600; k++) g_cb[OBS_DRS_SCALE](d, 0x451ea0 / 16);
    CHECK(g_nlog == n0, "DRS log off by default: no line");
    // Mario Kart 8 Deluxe's controller views (OBS_DRS_VIEW): off by default
    static float view0[0x580 / 4]; view0[0x28 / 4] = 0.875f; view0[0x2c / 4] = 0.75f;
    static uint64_t ctl[4]; ctl[2] = (uint64_t)(uintptr_t)view0; d[0] = (uint64_t)(uintptr_t)ctl;
    for (int k = 0; k < 200; k++) g_cb[OBS_DRS_VIEW](d, 0x10 / 8 | (0x28 / 4) << 8);
    CHECK(g_nlog == n0, "DRS view log off by default: no line");
    return fails != 0 ? (printf("%d of %d failed\n", fails, checks), 1) : (printf("game diagnostic gates: %d checks OK\n", checks), 0);
}
