"""Wave 51 Track 2 (W51-2): NVN Replay & Submit CPU Hot-Path Diet.

Covers:
  1. dm/gfx/nvn/nvn_hmap.h:
     - Hardware CRC32 (__crc32cd) fast paths for len == 8 and 4-lane len >= 32 (424-byte pso_key).
     - NEON 32-byte early-reject nvn_hm_eq replacing memcmp across get/get_hint/get_hint4/put/del.
     - Explicit m->klen == 8 word-compare fast paths in nvn_hm_put and nvn_hm_del.
  2. dm/gfx/nvn/nvn_queue.inc + dm/gfx/nvn/nvn_mtl.m (mdx_prescan & mdx_run diet):
     - nq_node.has_ind_draw set in both nq_record_one (DM_NVN_NQ_BULK=0) and nq_flatten
       (DM_NVN_NQ_BULK=1, including OPC_DRAW_IND / OPC_DRAW_IDX_IND compact ops).
     - mtl_exec_set_mdx_hint / g_exec_may_have_mdx O(1) fast-out in mdx_prescan, defaulting to 1
       and resetting to 1 on outermost mtl_exec() exit so direct callers always prescan.
     - Dual hulls [lo_rec, hi_rec) / [lo_cnt, hi_cnt) + 64-bit 4 KB page bloom filter in mdx_run
       OP_UPDATE_UB check (zero false negatives, including 8-byte mesh task records).
     - Same-page ind / same-address cnt / same-(ib, isz) mtl_gpu_addr cache in mdx_run mjob loop
       plus tail-only padding memset.
  3. dm/gfx/nvn/nvn_mtl.m (treg_sampled_pkg_notes SoA fast-skip diet):
     - Compact 24-byte sampled_pkg_fast_t parallel SoA array (g_sampled_pkg_fast) + monotonic
       g_treg_pkg_mut_gen bumped under g_rmu on treg registration/drop/gone/restamp mutations.
     - Contiguous read-only fast-skip in steady state with zero scattered g_treg[tid] dereferences.

Cross-platform static & invariant verification runs everywhere (including Windows PC).
Darwin-native compiled ARM64 harnesses build & run t_hmap, t_mdx_prescan, t_tex_seq, t_notes_seq,
plus focused W51-2 correctness tests and CPU microbenchmarks on macOS Apple Silicon.
"""

from pathlib import Path
import os
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
TEX_DIR = REPO_ROOT / "dm" / "gfx" / "tex"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"
HOST_DIR = REPO_ROOT / "dm" / "host"
ZSTD_DIR = REPO_ROOT / "dm" / "third_party" / "zstd"

NVN_HMAP_H = NVN_DIR / "nvn_hmap.h"
HLE_NVN_C = NVN_DIR / "hle_nvn.c"
NVN_QUEUE_INC = NVN_DIR / "nvn_queue.inc"
NVN_MTL_M = NVN_DIR / "nvn_mtl.m"
THIS_TEST = Path(__file__).resolve()


W51_HARNESS_M = r"""
#import <Foundation/Foundation.h>
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#undef nvn_game_fps
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft
#include <sys/mman.h>

uint64_t g_t0_ns;
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod;
int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int g_checks = 0, g_failed = 0;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

/* =========================================================================
 * 1. nvn_hmap.h: CRC32 hash distribution/throughput + NEON nvn_hm_eq + klen=8
 * ========================================================================= */
static void test_hmap_crc32_neon_and_bench(void) {
    /* Exhaustive single-bit difference checks across diverse key lengths */
    const uint32_t lens[] = {1, 4, 7, 8, 12, 16, 20, 31, 32, 33, 64, 128, 424};
    uint8_t a[512], b[512];
    for (size_t li = 0; li < sizeof(lens) / sizeof(lens[0]); li++) {
        uint32_t L = lens[li];
        for (uint32_t i = 0; i < L; i++) a[i] = (uint8_t)((i * 131u + 17u) & 0xffu);
        memcpy(b, a, L);
        CHECK(nvn_hm_eq(a, b, L) == 1, "nvn_hm_eq identical keys");
        int bit_ok = 1;
        for (uint32_t pos = 0; pos < L; pos++) {
            b[pos] ^= (uint8_t)(1u << (pos & 7u));
            if (nvn_hm_eq(a, b, L) != 0) bit_ok = 0;
            b[pos] = a[pos];
        }
        CHECK(bit_ok, "nvn_hm_eq rejects every single-bit diff");

        /* Put / overwrite / get / get_hint / get_hint4 / del parity */
        nvn_hmap hm; nvn_hm_init(&hm, L);
        const int N = 256;
        uint32_t hint = 0;
        nvn_hm_hint4 h4 = {{0}, {0}};
        int ok = 1;
        for (int i = 0; i < N; i++) {
            uint8_t k[512]; memset(k, 0x5a, L);
            uint32_t id = (uint32_t)(i + 1);
            memcpy(k, &id, L < 4 ? L : 4);
            if (L >= 8) k[L - 1] = (uint8_t)(i ^ 0x33);
            if (nvn_hm_put(&hm, k, (void *)(uintptr_t)(0x1000 + i)) != NULL) ok = 0;
        }
        for (int i = 0; i < N; i++) {
            uint8_t k[512]; memset(k, 0x5a, L);
            uint32_t id = (uint32_t)(i + 1);
            memcpy(k, &id, L < 4 ? L : 4);
            if (L >= 8) k[L - 1] = (uint8_t)(i ^ 0x33);
            void *want = (void *)(uintptr_t)(0x1000 + i);
            int hit4 = 0;
            if (nvn_hm_get(&hm, k) != want) ok = 0;
            if (nvn_hm_get_hint(&hm, k, &hint) != want) ok = 0;
            if (nvn_hm_get_hint4(&hm, k, id, &h4, &hit4) != want) ok = 0;
        }
        for (int i = 0; i < N; i += 2) {
            uint8_t k[512]; memset(k, 0x5a, L);
            uint32_t id = (uint32_t)(i + 1);
            memcpy(k, &id, L < 4 ? L : 4);
            if (L >= 8) k[L - 1] = (uint8_t)(i ^ 0x33);
            if (nvn_hm_del(&hm, k) != (void *)(uintptr_t)(0x1000 + i)) ok = 0;
        }
        for (int i = 0; i < N; i++) {
            uint8_t k[512]; memset(k, 0x5a, L);
            uint32_t id = (uint32_t)(i + 1);
            memcpy(k, &id, L < 4 ? L : 4);
            if (L >= 8) k[L - 1] = (uint8_t)(i ^ 0x33);
            void *want = (i & 1) ? (void *)(uintptr_t)(0x1000 + i) : NULL;
            if (nvn_hm_get(&hm, k) != want) ok = 0;
        }
        CHECK(ok && hm.n == (uint32_t)(N / 2), "nvn_hmap put/get/hint/del exact across key lengths");
        free(hm.keys); free(hm.vals);
    }

    /* Distribution check: klen=8 (4096 keys in 8192 buckets) and klen=424 (1024 keys in 2048 buckets) */
    {
        uint32_t b8[8192] = {0};
        for (uint64_t i = 0; i < 4096; i++) {
            uint64_t key = 0x10000000ull + i * 16ull;
            b8[nvn_hm_hash(&key, 8) & 8191u]++;
        }
        uint32_t used8 = 0, max8 = 0;
        for (int i = 0; i < 8192; i++) { if (b8[i]) used8++; if (b8[i] > max8) max8 = b8[i]; }
        CHECK(used8 > 2800 && max8 <= 12, "nvn_hm_hash klen=8 bucket distribution healthy");

        uint32_t b424[2048] = {0};
        uint8_t pk[424]; memset(pk, 0, sizeof pk);
        for (uint32_t i = 0; i < 1024; i++) {
            memcpy(pk + 0, &i, 4);
            uint32_t tail = i * 2654435761u;
            memcpy(pk + 416, &tail, 4);
            b424[nvn_hm_hash(pk, 424) & 2047u]++;
        }
        uint32_t used424 = 0, max424 = 0;
        for (int i = 0; i < 2048; i++) { if (b424[i]) used424++; if (b424[i] > max424) max424 = b424[i]; }
        CHECK(used424 > 700 && max424 <= 12, "nvn_hm_hash klen=424 bucket distribution healthy");
        printf("w51 hmap dist: klen=8 used=%u/8192 max=%u | klen=424 used=%u/2048 max=%u\n", used8, max8, used424, max424);
    }

    /* Throughput microbenchmark */
    {
        const int ITERS = 200000;
        volatile uint64_t sink = 0;
        uint64_t k8 = 0x123456789abcdef0ull;
        uint64_t t0 = bp_now();
        uint64_t acc = 0;
        for (int i = 0; i < ITERS; i++) { k8 += 0x10; acc ^= nvn_hm_hash(&k8, 8); }
        uint64_t dt8 = bp_now() - t0;
        sink ^= acc;

        uint8_t k424a[424], k424b[424];
        for (int i = 0; i < 424; i++) k424a[i] = (uint8_t)(i * 7 + 3);
        memcpy(k424b, k424a, 424);
        t0 = bp_now();
        acc = 0;
        for (int i = 0; i < ITERS; i++) { k424a[0] = (uint8_t)i; k424a[420] = (uint8_t)(i >> 8); acc ^= nvn_hm_hash(k424a, 424); }
        uint64_t dt424 = bp_now() - t0;
        sink ^= acc;

        k424a[0] = k424b[0]; k424a[420] = k424b[420];
        t0 = bp_now();
        int eq_acc = 0;
        for (int i = 0; i < ITERS; i++) eq_acc += nvn_hm_eq(k424a, k424b, 424);
        uint64_t dteq = bp_now() - t0;
        sink ^= (uint64_t)eq_acc;

        printf("w51 hmap bench: hash(8)=%.2f ns | hash(424)=%.2f ns | eq(424)=%.2f ns (sink=%#llx)\n",
               (double)dt8 / ITERS, (double)dt424 / ITERS, (double)dteq / ITERS, (unsigned long long)sink);
    }
}

/* =========================================================================
 * 2. nq_node.has_ind_draw + mdx_prescan O(1) skip + mdx_run dual-hull/bloom
 * ========================================================================= */
static _Alignas(16) uint8_t g_cb_storage[32 * 1024];

static int flatten_has_ind(uint64_t handle, int bulk_mode) {
    int prev = atomic_exchange(&nq_bulk, bulk_mode);
    nq_job *j = nq_job_alloc();
    j->objects.klen = 16;
    nq_flatten(j, (const uint8_t *)(uintptr_t)handle);
    nq_end(j);
    int any = 0;
    for (nq_node *nd = j->first; nd; nd = nd->next) if (nd->kind == NQ_COMMANDS && nd->has_ind_draw) any = 1;
    for (nq_node *nd = j->first, *nx; nd; nd = nx) { nx = nd->next; nq_node_free(nd); }
    nq_job_free(j);
    atomic_store(&nq_bulk, prev);
    return any;
}

static void test_nq_has_ind_draw_and_mdx_diet(void) {
    size_t pbytes = 64 * 1024;
    uint8_t *pool = mmap(NULL, pbytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (pool == MAP_FAILED) abort();
    NVNmemoryPool physical;
    pool_builder_t pb = {.mem = pool, .size = pbytes, .flags = 0x24};
    CHECK(h_nvnMemoryPoolInitialize(&physical, (const NVNmemoryPoolBuilder *)&pb), "mdx test pool initialized");
    uint64_t base = (uint64_t)(uintptr_t)pool;

    /* 2a. nq_flatten has_ind_draw tracking across bulk=0 and bulk=1 */
    NVNcommandBuffer cb = {0};
    CB(&cb)->cur = g_cb_storage; CB(&cb)->end = g_cb_storage + sizeof g_cb_storage;
    h_nvnCommandBufferBeginRecording(&cb);
    h_nvnCommandBufferDrawArrays(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3);
    h_nvnCommandBufferDrawElements(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_INT, 3, base + 64);
    uint64_t h_direct = h_nvnCommandBufferEndRecording(&cb);
    CHECK(flatten_has_ind(h_direct, 1) == 0, "direct-only list has_ind_draw == 0 (bulk=1)");
    CHECK(flatten_has_ind(h_direct, 0) == 0, "direct-only list has_ind_draw == 0 (bulk=0)");

    CB(&cb)->cur = g_cb_storage; CB(&cb)->end = g_cb_storage + sizeof g_cb_storage;
    h_nvnCommandBufferBeginRecording(&cb);
    h_nvnCommandBufferDrawArrays(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3);
    h_nvnCommandBufferDrawArraysIndirect(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, base + 0x1000);
    uint64_t h_ind_arr = h_nvnCommandBufferEndRecording(&cb);
    CHECK(flatten_has_ind(h_ind_arr, 1) == 1, "DrawArraysIndirect (OPC_DRAW_IND) sets has_ind_draw == 1 (bulk=1)");
    CHECK(flatten_has_ind(h_ind_arr, 0) == 1, "DrawArraysIndirect sets has_ind_draw == 1 (bulk=0)");

    CB(&cb)->cur = g_cb_storage; CB(&cb)->end = g_cb_storage + sizeof g_cb_storage;
    h_nvnCommandBufferBeginRecording(&cb);
    h_nvnCommandBufferDrawElementsIndirect(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_INT, base + 64, base + 0x1000);
    uint64_t h_ind_idx = h_nvnCommandBufferEndRecording(&cb);
    CHECK(flatten_has_ind(h_ind_idx, 1) == 1, "DrawElementsIndirect (OPC_DRAW_IDX_IND) sets has_ind_draw == 1 (bulk=1)");
    CHECK(flatten_has_ind(h_ind_idx, 0) == 1, "DrawElementsIndirect sets has_ind_draw == 1 (bulk=0)");

    CB(&cb)->cur = g_cb_storage; CB(&cb)->end = g_cb_storage + sizeof g_cb_storage;
    h_nvnCommandBufferBeginRecording(&cb);
    h_nvnCommandBufferMultiDrawArraysIndirectCount(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, base + 0x1000, base + 0x8000, 4, 16);
    uint64_t h_mdi = h_nvnCommandBufferEndRecording(&cb);
    CHECK(flatten_has_ind(h_mdi, 1) == 1, "MultiDrawArraysIndirectCount (OP_MULTI_DRAW) sets has_ind_draw == 1 (bulk=1)");
    CHECK(flatten_has_ind(h_mdi, 0) == 1, "MultiDrawArraysIndirectCount sets has_ind_draw == 1 (bulk=0)");

    /* 2b. Live Metal 4 verification: mdx_prescan O(1) skip, hint reset, and dual-hull/bloom OP_UPDATE_UB */
    NSError *err = nil;
    id<MTLLibrary> lib = t4_lib(@"#include <metal_stdlib>\nusing namespace metal;\n"
                                "vertex float4 v(uint i [[vertex_id]]){const float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};return float4(p[i%3],0,1);}\n"
                                "fragment float4 g(){return float4(0,1,0,1);}\n"
                                "fragment float4 r(){return float4(1,0,0,1);}\n", nil, &err);
    CHECK(lib != nil, "test Metal shaders compiled");
    prog_t pg[2];
    const char *fn[2] = {"g", "r"};
    for (int k = 0; k < 2; k++) {
        NvProg *pr = [NvProg new];
        pr->sh[0] = [NvShader new]; pr->sh[1] = [NvShader new];
        pr->sh[0]->fn = t4_fn(lib, @"v");
        pr->sh[1]->fn = t4_fn(lib, @(fn[k]));
        pr->sh[1]->stage = 1; pr->sh[1]->rf.color_known = 1; pr->sh[1]->rf.color_mask = 1;
        pg[k] = (prog_t){.serial = nvn_new_serial()};
        serial_put(pg[k].serial, pr);
    }

    enum { PIXELS = 8 };
    tex_t rt = {.magic = MAGIC('T', 'E', 'X', 0), .serial = nvn_new_serial()};
    rt.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = PIXELS, .height = PIXELS, .depth = 1, .levels = 1, .samples = 1};
    MTLTextureDescriptor *td = tex_desc(&rt, 0);
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> out = [g_dev newTextureWithDescriptor:td];
    res_add(out); mtl_tex_init(&rt); serial_put(rt.serial, out);

    /* Prime g_mdx_runs >= 1 with one indirect draw submission */
    uint32_t *rec0 = (uint32_t *)(pool + 0x1000);
    rec0[0] = 3; rec0[1] = 1; rec0[2] = 0; rec0[3] = 0;
    uint32_t *rec1 = (uint32_t *)(pool + 0x3000);
    rec1[0] = 3; rec1[1] = 1; rec1[2] = 0; rec1[3] = 0;
    *(uint32_t *)(pool + 0x8000) = 1;

    CB(&cb)->cur = g_cb_storage; CB(&cb)->end = g_cb_storage + sizeof g_cb_storage;
    h_nvnCommandBufferBeginRecording(&cb);
    h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)&pg[1], 3);
    h_nvnCommandBufferDrawArraysIndirect(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, base + 0x1000);
    uint8_t *lin = nvn_rec_linear(h_nvnCommandBufferEndRecording(&cb), NULL);
    state_reset(); memset(&R, 0, sizeof R); R.has_rt = 1; R.rt.n = 1; R.rt.color[0] = &rt;
    S.ds.dt = S.ds.dw = S.ds.st = 0; S.poly.cull = 0; S.color.blend_en = 0; S.chmask.mask = 0xffff;
    mtl_sub_begin(); mtl_exec(lin);
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "prime indirect draw completed");
    free(lin);
    CHECK(g_mdx_runs >= 1, "g_mdx_runs primed >= 1");

    /* Direct-draw list with mtl_exec_set_mdx_hint(0): mdx_prescan MUST skip in O(1), and hint resets to 1 on exit */
    CB(&cb)->cur = g_cb_storage; CB(&cb)->end = g_cb_storage + sizeof g_cb_storage;
    h_nvnCommandBufferBeginRecording(&cb);
    h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)&pg[0], 3);
    h_nvnCommandBufferDrawArrays(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3);
    lin = nvn_rec_linear(h_nvnCommandBufferEndRecording(&cb), NULL);
    uint64_t pre0 = g_mdx_pre;
    state_reset(); memset(&R, 0, sizeof R); R.has_rt = 1; R.rt.n = 1; R.rt.color[0] = &rt;
    S.ds.dt = S.ds.dw = S.ds.st = 0; S.poly.cull = 0; S.color.blend_en = 0; S.chmask.mask = 0xffff;
    mtl_sub_begin();
    mtl_exec_set_mdx_hint(0);
    mtl_exec(lin);
    CHECK(g_mdx_pre == pre0, "mtl_exec_set_mdx_hint(0) skips mdx_prescan on direct-only list");
    CHECK(g_exec_may_have_mdx == 1, "mtl_exec() resets g_exec_may_have_mdx = 1 on exit");
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "direct-only draw completed");
    free(lin);

    /* Direct mtl_exec() without hint on indirect list: mdx_prescan MUST run and avoid pass split */
    CB(&cb)->cur = g_cb_storage; CB(&cb)->end = g_cb_storage + sizeof g_cb_storage;
    h_nvnCommandBufferBeginRecording(&cb);
    h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)&pg[0], 3);
    h_nvnCommandBufferDrawArrays(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3);
    h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)&pg[1], 3);
    h_nvnCommandBufferDrawArraysIndirect(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, base + 0x1000);
    lin = nvn_rec_linear(h_nvnCommandBufferEndRecording(&cb), NULL);
    pre0 = g_mdx_pre; uint64_t pass0 = g_stat_pass;
    state_reset(); memset(&R, 0, sizeof R); R.has_rt = 1; R.rt.n = 1; R.rt.color[0] = &rt;
    S.ds.dt = S.ds.dw = S.ds.st = 0; S.poly.cull = 0; S.color.blend_en = 0; S.chmask.mask = 0xffff;
    mtl_sub_begin(); mtl_exec(lin);
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "indirect list completed");
    CHECK(g_mdx_pre == pre0 + 1 && g_stat_pass - pass0 == 1, "direct mtl_exec() runs mdx_prescan with 0 pass splits");
    free(lin);

    /* Dual-hull + 64-bit 4 KB page bloom OP_UPDATE_UB stop verification:
     * Records at base+0x1000 and base+0x3000, count at base+0x8000.
     * - Update at base+0x4000 (between rec hull and cnt hull): dual hulls reject -> no stop.
     * - Update at base+0x2000 (inside rec hull [0x1000, 0x3010), untouched 4 KB page): bloom rejects -> no stop.
     * - Update at base+0x3000 (hits rec1): MUST set g_mdx_stop == that OP_UPDATE_UB! */
    {
        uint8_t ops[1024]; size_t off = 0;
        #define EMIT(OP, PAY, SZ) do { op_hdr oh_ = {(OP), (uint32_t)((8 + (SZ) + 7) & ~7u)}; \
            memset(ops + off, 0, oh_.size); memcpy(ops + off, &oh_, 8); \
            if (SZ) memcpy(ops + off + 8, (PAY), (SZ)); off += oh_.size; } while (0)
        p_draw d0 = {.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .instances = 1, .ind = base + 0x1000, .mdi_cnt = base + 0x8000, .mdi_i = 0};
        p_draw d1 = {.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .instances = 1, .ind = base + 0x3000, .mdi_cnt = base + 0x8000, .mdi_i = 0};
        EMIT(OP_DRAW, &d0, sizeof d0);
        EMIT(OP_DRAW, &d1, sizeof d1);
        /* Non-overlapping update between rec hull and cnt hull */
        uint8_t ub_gap[32] = {0}; uint64_t da = base + 0x4000, dn = 16;
        memcpy(ub_gap, &da, 8); memcpy(ub_gap + 8, &dn, 8);
        EMIT(OP_UPDATE_UB, ub_gap, sizeof ub_gap);
        /* Non-overlapping update inside rec hull on untouched 4 KB page 0x2000 */
        uint8_t ub_mid[32] = {0}; da = base + 0x2000; dn = 16;
        memcpy(ub_mid, &da, 8); memcpy(ub_mid + 8, &dn, 8);
        EMIT(OP_UPDATE_UB, ub_mid, sizeof ub_mid);
        /* Overlapping update at rec1 (base + 0x3000) -> MUST stop here */
        const uint8_t *want_stop = ops + off;
        uint8_t ub_hit[32] = {0}; da = base + 0x3000; dn = 16;
        memcpy(ub_hit, &da, 8); memcpy(ub_hit + 8, &dn, 8);
        EMIT(OP_UPDATE_UB, ub_hit, sizeof ub_hit);
        EMIT(OP_END, NULL, 0);
        #undef EMIT

        mtl_sub_begin();
        g_mdx_epoch++; g_mdx_stop = NULL;
        g_exec_next = ops; g_ret_n = 0; g_nrest = 0;
        mdx_run(NULL, NULL);
        g_exec_next = NULL;
        CHECK(g_mdx_stop == want_stop, "mdx_run dual-hull + page bloom skips non-overlapping UBs and stops on exact rec hit");
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "mdx_run UB stop test committed");
    }

    for (int k = 0; k < 2; k++) serial_del(pg[k].serial);
    mtl_tex_release(&rt);
    h_nvnMemoryPoolFinalize(&physical);
    mtl_drain();
    munmap(pool, pbytes);
}

/* =========================================================================
 * 3. treg_sampled_pkg_notes SoA fast-skip coherence & microbenchmark
 * ========================================================================= */
static void test_treg_sampled_pkg_soa(void) {
    enum { P = 64, PER = 4, N = P * PER, TW = 64, POOL = 256 << 10, TOFF = 32 << 10 };
    size_t pg = (size_t)getpagesize();
    static uint8_t *pmem[P], *dmem;
    static pool_t pools[P], dpool;
    static NVNtexture texs[N];

    dmem = mmap(NULL, POOL, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (dmem == MAP_FAILED) abort();
    pool_builder_t dpb = {.mem = dmem, .size = POOL, .flags = NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&dpool, (const NVNmemoryPoolBuilder *)&dpb), "soa data pool init");

    static uint8_t px[TW * TW * 4];
    for (int p = 0; p < P; p++) {
        pmem[p] = mmap(NULL, POOL, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        if (pmem[p] == MAP_FAILED) abort();
        pool_builder_t pb = {.mem = pmem[p], .size = POOL, .flags = NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
        CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&pools[p], (const NVNmemoryPoolBuilder *)&pb), "soa tex pool init");
        for (int j = 0; j < PER; j++) {
            int idx = p * PER + j;
            NVNtextureBuilder tb; h_nvnTextureBuilderSetDefaults(&tb);
            h_nvnTextureBuilderSetTarget(&tb, NVN_TEXTURE_TARGET_2D);
            h_nvnTextureBuilderSetWidth(&tb, TW); h_nvnTextureBuilderSetHeight(&tb, TW); h_nvnTextureBuilderSetDepth(&tb, 1);
            h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
            h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pools[p], (ptrdiff_t)j * TOFF);
            CHECK(h_nvnTextureInitialize(&texs[idx], &tb), "soa tex init");
            memset(px, (uint8_t)(idx & 0xff), sizeof px);
            NVNcopyRegion cr = {0, 0, 0, TW, TW, 1};
            h_nvnTextureWriteTexels(&texs[idx], NULL, &cr, px);
        }
    }

    const int BASE_ID = 1000;
    for (int i = 0; i < N; i++) mtl_reg_tex(BASE_ID + i, (const tex_t *)&texs[i], NULL);
    mtl_sub_begin();
    rmu_lock();
    for (int i = 0; i < N; i++) { void *tv = NULL; tex_fast_rid(BASE_ID + i, &tv); treg_sampled_pkg_add(BASE_ID + i); }
    os_unfair_lock_unlock(&g_rmu);
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "soa uploads committed");
    CHECK(g_sampled_pkg_n >= N && g_sampled_pkg_fast != NULL, "soa fast array allocated alongside g_sampled_pkg_ids");

    g_notes_seq = 1; g_tex_seq = 1;
    /* Settle once so every entry populates g_sampled_pkg_fast */
    for (int r = 0; r < 2; r++) {
        void *p = dmem + (size_t)r * pg + 64;
        void *al = (void *)((uintptr_t)p & ~(pg - 1));
        nvn_dirty_protect(al, pg); dm_guest_write_prepare(p, 16); memset(p, 0x33, 16);
        treg_sampled_pkg_notes();
    }

    /* Steady-state fast-skip check + benchmark */
    uint64_t sc0 = g_stat_pkg_note_scans, kp0 = g_stat_pkg_note_kept, nt0 = g_stat_pkg_note_noted;
    const int ROUNDS = 200;
    uint64_t t_ns = 0;
    for (int r = 0; r < ROUNDS; r++) {
        void *p = dmem + (size_t)(r % 16) * pg + 64;
        void *al = (void *)((uintptr_t)p & ~(pg - 1));
        nvn_dirty_protect(al, pg); dm_guest_write_prepare(p, 16); memset(p, 0x44, 16);
        uint64_t t0 = bp_now();
        treg_sampled_pkg_notes();
        t_ns += bp_now() - t0;
    }
    CHECK(g_stat_pkg_note_scans == sc0 && g_stat_pkg_note_noted == nt0 && g_stat_pkg_note_kept - kp0 == (uint64_t)ROUNDS * N,
          "soa steady state: 0 page scans, 0 notes, all IDs fast-skipped");
    printf("w51 treg_sampled_pkg_notes SoA (%d IDs, %d rounds): %.1f ns/look (%.2f ns/ID)\n",
           N, ROUNDS, (double)t_ns / ROUNDS, (double)t_ns / ((double)ROUNDS * N));

    /* Write into one texture's own pages -> must fall out of fast-skip and note exactly 1 ID */
    {
        uint8_t *vp = ((tex_t *)&texs[10])->mem + 4096;
        void *al = (void *)((uintptr_t)vp & ~(pg - 1));
        nvn_dirty_protect(al, pg); dm_guest_write_prepare(vp, 16); memset(vp, 0x77, 16);
        uint64_t n0 = g_stat_pkg_note_noted;
        treg_sampled_pkg_notes();
        CHECK(g_stat_pkg_note_noted == n0 + 1, "soa catches real write into texture pages");
    }

    /* Mutation coherence: unregister + treg_gone + treg_drop_views must bump g_treg_pkg_mut_gen and drop entries */
    {
        size_t before_n = g_sampled_pkg_n;
        uint64_t gen0 = g_treg_pkg_mut_gen;
        mtl_reg_tex(BASE_ID + 0, NULL, NULL);
        mtl_reg_tex_gone(BASE_ID + 1);
        rmu_lock(); treg_drop_views(&g_treg[BASE_ID + 2]); os_unfair_lock_unlock(&g_rmu);
        CHECK(g_treg_pkg_mut_gen > gen0, "mutations bump g_treg_pkg_mut_gen");
        void *p = dmem + 64; void *al = (void *)((uintptr_t)p & ~(pg - 1));
        nvn_dirty_protect(al, pg); dm_guest_write_prepare(p, 16); memset(p, 0x88, 16);
        treg_sampled_pkg_notes();
        CHECK(g_sampled_pkg_n == before_n - 3, "soa drops unregistered/gone/view-dropped IDs cleanly");
        CHECK(!g_treg[BASE_ID + 0].sampled_pkg && !g_treg[BASE_ID + 1].sampled_pkg && !g_treg[BASE_ID + 2].sampled_pkg,
              "dropped IDs have sampled_pkg cleared");
    }

    for (int i = 0; i < N; i++) h_nvnTextureFinalize(&texs[i]);
    for (int p = 0; p < P; p++) { h_nvnMemoryPoolFinalize((NVNmemoryPool *)&pools[p]); munmap(pmem[p], POOL); }
    h_nvnMemoryPoolFinalize((NVNmemoryPool *)&dpool); munmap(dmem, POOL);
    mtl_drain();
}

int main(void) {
    @autoreleasepool {
        alarm(300);
        setenv("DM_PSO_ARCHIVE", "off", 1);
        setenv("DM_PSO_PREBUILD", "0", 1);
        setenv("DM_PSO_MANIFEST", "off", 1);
        setenv("DM_PSO_USER", "/dev/null", 1);
        setenv("DM_PSO_RECORD", "/dev/null", 1);
        mtl_init();
        test_hmap_crc32_neon_and_bench();
        test_nq_has_ind_draw_and_mdx_diet();
        test_treg_sampled_pkg_soa();
        printf("w51_nvn_cpu_diet: %d checks, %d failed\n", g_checks, g_failed);
        return g_failed != 0;
    }
}
"""


class TestW51NvnCpuDietStatic(unittest.TestCase):
    def test_pure_lf_line_endings(self):
        for p in (NVN_HMAP_H, HLE_NVN_C, NVN_QUEUE_INC, NVN_MTL_M, THIS_TEST):
            raw = p.read_bytes()
            self.assertEqual(raw.count(b"\r"), 0, f"CR found in {p}")

    def test_no_new_env_switches(self):
        r = subprocess.run(
            [sys.executable, str(REPO_ROOT / "dm" / "tools" / "env_switches.py"), "--check"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_upstream_fixes_preserved(self):
        mtl = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertIn("mtl_view_pf_compat(", mtl)

    def test_nvn_hmap_contracts(self):
        src = NVN_HMAP_H.read_text(encoding="utf-8", errors="replace")
        self.assertIn("#include <arm_neon.h>", src)
        self.assertIn("#include <arm_acle.h>", src)
        self.assertIn("defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)", src)
        self.assertIn("__crc32cd(0xffffffffu, w)", src)
        self.assertIn("static inline int nvn_hm_eq(const void *a, const void *b, uint32_t len)", src)
        self.assertIn("veorq_u8(", src)
        self.assertIn("vorrq_u8(", src)
        self.assertIn("vmaxvq_u32(", src)
        self.assertNotIn("!memcmp(", src)
        # klen == 8 fast path in get, put, and del
        self.assertGreaterEqual(src.count("if (m->klen == 8)"), 3)

    def test_mdx_prescan_and_run_contracts(self):
        qsrc = NVN_QUEUE_INC.read_text(encoding="utf-8", errors="replace")
        self.assertIn("uint8_t has_ind_draw;", qsrc)
        self.assertIn("nq_op_has_ind_draw(", qsrc)
        self.assertIn("OPC_DRAW_IND", qsrc)
        self.assertIn("OPC_DRAW_IDX_IND", qsrc)
        self.assertIn("mtl_exec_set_mdx_hint(rem_ind);", qsrc)
        self.assertIn("mtl_exec_set_mdx_hint(1);", qsrc)

        mtl = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertIn("static int g_exec_may_have_mdx = 1;", mtl)
        self.assertIn("void mtl_exec_set_mdx_hint(int may_have_mdx)", mtl)
        self.assertIn("if (!g_exec_may_have_mdx) return;", mtl)
        self.assertIn("if (!g_ret_n) g_exec_may_have_mdx = 1;", mtl)
        self.assertIn("uint64_t lo_rec = ~0ull, hi_rec = 0, lo_cnt = ~0ull, hi_cnt = 0, page_bloom = 0;", mtl)
        self.assertIn("static inline uint64_t mdx_pg_bit(uint64_t pg)", mtl)
        self.assertIn("if (nj > nq) memset(j + nq, 0, (size_t)(nj - nq) * sizeof(mjob));", mtl)
        self.assertIn("last_ind_pg", mtl)
        self.assertIn("last_cnt_a", mtl)
        self.assertIn("last_ib_a", mtl)

    def test_treg_sampled_pkg_soa_contracts(self):
        mtl = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertIn("typedef struct { const void *wp; uint64_t w; uint64_t dirty; } sampled_pkg_fast_t;", mtl)
        self.assertIn("static sampled_pkg_fast_t *g_sampled_pkg_fast;", mtl)
        self.assertIn("static uint64_t g_treg_pkg_mut_gen = 1;", mtl)
        self.assertIn("const int use_fast = seq && fast_seq && fast_mut_gen == g_treg_pkg_mut_gen;", mtl)
        self.assertGreaterEqual(mtl.count("g_treg_pkg_mut_gen++"), 7)


@unittest.skipUnless(sys.platform == "darwin", "Live arm64 + Metal 4 verification requires macOS Apple Silicon")
class TestW51NvnCpuDietDarwin(unittest.TestCase):
    def _build_and_run_mtl_test(self, td_path: Path, name: str, src_path: Path, game_h_dir: Path, msl_h_dir: Path, zstd_obj: Path, gfx_srcs: list):
        exe = td_path / name
        cmd = [
            "clang",
            "-O2",
            "-g",
            "-Wall",
            "-Wno-unused-function",
            "-fobjc-arc",
            "-DDM_ZSTD=1",
            f"-I{GFX_TESTS_DIR}",
            f"-I{ZSTD_DIR}",
            f"-I{NVN_DIR / 'include'}",
            f"-I{game_h_dir}",
            f"-I{msl_h_dir}",
            "-o",
            str(exe),
            str(src_path),
            str(HOST_DIR / "crash.c"),
            str(HOST_DIR / "hle_bigstack.c"),
            str(GFX_TESTS_DIR / "t_host_stubs.c"),
            str(zstd_obj),
            *gfx_srcs,
            "-framework", "Metal",
            "-framework", "MetalFX",
            "-framework", "Foundation",
            "-framework", "IOKit",
            "-framework", "QuartzCore",
            "-framework", "ImageIO",
            "-framework", "CoreGraphics",
            "-framework", "UniformTypeIdentifiers",
        ]
        comp = subprocess.run(cmd, capture_output=True, text=True)
        self.assertEqual(comp.returncode, 0, f"{name} compile failed:\n{comp.stderr}")
        w51_warns = [
            ln for ln in comp.stderr.splitlines()
            if "warning:" in ln and any(k in ln for k in ("nvn_hmap.h", "nvn_queue.inc", "t_w51_harness.m", "mdx_", "treg_sampled_pkg_"))
        ]
        self.assertEqual(w51_warns, [], f"{name} produced W51-2 warnings:\n" + "\n".join(w51_warns))
        run_env = dict(os.environ)
        run_env.pop("MTL_DEBUG_LAYER", None)
        res = subprocess.run([str(exe)], capture_output=True, text=True, env=run_env)
        if res.stdout:
            sys.stdout.write(f"\n[{name}]\n" + res.stdout)
            sys.stdout.flush()
        self.assertEqual(res.returncode, 0, f"{name} failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
        return res.stdout

    def test_existing_and_w51_darwin_suites(self):
        game = os.environ.get("GAME") or os.environ.get("DM_GAME") or "0400486024DEC000"
        env = dict(os.environ, GAME=game)
        subprocess.run(["make", "-s", "-C", str(HOST_DIR), "game_profile", "host_msl", f"GAME={game}"], check=True, env=env)
        subprocess.run(["make", "-s", "-C", str(GFX_TESTS_DIR), "zstddeclib.o", f"GAME={game}"], check=True, env=env)

        game_h_dir = HOST_DIR / "gen" / game
        msl_h_dir = HOST_DIR / "gen" / "msl-macosx"
        zstd_obj = GFX_TESTS_DIR / "zstddeclib.o"

        gfx_srcs = []
        for pat in ("*.c", "*.m", "*.S"):
            for p in sorted(NVN_DIR.glob(pat)):
                if p.name in ("hle_nvn.c", "nvn_mtl.m"):
                    continue
                gfx_srcs.append(str(p))
            for p in sorted(TEX_DIR.glob(pat)):
                gfx_srcs.append(str(p))

        with tempfile.TemporaryDirectory(prefix="w51_nvn_diet_") as td:
            td_path = Path(td)

            # 1) t_hmap (pure C)
            hmap_exe = td_path / "t_hmap"
            comp = subprocess.run(
                ["clang", "-O2", "-Wall", "-Wextra", "-Werror", "-o", str(hmap_exe), str(GFX_TESTS_DIR / "t_hmap.c")],
                capture_output=True,
                text=True,
            )
            self.assertEqual(comp.returncode, 0, f"t_hmap compile failed:\n{comp.stderr}")
            res = subprocess.run([str(hmap_exe)], capture_output=True, text=True)
            sys.stdout.write("\n[t_hmap]\n" + res.stdout)
            sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"t_hmap failed:\n{res.stdout}\n{res.stderr}")

            # 2) Existing regression tests: t_mdx_prescan, t_tex_seq, t_notes_seq
            for tname in ("t_mdx_prescan", "t_tex_seq", "t_notes_seq"):
                self._build_and_run_mtl_test(
                    td_path, tname, GFX_TESTS_DIR / f"{tname}.m", game_h_dir, msl_h_dir, zstd_obj, gfx_srcs
                )

            # 3) W51-2 focused test + microbenchmark harness
            w51_src = td_path / "t_w51_harness.m"
            w51_src.write_text(W51_HARNESS_M, encoding="utf-8", newline="\n")
            out = self._build_and_run_mtl_test(
                td_path, "t_w51_harness", w51_src, game_h_dir, msl_h_dir, zstd_obj, gfx_srcs
            )
            self.assertIn("0 failed", out)


if __name__ == "__main__":
    unittest.main()
