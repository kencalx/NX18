// t_gamelog.c's other side: DM_SF_DRS_LOG=1 and DM_POKOPIA_ALLOC_RETRY_LOG=0 (the switches are read once, at the first gate, so a process of its own)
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
    setenv("DM_SF_DRS_LOG", "1", 1); setenv("DM_POKOPIA_ALLOC_RETRY_LOG", "0", 1);
    uint64_t r[32] = {0}; for (int k = 0; k < 5; k++) g_cb[OBS_ALLOC_RETRY](r, (0x13c600 >> 4) << 5 | 27);
    CHECK(count("allocator") == 0, "DM_POKOPIA_ALLOC_RETRY_LOG=0: no line");
    static float state[0x451ea8 / 4]; state[0x451ea0 / 4] = 0.75f; state[0x451ea4 / 4] = 0.8125f;
    uint64_t d[32] = {0}, keep[32]; d[0] = (uint64_t)(uintptr_t)state; memcpy(keep, d, sizeof d);
    for (int k = 0; k < 601; k++) g_cb[OBS_DRS_SCALE](d, 0x451ea0 / 16);
    CHECK(!memcmp(keep, d, sizeof d), "the registers left as they were");
    CHECK(count("dynamic resolution scale 0.750 x 0.812 at update 0") == 1 && count("at update 300") == 1 && count("at update 600") == 1 && count("dynamic resolution scale") == 3, "DM_SF_DRS_LOG=1: the pair at updates 0, 300 and 600");
    d[0] = 0x10; g_cb[OBS_DRS_SCALE](d, 0x451ea0 / 16);   // update 601: not a 300th
    for (int k = 0; k < 299; k++) g_cb[OBS_DRS_SCALE](d, 0x451ea0 / 16);   // update 900 reads an unreadable state
    CHECK(count("is not readable") == 1, "an unreadable state: a red line, no crash");
    return fails != 0 ? (printf("%d of %d failed\n", fails, checks), 1) : (printf("game diagnostic gates, switches set: %d checks OK\n", checks), 0);
}
