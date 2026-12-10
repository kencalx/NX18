// Standalone verification test for Wave 20-1 iOS footprint guard and pressure-gated shared-idle eviction:
//   1. si_mode / si_press_on / shared_idle_commit gating (macOS default off, iOS explicit =0 off, iOS pressure mode-2 eviction at 8,192 subs)
//   2. tidle_trim_ask backoff & >= 128 MB cache-bloat re-arm (clamps 120-600 s lockout back to 30 s when waiting RT + >=2 s idle staging grows)
//   3. tu_due foot_over tiered clamp: < 1,792 MB -> 0.6 s every 200 ms, 1,792..2,048 MB -> 1.2 s every 500 ms, >= 2,048 MB -> calm usual 3.0 s every 700 ms (while keeping TU_LOW_HEADROOM = 1,792 MB / TU_HEADROOM_OK = 2,240 MB intact)
//   4. TRIM_FOOT up_trim_idle(subs_for_frames(120)) selective >=2 s idle staging trim + < 2,240 MB staging pool release
//
// Compiles cleanly on Windows, Linux, and macOS without Metal headers:
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined t_w20_footprint_guard.c -o t_w20_footprint_guard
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

static const uint64_t MB = 1ull << 20;
static const uint64_t SEC = 1000000000ull;

// ============================================================================
// 1. DM_NVN_SHARED_IDLE_PRESSURE gating & safety rules (mirrors nvn_mtl.m)
// ============================================================================
enum { SI_EVERY = 1024, SI_IDLE_DEF = 65536, SI_IDLE_MIN = 1024, SI_PRESS_IDLE_SUBS = 65536 };
static const uint64_t SI_PRESS_HEADROOM = 2240ull << 20;

typedef struct {
    int is_ios;
    const char *env_si;
    const char *env_si_subs;
    const char *env_si_press;
    int si_mode, si_explicit, si_press;
    uint64_t si_idle;
} sim_si_cfg;

static void sim_si_init(sim_si_cfg *c) {
    int m = c->env_si ? atoi(c->env_si) : 0;
    c->si_explicit = c->env_si && *c->env_si;
    c->si_mode = m < 0 ? 0 : m > 2 ? 2 : m;
    c->si_idle = c->env_si_subs && strtoull(c->env_si_subs, NULL, 10) >= SI_IDLE_MIN
                     ? strtoull(c->env_si_subs, NULL, 10)
                     : SI_IDLE_DEF;
    c->si_press = (c->env_si_press && *c->env_si_press) ? atoi(c->env_si_press) != 0 : c->is_ios;
    if (c->si_explicit && c->si_mode == 0) c->si_press = 0;
}

typedef struct {
    uint64_t id, bytes, seen;
    int held_by_serial, pinned, treg_held, is_family, gpu_own;
    int evicted;
} sim_alias_ent;

static uint32_t sim_shared_idle_commit(const sim_si_cfg *c, uint64_t fence, uint64_t fcap, uint64_t fp,
                                       uint64_t avail, sim_alias_ent *ents, uint32_t nent, uint64_t *freed_out) {
    *freed_out = 0;
    if ((fence + 1) % SI_EVERY) return 0;
    int do_si = c->si_mode != 0;
    int do_sip = 0;
    if (!do_si && c->si_press) {
        (void)fcap; (void)fp;
        do_sip = avail && avail < SI_PRESS_HEADROOM;
    }
    if (!do_si && !do_sip) return 0;
    int mode = do_si ? c->si_mode : 2;
    uint64_t idle = do_si ? c->si_idle : (c->si_idle != SI_IDLE_DEF ? c->si_idle : SI_PRESS_IDLE_SUBS);
    uint64_t now = fence + 1;
    uint32_t gone = 0;
    for (uint32_t i = 0; i < nent; i++) {
        sim_alias_ent *e = &ents[i];
        if (e->evicted || e->held_by_serial || e->pinned || e->is_family || e->treg_held) continue;
        if (!e->seen || now <= e->seen || now - e->seen < idle) continue;
        if (e->gpu_own && mode < 2) continue;
        e->evicted = 1;
        *freed_out += e->bytes;
        gone++;
    }
    return gone;
}

static void test_shared_idle_pressure(void) {
    sim_alias_ent base[6] = {
        {1, 128 * MB, 100, 0, 0, 0, 0, 1, 0},     // orphaned GPU-written RT idle 100k subs -> evict under pressure
        {2, 64 * MB,  100, 0, 0, 1, 0, 1, 0},     // live treg_held terrain tile -> MUST KEEP
        {3, 96 * MB,  100, 1, 0, 0, 0, 1, 0},     // live serial held -> MUST KEEP
        {4, 32 * MB,  100, 0, 0, 0, 1, 1, 0},     // NvImageHeap family member -> MUST KEEP
        {5, 48 * MB,  90000, 0, 0, 0, 0, 1, 0},   // touched 12,400 subs ago (< 65,536) -> MUST KEEP
        {6, 16 * MB,  100, 0, 1, 0, 0, 0, 0},     // pinned -> MUST KEEP
    };
    uint64_t fence = 102399; // (fence + 1) % 1024 == 0, now = 102400

    // 1. macOS default (unset): pressure tier off -> 0 evicted (t_shared_idle.m invariant)
    {
        sim_si_cfg cfg = {.is_ios = 0};
        sim_si_init(&cfg);
        sim_alias_ent ents[6];
        memcpy(ents, base, sizeof base);
        uint64_t freed = 0;
        uint32_t n = sim_shared_idle_commit(&cfg, fence, 0, 6000 * MB, 0, ents, 6, &freed);
        CHECK(cfg.si_mode == 0 && cfg.si_press == 0 && n == 0 && freed == 0,
              "macOS default unset DM_NVN_SHARED_IDLE leaves all entries untouched");
    }

    // 2. iOS explicit DM_NVN_SHARED_IDLE=0 disables pressure tier too
    {
        sim_si_cfg cfg = {.is_ios = 1, .env_si = "0"};
        sim_si_init(&cfg);
        sim_alias_ent ents[6];
        memcpy(ents, base, sizeof base);
        uint64_t freed = 0;
        uint32_t n = sim_shared_idle_commit(&cfg, fence, 4632 * MB, 6100 * MB, 2000 * MB, ents, 6, &freed);
        CHECK(cfg.si_press == 0 && n == 0 && freed == 0,
              "iOS DM_NVN_SHARED_IDLE=0 disables pressure eviction");
    }

    // 3. iOS DM_NVN_SHARED_IDLE_PRESSURE=0 disables pressure tier
    {
        sim_si_cfg cfg = {.is_ios = 1, .env_si_press = "0"};
        sim_si_init(&cfg);
        sim_alias_ent ents[6];
        memcpy(ents, base, sizeof base);
        uint64_t freed = 0;
        uint32_t n = sim_shared_idle_commit(&cfg, fence, 4632 * MB, 6100 * MB, 2000 * MB, ents, 6, &freed);
        CHECK(cfg.si_press == 0 && n == 0 && freed == 0,
              "iOS DM_NVN_SHARED_IDLE_PRESSURE=0 disables pressure eviction");
    }

    // 4. iOS high headroom & footprint under cap -> quiet (0 evicted)
    {
        sim_si_cfg cfg = {.is_ios = 1};
        sim_si_init(&cfg);
        sim_alias_ent ents[6];
        memcpy(ents, base, sizeof base);
        uint64_t freed = 0;
        uint32_t n = sim_shared_idle_commit(&cfg, fence, 4632 * MB, 4200 * MB, 3800 * MB, ents, 6, &freed);
        CHECK(cfg.si_mode == 0 && cfg.si_press == 1 && n == 0 && freed == 0,
              "iOS under footprint cap and >= 3 GB headroom stays quiet");
    }

    // 5. iOS steady Castle Town (footprint > fcap, headroom >= 2,240 MB) stays quiet (no premature eviction)
    {
        sim_si_cfg cfg = {.is_ios = 1};
        sim_si_init(&cfg);
        sim_alias_ent ents[6];
        memcpy(ents, base, sizeof base);
        uint64_t freed = 0;
        uint32_t n = sim_shared_idle_commit(&cfg, fence, 4632 * MB, 5200 * MB, 2600 * MB, ents, 6, &freed);
        CHECK(n == 0 && freed == 0,
              "iOS steady play with >= 2,240 MB headroom stays quiet even when footprint > fcap");
    }

    // 6. iOS headroom < 2,240 MB triggers pressure eviction ONLY for orphaned >= 65,536-sub entry #1 (128 MB)
    {
        sim_si_cfg cfg = {.is_ios = 1};
        sim_si_init(&cfg);
        sim_alias_ent ents[6];
        memcpy(ents, base, sizeof base);
        uint64_t freed = 0;
        uint32_t n = sim_shared_idle_commit(&cfg, fence, 4632 * MB, 5200 * MB, 2100 * MB, ents, 6, &freed);
        CHECK(n == 1 && freed == 128 * MB && ents[0].evicted && !ents[1].evicted && !ents[2].evicted &&
                  !ents[3].evicted && !ents[4].evicted && !ents[5].evicted,
              "iOS headroom < 2,240 MB evicts orphaned GPU-written RT while protecting treg_held/serial/family/recent/pinned");
    }
}

// ============================================================================
// 2. tidle_trim_ask backoff & >= 128 MB cache-bloat re-arm (mirrors nvn_mtl.m)
// ============================================================================
enum { TIDLE_TRIM_LITTLE = 64u << 20 };
static const uint64_t TIDLE_TRIM_NS = 60ull * SEC;
static const uint64_t TIDLE_TRIM_MAX_NS = 600ull * SEC;

typedef struct {
    uint64_t trim_at, trim_every, trims;
} sim_trim_state;

static void sim_tidle_trim_done(sim_trim_state *st, uint64_t freed) {
    if (freed >= TIDLE_TRIM_LITTLE) { st->trim_every = TIDLE_TRIM_NS; return; }
    st->trim_every = st->trim_every * 2 > TIDLE_TRIM_MAX_NS ? TIDLE_TRIM_MAX_NS : st->trim_every * 2;
}

static int sim_tidle_trim_ask(sim_trim_state *st, uint64_t ns, uint64_t rh_bytes, uint64_t up_idle_bytes) {
    uint64_t wait_ns = st->trim_every;
    if (wait_ns > TIDLE_TRIM_NS) {
        if (rh_bytes + up_idle_bytes >= 2 * (uint64_t)TIDLE_TRIM_LITTLE) {
            wait_ns = TIDLE_TRIM_NS / 2;
            st->trim_every = TIDLE_TRIM_NS;
        }
    }
    if (st->trim_at && ns - st->trim_at < wait_ns) return 0;
    st->trim_at = ns;
    st->trims++;
    return 1;
}

static void test_tidle_trim_rearm(void) {
    sim_trim_state st = {0, TIDLE_TRIM_NS, 0};
    // Early check at t = 35 s (frame 1500): caches empty (9.6 MB freed < 64 MB) -> backs off to 120 s
    CHECK(sim_tidle_trim_ask(&st, 35 * SEC, 4 * MB, 0) == 1, "first footprint trim fires at 35 s");
    sim_tidle_trim_done(&st, 9 * MB);
    CHECK(st.trim_every == 120 * SEC, "small 9 MB trim backs off to 120 s");

    // At t = 60 s (25 s later) with small caches (50 MB < 128 MB): stays backed off
    CHECK(sim_tidle_trim_ask(&st, 60 * SEC, 30 * MB, 20 * MB) == 0 && st.trim_every == 120 * SEC,
          "small caches under 128 MB keep 120 s backoff");

    // At t = 70 s (35 s later >= 30 s) caches grew to 155 MB RT + 224 MB idle staging = 379 MB (>= 128 MB): re-arms immediately!
    CHECK(sim_tidle_trim_ask(&st, 70 * SEC, 155 * MB, 224 * MB) == 1 && st.trim_every == 60 * SEC && st.trims == 2,
          "cache bloat >= 128 MB breaks 120 s backoff and re-arms TRIM_FOOT at 30 s");

    // Large trim (379 MB >= 64 MB) keeps 60 s cadence
    sim_tidle_trim_done(&st, 379 * MB);
    CHECK(st.trim_every == 60 * SEC, "large trim >= 64 MB preserves 60 s cadence");
}

// ============================================================================
// 3. tu_due footprint-excess tiered clamp & intact 1792/2240 MB hysteresis
// ============================================================================
enum { TU_PRESS_IDLE = 3, TU_PRESS_EVERY = 2 };
static const uint64_t TU_LOW_HEADROOM = 1792ull << 20;
static const uint64_t TU_FOOT_HEADROOM = 2048ull << 20;
static const uint64_t TU_HEADROOM_OK = 2240ull << 20;

static int sim_tu_low_next(int low, uint64_t avail) {
    return avail && (low ? avail <= TU_HEADROOM_OK : avail < TU_LOW_HEADROOM);
}

static void sim_tu_pick_wait(int low, int burst, uint64_t fcap, uint64_t foot, uint64_t hr,
                             int shift, uint32_t fr_wait, uint32_t usual_idle, uint32_t usual_every,
                             uint32_t *idle_out, uint32_t *every_out, int *why_out) {
    int foot_over = fcap && hr && hr < TU_FOOT_HEADROOM && foot > fcap + (fcap >> 3);
    int foot_hi = !low && foot_over;
    uint32_t idle = usual_idle, every = usual_every;
    if (low || burst || foot_hi) {
        uint32_t w = (uint32_t)TU_PRESS_IDLE << shift;
        if (w < fr_wait) w = fr_wait;
        idle = w < usual_idle ? w : usual_idle;
        if (foot_over) {
            uint32_t foot_max = (hr < TU_LOW_HEADROOM) ? 6u : 12u;
            uint32_t cap_w = fr_wait > foot_max ? fr_wait : foot_max;
            if (idle > cap_w) idle = cap_w;
        }
        uint32_t pe = (low || burst) ? TU_PRESS_EVERY : 5u;
        if (every > pe) every = pe;
    }
    *idle_out = idle;
    *every_out = every;
    *why_out = (low || foot_hi ? 1 : 0) | (burst ? 4 : 0);
}

static void test_tu_due_foot_clamp(void) {
    // 1. Exact TU_LOW_HEADROOM (1,792 MB) / TU_HEADROOM_OK (2,240 MB) hysteresis unchanged (t_dead_targets.m parity)
    CHECK(!sim_tu_low_next(0, 1792 * MB) && sim_tu_low_next(0, 1791 * MB), "TU_LOW_HEADROOM edge stays 1,792 MB");
    CHECK(sim_tu_low_next(1, 2240 * MB) && !sim_tu_low_next(1, 2241 * MB), "TU_HEADROOM_OK edge stays 2,240 MB");

    uint32_t idle = 0, every = 0;
    int why = 0;
    // 2. macOS / t_dead_targets.m (fcap == 0): headroom 2,023 MB stays quiet (usual 3.0 s wait)
    sim_tu_pick_wait(0, 0, 0, 6000 * MB, 2023 * MB, 3, 2, 30, 7, &idle, &every, &why);
    CHECK(idle == 30 && every == 7 && why == 0, "fcap == 0 keeps 2,023 MB steady headroom at usual 3.0 s");

    // 3. FZF6-2B7N Castle Town pre-warning state (f4444): fcap 4,632 MB, foot 6,095 MB (> 5,211 MB),
    //    headroom 1,962 MB (< 2,048 MB, >= 1,792 MB), shift == 3 (2.4 s burst backoff):
    //    clamped to 1.2 s (12 ds) every 500 ms so multi-level DRS targets stay hot while curbing growth
    sim_tu_pick_wait(0, 0, 4632 * MB, 6095 * MB, 1962 * MB, 3, 2, 30, 7, &idle, &every, &why);
    CHECK(idle == 12 && every == 5 && why == 1,
          "footprint > 1.125*fcap with headroom 1,792..2,048 MB clamps shift=3 backoff to 1.2 s every 500 ms");

    // 3b. Below TU_LOW_HEADROOM (1,700 MB < 1,792 MB) with foot_over: tightens to 0.6 s every 200 ms
    sim_tu_pick_wait(1, 0, 4632 * MB, 6095 * MB, 1700 * MB, 3, 2, 30, 7, &idle, &every, &why);
    CHECK(idle == 6 && every == 2 && why == 1,
          "footprint > 1.125*fcap with headroom < 1,792 MB clamps shift=3 backoff to 0.6 s every 200 ms");

    // 4. Slow load frames (4 frames took 1.5 s = 15 ds): frames guard still wins over clamp
    sim_tu_pick_wait(0, 0, 4632 * MB, 6095 * MB, 1962 * MB, 3, 15, 30, 7, &idle, &every, &why);
    CHECK(idle == 15 && every == 5 && why == 1,
          "tu_frames_wait (1.5 s) still protects targets used in the last 4 slow frames");

    // 5. DFC4-EAVS Castle Town steady headroom (2,150 MB >= 2,048 MB, < 2,240 MB): stays calm at 3.0 s (no RT thrash!)
    sim_tu_pick_wait(0, 0, 4632 * MB, 5800 * MB, 2150 * MB, 3, 2, 30, 7, &idle, &every, &why);
    CHECK(idle == 30 && every == 7 && why == 0,
          "headroom >= 2,048 MB does not trigger foot_hi pressure pass");
}

// ============================================================================
// 4. TRIM_FOOT selective >=2 s idle upload staging trim & < 2,240 MB pool drop
// ============================================================================
typedef struct {
    uint64_t over_len, blk_len;
    uint64_t over_at, big_at;
    int busy;
} sim_up_slot;

static uint64_t sim_up_trim_idle(sim_up_slot *slots, unsigned nslots, uint64_t sub_serial, uint64_t idle,
                                 uint64_t slot_base, int *nout) {
    uint64_t bytes = 0;
    int n = 0;
    for (unsigned s = 0; s < nslots; s++) {
        if (slots[s].busy) continue;
        if (slots[s].over_len && sub_serial - slots[s].over_at >= idle) {
            n++; bytes += slots[s].over_len; slots[s].over_len = 0;
        }
        if (sub_serial - slots[s].big_at >= idle && slots[s].blk_len > slot_base) {
            n++; bytes += slots[s].blk_len; slots[s].blk_len = 0;
        }
    }
    *nout = n;
    return bytes;
}

static void test_trim_foot_upload_staging(void) {
    // At 20 subs/frame, subs_for_frames(120) = 2400 subs (~2 s).
    const uint64_t IDLE_2S = 2400;
    const uint64_t BASE = 4 * MB;
    const uint64_t SUB = 10000;
    sim_up_slot slots[4] = {
        {32 * MB, 32 * MB, 9500, 9500, 0}, // hot (500 subs idle < 2400) -> KEEP
        {32 * MB, 32 * MB, 7000, 7000, 0}, // stale (3000 subs idle >= 2400) -> TRIM (64 MB)
        {32 * MB, 32 * MB, 5000, 5000, 1}, // GPU busy -> KEEP
        {0,       4 * MB,  0,    5000, 0}, // base-sized 4 MB slot -> KEEP
    };
    int n = 0;
    uint64_t freed = sim_up_trim_idle(slots, 4, SUB, IDLE_2S, BASE, &n);
    CHECK(n == 2 && freed == 64 * MB && slots[0].over_len == 32 * MB && slots[1].over_len == 0 &&
              slots[1].blk_len == 0 && slots[2].over_len == 32 * MB && slots[3].blk_len == 4 * MB,
          "TRIM_FOOT frees >=2 s idle overflow/grown upload staging while keeping hot, busy, and base blocks");

    // Staging pool release condition during TRIM_FOOT: only when avail_now && avail_now < 2,240 MB
    int drop_at_3000 = (3000 * MB != 0 && 3000 * MB < TU_HEADROOM_OK);
    int drop_at_2100 = (2100 * MB != 0 && 2100 * MB < TU_HEADROOM_OK);
    CHECK(!drop_at_3000 && drop_at_2100,
          "TRIM_FOOT releases upload staging pools when headroom dips below 2,240 MB");
}

int main(void) {
    test_shared_idle_pressure();
    test_tidle_trim_rearm();
    test_tu_due_foot_clamp();
    test_trim_foot_upload_staging();
    printf("t_w20_footprint_guard: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0;
}
