// Apple Silicon 3-tier AMP topology helper (Guide 5.0 §2: M5 S+P+E / S+P vs M1-M4 P+E)
// and E-core/disk-throttled background thread containment.
#pragma once
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#if defined(__APPLE__)
#include <sys/resource.h>
#include <sys/sysctl.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

enum {
    DM_AMP_MAX_LEVELS = 4,
};

typedef struct {
    int nlevels;
    int has_super;
    int has_perf;
    int has_eff;
    int total_phys_cpus;
    int sme_threads_per_cluster;   // Guide 5.0 §2: cap SME-heavy compute to <= 2 per cluster
    char names[DM_AMP_MAX_LEVELS][32];
    int phys_cpus[DM_AMP_MAX_LEVELS];
    int cpus_per_l2[DM_AMP_MAX_LEVELS];
} dm_amp_topo_t;

static inline dm_amp_topo_t *dm_amp_topo_storage_(void) {
    static dm_amp_topo_t g_topo;
    return &g_topo;
}

static inline void dm_amp_topo_init_once_(void) {
    dm_amp_topo_t *out = dm_amp_topo_storage_();
    memset(out, 0, sizeof *out);
    out->sme_threads_per_cluster = 2;
#if defined(__APPLE__)
    int levels = 0;
    size_t sz = sizeof levels;
    if (sysctlbyname("hw.nperflevels", &levels, &sz, NULL, 0) != 0 || levels <= 0) {
        levels = 1;
    }
    if (levels > DM_AMP_MAX_LEVELS) levels = DM_AMP_MAX_LEVELS;
    out->nlevels = levels;
    for (int i = 0; i < levels; i++) {
        char key[64];
        size_t nsz = sizeof(out->names[i]) - 1;
        snprintf(key, sizeof key, "hw.perflevel%d.name", i);
        if (sysctlbyname(key, out->names[i], &nsz, NULL, 0) == 0) {
            out->names[i][sizeof(out->names[i]) - 1] = '\0';
            if (strstr(out->names[i], "Super")) out->has_super = 1;
            else if (strstr(out->names[i], "Performance")) out->has_perf = 1;
            else if (strstr(out->names[i], "Efficiency")) out->has_eff = 1;
        }
        int pc = 0;
        sz = sizeof pc;
        snprintf(key, sizeof key, "hw.perflevel%d.physicalcpu", i);
        if (sysctlbyname(key, &pc, &sz, NULL, 0) == 0 && pc > 0) {
            out->phys_cpus[i] = pc;
            out->total_phys_cpus += pc;
        }
        int cpl2 = 0;
        sz = sizeof cpl2;
        snprintf(key, sizeof key, "hw.perflevel%d.cpusperl2", i);
        if (sysctlbyname(key, &cpl2, &sz, NULL, 0) == 0 && cpl2 > 0) {
            out->cpus_per_l2[i] = cpl2;
        }
    }
    out->sme_threads_per_cluster = (out->cpus_per_l2[0] > 0 && out->cpus_per_l2[0] < 2)
                                       ? out->cpus_per_l2[0]
                                       : 2;
#else
    out->nlevels = 1;
#endif
}

static inline const dm_amp_topo_t *dm_amp_topo(void) {
    static pthread_once_t g_once = PTHREAD_ONCE_INIT;
    pthread_once(&g_once, dm_amp_topo_init_once_);
    return dm_amp_topo_storage_();
}

// Keep non-frame-critical threads (STUN probes, IOReport sampling, background I/O) on E-cores
// with throttled disk I/O so they do not wake Super/Performance clusters unnecessarily.
static inline void dm_thread_contain_background_io(void) {
#if defined(__APPLE__)
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE);
#endif
}

#ifdef __cplusplus
}
#endif
