// Standalone cross-platform C11 verification suite for Wave 22 Track 3:
//   W22-3a: idle-texture TW_UNUSED aging from reg_tu (wait = pds = 30 s) and selective TW_MIPDROP
//           eviction (evicts steady-state pk->md > 0 && !pk->md_no && pk->md_ext != 3 while
//           protecting md_no, pressure-floor md_ext == 3, and whole-eligible shapes).
//   W22-3b: DM_NVN_GMEM_SPAN for non-full g_big chunks, 16 KB GMEM_SPAN_MIN_SAVE granularity,
//           big_lookup chunk-lengthening gbuf retirement without g_pool_res_n drift, and
//           res_trickle skipping already span-trimmed (gbuf_res) pools.
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

enum { TW_OK, TW_STAND, TW_UNUSED, TW_BUSY, TW_MIPDROP };
enum { TIDLE_POOL_DS = 300 };

typedef struct {
    int ok, gone, tt1, stand;
    uint32_t used, reg_tu;
} treg_m;

static uint32_t tidle_ids_check(const treg_m *r, uint32_t now, uint32_t tidle_ds, int allow_pool, int *why) {
    uint32_t pds = tidle_ds > TIDLE_POOL_DS ? tidle_ds : TIDLE_POOL_DS;
    if (!r->ok || r->gone) { *why = TW_UNUSED; return 0; }
    if (r->tt1) {
        if (!allow_pool || r->stand) { *why = TW_STAND; return 0; }
        uint32_t u = r->used ? r->used : r->reg_tu;
        int w = !u ? TW_UNUSED : (now <= u || now - u < pds) ? TW_BUSY : TW_OK;
        *why = w;
        return w == TW_OK ? u : 0;
    }
    uint32_t u = r->used ? r->used : r->reg_tu;
    uint32_t wait = r->used ? tidle_ds : pds;
    int w = r->stand ? TW_STAND : !u ? TW_UNUSED : (now <= u || now - u < wait) ? TW_BUSY : TW_OK;
    *why = w;
    return w == TW_OK ? u : 0;
}

typedef struct {
    int md;
    int md_no;
    int md_ext;
} pkg_m;

// shape_would_drop: 1 if md_shape_why_floor(t, md_cur, md_min_lowest()) < 0
static int tidle_mipdrop_why(int strict, const pkg_m *pk, int md_cur, int shape_would_drop) {
    if (strict && pk && (pk->md_no || pk->md_ext == 3 || (!pk->md && md_cur > 0 && shape_would_drop))) {
        return TW_MIPDROP;
    }
    return TW_OK;
}

static void test_w22_3_tidle(void) {
    int why = 0;
    // 1. Unbound texture without reg_tu stays TW_UNUSED
    treg_m r0 = {.ok = 1, .used = 0, .reg_tu = 0};
    assert(tidle_ids_check(&r0, 1000, 50, 1, &why) == 0 && why == TW_UNUSED);

    // 2. Unbound texture registered at t=100 stays TW_BUSY until pds (300 ds = 30 s) elapses
    treg_m r1 = {.ok = 1, .used = 0, .reg_tu = 100};
    assert(tidle_ids_check(&r1, 399, 50, 1, &why) == 0 && why == TW_BUSY);
    assert(tidle_ids_check(&r1, 400, 50, 1, &why) == 100 && why == TW_OK);

    // 3. Bound texture still uses g_tidle_ds (50 ds = 5 s), not pds
    treg_m r2 = {.ok = 1, .used = 300, .reg_tu = 100};
    assert(tidle_ids_check(&r2, 349, 50, 1, &why) == 0 && why == TW_BUSY);
    assert(tidle_ids_check(&r2, 350, 50, 1, &why) == 300 && why == TW_OK);

    // 4. TW_MIPDROP selective eviction rules
    pkg_m steady_drop   = {.md = 1, .md_no = 0, .md_ext = 0}; // steady-state >= g_md_min drop -> evictable
    pkg_m ext1_drop     = {.md = 1, .md_no = 0, .md_ext = 1}; // COMPRESSIBLE drop -> evictable
    pkg_m whole_for_cpu = {.md = 0, .md_no = 1, .md_ext = 0}; // md_whole -> protected
    pkg_m press_drop    = {.md = 1, .md_no = 0, .md_ext = 3}; // transient pressure-floor drop -> protected
    pkg_m whole_pkg     = {.md = 0, .md_no = 0, .md_ext = 0};

    assert(tidle_mipdrop_why(1, &steady_drop, 1, 1) == TW_OK);
    assert(tidle_mipdrop_why(1, &ext1_drop, 1, 1) == TW_OK);
    assert(tidle_mipdrop_why(1, &whole_for_cpu, 1, 1) == TW_MIPDROP);
    assert(tidle_mipdrop_why(1, &press_drop, 1, 1) == TW_MIPDROP);
    // Whole package whose shape would drop on reload stays protected
    assert(tidle_mipdrop_why(1, &whole_pkg, 1, 1) == TW_MIPDROP);
    // Whole package whose shape does NOT drop (e.g. small or UI) is evictable
    assert(tidle_mipdrop_why(1, &whole_pkg, 1, 0) == TW_OK);
    // strict == 0 (DM_NVN_IDLE_TEX_PKG=0) never flags TW_MIPDROP
    assert(tidle_mipdrop_why(0, &whole_for_cpu, 1, 1) == TW_OK);

    puts("PASS: W22-3a TW_UNUSED 30 s reg_tu aging and selective TW_MIPDROP eviction");
}

// -------- W22-3b Model (mirrors gmem_map_at / big_lookup / res_trickle) --------

enum { REACH_SHORT = 0, REACH_END = 1, REACH_WHOLE = 2 };
enum { GMEM_SPAN_MIN_SAVE = 16u << 10 };
enum { HOST_PG = 16u << 10 };

typedef struct {
    uint64_t base, blen;
    int reach;
    int res;
    int gbuf_id;
    int gbuf_res;
    uint64_t gbuf_a, gbuf_b;
    int buf_id;
} pool_ent_m;

typedef struct {
    int full;
    int old_ids[16];
    int nold;
} big_pool_m;

static int span_would_trim(int span_on, const pool_ent_m *p, int bi, const big_pool_m *big,
                           uint64_t alo, uint64_t ahi, uint64_t *out_a, uint64_t *out_b) {
    if (!span_on || p->res || p->reach == REACH_WHOLE || (bi >= 0 && big->full)) return 0;
    uint64_t aa = alo & ~(uint64_t)(HOST_PG - 1);
    if (aa < p->base) aa = p->base;
    uint64_t ab = (ahi + HOST_PG - 1) & ~(uint64_t)(HOST_PG - 1);
    if (ab > p->base + p->blen) ab = p->base + p->blen;
    if (p->gbuf_id) {
        if (p->gbuf_a < aa) aa = p->gbuf_a;
        if (p->gbuf_b > ab) ab = p->gbuf_b;
    }
    if (ab > aa && p->blen > (ab - aa) && p->blen - (ab - aa) >= GMEM_SPAN_MIN_SAVE) {
        *out_a = aa;
        *out_b = ab;
        return 1;
    }
    return 0;
}

static void big_lengthen_retire(big_pool_m *b, pool_ent_m *old_p, const pool_ent_m *new_p,
                                int *pool_res_n, int *keep_removes) {
    if (old_p->gbuf_id) {
        if (old_p->gbuf_res) {
            b->old_ids[b->nold++] = old_p->gbuf_id;
            (*pool_res_n)--;
        }
        (*keep_removes)++;
    }
    if (old_p->res) {
        b->old_ids[b->nold++] = old_p->buf_id;
        (*pool_res_n)--;
    }
    (*keep_removes)++;
    *old_p = *new_p;
    old_p->res = 0;
}

static int trickle_should_wire(const pool_ent_m *p, int is_big, int addr_hit) {
    if (p->res || p->gbuf_res || !p->buf_id || p->blen > (64u << 20) || is_big || !addr_hit) return 0;
    return 1;
}

static void test_w22_3_span(void) {
    // 1. 305 MB g_big pool chunk (16 MB REACH_SHORT) with 64 KB addressed buffer trims to 64 KB gbuf
    big_pool_m big = {.full = 0, .nold = 0};
    pool_ent_m chunk = {
        .base = 0x10000000ull, .blen = 16u << 20, .reach = REACH_SHORT,
        .res = 0, .gbuf_id = 0, .gbuf_res = 0, .buf_id = 101
    };
    uint64_t aa = 0, ab = 0;
    assert(span_would_trim(1, &chunk, 0, &big, 0x10000000ull, 0x10010000ull, &aa, &ab) == 1);
    assert(aa == 0x10000000ull && ab == 0x10010000ull && (ab - aa) == (64u << 10));

    // When big.full is set (or REACH_WHOLE), span-trimming is disabled
    big.full = 1;
    assert(span_would_trim(1, &chunk, 0, &big, 0x10000000ull, 0x10010000ull, &aa, &ab) == 0);
    big.full = 0;
    chunk.reach = REACH_WHOLE;
    assert(span_would_trim(1, &chunk, 0, &big, 0x10000000ull, 0x10010000ull, &aa, &ab) == 0);
    chunk.reach = REACH_SHORT;

    // 2. 16 KB GMEM_SPAN_MIN_SAVE boundary: 32 KB pool with 16 KB addressed saves 16 KB -> trims!
    pool_ent_m small32 = {
        .base = 0x20000000ull, .blen = 32u << 10, .reach = REACH_END,
        .res = 0, .gbuf_id = 0, .gbuf_res = 0, .buf_id = 102
    };
    assert(span_would_trim(1, &small32, -1, NULL, 0x20000000ull, 0x20004000ull, &aa, &ab) == 1);
    assert((ab - aa) == (16u << 10));
    // 16 KB pool with 16 KB addressed saves 0 -> does not trim
    pool_ent_m small16 = small32;
    small16.blen = 16u << 10;
    assert(span_would_trim(1, &small16, -1, NULL, 0x20000000ull, 0x20004000ull, &aa, &ab) == 0);

    // 3. big_lookup lengthening a span-trimmed chunk (gbuf_res=1, res=0):
    //    archives only gbuf (not unwired buf) and keeps g_pool_res_n exact
    chunk.gbuf_id = 201;
    chunk.gbuf_res = 1;
    chunk.res = 0;
    int pool_res_n = 1;
    int keep_removes = 0;
    pool_ent_m wider = {
        .base = 0x10000000ull, .blen = 32u << 20, .reach = REACH_SHORT,
        .res = 0, .gbuf_id = 0, .gbuf_res = 0, .buf_id = 103
    };
    big_lengthen_retire(&big, &chunk, &wider, &pool_res_n, &keep_removes);
    assert(pool_res_n == 0);
    assert(keep_removes == 2); // removed gbuf and buf from g_keep
    assert(big.nold == 1 && big.old_ids[0] == 201); // only resident gbuf archived to b->old
    assert(chunk.buf_id == 103 && chunk.gbuf_id == 0 && chunk.res == 0);

    // Lengthening a fully-resident chunk (res=1, gbuf=0) archives buf and decrements pool_res_n once
    chunk.res = 1;
    pool_res_n = 1;
    keep_removes = 0;
    pool_ent_m wider2 = {
        .base = 0x10000000ull, .blen = 48u << 20, .reach = REACH_END,
        .res = 0, .gbuf_id = 0, .gbuf_res = 0, .buf_id = 104
    };
    big_lengthen_retire(&big, &chunk, &wider2, &pool_res_n, &keep_removes);
    assert(pool_res_n == 0 && keep_removes == 1);
    assert(big.nold == 2 && big.old_ids[1] == 103);

    // 4. res_trickle skips already span-trimmed pools (p->gbuf_res == 1)
    small32.gbuf_id = 301;
    small32.gbuf_res = 1;
    assert(trickle_should_wire(&small32, 0, 1) == 0);
    small32.gbuf_res = 0;
    assert(trickle_should_wire(&small32, 0, 1) == 1);

    puts("PASS: W22-3b g_big DM_NVN_GMEM_SPAN, 16 KB min-save, gbuf retirement, and res_trickle skip");
}

int main(void) {
    test_w22_3_tidle();
    test_w22_3_span();
    puts("ALL PASS: t_w22_tidle_and_span");
    return 0;
}
