// The raw pool table's own generation and its buffer ring (nvn_mtl.m gmem_map_at, DM_NVN_GMEM_PGEN; adapted from S2Arm 210e92bba). A pool that meets no addressed range, made or
// taken out, does not build the table again, in this submission or the next; an addressed one does. A build takes a ring buffer whose last submission completed and that no write
// log holds (its busy count), and fills it whole: the table names the pools as they are, nothing of the buffer's earlier table. A buffer the open submission holds is never taken,
// nor one whose submission is still on the GPU. A pool made inside a range addressed before it existed builds the table again with it (no new address is given).
// `t_gmem_pgen --off` runs under DM_NVN_GMEM_PGEN=0: every pool change builds the table again at the next submission, into a new buffer each time, as before.
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(label, c) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } } while (0)
static int table_has(uint64_t guest) {   // the current table has an entry that starts at the guest address
    const uint8_t *t = g_gmem_buf.contents;
    for (unsigned k = 1, n = (unsigned)(g_gmem_buf.length / DMSH_GMEM_MAP_ENTRY); k < n; k++) { uint64_t lo; memcpy(&lo, t + (size_t)k * DMSH_GMEM_MAP_ENTRY, sizeof lo); if (lo == guest) return 1; }
    return 0;
}
static uint64_t builds(void) { uint64_t b, k; mtl_gmem_builds(&b, &k); return b; }
int main(int argc, char **argv) { @autoreleasepool {
    int off = argc == 2 && !strcmp(argv[1], "--off");
    if (off) setenv("DM_NVN_GMEM_PGEN", "0", 1); else unsetenv("DM_NVN_GMEM_PGEN");
    mtl_init();
    const uint64_t MB = 1ull << 20;
    uint8_t *mem = mmap(NULL, 64 * MB, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0); if (mem == MAP_FAILED) abort();
    uint64_t a = (uint64_t)(uintptr_t)mem;
    mtl_pool_add(mem, 4 * MB); mtl_pool_addressed(mem, 4 * MB);
    mtl_sub_begin();
    uint64_t t0 = gmem_map_gpu(), b0 = builds();
    CHECK("the first draw builds the table", t0 && table_has(a));
    CHECK("submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull));
    // a pool no address was given in, made and then taken out: on, nothing to build in either submission
    mtl_sub_begin();
    mtl_pool_add(mem + 8 * MB, 4 * MB);
    uint64_t t1 = gmem_map_gpu();
    if (off) CHECK("off: an unaddressed pool made builds the table again at the next submission", t1 != t0 && builds() == b0 + 1);
    else CHECK("an unaddressed pool made keeps the table, in the next submission too", t1 == t0 && builds() == b0);
    CHECK("submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull));
    uint64_t b1 = builds();
    mtl_sub_begin();
    mtl_pool_del(mem + 8 * MB);
    uint64_t t2 = gmem_map_gpu();
    if (off) CHECK("off: an unaddressed pool taken out builds the table again", t2 != t1 && builds() == b1 + 1);
    else CHECK("an unaddressed pool taken out keeps the table", t2 == t1 && builds() == b1);
    CHECK("submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull));
    // an addressed pool: built again, and on, into the ring buffer the earlier (completed) submissions used, which the open one does not hold
    uint64_t b2 = builds(), r2 = mtl_gmem_reused();
    mtl_sub_begin();
    uint64_t t3a = gmem_map_gpu();   // this submission holds the current table
    mtl_pool_add(mem + 16 * MB, 4 * MB); mtl_pool_addressed(mem + 16 * MB, 4 * MB);
    uint64_t w = t3a; gmem_slot_note(&w, NULL); gmem_commit_patch();   // the commit builds it with the new pool
    uint64_t t3 = g_gmem_buf.gpuAddress;
    CHECK("an addressed pool builds the table again, and the table holds it", t3 != t3a && w == t3 && builds() == b2 + 1 && table_has(a + 16 * MB) && table_has(a));
    if (off) CHECK("off: a new buffer", mtl_gmem_reused() == r2);
    else CHECK("not into the buffer the open submission holds: a new ring buffer", mtl_gmem_reused() == r2);
    CHECK("submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull));
    // the next build, both earlier submissions complete: on, the older ring buffer again, filled whole (the pool taken out since is not in it)
    mtl_sub_begin();
    mtl_pool_del(mem + 16 * MB);
    uint64_t t4 = gmem_map_gpu();
    CHECK("an addressed pool taken out builds the table again without it", t4 != t3 && !table_has(a + 16 * MB) && table_has(a));
    if (off) CHECK("off: a new buffer", mtl_gmem_reused() == r2);
    else CHECK("the completed submissions' ring buffer taken again", t4 == t3a && mtl_gmem_reused() == r2 + 1);
    CHECK("submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull));
    if (!off) {   // a write log still to be read holds its buffer: the next build takes another
        int held = -1; for (int s_ = 0; s_ < GMEM_RING; s_++) if (g_gmem_ring[s_].buf && s_ != g_gmem_slot) held = s_;
        CHECK("a second ring buffer exists", held >= 0);
        gmem_ring_busy(held, 1);
        mtl_sub_begin();
        mtl_pool_add(mem + 24 * MB, 4 * MB); mtl_pool_addressed(mem + 24 * MB, 4 * MB);
        uint64_t r5 = mtl_gmem_reused(), t5 = gmem_map_gpu();
        CHECK("a busy ring buffer is not taken", held >= 0 && t5 != g_gmem_ring[held].buf.gpuAddress && t5 != t4 && mtl_gmem_reused() == r5 && table_has(a + 24 * MB));
        CHECK("submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull));
        gmem_ring_busy(held, -1);
        mtl_sub_begin();
        mtl_pool_add(mem + 32 * MB, 4 * MB); mtl_pool_addressed(mem + 32 * MB, 4 * MB);
        uint64_t t6 = gmem_map_gpu();
        CHECK("once read, it is taken again", t6 != t5 && mtl_gmem_reused() == r5 + 1 && table_has(a + 32 * MB) && table_has(a + 24 * MB));
        CHECK("submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull));
        // ring buffers whose last submission has not completed (their fences past g_done, as for ones still on the GPU) are not taken either
        uint64_t fence_was[GMEM_RING]; int fly = 0;
        for (int s_ = 0; s_ < GMEM_RING; s_++) { fence_was[s_] = g_gmem_ring[s_].fence; if (g_gmem_ring[s_].buf && s_ != g_gmem_slot) { g_gmem_ring[s_].fence = atomic_load(&g_done) + 1000; fly++; } }
        mtl_sub_begin();
        mtl_pool_add(mem + 36 * MB, 2 * MB); mtl_pool_addressed(mem + 36 * MB, 2 * MB);
        uint64_t r7 = mtl_gmem_reused(), t7 = gmem_map_gpu();
        CHECK("ring buffers still in flight are not taken", fly > 0 && t7 != t6 && mtl_gmem_reused() == r7 && table_has(a + 36 * MB));
        CHECK("submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull));
        for (int s_ = 0; s_ < GMEM_RING; s_++) if (g_gmem_ring[s_].fence > atomic_load(&g_done) + 100) g_gmem_ring[s_].fence = fence_was[s_];
    }
    // a pool made inside a range addressed before it existed (a streaming game's run mapped again into its addressed virtual pool): no new address, the table is built again with it
    mtl_pool_addressed(mem + 40 * MB, 16 * MB);
    mtl_sub_begin();
    uint64_t t8 = gmem_map_gpu(), b8 = builds();
    CHECK("submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull));
    mtl_sub_begin();
    mtl_pool_add(mem + 44 * MB, 4 * MB);
    uint64_t t9 = gmem_map_gpu();
    CHECK("a pool made in an addressed range builds the table again, and the table holds it", t9 != t8 && builds() == b8 + 1 && table_has(a + 44 * MB));
    CHECK("submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull));
    CHECK("GPU has no submission error", !mtl_last_commit_error());
    printf("t_gmem_pgen%s: %d checks, %d failed\n", off ? " --off" : "", checks, failed); return failed != 0;
} }
