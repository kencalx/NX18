// Standalone verification test for Wave 15 NVN-Metal optimizations (W15-1 and W15-2):
//   1. rh_cap_for headroom taper curve + < 2048 MB pressure waiting-heap trim priority
//   2. rh_place_ex reused_resident residency-add skip logic (including volatile empty fallback)
//   3. pool_spans_vm_regions multi-VM region detection and retry-skip policy
//   4. g_vt_stage state machine (VS -> MTK -> MTK -> VS, encoder reset, geo_mesh reset, miss & env=0 fallback)
//   5. args_xkind / args_partial_ex stage eligibility (0, 1, 3/task, 4/mesh allowed; 2, 5, tess rejected)
//   6. pass-as-compute candidate MLOG cadence (gp_active=0 vs gp_active=1)
//
// Compiles cleanly on Windows, Linux, and macOS without Metal headers:
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined t_w15_residency_and_mtk_args.c -o t_w15
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks, g_failed;
#define CHECK(cond, msg) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL (line %d): %s\n", __LINE__, (msg)); \
    } \
} while (0)

// ---- 1. rh_cap_for curve and pressure trim (mirrors dm/gfx/nvn/nvn_mtl.m) ----
enum { RH_CAP_MAX = 256u << 20 };
static const uint64_t TU_LOW_HEADROOM = 2048ull << 20;

static uint64_t rh_cap_for(uint64_t avail) {
    if (!avail || avail >= (2560ull << 20)) return RH_CAP_MAX;
    if (avail >= (2048ull << 20)) return RH_CAP_MAX / 2;
    if (avail >= (1536ull << 20)) return RH_CAP_MAX / 4;
    if (avail >= (1024ull << 20)) return RH_CAP_MAX / 8;
    return 0;
}

typedef struct {
    uint64_t id, size, t;
    uint8_t vol, cold, has_tex;
} mock_rh_ent;

static inline int rh_evict_prio(const mock_rh_ent *e) {
    return e->vol ? 0 : e->cold ? 1 : !e->has_tex ? 2 : 3;
}

static unsigned rh_trim_to_cap_sim(mock_rh_ent *arr, unsigned *n_io, uint64_t *bytes_io, uint64_t cap,
                                   uint64_t *evicted_ids, unsigned max_evicted) {
    unsigned n = *n_io, ev = 0;
    uint64_t bytes = *bytes_io;
    while (n && bytes > cap) {
        unsigned victim = 0;
        int bp = rh_evict_prio(&arr[0]);
        for (unsigned i = 1; i < n; i++) {
            int p = rh_evict_prio(&arr[i]);
            int better = p < bp || (p == bp && (p == 1
                ? (arr[i].size > arr[victim].size || (arr[i].size == arr[victim].size && arr[i].t < arr[victim].t))
                : arr[i].t < arr[victim].t));
            if (better) { victim = i; bp = p; }
        }
        if (ev < max_evicted) evicted_ids[ev] = arr[victim].id;
        ev++;
        bytes -= arr[victim].size;
        arr[victim] = arr[--n];
    }
    *n_io = n;
    *bytes_io = bytes;
    return ev;
}

static void test_rh_cap_and_pressure_trim(void) {
    const uint64_t MB = 1ull << 20;
    CHECK(rh_cap_for(0) == 256 * MB, "rh_cap_for(0) keeps full 256 MB (unknown/Simulator)");
    CHECK(rh_cap_for(4096 * MB) == 256 * MB, "rh_cap_for(4096 MB) == 256 MB");
    CHECK(rh_cap_for(2560 * MB) == 256 * MB, "rh_cap_for(2560 MB) == 256 MB");
    CHECK(rh_cap_for(2559 * MB) == 128 * MB, "rh_cap_for(2559 MB) == 128 MB");
    CHECK(rh_cap_for(2048 * MB) == 128 * MB, "rh_cap_for(2048 MB) == 128 MB");
    CHECK(rh_cap_for(2047 * MB) == 64 * MB, "rh_cap_for(2047 MB) == 64 MB");
    CHECK(rh_cap_for(1536 * MB) == 64 * MB, "rh_cap_for(1536 MB) == 64 MB");
    CHECK(rh_cap_for(1535 * MB) == 32 * MB, "rh_cap_for(1535 MB) == 32 MB");
    CHECK(rh_cap_for(1024 * MB) == 32 * MB, "rh_cap_for(1024 MB) == 32 MB");
    CHECK(rh_cap_for(1023 * MB) == 0, "rh_cap_for(1023 MB) == 0");
    CHECK(rh_cap_for(512 * MB) == 0, "rh_cap_for(512 MB) == 0");
    CHECK(rh_cap_for(1) == 0, "rh_cap_for(1 B) == 0");

    // Simulate 254 MB of waiting heaps across all 4 eviction priority buckets when headroom dips to 1900 MB (< 2048 MB).
    mock_rh_ent pool[8] = {
        {1, 32 * MB, 100, 0, 0, 1},  // hot resident oldest (prio 3)
        {2, 32 * MB, 200, 0, 0, 1},  // hot resident newest (prio 3)
        {3, 40 * MB, 150, 0, 0, 0},  // heap-only (prio 2)
        {4, 30 * MB, 120, 0, 1, 1},  // cold smaller (prio 1)
        {5, 50 * MB, 180, 0, 1, 1},  // cold largest (prio 1 -> evicted before smaller cold)
        {6, 70 * MB, 190, 1, 0, 1},  // volatile (prio 0 -> evicted first)
    };
    unsigned n = 6;
    uint64_t bytes = 254 * MB;
    uint64_t head = 1900 * MB;
    CHECK(head > 0 && head < TU_LOW_HEADROOM, "1900 MB triggers pressure trim");
    uint64_t ev[8] = {0};
    unsigned nev = rh_trim_to_cap_sim(pool, &n, &bytes, rh_cap_for(head), ev, 8);
    CHECK(bytes <= 64 * MB && n == 2, "1900 MB headroom trims 254 MB waiting heaps down to 64 MB");
    CHECK(nev == 4 && ev[0] == 6 && ev[1] == 5 && ev[2] == 4 && ev[3] == 3,
          "eviction order: volatile(6) -> cold largest(5) -> cold smaller(4) -> heap-only(3), keeping hot resident(1,2)");

    // Drop below 1024 MB -> trims down to 0
    uint64_t ev2[8] = {0};
    unsigned nev2 = rh_trim_to_cap_sim(pool, &n, &bytes, rh_cap_for(900 * MB), ev2, 8);
    CHECK(n == 0 && bytes == 0 && nev2 == 2 && ev2[0] == 1 && ev2[1] == 2,
          "900 MB headroom trims remaining hot heaps oldest-first down to 0");
}

// ---- 2. rh_place_ex reused_resident residency-add skip logic ----
typedef struct {
    int tex_id;
    uint32_t desc;
    int resident;
    int vol_emptied;
} mock_parked;

static int g_res_add_calls, g_res_remove_calls;

static int rh_place_ex_sim(mock_parked *slot, uint32_t want_desc, int *reused_resident) {
    if (reused_resident) *reused_resident = 0;
    if (slot->tex_id) {
        if (slot->vol_emptied) {
            // OS purged volatile heap: remove both cached texture & heap, allocate fresh
            g_res_remove_calls += 2;
            slot->resident = 0;
            slot->tex_id = 0;
        } else if (slot->desc == want_desc && slot->resident) {
            int id = slot->tex_id;
            slot->tex_id = 0;
            if (reused_resident) *reused_resident = 1;
            return id;
        } else {
            // Descriptor mismatch: retire cached texture, place new texture in same heap
            g_res_remove_calls += 1;
            slot->tex_id = 0;
            return 900;
        }
    }
    return 1000;
}

static void tex_mtl_sim(mock_parked *slot, uint32_t want_desc) {
    int rr = 0;
    int mt = rh_place_ex_sim(slot, want_desc, &rr);
    if (mt && !rr) g_res_add_calls++;
}

static void test_reused_resident_skip(void) {
    g_res_add_calls = 0; g_res_remove_calls = 0;
    mock_parked slot = {0};

    // Fresh allocation -> res_add called
    tex_mtl_sim(&slot, 0xA1);
    CHECK(g_res_add_calls == 1 && g_res_remove_calls == 0, "fresh texture calls res_add once");

    // Parked exact-descriptor resident hit -> skips res_add completely
    slot = (mock_parked){.tex_id = 42, .desc = 0xA1, .resident = 1, .vol_emptied = 0};
    tex_mtl_sim(&slot, 0xA1);
    CHECK(g_res_add_calls == 1 && g_res_remove_calls == 0, "parked resident hit skips res_add");

    // Descriptor mismatch on parked entry -> retires old tex and calls res_add for newly placed tex
    slot = (mock_parked){.tex_id = 43, .desc = 0xA1, .resident = 1, .vol_emptied = 0};
    tex_mtl_sim(&slot, 0xB2);
    CHECK(g_res_add_calls == 2 && g_res_remove_calls == 1, "descriptor mismatch retires cached tex and calls res_add");

    // Volatile entry emptied by OS -> removes old tex+heap and calls res_add for fresh allocation
    slot = (mock_parked){.tex_id = 44, .desc = 0xA1, .resident = 1, .vol_emptied = 1};
    tex_mtl_sim(&slot, 0xA1);
    CHECK(g_res_add_calls == 3 && g_res_remove_calls == 3, "emptied volatile entry calls res_remove and res_add on fresh alloc");
}

// ---- 3. pool_spans_vm_regions boundary logic ----
static int pool_spans_vm_regions_check(int kr_ok, uint64_t addr, uint64_t len, uint64_t region_addr, uint64_t region_size) {
    if (!len) return 0;
    return kr_ok && region_addr <= addr && region_size >= (addr - region_addr) && (region_size - (addr - region_addr)) < len;
}

static void test_pool_spans_vm_regions(void) {
    const uint64_t MB = 1ull << 20;
    // Single 256 MB region containing a 64 MB pool -> 0 (not straddling)
    CHECK(!pool_spans_vm_regions_check(1, 0x100000000ull + 16 * MB, 64 * MB, 0x100000000ull, 256 * MB),
          "single VM region covering pool returns 0");
    // Exact fit -> 0
    CHECK(!pool_spans_vm_regions_check(1, 0x100000000ull, 128 * MB, 0x100000000ull, 128 * MB),
          "exact single VM region fit returns 0");
    // Straddles two 128 MB Wave 14 chunks -> 1
    CHECK(pool_spans_vm_regions_check(1, 0x100000000ull + 96 * MB, 64 * MB, 0x100000000ull, 128 * MB),
          "pool straddling two 128 MB VM chunks returns 1");
    // Unmapped hole at addr (region_addr > addr) -> 0 (keeps [RED] diagnostic path)
    CHECK(!pool_spans_vm_regions_check(1, 0x100000000ull, 64 * MB, 0x100000000ull + 16 * MB, 128 * MB),
          "unmapped hole at start returns 0");
    // vm_region_64 failed -> 0
    CHECK(!pool_spans_vm_regions_check(0, 0x100000000ull, 64 * MB, 0x100000000ull, 64 * MB),
          "failed vm_region_64 returns 0");
    // Zero length -> 0
    CHECK(!pool_spans_vm_regions_check(1, 0x100000000ull, 0, 0x100000000ull, 64 * MB),
          "zero length returns 0");
}

// ---- 4. g_vt_stage transition state machine & DM_NVN_MTK_ARGS ----
typedef struct {
    uint64_t seq;
    uint64_t gen[6], sgen[6], hgen[6], pk_floor[6];
    int vt_stage;
    void *mtk_tab_en;
    int mtk_args_on;
    int mtk_keep;
    uint64_t mtk_kept;
    int soft_dirty_cnt[6];
    int hard_dirty_cnt[6];
} mtk_sim;

static void sim_init(mtk_sim *s, int mtk_args_on, int mtk_keep) {
    memset(s, 0, sizeof *s);
    s->seq = 6;
    for (int i = 0; i < 6; i++) s->gen[i] = s->hgen[i] = (uint64_t)(i + 1);
    s->vt_stage = -1;
    s->mtk_args_on = mtk_args_on;
    s->mtk_keep = mtk_keep;
}

static void sim_dirty_hard(mtk_sim *s, int st) {
    s->gen[st] = s->hgen[st] = ++s->seq;
    s->pk_floor[st] = s->seq;
    s->hard_dirty_cnt[st]++;
}

static void sim_dirty_all(mtk_sim *s) {
    s->vt_stage = -1;
    for (int st = 0; st < 6; st++) sim_dirty_hard(s, st);
}

static void sim_dirty_soft_st(mtk_sim *s, int st) {
    s->gen[st] = s->sgen[st] = ++s->seq;
    s->soft_dirty_cnt[st]++;
}

static void sim_rp_end(mtk_sim *s) {
    s->mtk_tab_en = NULL;
    s->vt_stage = -1;
}

static void sim_geo_mesh_touch(mtk_sim *s) {
    s->vt_stage = -1;
}

static void sim_vs_draw(mtk_sim *s) {
    s->vt_stage = 0;
}

static void sim_mtk_bind(mtk_sim *s, void *en) {
    int new_en = s->mtk_tab_en != en;
    if (new_en) s->mtk_tab_en = en;
    if (s->mtk_args_on) {
        if (new_en) { sim_dirty_soft_st(s, 3); sim_dirty_soft_st(s, 4); }
        else if (s->vt_stage != 4) { sim_dirty_soft_st(s, 4); }
        s->vt_stage = 4;
        return;
    }
    s->vt_stage = 4;
    sim_dirty_hard(s, 3);
    sim_dirty_hard(s, 4);
}

static void sim_mtk_draw_end(mtk_sim *s, int miss) {
    if (s->mtk_args_on && s->mtk_keep > 0 && !miss) {
        sim_dirty_soft_st(s, 0);
        s->mtk_kept++;
    } else {
        uint64_t f = s->gen[1];
        sim_dirty_all(s);
        if (s->mtk_keep > 0 && !miss) { s->gen[1] = f; s->mtk_kept++; }
    }
}

static void test_vt_stage_state_machine(void) {
    mtk_sim s;
    int enc1 = 1, enc2 = 2;

    // Case A: DM_NVN_MTK_ARGS=1, VS -> MTK -> MTK -> VS in same encoder
    sim_init(&s, 1, 1);
    uint64_t h0[6], f0[6];
    memcpy(h0, s.hgen, sizeof h0); memcpy(f0, s.pk_floor, sizeof f0);

    sim_vs_draw(&s);
    CHECK(s.vt_stage == 0, "VS draw sets g_vt_stage = 0");

    // First MTK on enc1: new_en=1 -> soft-dirty 3 & 4; draw end -> soft-dirty 0; zero hard dirties
    sim_mtk_bind(&s, &enc1);
    CHECK(s.vt_stage == 4 && s.soft_dirty_cnt[3] == 1 && s.soft_dirty_cnt[4] == 1,
          "first MTK on new encoder soft-dirties stages 3 and 4 and sets g_vt_stage = 4");
    sim_mtk_draw_end(&s, 0);
    CHECK(s.soft_dirty_cnt[0] == 1 && s.soft_dirty_cnt[1] == 0 && s.mtk_kept == 1,
          "first MTK end soft-dirties stage 0 only and leaves stage 1 untouched");
    CHECK(!memcmp(h0, s.hgen, sizeof h0) && !memcmp(f0, s.pk_floor, sizeof f0),
          "first MTK causes zero hard invalidations and preserves all pk floors");

    // Second MTK on enc1: new_en=0, vt_stage==4 -> zero soft or hard dirties on 1, 3, 4
    sim_mtk_bind(&s, &enc1);
    CHECK(s.vt_stage == 4 && s.soft_dirty_cnt[3] == 1 && s.soft_dirty_cnt[4] == 1,
          "consecutive MTK on same encoder does not soft-dirty stage 3 or 4");
    sim_mtk_draw_end(&s, 0);
    CHECK(s.soft_dirty_cnt[0] == 2 && s.soft_dirty_cnt[1] == 0 && s.mtk_kept == 2,
          "consecutive MTK end soft-dirties stage 0 only");
    CHECK(!memcmp(h0, s.hgen, sizeof h0) && !memcmp(f0, s.pk_floor, sizeof f0),
          "consecutive MTK preserves all hgen and pk floors");

    // Return to VS on enc1, then MTK again: new_en=0, vt_stage==0 -> soft-dirty 4 only (not 3)
    sim_vs_draw(&s);
    CHECK(s.vt_stage == 0, "VS draw restores g_vt_stage = 0");
    sim_mtk_bind(&s, &enc1);
    CHECK(s.vt_stage == 4 && s.soft_dirty_cnt[3] == 1 && s.soft_dirty_cnt[4] == 2,
          "VS -> MTK on same encoder soft-dirties stage 4 only (g_ot stage 3 stays clean)");
    sim_mtk_draw_end(&s, 0);

    // geo_mesh_flush resets g_vt_stage = -1 -> next MTK on same encoder soft-dirties 4
    sim_geo_mesh_touch(&s);
    CHECK(s.vt_stage == -1, "geo_mesh touch resets g_vt_stage = -1");
    sim_mtk_bind(&s, &enc1);
    CHECK(s.vt_stage == 4 && s.soft_dirty_cnt[3] == 1 && s.soft_dirty_cnt[4] == 3,
          "MTK after geo_mesh touch soft-dirties stage 4");
    sim_mtk_draw_end(&s, 0);

    // Encoder reset (rp_end) -> new encoder enc2 soft-dirties 3 and 4
    sim_rp_end(&s);
    CHECK(s.vt_stage == -1 && s.mtk_tab_en == NULL, "rp_end resets g_vt_stage and g_mtk_tab_en");
    sim_mtk_bind(&s, &enc2);
    CHECK(s.vt_stage == 4 && s.soft_dirty_cnt[3] == 2 && s.soft_dirty_cnt[4] == 4,
          "MTK on new encoder soft-dirties stages 3 and 4");

    // g_mtk.miss == 1 fallback -> calls args_dirty_all(), bumps hgen & resets vt_stage = -1
    uint64_t kept_before = s.mtk_kept;
    sim_mtk_draw_end(&s, 1);
    CHECK(s.vt_stage == -1 && s.mtk_kept == kept_before && s.hard_dirty_cnt[0] == 1 && s.hard_dirty_cnt[1] == 1 && s.hard_dirty_cnt[3] == 1 && s.hard_dirty_cnt[4] == 1,
          "g_mtk.miss fallback runs args_dirty_all and resets g_vt_stage = -1");

    // Case B: DM_NVN_MTK_ARGS=0 legacy fallback -> hard dirties 3, 4 and calls args_dirty_all() while keeping gen[1]
    sim_init(&s, 0, 1);
    uint64_t g1_before = s.gen[1];
    sim_mtk_bind(&s, &enc1);
    CHECK(s.hard_dirty_cnt[3] == 1 && s.hard_dirty_cnt[4] == 1, "DM_NVN_MTK_ARGS=0 hard-dirties stages 3 and 4");
    sim_mtk_draw_end(&s, 0);
    CHECK(s.vt_stage == -1 && s.gen[1] == g1_before && s.hard_dirty_cnt[0] == 1 && s.hard_dirty_cnt[1] == 1 && s.mtk_kept == 1,
          "DM_NVN_MTK_ARGS=0 runs legacy args_dirty_all with gen[1] keep");
}

// ---- 5. args_xkind & args_partial_ex stage eligibility ----
static int stage_xkind_partial_ok(int st, int mesh_kind, int mtk_args_on) {
    return st == 0 || st == 1
        || (mtk_args_on && ((st == 3 && mesh_kind == 1) || (st == 4 && mesh_kind == 2)));
}

static int stage_sample_mismatch_rejects(int st, int drv_read0, uint32_t ab_samples, uint32_t pass_samples) {
    return st == 1 && drv_read0 && ab_samples != pass_samples;
}

static void test_stage_eligibility(void) {
    // mtk_args_on = 1
    CHECK(stage_xkind_partial_ok(0, 0, 1), "stage 0 (VS) eligible");
    CHECK(stage_xkind_partial_ok(1, 0, 1), "stage 1 (FS) eligible");
    CHECK(!stage_xkind_partial_ok(2, 0, 1), "stage 2 (GS) rejected");
    CHECK(stage_xkind_partial_ok(3, 1, 1), "stage 3 (Task, mesh_kind=1) eligible");
    CHECK(!stage_xkind_partial_ok(3, 0, 1), "stage 3 (Hull/TCS, mesh_kind=0) rejected");
    CHECK(!stage_xkind_partial_ok(3, 2, 1), "stage 3 with mismatched mesh_kind=2 rejected");
    CHECK(stage_xkind_partial_ok(4, 2, 1), "stage 4 (Mesh, mesh_kind=2) eligible");
    CHECK(!stage_xkind_partial_ok(4, 0, 1), "stage 4 (Domain/TES, mesh_kind=0) rejected");
    CHECK(!stage_xkind_partial_ok(4, 1, 1), "stage 4 with mismatched mesh_kind=1 rejected");
    CHECK(!stage_xkind_partial_ok(5, 0, 1), "stage 5 (Compute) rejected");

    // mtk_args_on = 0 (legacy)
    CHECK(stage_xkind_partial_ok(0, 0, 0) && stage_xkind_partial_ok(1, 0, 0), "legacy: stages 0 and 1 eligible");
    CHECK(!stage_xkind_partial_ok(3, 1, 0) && !stage_xkind_partial_ok(4, 2, 0), "legacy: stages 3 and 4 rejected");
    CHECK(!stage_xkind_partial_ok(2, 0, 0) && !stage_xkind_partial_ok(5, 0, 0), "legacy: stages 2 and 5 rejected");

    // Sample-count check stays stage-1-only
    CHECK(stage_sample_mismatch_rejects(1, 1, 1, 4), "stage 1 with drv_read[0] rejects sample mismatch");
    CHECK(!stage_sample_mismatch_rejects(1, 0, 1, 4), "stage 1 without drv_read[0] ignores sample mismatch");
    CHECK(!stage_sample_mismatch_rejects(3, 1, 1, 4), "stage 3 (Task) unaffected by sample count");
    CHECK(!stage_sample_mismatch_rejects(4, 1, 1, 4), "stage 4 (Mesh) unaffected by sample count");
}

// ---- 6. pcm_eval MLOG throttle cadence ----
static int pcm_should_log(uint64_t pe, int gp_active) {
    return gp_active ? !(pe % 1000) : (pe == 1000 || !(pe % 60000));
}

static void test_pcm_log_cadence(void) {
    unsigned gp_on_logs = 0, gp_off_logs = 0;
    uint64_t off_hits[8] = {0};
    for (uint64_t pe = 1; pe <= 120000; pe++) {
        if (pcm_should_log(pe, 1)) gp_on_logs++;
        if (pcm_should_log(pe, 0)) {
            if (gp_off_logs < 8) off_hits[gp_off_logs] = pe;
            gp_off_logs++;
        }
    }
    CHECK(gp_on_logs == 120, "gp_active=1 logs every 1000 evals (120 times in 120000)");
    CHECK(gp_off_logs == 3 && off_hits[0] == 1000 && off_hits[1] == 60000 && off_hits[2] == 120000,
          "gp_active=0 logs once at 1000 and every 60000 thereafter (1000, 60000, 120000)");
}

int main(void) {
    test_rh_cap_and_pressure_trim();
    test_reused_resident_skip();
    test_pool_spans_vm_regions();
    test_vt_stage_state_machine();
    test_stage_eligibility();
    test_pcm_log_cadence();
    printf("t_w15_residency_and_mtk_args: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0;
}
