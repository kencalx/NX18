// A sparse pool's mapped run without a buffer until its first lookup (nvn_mtl.m pool_materialize, DM_NVN_POOL_LAZY_RUN; upstream NXNative 1a54371cf's sparse runs). Expected by hand:
// - mtl_pool_replace puts a run into the table with no zero-copy buffer; mtl_addr_known finds it and still makes none;
// - mtl_gpu_addr makes it: a buffer over the run's pages, the GPU address and offset right, the bytes the CPU wrote seen through it; a second lookup gives the same buffer;
// - a run replaced before any lookup never gets a buffer, and its replacement is found; mtl_pool_del of a run with no buffer takes it out;
// - a GPU copy out of a run made at its lookup reads what the CPU wrote (the buffer is resident when the submission runs);
// - a run no buffer can be made for is in no pool, and a later lookup does not try again (its refusal stays until a map replaces the run);
// - negative control: mtl_pool_add (not a sparse run) makes its buffer at once; DM_NVN_POOL_LAZY_RUN=0 (the Makefile's second run) makes the run's at once too
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#include <sys/mman.h>
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(label, c) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } } while (0)
static int has_buf(const void *key) { int n = -1; pthread_mutex_lock(&g_mu); for (int i = 0; i < g_npool; i++) if (g_pools[i].key == key) n = g_pools[i].buf != nil; pthread_mutex_unlock(&g_mu); return n; }   // -1: not in the table

int main(void) { @autoreleasepool {
    mtl_init();
    const char *e = getenv("DM_NVN_POOL_LAZY_RUN"); int lazy = !(e && !strcmp(e, "0"));
    const uint64_t MB = 1ull << 20;
    uint8_t *mem = mmap(NULL, 16 * MB, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0); if (mem == MAP_FAILED) abort();
    for (int i = 0; i < 4096; i++) mem[2 * MB + i] = (uint8_t)(i * 7 + 3);
    uint64_t n0 = g_pool_lazy_n, m0 = g_pool_lazy_made;
    const void *add[1] = {mem + 2 * MB}; uint64_t asz[1] = {2 * MB};
    mtl_pool_replace(NULL, 0, add, asz, 1);
    CHECK("a replaced-in run: in the table", has_buf(mem + 2 * MB) >= 0);
    CHECK(lazy ? "with no buffer yet" : "DM_NVN_POOL_LAZY_RUN=0: its buffer at once", has_buf(mem + 2 * MB) == !lazy && g_pool_lazy_n == n0 + (uint64_t)lazy);
    CHECK("mtl_addr_known finds it", mtl_addr_known((uint64_t)(uintptr_t)(mem + 2 * MB + 100), 64));
    CHECK("and makes no buffer", has_buf(mem + 2 * MB) == !lazy);
    void *b = NULL; uint64_t off = 0, gpu = 0;
    CHECK("mtl_gpu_addr resolves the run", mtl_gpu_addr((uint64_t)(uintptr_t)(mem + 2 * MB + 100), 64, &b, &off, &gpu));
    id<MTLBuffer> buf = (__bridge id<MTLBuffer>)b;
    CHECK("its buffer now, made at the lookup", has_buf(mem + 2 * MB) == 1 && buf && g_pool_lazy_made == m0 + (uint64_t)lazy);
    CHECK("the offset and GPU address are the run's", (uint8_t *)buf.contents + off == mem + 2 * MB + 100 && gpu == buf.gpuAddress + off && buf.length >= 2 * MB);
    CHECK("the CPU's bytes through it", ((uint8_t *)buf.contents)[off] == (uint8_t)(100 * 7 + 3));
    { void *b2 = NULL; uint64_t o2 = 0, g2 = 0; CHECK("a second lookup: the same buffer", mtl_gpu_addr((uint64_t)(uintptr_t)(mem + 2 * MB + 4000), 16, &b2, &o2, &g2) && b2 == b && o2 == off + 3900); }
    // The GPU reads the run through it: a copy into a shared buffer
    { id<MTLBuffer> out = [g_dev newBufferWithLength:4096 options:MTLResourceStorageModeShared]; res_add(out); res_commit();
      mtl_sub_begin(); enc_b_copy_buffer(blit_buf(0, 0, 1, 2), buf, off - 100, out, 0, 4096);
      CHECK("the copy's submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error());
      int same = 1; for (int i = 0; i < 4096; i++) same &= ((uint8_t *)out.contents)[i] == (uint8_t)(i * 7 + 3);
      CHECK("the GPU read what the CPU wrote, through the buffer made at the lookup", same); }
    // Replaced before any lookup: never a buffer; the replacement found; mtl_pool_del of a run with none
    uint64_t m1 = g_pool_lazy_made;
    const void *del[1] = {mem + 2 * MB}; const void *add2[1] = {mem + 6 * MB}; uint64_t asz2[1] = {MB};
    mtl_pool_replace(del, 1, add2, asz2, 1);
    const void *del2[1] = {mem + 6 * MB}; const void *add3[2] = {mem + 6 * MB, mem + 8 * MB}; uint64_t asz3[2] = {MB, MB};
    mtl_pool_replace(del2, 1, add3, asz3, 2);
    CHECK("the old run is out", has_buf(mem + 2 * MB) == -1);
    CHECK(lazy ? "runs replaced before any lookup never got a buffer" : "=0: each run its buffer at once", g_pool_lazy_made == m1 && has_buf(mem + 6 * MB) == !lazy && has_buf(mem + 8 * MB) == !lazy);
    { void *b3 = NULL; uint64_t o3 = 0; CHECK("the replacement is found", mtl_addr((uint64_t)(uintptr_t)(mem + 8 * MB + 8), 8, &b3, &o3) && b3 && (uint8_t *)((__bridge id<MTLBuffer>)b3).contents + o3 == mem + 8 * MB + 8); }
    mtl_pool_del(mem + 6 * MB);
    CHECK("mtl_pool_del takes out a run with no buffer", has_buf(mem + 6 * MB) == -1);
    { void *b4 = NULL; uint64_t o4 = 0; CHECK("and its addresses are in no pool", !mtl_addr((uint64_t)(uintptr_t)(mem + 6 * MB + 8), 8, &b4, &o4)); }
    mtl_pool_del(mem + 8 * MB);
    // A run no buffer can be made for (g_pool_refuse 2: the zero-copy buffer and the remapped view both refused): in no pool, and its refusal stays, so a later lookup does not try
    // again under g_mu (pool_buf_made's retries); =0 never registers it, as before
    { uint64_t r0 = g_pool_lazy_refused; g_pool_refuse = 2;
      const void *add4[1] = {mem + 10 * MB}; uint64_t asz4[1] = {MB};
      mtl_pool_replace(NULL, 0, add4, asz4, 1);
      void *b5 = NULL; uint64_t o5 = 0, g5 = 0;
      CHECK("a run whose buffer is refused is in no pool", !mtl_gpu_addr((uint64_t)(uintptr_t)(mem + 10 * MB + 8), 8, &b5, &o5, &g5));
      CHECK(lazy ? "its refusal counted once" : "=0: not registered at all", lazy ? g_pool_lazy_refused == r0 + 1 && has_buf(mem + 10 * MB) == 0 : has_buf(mem + 10 * MB) == -1);
      g_pool_refuse = 0;
      CHECK("a later lookup: still in no pool", !mtl_addr((uint64_t)(uintptr_t)(mem + 10 * MB + 8), 8, &b5, &o5));
      CHECK("and no second try at its buffer", g_pool_lazy_refused == r0 + (uint64_t)lazy && has_buf(mem + 10 * MB) == (lazy ? 0 : -1));
      const void *del4[1] = {mem + 10 * MB}; const void *add5[1] = {mem + 10 * MB}; uint64_t asz5[1] = {MB};
      mtl_pool_replace(del4, 1, add5, asz5, 1);
      CHECK("mapped again: the new run is found and gets its buffer", mtl_addr((uint64_t)(uintptr_t)(mem + 10 * MB + 8), 8, &b5, &o5) && b5 && has_buf(mem + 10 * MB) == 1);
      mtl_pool_del(mem + 10 * MB); }
    // Negative control: an ordinary pool (mtl_pool_add) has its buffer at once
    uint64_t n2 = g_pool_lazy_n;
    mtl_pool_add(mem + 12 * MB, MB);
    CHECK("an ordinary pool: its buffer at once, never lazy", has_buf(mem + 12 * MB) == 1 && g_pool_lazy_n == n2);
    mtl_pool_del(mem + 12 * MB);
    mtl_sub_begin(); CHECK("submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull)); mtl_drain();
    munmap(mem, 16 * MB);
    printf("t_pool_lazy_run (%s): %d checks, %d failed\n", lazy ? "lazy" : "DM_NVN_POOL_LAZY_RUN=0", checks, failed);
    return failed != 0;
} }
