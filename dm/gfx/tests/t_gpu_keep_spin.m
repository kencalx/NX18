// The GPU clock keeper's spin on the GPU (nvn_gpu_keep.inc gk_spin_make / gk_spin_once; t_gpu_keep.c tests its decisions): nothing is made before the first probe; the kernel is
// the host's own library (dm/gfx/msl/gpu_keep.metal) as a Metal 4 pipeline, on a Metal 4 queue of the keeper's own with its own residency set; each spin completes without a GPU
// error (the Makefile runs it under the Metal debug layer), one command buffer used again for each; and a spin is not counted in the game queue's GPU busy time, which the host's
// clock decisions read. It also prints what a spin takes here
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)
int main(void) { @autoreleasepool {
    mtl_init();
    CHECK(atomic_load(&g_gk_on) == 1 && !g_gk_started && !g_gk_ps && !g_gk_q, "on by default, with no thread, pipeline or queue before a longer hold");
    NSError *e = nil;
    int made = gk_spin_make(&e);
    CHECK(made && g_gk_ps && g_gk_q && g_gk_res && g_gk_at && g_gk_al && g_gk_cb, "the spin's pipeline, queue, residency set and command buffer are made");
    if (!made) { fprintf(stderr, "gk_spin_make: %s\n", e ? e.localizedDescription.UTF8String : "no error"); return 1; }
    CHECK((id)g_gk_q != (id)g_q4, "a queue of the keeper's own, not the game's");
    CHECK(g_gk_res.allocationCount == 2 && g_gk_out.storageMode == MTLStorageModePrivate && *(const uint32_t *)g_gk_n.contents == GK_SPIN, "its two buffers are resident in its own set, the count GK_SPIN");
    mtl_drain(); t4_drain(); usleep(50000);   // the host's start-up work is off the game's queue
    uint64_t busy0 = mtl_gpu_busy_ns(), best = UINT64_MAX; int ran = 0, clean = 0;
    for (int i = 0; i < 8; i++) {
        uint64_t ns = 0; NSError *ge = nil; int ok = gk_spin_once(&ns, &ge);
        ran += ok; clean += ok && !ge && ns > 0;
        if (ge) fprintf(stderr, "spin %d: %s\n", i, ge.localizedDescription.UTF8String);
        if (ok && ns < best) best = ns;
    }
    CHECK(ran == 8, "8 spins encoded, each on the command buffer of the one before");
    CHECK(clean == 8, "each completed without a GPU error");
    CHECK(mtl_gpu_busy_ns() == busy0, "the spins are not counted in the game queue's GPU busy time");
    printf("info: a spin of %d steps takes %.2f ms here, commit to completion (best of 8)\n", GK_SPIN, best / 1e6);
    printf("t_gpu_keep_spin: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
