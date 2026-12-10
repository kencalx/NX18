// Standalone portable C11 unit and regression suite for Wave 15B:
//   1. 2-P-core aggregate RT computation budget clamping & dm-encode workgroup isolation (dm/gfx/nvn/nvn_rt.h)
//   2. iOS default priority->QoS edges 44,47 (dm/host/hle_thread.c)
//   3. nvnCommandBufferAddCommandMemory pool-tail over-ask clamping (dm/gfx/nvn/hle_nvn.c)
//   4. Multi-module SWITCH_STATE_OFF (ENV:) support alongside main FPS_STATE_OFF (dm/host/loader.c)
//
// Standalone build (macOS, Linux, Windows):
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -g -O1 t_w15_clpc_and_cmdpool.c -o t_w15_clpc_and_cmdpool
// Real-loader build (links ../loader.c directly, same flags as t_state_env):
//   clang -std=c11 -O1 -g -Wall -Werror -Wno-unused-function -Wno-deprecated-declarations -DW15_TEST_REAL_LOADER -I.. <GINC> t_w15_clpc_and_cmdpool.c -o t_w15_real_loader

#include "../../gfx/nvn/nvn_rt.h"
#include <math.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef W15_TEST_REAL_LOADER
#include "../loader.c"
void mtl_present_screen(uint32_t w, uint32_t h) { (void)w; (void)h; }
int front_env_copy(const char *name, char *out, size_t cap) {
    const char *e = getenv(name);
    if (cap) snprintf(out, cap, "%s", e ? e : "");
    return e != NULL;
}
struct dm_flags g_flag;
uint64_t now_ns(void) { return 0; }
void gate_register(uint64_t a, const char *k, int n, uint64_t o) { (void)a; (void)k; (void)n; (void)o; }
void hlecount_seal(void) {}
void *hlecount_wrap(const char *kind, const char *name, void *fn) { (void)kind; (void)name; return fn; }
uint64_t resolve_import(module_t *m, const char *name) { (void)m; (void)name; return 0; }
int hle_implements(const char *name) { (void)name; return 0; }
int svc_nro_deactivate(module_t *m) { m->loaded = 0; return 1; }
#endif

static int g_checks = 0;
static int g_failed = 0;

#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

// ---------------------------------------------------------------------------
// 1. 2-P-core aggregate RT budget clamp & dm-encode workgroup isolation
//    (exercises real nvn_rt_budget_pct_parse & nvn_rt_budget_clamp_ms in nvn_rt.h)
// ---------------------------------------------------------------------------
static int sim_enc_frame_wg_allowed(const char *who, int pcores, const char *env_enc_wg) {
    if (!who || strcmp(who, "dm-encode") != 0) return 1;
    if (env_enc_wg && *env_enc_wg) return atoi(env_enc_wg) != 0;
    return pcores > 2;
}

static void test_rt_budget_and_wg(void) {
    const double P60 = 1000.0 / 60.0;   // 16.666667 ms
    const double P120 = 1000.0 / 120.0; // 8.333333 ms
    const double B2P = P60 * 1.45;      // 24.166667 ms

    // Env parser checks
    CHECK(nvn_rt_budget_pct_parse(NULL, 2) == 145, "2-P-core default DM_RT_BUDGET_PCT is 145");
    CHECK(nvn_rt_budget_pct_parse("", 2) == 145, "2-P-core empty DM_RT_BUDGET_PCT is 145");
    CHECK(nvn_rt_budget_pct_parse(NULL, 4) == 0, "4-P-core Mac default DM_RT_BUDGET_PCT is 0 (disabled)");
    CHECK(nvn_rt_budget_pct_parse("0", 2) == 0, "DM_RT_BUDGET_PCT=0 disables budget on 2-P-core");
    CHECK(nvn_rt_budget_pct_parse("50", 2) == 50, "DM_RT_BUDGET_PCT=50 valid lower bound");
    CHECK(nvn_rt_budget_pct_parse("400", 4) == 400, "DM_RT_BUDGET_PCT=400 valid upper bound");
    CHECK(nvn_rt_budget_pct_parse("49", 2) == 145, "DM_RT_BUDGET_PCT=49 rejected -> default");
    CHECK(nvn_rt_budget_pct_parse("401", 2) == 145, "DM_RT_BUDGET_PCT=401 rejected -> default");
    CHECK(nvn_rt_budget_pct_parse("-10", 2) == 145, "DM_RT_BUDGET_PCT=-10 rejected -> default");
    CHECK(nvn_rt_budget_pct_parse("145x", 2) == 145, "DM_RT_BUDGET_PCT trailing junk -> default");

    // 2-P-core iPhone Castle Town scenario: 8.17 + 15.00 + 14.60 = 37.77 ms -> <= 24.17 ms
    double act[3] = {8.17, 15.00, 14.60};
    double r1 = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_REPLAY, P60, 15.00, act, 2, 145);
    act[1] = r1;
    double e1 = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_ENCODE, P60, 14.60, act, 2, 145);
    act[2] = e1;
    double m1 = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_MAIN, P60, 8.17, act, 2, 145);
    act[0] = m1;
    CHECK(e1 <= P60 * 0.30 + 1e-6 && e1 >= P60 * NVN_RTW_FLOOR - 1e-6, "dm-encode capped <= 5.0 ms and >= floor");
    CHECK(m1 + r1 + e1 <= B2P + 1e-5, "aggregate main+replay+encode <= 24.17 ms at 60 Hz");
    CHECK(fabs(m1 - 8.17) < 1e-5, "main keeps full 8.17 ms under 2-P-core budget");
    CHECK(r1 >= 9.9 && r1 <= 11.01, "replay gets remaining ~11.0 ms without starving");

    // Encode ticks first while main=8.17, replay=15.00: encode trimmed to floor (1.667 ms)
    double act_enc_first[3] = {8.17, 15.00, 0.0};
    double ef = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_ENCODE, P60, 14.60, act_enc_first, 2, 145);
    CHECK(fabs(ef - P60 * NVN_RTW_FLOOR) < 1e-5, "encode trims to floor_ms when main+replay already near budget");

    // Starvation recovery (Wave 16): main=6.91, replay=15.00, dm-encode was clamped to 2.25 ms and now needs 4.50 ms.
    // Once replay sees dm-encode's unclamped demand (max(decl, want) = 4.50 ms), replay yields 15.00 -> 12.76 ms and dm-encode recovers to 4.50 ms.
    CHECK(nvn_rt_enc_starved(P60, 2.25, 4.50), "dm-encode at 2.25 ms wanting 4.50 ms is detected as starved");
    CHECK(!nvn_rt_enc_starved(P60, 5.00, 14.60), "dm-encode already at enc_cap (5.00 ms) is not flagged as starved");
    CHECK(!nvn_rt_enc_starved(P60, 0.0, 4.50), "inactive dm-encode (decl 0) is not flagged as starved");
    double st_act[3] = {6.91, 15.00, 4.50};   // active[2] = max(decl 2.25, want 4.50)
    double sr = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_REPLAY, P60, 15.00, st_act, 2, 145);
    st_act[1] = sr;
    double se = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_ENCODE, P60, 4.50, st_act, 2, 145);
    CHECK(fabs(sr - (B2P - 6.91 - 4.50)) < 1e-4, "replay yields from 15.00 to ~12.76 ms to unstarve dm-encode");
    CHECK(fabs(se - 4.50) < 1e-4, "dm-encode recovers full 4.50 ms once replay yields");
    CHECK(6.91 + sr + se <= B2P + 1e-5, "starvation recovery keeps aggregate within 145% budget");

    // Both main and replay want 15.00 ms with encode active: neither starves and sum <= 24.17 ms
    double heavy[3] = {15.00, 15.00, 14.60};
    double hm = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_MAIN, P60, 15.00, heavy, 2, 145);
    heavy[0] = hm;
    double hr = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_REPLAY, P60, 15.00, heavy, 2, 145);
    heavy[1] = hr;
    double he = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_ENCODE, P60, 14.60, heavy, 2, 145);
    heavy[2] = he;
    CHECK(hm >= (B2P - 5.0) * 0.48 - 1e-5, "main guaranteed >= 48% of main+replay share");
    CHECK(hr >= (B2P - 5.0) * 0.52 - 1e-5, "replay guaranteed >= 52% of main+replay share");
    CHECK(he <= 5.0 + 1e-5, "encode stays <= 5.0 ms");
    CHECK(hm + hr + he <= B2P + 1e-5, "heavy triple-RT total <= 24.17 ms");

    // Short period (120 Hz): floor >= 1.0 ms respected
    double act120[3] = {7.0, 7.0, 5.0};
    double e120 = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_ENCODE, P120, 5.0, act120, 2, 145);
    CHECK(fabs(e120 - 1.0) < 1e-5, "120 Hz floor is at least 1.0 ms");

    // 4-P-core Mac uncapped (default budget_pct = 0 or -1)
    double mac_act[3] = {8.17, 15.00, 14.60};
    CHECK(fabs(nvn_rt_budget_clamp_ms(NVN_RT_SLOT_ENCODE, P60, 14.60, mac_act, 4, -1) - 14.60) < 1e-6,
          "4-P-core Mac encode uncapped");
    CHECK(fabs(nvn_rt_budget_clamp_ms(NVN_RT_SLOT_REPLAY, P60, 15.00, mac_act, 4, 0) - 15.00) < 1e-6,
          "4-P-core Mac replay uncapped");

    // DM_RT_BUDGET_PCT=0 uncapped even on 2-P-core iPhone
    CHECK(fabs(nvn_rt_budget_clamp_ms(NVN_RT_SLOT_ENCODE, P60, 14.60, mac_act, 2, 0) - 14.60) < 1e-6,
          "DM_RT_BUDGET_PCT=0 leaves encode uncapped on 2-P-core");
    CHECK(fabs(nvn_rt_budget_clamp_ms(NVN_RT_SLOT_REPLAY, P60, 15.00, mac_act, 2, 0) - 15.00) < 1e-6,
          "DM_RT_BUDGET_PCT=0 leaves replay uncapped on 2-P-core");

    // dm-encode frame workgroup isolation on 2-P-core host
    CHECK(!sim_enc_frame_wg_allowed("dm-encode", 2, NULL), "dm-encode skipped from nx18-frame on 2-P-core by default");
    CHECK(sim_enc_frame_wg_allowed("dm-encode", 2, "1"), "DM_ENC_FRAME_WG=1 opts dm-encode back into nx18-frame");
    CHECK(sim_enc_frame_wg_allowed("dm-encode", 4, NULL), "dm-encode joins nx18-frame on 4-P-core Mac by default");
    CHECK(sim_enc_frame_wg_allowed("NVN queue replay", 2, NULL), "NVN queue replay always joins nx18-frame on 2-P-core");
}

// ---------------------------------------------------------------------------
// 2. iOS default priority->QoS edge (g_qos_e1 = 44, g_qos_e2 = 47)
// ---------------------------------------------------------------------------
enum { W15_QOS_UT = 0x11u, W15_QOS_IN = 0x19u, W15_QOS_UI = 0x21u };

static uint32_t sim_ios_prio_qos(int prio) {
    const int e1 = 44, e2 = 47;
    return prio <= e1 ? W15_QOS_UI : prio <= e2 ? W15_QOS_IN : W15_QOS_UT;
}

static void test_ios_qos_edges(void) {
    CHECK(sim_ios_prio_qos(32) == W15_QOS_UI, "iOS prio 32 (audio/high) -> UI");
    CHECK(sim_ios_prio_qos(43) == W15_QOS_UI, "iOS prio 43 -> UI");
    CHECK(sim_ios_prio_qos(44) == W15_QOS_UI, "iOS prio 44 (Horizon DefaultThreadPriority / intra-frame worker) -> UI");
    CHECK(sim_ios_prio_qos(45) == W15_QOS_IN, "iOS prio 45 -> IN");
    CHECK(sim_ios_prio_qos(47) == W15_QOS_IN, "iOS prio 47 -> IN");
    CHECK(sim_ios_prio_qos(48) == W15_QOS_UT, "iOS prio 48 -> UT");
    CHECK(sim_ios_prio_qos(60) == W15_QOS_UT, "iOS prio 60 -> UT");
}

// ---------------------------------------------------------------------------
// 3. nvnCommandBufferAddCommandMemory pool-tail over-ask clamping
//    (mirrors dm/gfx/nvn/hle_nvn.c nvnCommandBufferAddCommandMemory)
// ---------------------------------------------------------------------------
typedef struct { uint32_t op, size; } sim_op_hdr;
typedef struct { uint32_t magic; uint8_t *mem; uint64_t size; } sim_pool_t;
typedef struct { uint8_t *cur, *end; size_t cmd_size; uint64_t used; } sim_cmd_t;

static uint8_t *sim_align8(uint8_t *p) { return (uint8_t *)(((uintptr_t)p + 7u) & ~(uintptr_t)7u); }

static int g_sim_red_logs = 0;
static int g_sim_hostsegs = 0;
static uint8_t g_sim_hostseg_buf[4096];

static void sim_add_command_memory(sim_cmd_t *c, const sim_pool_t *pl, ptrdiff_t off, size_t n) {
    if (pl) c->cmd_size = n;
    if (!pl || n < sizeof(sim_op_hdr)) {
        g_sim_hostsegs++;
        c->cur = sim_align8(g_sim_hostseg_buf);
        c->end = g_sim_hostseg_buf + sizeof g_sim_hostseg_buf;
        return;
    }
    if (pl->magic != 0x4c4f4f50u || !pl->mem) {
        g_sim_red_logs++;
        return;
    }
    if (off < 0 || (uint64_t)off >= pl->size || pl->size - (uint64_t)off < sizeof(sim_op_hdr)) {
        g_sim_red_logs++;
        g_sim_hostsegs++;
        c->cur = sim_align8(g_sim_hostseg_buf);
        c->end = g_sim_hostseg_buf + sizeof g_sim_hostseg_buf;
        return;
    }
    uint64_t rem = pl->size - (uint64_t)off;
    size_t avail = n > rem ? (size_t)rem : n;
    uint8_t *mem = pl->mem + off;
    uint8_t *start = sim_align8(mem), *end = mem + avail;
    if (start > end) start = end;
    c->cur = start;
    c->end = end;
    c->used = 0;
}

static void test_add_command_memory_tail_clamp(void) {
    uint8_t *pool_mem = (uint8_t *)calloc(1, 0x100000);
    CHECK(pool_mem != NULL, "allocate 1 MiB synthetic pool");
    if (!pool_mem) return;
    sim_pool_t pl = { .magic = 0x4c4f4f50u, .mem = pool_mem, .size = 0x100000 };
    sim_cmd_t cb;

    // TotK / agl pool-tail over-ask: off=0xffe08, n=0x200, pool=0x100000 -> avail=0x1f8, cmd_size=0x200, 0 [RED], 0 hostseg
    memset(&cb, 0, sizeof cb);
    g_sim_red_logs = 0; g_sim_hostsegs = 0;
    sim_add_command_memory(&cb, &pl, 0xffe08, 0x200);
    CHECK(cb.cmd_size == 0x200, "pool-tail clamp preserves cmd_size = 0x200");
    CHECK(cb.cur == pool_mem + 0xffe08, "pool-tail clamp starts at pool_mem + 0xffe08");
    CHECK(cb.end == pool_mem + 0x100000, "pool-tail clamp ends exactly at pool_mem + pool.size");
    CHECK((size_t)(cb.end - cb.cur) == 0x1f8, "pool-tail clamp usable avail = 0x1f8");
    CHECK(g_sim_red_logs == 0, "pool-tail clamp emits 0 [RED] logs");
    CHECK(g_sim_hostsegs == 0, "pool-tail clamp leaks 0 hostseg_t blocks");

    // Exact sizeof(op_hdr) = 8 bytes left at tail: off=0xffff8, n=0x200 -> avail=8, 0 [RED], 0 hostseg
    memset(&cb, 0, sizeof cb);
    g_sim_red_logs = 0; g_sim_hostsegs = 0;
    sim_add_command_memory(&cb, &pl, 0xffff8, 0x200);
    CHECK((size_t)(cb.end - cb.cur) == 8 && cb.cmd_size == 0x200, "8-byte tail clamps cleanly");
    CHECK(g_sim_red_logs == 0 && g_sim_hostsegs == 0, "8-byte tail emits 0 [RED] and 0 hostseg");

    // Less than sizeof(op_hdr) left: off=0xffffc (4 bytes) -> [RED] + hostseg fallback
    memset(&cb, 0, sizeof cb);
    g_sim_red_logs = 0; g_sim_hostsegs = 0;
    sim_add_command_memory(&cb, &pl, 0xffffc, 0x200);
    CHECK(g_sim_red_logs == 1 && g_sim_hostsegs == 1, "off=0xffffc (< sizeof(op_hdr) left) still fails with [RED] + hostseg");

    // At pool end: off=0x100000 -> [RED] + hostseg fallback
    memset(&cb, 0, sizeof cb);
    g_sim_red_logs = 0; g_sim_hostsegs = 0;
    sim_add_command_memory(&cb, &pl, 0x100000, 0x200);
    CHECK(g_sim_red_logs == 1 && g_sim_hostsegs == 1, "off=0x100000 (at pool end) still fails with [RED] + hostseg");

    // Negative offset: off=-8 -> [RED] + hostseg fallback
    memset(&cb, 0, sizeof cb);
    g_sim_red_logs = 0; g_sim_hostsegs = 0;
    sim_add_command_memory(&cb, &pl, -8, 0x200);
    CHECK(g_sim_red_logs == 1 && g_sim_hostsegs == 1, "off<0 still fails with [RED] + hostseg");

    // Normal in-bounds grant: off=0x1000, n=0x200 -> exact 0x200
    memset(&cb, 0, sizeof cb);
    g_sim_red_logs = 0; g_sim_hostsegs = 0;
    sim_add_command_memory(&cb, &pl, 0x1000, 0x200);
    CHECK((size_t)(cb.end - cb.cur) == 0x200 && cb.cur == pool_mem + 0x1000, "in-bounds grant unchanged");
    CHECK(g_sim_red_logs == 0 && g_sim_hostsegs == 0, "in-bounds grant emits 0 [RED] and 0 hostseg");

    free(pool_mem);
}

// ---------------------------------------------------------------------------
// 4. Multi-module SWITCH_STATE_OFF (ENV:) support
// ---------------------------------------------------------------------------
#ifdef W15_TEST_REAL_LOADER
static uint32_t read_u32(const uint8_t *page, unsigned off) {
    uint32_t v = 0;
    memcpy(&v, page + off, sizeof v);
    return v;
}

static void test_multimod_switch_real_loader(void) {
    static _Alignas(0x4000) uint8_t main_img[0xc000];
    static _Alignas(0x4000) uint8_t sdk_img[0xc000];
    static _Alignas(0x4000) uint8_t sub_img[0xc000];
    memset(main_img, 0, sizeof main_img);
    memset(sdk_img, 0, sizeof sdk_img);
    memset(sub_img, 0, sizeof sub_img);

    dm_fps_state = NULL; g_env_mod = NULL; g_env_page = NULL;
    atomic_store(&g_aux_env_n, 0);

    module_t m_main = {0}, m_sdk = {0}, m_sub = {0};
    strcpy(m_main.name, "main");
    m_main.base = main_img; m_main.size = sizeof main_img;
    m_main.key_page_off = 0x4000; m_main.key_page_size = 0x4000;
    m_main.fps_state_off = 0x8000;
    m_main.n_state_env = 1;
    strcpy(m_main.state_env[0].name, "DM_W15_MAIN_SW");
    m_main.state_env[0].off = 0x300; m_main.state_env[0].def = 1;
    m_main.state_env[0].lo = 1; m_main.state_env[0].hi = 4;

    strcpy(m_sdk.name, "sdk");
    m_sdk.base = sdk_img; m_sdk.size = sizeof sdk_img;
    m_sdk.key_page_off = 0x4000; m_sdk.key_page_size = 0x4000;
    m_sdk.switch_state_off = 0x8000;
    m_sdk.n_state_env = 1;
    strcpy(m_sdk.state_env[0].name, "DM_X18_RENAME");
    m_sdk.state_env[0].off = 0xff0; m_sdk.state_env[0].def = 1;
    m_sdk.state_env[0].lo = 1; m_sdk.state_env[0].hi = 1;

    strcpy(m_sub.name, "subsdk0");
    m_sub.base = sub_img; m_sub.size = sizeof sub_img;
    m_sub.key_page_off = 0x4000; m_sub.key_page_size = 0x4000;
    m_sub.switch_state_off = 0x8000;
    m_sub.n_state_env = 1;
    strcpy(m_sub.state_env[0].name, "DM_X18_RENAME");
    m_sub.state_env[0].off = 0xff0; m_sub.state_env[0].def = 1;
    m_sub.state_env[0].lo = 1; m_sub.state_env[0].hi = 1;

    unsetenv("DM_W15_MAIN_SW"); unsetenv("DM_X18_RENAME");
    setenv("DM_FPS_TARGET", "60", 1); unsetenv("DM_RENDER_SCALE");
    unsetenv("DM_DYNAMIC_RESOLUTION"); unsetenv("DM_SCREEN_ASPECT"); unsetenv("DM_MOD_ULTRAWIDE");

    install_fps_state(&m_main);
    install_switch_page(&m_sdk);
    install_switch_page(&m_sub);

    CHECK(dm_fps_state == main_img + 0x8000, "dm_fps_state stays strictly on main's page");
    CHECK(g_env_mod == &m_main && g_env_page == main_img + 0x8000, "g_env_mod/g_env_page stay on main");
    CHECK(atomic_load(&g_aux_env_n) == 2, "sdk and subsdk0 registered in g_aux_env");
    CHECK(read_u32(main_img + 0x8000, 0x300) == 1, "main default written at install");
    CHECK(read_u32(sdk_img + 0x8000, 0xff0) == 1, "sdk DM_X18_RENAME default=1 written at install");
    CHECK(read_u32(sub_img + 0x8000, 0xff0) == 1, "subsdk0 DM_X18_RENAME default=1 written at install");

    // Re-installing sdk updates in place (no duplicate slot)
    install_switch_page(&m_sdk);
    CHECK(atomic_load(&g_aux_env_n) == 2, "re-installing sdk does not duplicate g_aux_env slot");

    // dm_fps_state_apply() updates main AND sdk/subsdk0 from env
    setenv("DM_W15_MAIN_SW", "3", 1);
    setenv("DM_X18_RENAME", "0", 1);
    dm_fps_state_apply();
    CHECK(dm_fps_state == main_img + 0x8000, "dm_fps_state unchanged after apply");
    CHECK(read_u32(main_img + 0x8000, 0x300) == 3, "main switch updated by dm_fps_state_apply");
    CHECK(read_u32(sdk_img + 0x8000, 0xff0) == 0, "sdk DM_X18_RENAME updated to 0 by dm_fps_state_apply");
    CHECK(read_u32(sub_img + 0x8000, 0xff0) == 0, "subsdk0 DM_X18_RENAME updated to 0 by dm_fps_state_apply");
    CHECK(read_u32(sdk_img + 0x8000, 0x0) == 0 && read_u32(sdk_img + 0x8000, 0x10) == 0, "sdk page has no fps_state fields written");

    // dm_state_env_tick(59) ignored; dm_state_env_tick(60) updates both main and aux modules live
    setenv("DM_W15_MAIN_SW", "2", 1);
    setenv("DM_X18_RENAME", "1", 1);
    dm_state_env_tick(59);
    CHECK(read_u32(main_img + 0x8000, 0x300) == 3 && read_u32(sdk_img + 0x8000, 0xff0) == 0,
          "dm_state_env_tick(59) does not tick");
    dm_state_env_tick(60);
    CHECK(read_u32(main_img + 0x8000, 0x300) == 2, "main switch updated live at frame 60");
    CHECK(read_u32(sdk_img + 0x8000, 0xff0) == 1, "sdk DM_X18_RENAME updated live to 1 at frame 60");
    CHECK(read_u32(sub_img + 0x8000, 0xff0) == 1, "subsdk0 DM_X18_RENAME updated live to 1 at frame 60");

    // Removing subsdk0 (NRO unload path) removes only subsdk0
    aux_env_remove(&m_sub);
    CHECK(atomic_load(&g_aux_env_n) == 1, "aux_env_remove removes unloaded module");
    setenv("DM_X18_RENAME", "0", 1);
    dm_state_env_tick(120);
    CHECK(read_u32(sdk_img + 0x8000, 0xff0) == 0, "sdk still updates after subsdk0 removed");
    CHECK(read_u32(sub_img + 0x8000, 0xff0) == 1, "removed subsdk0 is no longer touched");

    // Non-main switch page works even when main has NO state/switch page (dm_fps_state == NULL, g_env_mod == NULL)
    dm_fps_state = NULL; g_env_mod = NULL; g_env_page = NULL;
    setenv("DM_X18_RENAME", "1", 1);
    dm_fps_state_apply();
    CHECK(dm_fps_state == NULL && read_u32(sdk_img + 0x8000, 0xff0) == 1,
          "sdk switch updates via dm_fps_state_apply even when main has no state page");
    setenv("DM_X18_RENAME", "0", 1);
    dm_state_env_tick(180);
    CHECK(dm_fps_state == NULL && read_u32(sdk_img + 0x8000, 0xff0) == 0,
          "sdk switch updates via dm_state_env_tick(180) even when main has no state page");

    aux_env_remove(&m_sdk);
    unsetenv("DM_W15_MAIN_SW"); unsetenv("DM_X18_RENAME"); unsetenv("DM_FPS_TARGET");
}
#else
// Portable mirror of loader.c multi-module switch-page routing (for Windows/Linux standalone builds without Apple headers)
typedef struct {
    char name[32];
    uint8_t *base;
    size_t size;
    uint64_t fps_state_off, switch_state_off;
    struct { char name[32]; uint32_t off, def, lo, hi; } state_env[4];
    int n_state_env;
} sim_mod_t;

static uint8_t *s_fps_state;
static sim_mod_t *s_env_mod;
static uint8_t *s_env_page;
enum { SIM_AUX_MAX = 24 };
static struct { sim_mod_t *mod; uint8_t *page; } s_aux[SIM_AUX_MAX];
static unsigned s_aux_n;
static const char *s_env_main_val;
static const char *s_env_x18_val;

static const char *sim_env_get(const char *k) {
    if (!strcmp(k, "DM_W15_MAIN_SW")) return s_env_main_val;
    if (!strcmp(k, "DM_X18_RENAME")) return s_env_x18_val;
    return NULL;
}

static void sim_apply_one(sim_mod_t *m, uint8_t *page, int from_env) {
    if (!m || !page) return;
    for (int k = 0; k < m->n_state_env; k++) {
        uint32_t val = m->state_env[k].def;
        const char *e = from_env ? sim_env_get(m->state_env[k].name) : NULL;
        if (e && *e) {
            char *end = NULL;
            unsigned long x = strtoul(e, &end, 10);
            if (end != e && !*end && (!x || (x >= m->state_env[k].lo && x <= m->state_env[k].hi)))
                val = (uint32_t)x;
        }
        memcpy(page + m->state_env[k].off, &val, sizeof val);
    }
}

static void sim_install_fps(sim_mod_t *m) {
    s_fps_state = m->base + m->fps_state_off;
    s_env_mod = m; s_env_page = s_fps_state;
    sim_apply_one(m, s_fps_state, 0);
}

static void sim_install_switch(sim_mod_t *m) {
    uint8_t *p = m->base + m->switch_state_off;
    if (!strcmp(m->name, "main")) {
        s_env_mod = m; s_env_page = p;
        sim_apply_one(m, p, 0);
        return;
    }
    for (unsigned i = 0; i < s_aux_n; i++) {
        if (s_aux[i].mod == m) { s_aux[i].page = p; sim_apply_one(m, p, 0); return; }
    }
    if (s_aux_n < SIM_AUX_MAX) {
        s_aux[s_aux_n].mod = m; s_aux[s_aux_n].page = p; s_aux_n++;
        sim_apply_one(m, p, 0);
    }
}

static void sim_apply_all(void) {
    sim_apply_one(s_env_mod, s_env_page, 1);
    for (unsigned i = 0; i < s_aux_n; i++) sim_apply_one(s_aux[i].mod, s_aux[i].page, 1);
}

static void sim_tick(uint64_t frame) {
    if (frame % 60 == 0 && ((s_env_mod && s_env_mod->n_state_env) || s_aux_n))
        sim_apply_all();
}

static uint32_t rd32(const uint8_t *p, unsigned off) { uint32_t v = 0; memcpy(&v, p + off, 4); return v; }

static void test_multimod_switch_portable(void) {
    static uint8_t main_img[0xc000], sdk_img[0xc000];
    memset(main_img, 0, sizeof main_img);
    memset(sdk_img, 0, sizeof sdk_img);
    s_fps_state = NULL; s_env_mod = NULL; s_env_page = NULL; s_aux_n = 0;
    s_env_main_val = NULL; s_env_x18_val = NULL;

    sim_mod_t m_main = {0}, m_sdk = {0};
    strcpy(m_main.name, "main"); m_main.base = main_img; m_main.size = sizeof main_img; m_main.fps_state_off = 0x8000;
    m_main.n_state_env = 1; strcpy(m_main.state_env[0].name, "DM_W15_MAIN_SW");
    m_main.state_env[0].off = 0x300; m_main.state_env[0].def = 1; m_main.state_env[0].lo = 1; m_main.state_env[0].hi = 4;

    strcpy(m_sdk.name, "sdk"); m_sdk.base = sdk_img; m_sdk.size = sizeof sdk_img; m_sdk.switch_state_off = 0x8000;
    m_sdk.n_state_env = 1; strcpy(m_sdk.state_env[0].name, "DM_X18_RENAME");
    m_sdk.state_env[0].off = 0xff0; m_sdk.state_env[0].def = 1; m_sdk.state_env[0].lo = 1; m_sdk.state_env[0].hi = 1;

    sim_install_fps(&m_main);
    sim_install_switch(&m_sdk);
    CHECK(s_fps_state == main_img + 0x8000, "dm_fps_state stays on main");
    CHECK(s_env_mod == &m_main && s_aux_n == 1, "sdk registered in aux slot without clobbering main");
    CHECK(rd32(main_img + 0x8000, 0x300) == 1 && rd32(sdk_img + 0x8000, 0xff0) == 1, "defaults installed in both main and sdk");

    s_env_main_val = "3"; s_env_x18_val = "0";
    sim_apply_all();
    CHECK(rd32(main_img + 0x8000, 0x300) == 3 && rd32(sdk_img + 0x8000, 0xff0) == 0, "apply updates main and sdk");

    s_env_main_val = "2"; s_env_x18_val = "1";
    sim_tick(59);
    CHECK(rd32(sdk_img + 0x8000, 0xff0) == 0, "tick(59) skips");
    sim_tick(60);
    CHECK(rd32(main_img + 0x8000, 0x300) == 2 && rd32(sdk_img + 0x8000, 0xff0) == 1, "tick(60) updates both live");
}
#endif

int main(void) {
    test_rt_budget_and_wg();
    test_ios_qos_edges();
    test_add_command_memory_tail_clamp();
#ifdef W15_TEST_REAL_LOADER
    test_multimod_switch_real_loader();
#else
    test_multimod_switch_portable();
#endif
    printf("t_w15_clpc_and_cmdpool: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0;
}
