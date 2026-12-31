// Unit tests for High-ROI perf modules: FEAT_CSSC dispatch/parity, 3-tier AMP topology, and sudoless IOReport.
#include "../dm_amp_topo.h"
#include "../dm_cssc.h"
#include "../dm_ioreport.h"

#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static void *bg_worker(void *arg) {
    int *ok = (int *)arg;
    dm_thread_contain_background_io();
    *ok = 1;
    return NULL;
}

static void test_cssc_parity(void) {
    static const uint16_t lens[7] = { 0, 17, 1150, 513, 1400, 99, 64 };
    uint16_t max_fb = 0, xor_fb = 0, max_rt = 0, xor_rt = 0;
    dm_cssc_max_xor_u16_fb(lens, 7, &max_fb, &xor_fb);
    dm_cssc_max_xor_u16(lens, 7, &max_rt, &xor_rt);
    assert(max_fb == 1400 && max_rt == max_fb && xor_rt == xor_fb);

    static const int32_t vals[6] = { -1000, -5, 0, 42, 100, 9999 };
    int32_t out_fb[6] = {0}, out_rt[6] = {0};
    dm_cssc_clamp_i32_batch_fb(vals, out_fb, 6, -10, 100);
    dm_cssc_clamp_i32_batch(vals, out_rt, 6, -10, 100);
    assert(memcmp(out_fb, out_rt, sizeof out_fb) == 0);
    assert(out_rt[0] == -10 && out_rt[5] == 100);

    static const uint64_t words[4] = { 0, 0x0000000000100080ULL, 0xFF00000000000001ULL, 0 };
    uint32_t pop_fb = 0, pop_rt = 0;
    int32_t first_fb = -9, first_rt = -9;
    dm_cssc_ctz_popcnt_u64_fb(words, 4, &pop_fb, &first_fb);
    dm_cssc_ctz_popcnt_u64(words, 4, &pop_rt, &first_rt);
    assert(pop_fb == 11u && first_fb == 71);
    assert(pop_rt == pop_fb && first_rt == first_fb);
    printf("PASS: dm_cssc parity (FEAT_CSSC available=%d)\n", dm_cssc_available());
}

static void test_amp_topo(void) {
    const dm_amp_topo_t *t = dm_amp_topo();
    assert(t != NULL && t->nlevels >= 1);
    assert(t->total_phys_cpus >= 1);
    assert(t->sme_threads_per_cluster >= 1 && t->sme_threads_per_cluster <= 2);

    int ok = 0;
    pthread_t th;
    assert(pthread_create(&th, NULL, bg_worker, &ok) == 0);
    assert(pthread_join(th, NULL) == 0);
    assert(ok == 1);
    printf("PASS: dm_amp_topo (nlevels=%d total=%d super=%d perf=%d eff=%d sme_cap=%d)\n",
           t->nlevels, t->total_phys_cpus, t->has_super, t->has_perf, t->has_eff, t->sme_threads_per_cluster);
}

static void test_ioreport_live(void) {
    dm_ioreport_start();
    volatile uint64_t acc = 0;
    for (int i = 0; i < 2000000; i++) acc += (uint64_t)i * 3u;
    (void)acc;
    usleep(80000);
    dm_ioreport_sample_t s;
    memset(&s, 0, sizeof s);
    int avail = dm_ioreport_read(&s);
    dm_ioreport_stop();
    if (avail) {
        assert(s.available == 1);
        printf("PASS: dm_ioreport live (cpu=%umW gpu=%umW ane=%umW dram=%umW pkg=%umW)\n",
               s.cpu_mw, s.gpu_mw, s.ane_mw, s.dram_mw, s.pkg_mw);
    } else {
        printf("PASS: dm_ioreport started/stopped cleanly (no live Energy Model sample yet in 80ms)\n");
    }
}

int main(void) {
    test_cssc_parity();
    test_amp_topo();
    test_ioreport_live();
    printf("ALL t_roi_perf tests passed.\n");
    return 0;
}
