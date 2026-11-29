// A game's own diagnostic gates (hle_gamelog.c): OBS_ALLOC_RETRY (Pokémon Pokopia's allocator front-ends: on unless DM_POKOPIA_ALLOC_RETRY_LOG=0, at most 8 lines, the function and
// the retry count from the number's upper bits) and OBS_DRS_SCALE (Star Fox's dynamic resolution: off unless DM_SF_DRS_LOG=1, every 300th update, the pair at x0 + offset, an
// unreadable state a red line and no crash). Registers are never changed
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
    CHECK(g_cb[OBS_ALLOC_RETRY] == alloc_retry && g_cb[OBS_DRS_SCALE] == drs_scale, "both callbacks attached");
    // The allocator: Pokopia's first front-end, main+0x13c240, its count in w23 (patches.py's number: 28 | (0x13c240 >> 4 << 5 | 23) << 8)
    unsetenv("DM_POKOPIA_ALLOC_RETRY_LOG");
    int param = (0x13c240 >> 4) << 5 | 23;
    uint64_t r[32] = {0}, keep[32];
    int same = 1;
    for (int k = 0; k < 12; k++) { r[23] = (uint64_t)k; memcpy(keep, r, sizeof r); g_cb[OBS_ALLOC_RETRY](r, param); same &= !memcmp(keep, r, sizeof r); }
    CHECK(same, "the registers left as they were");
    CHECK(count("allocator main+0x13c240: a null allocation, retry 1 of") == 1 && count("retry 8 of") == 1 && count("retry 9 of") == 0, "on by default: retries 1 to 8 logged with the function and the count");
    CHECK(count("later ones are not logged") == 1, "  then one line that says the rest are not");
    // The dynamic resolution: Star Fox's pair at +0x451ea0 of the render state, off by default
    static float state[0x451ea8 / 4]; state[0x451ea0 / 4] = 0.75f; state[0x451ea4 / 4] = 0.8125f;
    int n0 = g_nlog; uint64_t d[32] = {0}; d[0] = (uint64_t)(uintptr_t)state;
    for (int k = 0; k < 600; k++) g_cb[OBS_DRS_SCALE](d, 0x451ea0 / 16);
    CHECK(g_nlog == n0, "DRS log off by default: no line");
    return fails != 0 ? (printf("%d of %d failed\n", fails, checks), 1) : (printf("game diagnostic gates: %d checks OK\n", checks), 0);
}
