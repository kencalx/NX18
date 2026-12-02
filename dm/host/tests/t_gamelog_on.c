// t_gamelog.c's other side: DM_SF_DRS_LOG=1 and DM_MK8D_DRS_LOG=1 (the switches are read once, at the first gate, so a process of its own)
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
    setenv("DM_SF_DRS_LOG", "1", 1); setenv("DM_MK8D_DRS_LOG", "1", 1);
    static float state[0x451ea8 / 4]; state[0x451ea0 / 4] = 0.75f; state[0x451ea4 / 4] = 0.8125f;
    uint64_t d[32] = {0}, keep[32]; d[0] = (uint64_t)(uintptr_t)state; memcpy(keep, d, sizeof d);
    for (int k = 0; k < 601; k++) g_cb[OBS_DRS_SCALE](d, 0x451ea0 / 16);
    CHECK(!memcmp(keep, d, sizeof d), "the registers left as they were");
    CHECK(count("dynamic resolution scale 0.750 x 0.812 at update 0") == 1 && count("at update 300") == 1 && count("at update 600") == 1 && count("dynamic resolution scale") == 3, "DM_SF_DRS_LOG=1: the pair at updates 0, 300 and 600");
    d[0] = 0x10; g_cb[OBS_DRS_SCALE](d, 0x451ea0 / 16);   // update 601: not a 300th
    for (int k = 0; k < 299; k++) g_cb[OBS_DRS_SCALE](d, 0x451ea0 / 16);   // update 900 reads an unreadable state
    CHECK(count("is not readable") == 1, "an unreadable state: a red line, no crash");
    // DM_MK8D_DRS_LOG=1 (OBS_DRS_VIEW): view 0's scale and floor every 60th update, through the views pointer at +0x10, the scale at +0x28
    static float view0[0x580 / 4]; view0[0x28 / 4] = 0.875f; view0[0x2c / 4] = 0.75f;
    static uint64_t ctl[4]; ctl[2] = (uint64_t)(uintptr_t)view0; uint64_t v[32] = {0}; v[0] = (uint64_t)(uintptr_t)ctl; memcpy(keep, v, sizeof v);
    for (int k = 0; k < 121; k++) g_cb[OBS_DRS_VIEW](v, 0x10 / 8 | (0x28 / 4) << 8);
    CHECK(!memcmp(keep, v, sizeof v), "the controller's registers left as they were");
    CHECK(count("dynamic resolution view 0 scale 0.875 (its floor 0.750) at update 0") == 1 && count("view 0 scale 0.875 (its floor 0.750) at update 60") == 1 && count("at update 120") == 1 && count("view 0 scale") == 3, "DM_MK8D_DRS_LOG=1: view 0's scale and floor at updates 0, 60 and 120");
    ctl[2] = 0x10; for (int k = 0; k < 60; k++) g_cb[OBS_DRS_VIEW](v, 0x10 / 8 | (0x28 / 4) << 8);   // update 180 reads unreadable views
    CHECK(count("its views at") == 1, "unreadable views: a red line, no crash");
    return fails != 0 ? (printf("%d of %d failed\n", fails, checks), 1) : (printf("game diagnostic gates, switches set: %d checks OK\n", checks), 0);
}
