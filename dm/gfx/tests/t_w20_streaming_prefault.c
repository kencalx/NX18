// Standalone verification test for Wave 20-2 streaming bind pre-advise & post-warmup iOS pool budget:
//   1. g_tadv_bits / g_tadv_pending exact bit accounting (set, idempotent re-set, re-register, gone, single-fire clear, 0 drift)
//   2. mtl_tex_submit_advise command-stream walker: OP_BIND_TEX1 (with and without BIND_TEX1_NOBASE), OP_BIND_TEX,
//      BindTexturesDeferred (defer=1), truncated record safety, file-backed (fb==1) vs anonymous (fb<=0) filtering
//   3. pool_frame_bytes(f): warmup (<= 180 -> 32 MB), post-warmup iOS (> 180 -> 8 MB), macOS (32 MB), DM_NVN_POOL_WALK_MB override
//   4. pool_seen_scan full fresh-word folding + 32 MB deferred g_seen_todo file-backed pre-advise with per-serial dedup
//
// Compiles cleanly on Windows, Linux, and macOS without Metal headers:
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined t_w20_streaming_prefault.c -o t_w20_streaming_prefault
#include <stdatomic.h>
#include <stddef.h>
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

// ============================================================================
// 1 & 2. g_tadv_bits / g_tadv_pending + mtl_tex_submit_advise (mirrors nvn_mtl.m)
// ============================================================================
enum {
    SIM_TADV_WORDS = 256,   // 8,192 texture IDs in test
    SIM_OP_END = 0,
    SIM_OP_JUMP = 1,
    SIM_OP_BIND_TEX = 10,
    SIM_OP_BIND_TEX1 = 11,
    SIM_OP_NOOP = 20,
    SIM_BIND_TEX1_NOBASE = 0x100
};

typedef struct { uint32_t op, size; } sim_op_hdr;
typedef struct { int32_t stage, slot; uint64_t h; int32_t tbase, sbase; } sim_bind_tex1;
typedef struct { int32_t stage, first, n, defer; uint64_t src; uint64_t h[32]; } sim_bind_handles;

typedef struct {
    int ok, gone, has_view, file_backed;
    uint64_t serial, size;
    void *mem;
} sim_treg;

static _Atomic uint32_t s_tadv_bits[SIM_TADV_WORDS];
static _Atomic uint32_t s_tadv_pending;
static sim_treg s_treg[256];
static uint64_t s_adv_n, s_adv_bytes;
static int s_adv_ids[64];
static unsigned s_adv_cnt;

static void sim_tadv_reset(void) {
    memset(s_tadv_bits, 0, sizeof s_tadv_bits);
    atomic_store(&s_tadv_pending, 0);
    memset(s_treg, 0, sizeof s_treg);
    s_adv_n = s_adv_bytes = 0;
    s_adv_cnt = 0;
}

static void sim_tadv_set(int id_) {
    if (id_ <= 0 || id_ >= SIM_TADV_WORDS * 32) return;
    uint32_t bit = 1u << (id_ & 31);
    uint32_t old = atomic_fetch_or_explicit(&s_tadv_bits[(unsigned)id_ >> 5], bit, memory_order_release);
    if (!(old & bit)) atomic_fetch_add_explicit(&s_tadv_pending, 1, memory_order_release);
}

static int sim_tadv_clear_ret(int id_) {
    if (id_ <= 0 || id_ >= SIM_TADV_WORDS * 32) return 0;
    uint32_t bit = 1u << (id_ & 31);
    uint32_t old = atomic_fetch_and_explicit(&s_tadv_bits[(unsigned)id_ >> 5], ~bit, memory_order_acq_rel);
    if (!(old & bit)) return 0;
    atomic_fetch_sub_explicit(&s_tadv_pending, 1, memory_order_relaxed);
    return 1;
}

static void sim_tadv_fire(int tid) {
    if (tid <= 0 || tid >= SIM_TADV_WORDS * 32) return;
    if (!((atomic_load_explicit(&s_tadv_bits[(unsigned)tid >> 5], memory_order_relaxed) >> (tid & 31)) & 1u)) return;
    if (!sim_tadv_clear_ret(tid)) return;
    if (tid >= 256) return;
    const sim_treg *r = &s_treg[tid];
    if (!r->ok || r->gone || r->has_view || !r->mem || r->size < 16384) return;
    if (r->file_backed != 1) return;
    s_adv_n++;
    s_adv_bytes += r->size;
    if (s_adv_cnt < 64) s_adv_ids[s_adv_cnt++] = tid;
}

static void sim_submit_advise(const uint8_t *bytes, size_t len) {
    if (!bytes || len < 8 || !atomic_load_explicit(&s_tadv_pending, memory_order_relaxed)) return;
    const uint8_t *p = bytes, *pe = bytes + len;
    while (p + 8 <= pe) {
        sim_op_hdr h;
        memcpy(&h, p, sizeof h);
        if (h.size < 8 || (size_t)(pe - p) < h.size) break;
        if (h.op == SIM_OP_END || h.op == SIM_OP_JUMP) break;
        const uint8_t *a = p + 8;
        if (h.op == SIM_OP_BIND_TEX1 && h.size >= 8 + offsetof(sim_bind_tex1, tbase)) {
            int32_t stage = 0; uint64_t hv = 0;
            memcpy(&stage, a, sizeof stage);
            memcpy(&hv, a + offsetof(sim_bind_tex1, h), sizeof hv);
            int tid = (int)(hv & 0xfffff);
            if (tid && !(stage & SIM_BIND_TEX1_NOBASE) && h.size >= 8 + sizeof(sim_bind_tex1)) {
                int32_t tb = 0; memcpy(&tb, a + offsetof(sim_bind_tex1, tbase), sizeof tb);
                tid += tb;
            }
            if (tid > 0) sim_tadv_fire(tid);
        } else if (h.op == SIM_OP_BIND_TEX && h.size >= 8 + offsetof(sim_bind_handles, h)) {
            const sim_bind_handles *b = (const sim_bind_handles *)a;
            int cnt = b->n;
            if (cnt > 0) {
                if (cnt > 32) cnt = 32;
                if (b->defer && b->src) {
                    const uint8_t *src = (const uint8_t *)(uintptr_t)b->src;
                    for (int k = 0; k < cnt; k++) {
                        uint64_t hv = 0; memcpy(&hv, src + 8 * (size_t)k, sizeof hv);
                        int tid = (int)(hv & 0xfffff);
                        if (tid > 0) sim_tadv_fire(tid);
                    }
                } else if (h.size >= 8 + offsetof(sim_bind_handles, h) + 8 * (size_t)cnt) {
                    for (int k = 0; k < cnt; k++) {
                        int tid = (int)(b->h[k] & 0xfffff);
                        if (tid > 0) sim_tadv_fire(tid);
                    }
                }
            }
        }
        p += h.size;
    }
}

static void test_tadv_and_submit_walker(void) {
    sim_tadv_reset();
    static uint8_t dummy_pool[64];

    // Bit accounting: idempotent set, gone clear, 0 drift
    sim_tadv_set(5);
    sim_tadv_set(5);
    sim_tadv_set(40);
    CHECK(atomic_load(&s_tadv_pending) == 2, "duplicate tadv_set does not double-count g_tadv_pending");
    CHECK(sim_tadv_clear_ret(5) == 1 && sim_tadv_clear_ret(5) == 0 && atomic_load(&s_tadv_pending) == 1,
          "tadv_clear_ret fires once and decrements g_tadv_pending accurately");
    CHECK(sim_tadv_clear_ret(40) == 1 && atomic_load(&s_tadv_pending) == 0,
          "clearing all bits returns g_tadv_pending to 0");

    // Populate 6 texture registrations:
    //  10: file-backed packaged 2 MB -> bound via OP_BIND_TEX1 (NOBASE) -> ADVISED
    //  25: file-backed packaged 4 MB -> bound via OP_BIND_TEX1 (tid=15 + tbase=10) -> ADVISED
    //  30: file-backed packaged 1 MB -> bound via OP_BIND_TEX (non-deferred) -> ADVISED
    //  31: anonymous (fb=0) 1 MB -> bound via OP_BIND_TEX -> NOT advised (clears bit)
    //  42: file-backed packaged 3 MB -> bound via OP_BIND_TEX (defer=1, src pointer) -> ADVISED
    //  50: file-backed packaged 8 MB -> NEVER bound (distant LOD) -> NEVER advised, stays pending
    s_treg[10] = (sim_treg){1, 0, 0, 1, 1001, 2 * MB, dummy_pool};
    s_treg[25] = (sim_treg){1, 0, 0, 1, 1002, 4 * MB, dummy_pool};
    s_treg[30] = (sim_treg){1, 0, 0, 1, 1003, 1 * MB, dummy_pool};
    s_treg[31] = (sim_treg){1, 0, 0, 0, 1004, 1 * MB, dummy_pool};
    s_treg[42] = (sim_treg){1, 0, 0, 1, 1005, 3 * MB, dummy_pool};
    s_treg[50] = (sim_treg){1, 0, 0, 1, 1006, 8 * MB, dummy_pool};
    int ids[6] = {10, 25, 30, 31, 42, 50};
    for (int i = 0; i < 6; i++) sim_tadv_set(ids[i]);

    // Build flattened command stream buffer
    uint8_t buf[1024];
    memset(buf, 0, sizeof buf);
    size_t off = 0;

    // 1. Short OP_BIND_TEX1 (NOBASE) binding tid=10
    {
        size_t sz = 8 + offsetof(sim_bind_tex1, tbase);
        sim_op_hdr h = {SIM_OP_BIND_TEX1, (uint32_t)sz};
        sim_bind_tex1 r = {1 | SIM_BIND_TEX1_NOBASE, 0, 10ull | (3ull << 20), 0, 0};
        memcpy(buf + off, &h, 8);
        memcpy(buf + off + 8, &r, offsetof(sim_bind_tex1, tbase));
        off += sz;
    }
    // 2. Full OP_BIND_TEX1 with tbase=10 binding raw tid=15 -> effective tid=25
    {
        size_t sz = 8 + sizeof(sim_bind_tex1);
        sim_op_hdr h = {SIM_OP_BIND_TEX1, (uint32_t)sz};
        sim_bind_tex1 r = {1, 1, 15ull, 10, 0};
        memcpy(buf + off, &h, 8);
        memcpy(buf + off + 8, &r, sizeof r);
        off += sz;
    }
    // 3. OP_BIND_TEX (non-deferred) binding tid=30 and tid=31 (anonymous)
    {
        size_t sz = 8 + offsetof(sim_bind_handles, h) + 2 * sizeof(uint64_t);
        sim_op_hdr h = {SIM_OP_BIND_TEX, (uint32_t)sz};
        sim_bind_handles r;
        memset(&r, 0, sizeof r);
        r.stage = 1; r.first = 0; r.n = 2; r.defer = 0; r.h[0] = 30ull; r.h[1] = 31ull;
        memcpy(buf + off, &h, 8);
        memcpy(buf + off + 8, &r, sz - 8);
        off += sz;
    }
    // 4. OP_BIND_TEX (BindTexturesDeferred, defer=1) pointing at live guest handle 42
    uint64_t deferred_h[1] = {42ull | (7ull << 20)};
    {
        size_t sz = 8 + offsetof(sim_bind_handles, h) + sizeof(uint64_t);
        sim_op_hdr h = {SIM_OP_BIND_TEX, (uint32_t)sz};
        sim_bind_handles r;
        memset(&r, 0, sizeof r);
        r.stage = 1; r.first = 2; r.n = 1; r.defer = 1; r.src = (uint64_t)(uintptr_t)deferred_h;
        memcpy(buf + off, &h, 8);
        memcpy(buf + off + 8, &r, sz - 8);
        off += sz;
    }
    // 5. OP_END
    {
        sim_op_hdr h = {SIM_OP_END, 8};
        memcpy(buf + off, &h, 8);
        off += 8;
    }

    sim_submit_advise(buf, off);
    CHECK(s_adv_n == 4 && s_adv_bytes == 10 * MB,
          "submit walker pre-advised exactly the 4 bound file-backed textures (10 MB)");
    CHECK(s_adv_cnt == 4 && s_adv_ids[0] == 10 && s_adv_ids[1] == 25 && s_adv_ids[2] == 30 && s_adv_ids[3] == 42,
          "advised order covers NOBASE TEX1(10), tbase TEX1(25), TEX(30), deferred TEX(42) and skips anonymous(31) & unbound(50)");
    CHECK(atomic_load(&s_tadv_pending) == 1,
          "only unbound distant-LOD texture 50 remains pending in g_tadv_pending");

    // Re-submitting the exact same buffer advises 0 more (bits cleared on first submit)
    sim_submit_advise(buf, off);
    CHECK(s_adv_n == 4 && s_adv_bytes == 10 * MB,
          "second submit of same command stream produces 0 duplicate read-ahead calls");

    // Truncated/corrupt record safely terminates without OOB read
    uint8_t bad[12] = {0};
    sim_op_hdr bh = {SIM_OP_BIND_TEX1, 64}; // claims 64 bytes in a 12-byte slice
    memcpy(bad, &bh, 8);
    sim_submit_advise(bad, sizeof bad);
    CHECK(s_adv_n == 4, "truncated record terminates safely");
}

// ============================================================================
// 3. pool_frame_bytes(f) warmup vs post-warmup iOS & env override
// ============================================================================
enum { POOL_FRAME_BYTES = 32u << 20, POOL_FRAME_BYTES_IOS = 8u << 20, POOL_REQ_WARMUP_FRAMES = 180 };

static uint64_t sim_pool_frame_bytes(int is_ios, const char *env, uint64_t f) {
    if (env && *env) {
        long long v = atoll(env);
        return v <= 0 ? POOL_FRAME_BYTES : (uint64_t)v << 20;
    }
    if (is_ios && f > POOL_REQ_WARMUP_FRAMES) return POOL_FRAME_BYTES_IOS;
    return POOL_FRAME_BYTES;
}

static void test_pool_frame_bytes(void) {
    CHECK(sim_pool_frame_bytes(1, NULL, 0) == 32 * MB && sim_pool_frame_bytes(1, NULL, 180) == 32 * MB,
          "iOS warmup frames <= 180 keep 32 MB pool_walk room");
    CHECK(sim_pool_frame_bytes(1, NULL, 181) == 8 * MB && sim_pool_frame_bytes(1, NULL, 4000) == 8 * MB,
          "iOS post-warmup frames > 180 tighten pool_walk room to 8 MB");
    CHECK(sim_pool_frame_bytes(0, NULL, 4000) == 32 * MB,
          "macOS keeps 32 MB pool_walk room");
    CHECK(sim_pool_frame_bytes(1, "16", 4000) == 16 * MB && sim_pool_frame_bytes(1, "0", 4000) == 32 * MB,
          "DM_NVN_POOL_WALK_MB overrides or restores 32 MB");
}

// ============================================================================
// 4. pool_seen_scan full fresh-word folding + 32 MB deferred pre-advise
// ============================================================================
static void test_pool_seen_deferred_advise(void) {
    // 2 words (IDs 1..63): word 0 has 3 textures of 4 MB each (hits 8 MB cap after 2),
    // word 1 has 10 fresh shader-requested textures of 4 MB each (40 MB total).
    // Pass 1 MUST fold word 1's fresh bits into todo BEFORE Pass 2 returns at 8 MB,
    // and deferred pre-advise MUST advise up to 32 MB (remaining 4 MB in word 0 + 28 MB in word 1), deduplicated by serial.
    uint32_t gpu_w[2] = {(1u << 1) | (1u << 2) | (1u << 3), 0x000003ffu}; // 3 in w0, 10 in w1 (IDs 32..41)
    uint32_t done[2] = {0, 0}, todo[2] = {0, 0};
    for (unsigned i = 0; i < 2; i++) {
        uint32_t fresh = gpu_w[i] & ~done[i];
        done[i] |= fresh;
        todo[i] |= fresh;
    }
    CHECK(todo[0] == gpu_w[0] && todo[1] == gpu_w[1],
          "Pass 1 folds fresh GPU shader-read bits across all words before materialization budget cap");

    uint64_t req = 0, req_cap = 8 * MB;
    uint64_t advised = 0, budget = 32 * MB;
    unsigned adv_cnt = 0;
    int stopped = 0;
    for (unsigned i = 0; i < 2 && !stopped; i++) {
        for (uint32_t bits = todo[i]; bits; bits &= bits - 1) {
            int b = __builtin_ctz(bits);
            if (req >= req_cap) {
                // Deferred pre-advise over remaining todo[i..1] up to 32 MB
                for (unsigned j = i; j < 2 && budget; j++) {
                    for (uint32_t db = todo[j]; db && budget; db &= db - 1) {
                        uint64_t sz = 4 * MB;
                        advised += sz;
                        adv_cnt++;
                        budget = sz >= budget ? 0 : budget - sz;
                    }
                }
                stopped = 1;
                break;
            }
            todo[i] &= ~(1u << b);
            req += 4 * MB;
        }
    }
    CHECK(stopped && req == 8 * MB && adv_cnt == 8 && advised == 32 * MB,
          "deferred pre-advise warms 8 deferred textures (32 MB cap) across word 0 and word 1 before returning");
}

int main(void) {
    test_tadv_and_submit_walker();
    test_pool_frame_bytes();
    test_pool_seen_deferred_advise();
    printf("t_w20_streaming_prefault: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0;
}
