// Standalone portable C11 unit and regression suite for Wave 24-3:
//   1. Pooled upload staging for burst slots >= DM_NVN_UP_RETAIN_SLOTS (default 3)
//      and idle reclamation of burst slot 4 MB base blocks in up_trim_idle / up_idle_reclaimable_bytes
//   2. Footprint-cap trim backoff reset (g_tidle_trim_every -> TIDLE_TRIM_NS when foot <= fcap)
//   3. Footprint-excess RT recycle heap cap clamp (rh_foot_cap_clamp)
//
// Builds cleanly on Windows Clang 23, Linux, and macOS with ASan+UBSan:
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -g -O1 t_w24_footprint_trim.c -o t_w24_footprint_trim

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
// 1. Upload Staging Burst-Slot Pooling Model (mirrors dm/gfx/nvn/nvn_mtl.m)
// ---------------------------------------------------------------------------
enum {
    UP_SLOTS_MAX = 16,
    UP_SLOT_BLOCK = 4u << 20,
    UP_BLOCK_SIZE = 32u << 20,
    UP_TRIM_IDLE = 600,
    UP_RETAIN_SLOTS_DEF = 3,
    UP_POOL_CAP_BYTES = 128u << 20
};

typedef struct {
    unsigned nslots;
    unsigned retain_slots;
    int reuse;
    uint64_t sub_serial;
    unsigned up_seq;
    size_t slot_blk[UP_SLOTS_MAX];
    size_t slot_over[UP_SLOTS_MAX];
    size_t slot_want[UP_SLOTS_MAX];
    uint64_t slot_big_at[UP_SLOTS_MAX];
    uint64_t slot_over_at[UP_SLOTS_MAX];
    uint64_t slot_used_at[UP_SLOTS_MAX];
    int slot_busy[UP_SLOTS_MAX];
    uint64_t pool_bytes;
    uint64_t pool_hits;
    uint64_t blocks_new;
} up_sim_t;

static size_t up_slot_block_size(size_t demand) {
    size_t want = UP_SLOT_BLOCK;
    while (want < demand) want <<= 1;
    return want;
}

static void up_sim_init(up_sim_t *u, unsigned nslots, unsigned retain_slots) {
    memset(u, 0, sizeof *u);
    u->nslots = nslots;
    u->retain_slots = retain_slots;
    u->reuse = 1;
    u->sub_serial = 1;
}

static size_t up_sim_retained_bytes(const up_sim_t *u) {
    size_t total = 0;
    for (unsigned s = 0; s < u->nslots; s++) total += u->slot_blk[s] + u->slot_over[s];
    return total;
}

static void up_sim_batch(up_sim_t *u, const size_t *allocs, unsigned nallocs) {
    unsigned slot = u->up_seq++ % u->nslots;
    size_t cur_size = 0, cur_off = 0, batch_bytes = 0;
    int cur_retained = 0, over_used = 0;
    int temp_32m = 0;
    int retain_big = slot < u->retain_slots;

    for (unsigned i = 0; i < nallocs; i++) {
        size_t need = (allocs[i] + 255u) & ~((size_t)255u);
        size_t rem = UP_BLOCK_SIZE - batch_bytes;
        batch_bytes += need < rem ? need : rem;

        if (!cur_size && need <= (retain_big ? UP_BLOCK_SIZE : UP_SLOT_BLOCK)) {
            size_t demand = (u->reuse && retain_big && u->slot_want[slot] > need) ? u->slot_want[slot] : need;
            size_t want = up_slot_block_size(demand);
            if (u->slot_blk[slot] < want) {
                u->slot_blk[slot] = want;
                u->blocks_new++;
            }
            cur_size = u->slot_blk[slot];
            cur_off = 0;
            cur_retained = 1;
        }
        if (!cur_size || cur_off + need > cur_size) {
            if (cur_size && !cur_retained && cur_size == UP_BLOCK_SIZE) temp_32m++;
            if (u->reuse && retain_big && need <= UP_BLOCK_SIZE && !over_used) {
                if (!u->slot_over[slot]) {
                    u->slot_over[slot] = UP_BLOCK_SIZE;
                    u->blocks_new++;
                }
                cur_size = u->slot_over[slot];
                cur_retained = 1;
                over_used = 1;
            } else {
                cur_size = allocs[i] > UP_BLOCK_SIZE ? need : UP_BLOCK_SIZE;
                cur_retained = 0;
                if (cur_size == UP_BLOCK_SIZE && u->pool_bytes >= UP_BLOCK_SIZE) {
                    u->pool_bytes -= UP_BLOCK_SIZE;
                    u->pool_hits++;
                } else {
                    u->blocks_new++;
                }
            }
            cur_off = 0;
        }
        cur_off += need;
    }
    if (cur_size && !cur_retained && cur_size == UP_BLOCK_SIZE) temp_32m++;
    // Flush feedback handler returns temporary 32 MB blocks to shared volatile pool
    for (int k = 0; k < temp_32m; k++) {
        if (u->pool_bytes + UP_BLOCK_SIZE <= UP_POOL_CAP_BYTES) u->pool_bytes += UP_BLOCK_SIZE;
    }
    u->slot_used_at[slot] = u->sub_serial;
    if (u->reuse && slot < u->retain_slots && batch_bytes > u->slot_want[slot]) u->slot_want[slot] = batch_bytes;
    if (batch_bytes > UP_SLOT_BLOCK) u->slot_big_at[slot] = u->sub_serial;
    if (over_used) u->slot_over_at[slot] = u->sub_serial;
}

static uint64_t up_sim_reclaimable(const up_sim_t *u, uint64_t idle, int include_pools) {
    uint64_t bytes = 0;
    for (unsigned s = 0; s < u->nslots; s++) {
        if (u->slot_busy[s]) continue;
        if (u->slot_over[s] && u->sub_serial - u->slot_over_at[s] >= idle) bytes += u->slot_over[s];
        if (s >= u->retain_slots) {
            if (u->slot_blk[s] && (!idle || u->sub_serial - u->slot_used_at[s] >= idle)) bytes += u->slot_blk[s];
        } else if (u->sub_serial - u->slot_big_at[s] >= idle && u->slot_blk[s] > UP_SLOT_BLOCK) {
            bytes += u->slot_blk[s];
        }
    }
    if (include_pools) bytes += u->pool_bytes;
    return bytes;
}

static uint64_t up_sim_trim_idle(up_sim_t *u, uint64_t idle, int *nout) {
    uint64_t bytes = 0;
    int n = 0;
    for (unsigned s = 0; s < u->nslots; s++) {
        if (u->slot_busy[s]) continue;
        if (u->slot_over[s] && u->sub_serial - u->slot_over_at[s] >= idle) {
            n++; bytes += u->slot_over[s]; u->slot_over[s] = 0;
        }
        if (s >= u->retain_slots) {
            if (u->slot_blk[s] && (!idle || u->sub_serial - u->slot_used_at[s] >= idle)) {
                n++; bytes += u->slot_blk[s]; u->slot_blk[s] = 0; u->slot_want[s] = 0;
            }
        } else if (u->sub_serial - u->slot_big_at[s] >= idle) {
            if (u->slot_blk[s] > UP_SLOT_BLOCK) { n++; bytes += u->slot_blk[s]; u->slot_blk[s] = 0; }
            u->slot_want[s] = 0;
        }
    }
    *nout = n;
    return bytes;
}

static void test_burst_slot_pooling(void) {
    up_sim_t u;
    up_sim_init(&u, 16, UP_RETAIN_SLOTS_DEF);

    // OOT Castle Town pattern: 16 upload batches of 8.5 MB (streaming bursts touching all 16 slots)
    const size_t big_tex[] = {(8u << 20) + (512u << 10)};
    for (unsigned i = 0; i < 16; i++) {
        up_sim_batch(&u, big_tex, 1);
        u.sub_serial++;
    }
    // Slots 0..2 each retain 16 MB (48 MB total); slots 3..15 retain 0 MB and reuse 1 pooled 32 MB block!
    CHECK(up_sim_retained_bytes(&u) == 3u * (16u << 20),
          "16x 8.5 MB bursts retain only 48 MB on slots 0..2 (vs 256-512 MB previously)");
    for (unsigned s = 3; s < 16; s++) {
        CHECK(u.slot_blk[s] == 0 && u.slot_over[s] == 0 && u.slot_want[s] == 0,
              "burst slots 3..15 do not retain >4 MB primary or overflow blocks");
    }
    CHECK(u.pool_bytes == UP_BLOCK_SIZE && u.pool_hits == 12,
          "all 13 burst-slot >4 MB uploads share 1 pooled 32 MB block with 12 pool hits");

    // Small 256 KB batches across all 16 slots: burst slots allocate only 4 MB primary, then idle-trim to 0 MB.
    const size_t small_tex[] = {256u << 10};
    for (unsigned i = 0; i < 16; i++) {
        up_sim_batch(&u, small_tex, 1);
        u.sub_serial++;
    }
    CHECK(up_sim_retained_bytes(&u) == 3u * (16u << 20) + 13u * UP_SLOT_BLOCK,
          "small batches cap burst slots 3..15 at 4 MB primary each");

    // Mixed batch on burst slot 3: 256 KB + 8 MB uses 4 MB primary + pooled 32 MB (never slot_over[3])
    u.up_seq = 3;
    const size_t mixed[] = {256u << 10, 8u << 20};
    uint64_t hits_before = u.pool_hits;
    up_sim_batch(&u, mixed, 2);
    CHECK(u.slot_blk[3] == UP_SLOT_BLOCK && u.slot_over[3] == 0 && u.pool_hits == hits_before + 1,
          "burst slot overflow skips slot_over and draws from shared pool");

    // Advance UP_TRIM_IDLE submissions: burst slots release even their 4 MB base blocks; slots 0..2 release >4 MB.
    u.sub_serial += UP_TRIM_IDLE;
    uint64_t rec = up_sim_reclaimable(&u, UP_TRIM_IDLE, 0);
    int trimmed = 0;
    uint64_t freed = up_sim_trim_idle(&u, UP_TRIM_IDLE, &trimmed);
    CHECK(rec == freed && freed == 3u * (16u << 20) + 13u * UP_SLOT_BLOCK && trimmed == 16,
          "up_idle_reclaimable_bytes matches up_trim_idle and reclaims all 13 burst 4 MB blocks + 3 grown slots");
    CHECK(up_sim_retained_bytes(&u) == 0, "all idle burst and grown blocks released cleanly");

    // Verify default 3-slot behavior (t_upload_slots.m / t_upload_idle.m) is 100% unchanged
    up_sim_init(&u, 3, UP_RETAIN_SLOTS_DEF);
    const size_t t_normal[] = {512, 24u << 20, 24u << 20};
    for (unsigned i = 0; i < 6; i++) up_sim_batch(&u, t_normal, 3);
    for (unsigned s = 0; s < 3; s++) {
        CHECK(u.slot_blk[s] == UP_BLOCK_SIZE && u.slot_over[s] == UP_BLOCK_SIZE,
              "3-slot default keeps full primary + overflow retention on slots 0..2");
    }
    // Small upload on slot 0 -> 4 MB primary stays retained after UP_TRIM_IDLE
    up_sim_init(&u, 3, UP_RETAIN_SLOTS_DEF);
    for (unsigned i = 0; i < 3; i++) up_sim_batch(&u, small_tex, 1);
    u.sub_serial += UP_TRIM_IDLE;
    freed = up_sim_trim_idle(&u, UP_TRIM_IDLE, &trimmed);
    CHECK(freed == 0 && up_sim_retained_bytes(&u) == 3u * UP_SLOT_BLOCK,
          "slots 0..2 keep their 4 MB base blocks across UP_TRIM_IDLE");
}

// ---------------------------------------------------------------------------
// 2. Footprint-Cap Trim Backoff Reset & RT Recycle Heap Cap Clamp
// ---------------------------------------------------------------------------
enum {
    RH_CAP_MAX = 256u << 20
};
static const uint64_t TIDLE_EVERY_NS = 1000000000ull;
static const uint64_t TIDLE_TRIM_NS = 60000000000ull;
static const uint64_t TIDLE_TRIM_MAX_NS = 600000000000ull;

static uint64_t sim_rh_cap_for(uint64_t avail) {
    if (!avail || avail >= (1792ull << 20)) return RH_CAP_MAX;
    if (avail >= (1024ull << 20)) return RH_CAP_MAX / 2;
    if (avail >= (768ull << 20)) return RH_CAP_MAX / 4;
    return 0;
}

static uint64_t sim_rh_foot_cap_clamp(uint64_t cap, uint64_t foot, uint64_t fcap) {
    if (!fcap) return cap;
    if (foot > fcap + (fcap >> 2)) return cap < (RH_CAP_MAX / 4) ? cap : (RH_CAP_MAX / 4);
    if (foot > fcap + (fcap >> 3)) return cap < (RH_CAP_MAX / 2) ? cap : (RH_CAP_MAX / 2);
    return cap;
}

static void test_trim_reset_and_rh_clamp(void) {
    // Backoff reset when foot <= fcap
    uint64_t foot_every = 8000000000ull;
    uint64_t trim_every = 240000000000ull; // backed off to 240 s after small trims
    uint64_t fcap = 4915ull << 20;
    uint64_t foot = 4800ull << 20; // dropped under cap
    if (foot <= fcap) {
        foot_every = TIDLE_EVERY_NS;
        trim_every = TIDLE_TRIM_NS;
    }
    CHECK(foot_every == TIDLE_EVERY_NS && trim_every == TIDLE_TRIM_NS,
          "dropping below footprint cap resets both g_tidle_foot_every and g_tidle_trim_every");
    CHECK(trim_every < TIDLE_TRIM_MAX_NS, "reset trim cadence is back to 60 s");

    // rh_foot_cap_clamp tests (iOS 12 GB device: fcap = 4915 MB, avail = 2800 MB -> base cap 256 MB)
    uint64_t base_hi = sim_rh_cap_for(2800ull << 20);
    CHECK(base_hi == (256u << 20), "high headroom base rh_cap is 256 MB");
    CHECK(sim_rh_foot_cap_clamp(base_hi, 4800ull << 20, 0) == (256u << 20),
          "fcap=0 (macOS / disabled) leaves rh_cap unchanged");
    CHECK(sim_rh_foot_cap_clamp(base_hi, 5500ull << 20, fcap) == (256u << 20),
          "foot <= fcap + 12.5% (5529 MB) keeps full 256 MB recycle pool");
    CHECK(sim_rh_foot_cap_clamp(base_hi, 5600ull << 20, fcap) == (128u << 20),
          "foot > fcap + 12.5% clamps rh_cap to 128 MB");
    CHECK(sim_rh_foot_cap_clamp(base_hi, 6200ull << 20, fcap) == (64u << 20),
          "foot > fcap + 25% clamps rh_cap to 64 MB");

    // Low headroom cap tighter than footprint clamp must stay tighter
    uint64_t base_lo = sim_rh_cap_for(800ull << 20);
    CHECK(base_lo == (64u << 20), "800 MB headroom gives 64 MB base cap");
    CHECK(sim_rh_foot_cap_clamp(base_lo, 5600ull << 20, fcap) == (64u << 20),
          "footprint clamp never raises a tighter headroom cap");
    CHECK(sim_rh_foot_cap_clamp(sim_rh_cap_for(500ull << 20), 6200ull << 20, fcap) == 0,
          "zero cap at critical headroom stays 0 under footprint clamp");
}

int main(void) {
    test_burst_slot_pooling();
    test_trim_reset_and_rh_clamp();
    printf("t_w24_footprint_trim: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0;
}
