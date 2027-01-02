// Sudoless Apple Silicon Energy Model telemetry via libIOReport.dylib (vladkens/macmon technique).
// Uses a 1 Hz QOS_CLASS_UTILITY dispatch timer on macOS; compiles as a clean no-op on iOS/non-macOS.
#include "dm_ioreport.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif

#if defined(__APPLE__) && !TARGET_OS_IPHONE
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <time.h>

typedef CFDictionaryRef (*ior_copy_group_fn)(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t);
typedef void *(*ior_create_sub_fn)(void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef);
typedef CFDictionaryRef (*ior_create_samples_fn)(void *, CFMutableDictionaryRef, CFTypeRef);
typedef CFDictionaryRef (*ior_create_delta_fn)(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
typedef void (*ior_iterate_fn)(CFDictionaryRef, int (^)(CFDictionaryRef));
typedef CFStringRef (*ior_str_fn)(CFDictionaryRef);
typedef int64_t (*ior_simple_fn)(CFDictionaryRef, int);

typedef void *(*hid_create_fn)(CFAllocatorRef);
typedef int   (*hid_set_match_fn)(void *, CFDictionaryRef);
typedef CFArrayRef (*hid_copy_svcs_fn)(void *);
typedef CFTypeRef (*hid_svc_prop_fn)(void *, CFStringRef);
typedef void *(*hid_svc_event_fn)(void *, int64_t, int32_t, int64_t);
typedef double (*hid_ev_float_fn)(void *, int32_t);

enum { DM_IOR_MAX_TEMP_SVCS = 32 };

typedef struct {
    void                 *dl;
    ior_copy_group_fn     copy_group;
    ior_create_sub_fn     create_sub;
    ior_create_samples_fn create_samples;
    ior_create_delta_fn   create_delta;
    ior_iterate_fn        iterate;
    ior_str_fn            get_name;
    ior_str_fn            get_unit;
    ior_simple_fn         get_simple;
    void                 *sub;
    CFMutableDictionaryRef sub_ch;
    CFDictionaryRef       prev_sample;
    uint64_t              prev_ns;
    uint64_t              start_ns;
    void                 *iokit_dl;
    void                 *hid_client;
    hid_svc_event_fn      hid_svc_event;
    hid_ev_float_fn       hid_ev_float;
    void                 *temp_svcs[DM_IOR_MAX_TEMP_SVCS];
    int                   temp_svc_count;
    FILE                 *tsv_fp;
    dispatch_queue_t      queue;
    dispatch_source_t     timer;
    int                   active;
    int                   stopping;
} dm_ior_ctx_t;

static dm_ior_ctx_t g_ior;
static pthread_mutex_t g_ior_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint32_t g_ior_seq = 0;
static _Atomic int32_t  g_ior_avail = 0;
static _Atomic uint32_t g_ior_cpu_mw = 0;
static _Atomic uint32_t g_ior_gpu_mw = 0;
static _Atomic uint32_t g_ior_ane_mw = 0;
static _Atomic uint32_t g_ior_dram_mw = 0;
static _Atomic uint32_t g_ior_pkg_mw = 0;
static _Atomic uint64_t g_ior_updated_ns = 0;
static _Atomic uint32_t g_ior_soc_temp_bits = 0;
static _Atomic uint32_t g_ior_max_temp_bits = 0;

static inline uint32_t ior_f32_to_bits(float v) {
    uint32_t u = 0;
    memcpy(&u, &v, sizeof u);
    return u;
}

static inline float ior_bits_to_f32(uint32_t u) {
    float v = 0.0f;
    memcpy(&v, &u, sizeof v);
    return v;
}

static void ior_publish_snapshot(int32_t avail, uint32_t cpu_mw, uint32_t gpu_mw,
                                 uint32_t ane_mw, uint32_t dram_mw, uint32_t pkg_mw,
                                 uint64_t updated_ns, float soc_temp_c, float max_temp_c) {
    atomic_fetch_add_explicit(&g_ior_seq, 1u, memory_order_acq_rel);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&g_ior_avail, avail, memory_order_relaxed);
    atomic_store_explicit(&g_ior_cpu_mw, cpu_mw, memory_order_relaxed);
    atomic_store_explicit(&g_ior_gpu_mw, gpu_mw, memory_order_relaxed);
    atomic_store_explicit(&g_ior_ane_mw, ane_mw, memory_order_relaxed);
    atomic_store_explicit(&g_ior_dram_mw, dram_mw, memory_order_relaxed);
    atomic_store_explicit(&g_ior_pkg_mw, pkg_mw, memory_order_relaxed);
    atomic_store_explicit(&g_ior_updated_ns, updated_ns, memory_order_relaxed);
    atomic_store_explicit(&g_ior_soc_temp_bits, ior_f32_to_bits(soc_temp_c), memory_order_relaxed);
    atomic_store_explicit(&g_ior_max_temp_bits, ior_f32_to_bits(max_temp_c), memory_order_relaxed);
    atomic_fetch_add_explicit(&g_ior_seq, 1u, memory_order_release);
}

static int ior_is_soc_die_sensor(const char *prod) {
    if (!prod || !prod[0]) return 0;
    return strstr(prod, "tdie") != NULL ||
           strstr(prod, "SOC MTR Temp Sensor") != NULL ||
           strstr(prod, "pACC MTR Temp Sensor") != NULL ||
           strstr(prod, "eACC MTR Temp Sensor") != NULL ||
           strstr(prod, "GPU MTR Temp Sensor") != NULL ||
           strstr(prod, "ANE MTR Temp Sensor") != NULL;
}

static void ior_init_die_temps_locked(void) {
    void *sym_src = RTLD_DEFAULT;
    void *client = NULL;
    hid_create_fn f_create = (hid_create_fn)dlsym(sym_src, "IOHIDEventSystemClientCreate");
    if (!f_create) {
        g_ior.iokit_dl = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_LOCAL);
        if (!g_ior.iokit_dl) return;
        sym_src = g_ior.iokit_dl;
        f_create = (hid_create_fn)dlsym(sym_src, "IOHIDEventSystemClientCreate");
    }
    hid_set_match_fn f_match = (hid_set_match_fn)dlsym(sym_src, "IOHIDEventSystemClientSetMatching");
    hid_copy_svcs_fn f_svcs = (hid_copy_svcs_fn)dlsym(sym_src, "IOHIDEventSystemClientCopyServices");
    hid_svc_prop_fn f_prop = (hid_svc_prop_fn)dlsym(sym_src, "IOHIDServiceClientCopyProperty");
    hid_svc_event_fn f_ev = (hid_svc_event_fn)dlsym(sym_src, "IOHIDServiceClientCopyEvent");
    hid_ev_float_fn f_flt = (hid_ev_float_fn)dlsym(sym_src, "IOHIDEventGetFloatValue");
    if (!f_create || !f_match || !f_svcs || !f_prop || !f_ev || !f_flt) goto fail;

    client = f_create(kCFAllocatorDefault);
    if (!client) goto fail;

    int page = 0xFF00, usage = 5;
    CFNumberRef n_page = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &page);
    CFNumberRef n_usage = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &usage);
    if (n_page && n_usage) {
        const void *keys[2] = { CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage") };
        const void *vals[2] = { n_page, n_usage };
        CFDictionaryRef match = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 2,
                                                   &kCFTypeDictionaryKeyCallBacks,
                                                   &kCFTypeDictionaryValueCallBacks);
        if (match) {
            f_match(client, match);
            CFRelease(match);
        }
    } else {
        if (n_page) CFRelease(n_page);
        if (n_usage) CFRelease(n_usage);
        goto fail;
    }
    CFRelease(n_page);
    CFRelease(n_usage);

    CFArrayRef svcs = f_svcs(client);
    if (!svcs) goto fail;
    CFIndex n = CFArrayGetCount(svcs);
    int kept = 0;
    for (CFIndex i = 0; i < n && kept < DM_IOR_MAX_TEMP_SVCS; i++) {
        void *svc = (void *)CFArrayGetValueAtIndex(svcs, i);
        if (!svc) continue;
        CFTypeRef prop = f_prop(svc, CFSTR("Product"));
        if (!prop) continue;
        int ok = 0;
        if (CFGetTypeID(prop) == CFStringGetTypeID()) {
            char pbuf[128];
            if (CFStringGetCString((CFStringRef)prop, pbuf, sizeof pbuf, kCFStringEncodingUTF8)) {
                ok = ior_is_soc_die_sensor(pbuf);
            }
        }
        CFRelease(prop);
        if (ok) {
            CFRetain((CFTypeRef)svc);
            g_ior.temp_svcs[kept++] = svc;
        }
    }
    CFRelease(svcs);
    if (kept == 0) goto fail;
    g_ior.hid_client = client;
    g_ior.hid_svc_event = f_ev;
    g_ior.hid_ev_float = f_flt;
    g_ior.temp_svc_count = kept;
    return;

fail:
    if (client) CFRelease((CFTypeRef)client);
    if (g_ior.iokit_dl) {
        dlclose(g_ior.iokit_dl);
        g_ior.iokit_dl = NULL;
    }
}

static void ior_read_die_temps_locked(float *out_mean, float *out_max) {
    *out_mean = 0.0f;
    *out_max = 0.0f;
    if (!g_ior.hid_client || !g_ior.hid_svc_event || !g_ior.hid_ev_float || g_ior.temp_svc_count <= 0) {
        return;
    }
    double sum = 0.0, hi = 0.0;
    int cnt = 0;
    for (int i = 0; i < g_ior.temp_svc_count; i++) {
        void *ev = g_ior.hid_svc_event(g_ior.temp_svcs[i], 15 /* kIOHIDEventTypeTemperature */, 0, 0);
        if (!ev) continue;
        double t = g_ior.hid_ev_float(ev, 15 << 16);
        CFRelease((CFTypeRef)ev);
        if (t > 10.0 && t < 130.0) {
            sum += t;
            if (t > hi) hi = t;
            cnt++;
        }
    }
    if (cnt > 0) {
        *out_mean = (float)(sum / (double)cnt);
        *out_max = (float)hi;
    }
}

static uint64_t ior_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static double ior_energy_to_mw(int64_t raw_val, CFStringRef unit, double dt_sec) {
    if (raw_val <= 0 || dt_sec <= 0.0) return 0.0;
    double j = 0.0;
    if (!unit) return 0.0;
    char ubuf[32];
    if (!CFStringGetCString(unit, ubuf, sizeof ubuf, kCFStringEncodingUTF8)) return 0.0;
    if (!strcmp(ubuf, "nJ")) j = (double)raw_val * 1e-9;
    else if (!strcmp(ubuf, "uJ") || !strcmp(ubuf, "\xC2\xB5J")) j = (double)raw_val * 1e-6;
    else if (!strcmp(ubuf, "mJ")) j = (double)raw_val * 1e-3;
    else if (!strcmp(ubuf, "J"))  j = (double)raw_val;
    else return 0.0;
    return (j / dt_sec) * 1000.0;
}

static void ior_sample_once_locked(void) {
    if (!g_ior.active || !g_ior.sub || !g_ior.sub_ch) return;
    CFDictionaryRef cur = g_ior.create_samples(g_ior.sub, g_ior.sub_ch, NULL);
    uint64_t now_ns = ior_now_ns();
    if (!cur) return;

    if (g_ior.prev_sample && now_ns > g_ior.prev_ns) {
        double dt_sec = (double)(now_ns - g_ior.prev_ns) * 1e-9;
        if (dt_sec >= 0.05) {
            CFDictionaryRef delta = g_ior.create_delta(g_ior.prev_sample, cur, NULL);
            if (delta) {
                __block double cpu_mw = 0.0, gpu_mw = 0.0, ane_mw = 0.0, dram_mw = 0.0;
                g_ior.iterate(delta, ^int(CFDictionaryRef ch) {
                    CFStringRef name_ref = g_ior.get_name(ch);
                    CFStringRef unit_ref = g_ior.get_unit(ch);
                    if (!name_ref || !unit_ref) return 0;
                    char name[96];
                    if (!CFStringGetCString(name_ref, name, sizeof name, kCFStringEncodingUTF8)) return 0;
                    int64_t v = g_ior.get_simple(ch, 0);
                    double mw = ior_energy_to_mw(v, unit_ref, dt_sec);
                    if (mw <= 0.0) return 0;
                    if (!strcmp(name, "CPU Energy")) cpu_mw += mw;
                    else if (!strcmp(name, "GPU Energy")) gpu_mw += mw;
                    else if (strstr(name, "ANE") != NULL) ane_mw += mw;
                    else if (strstr(name, "DRAM") != NULL) dram_mw += mw;
                    return 0;
                });
                double pkg = cpu_mw + gpu_mw + ane_mw + dram_mw;
                float soc_temp_c = 0.0f, max_temp_c = 0.0f;
                ior_read_die_temps_locked(&soc_temp_c, &max_temp_c);
                uint32_t u_cpu = (uint32_t)(cpu_mw + 0.5);
                uint32_t u_gpu = (uint32_t)(gpu_mw + 0.5);
                uint32_t u_ane = (uint32_t)(ane_mw + 0.5);
                uint32_t u_dram = (uint32_t)(dram_mw + 0.5);
                uint32_t u_pkg = (uint32_t)(pkg + 0.5);
                ior_publish_snapshot(1, u_cpu, u_gpu, u_ane, u_dram, u_pkg, now_ns, soc_temp_c, max_temp_c);
                if (g_ior.tsv_fp) {
                    double t_s = now_ns >= g_ior.start_ns ? (double)(now_ns - g_ior.start_ns) * 1e-9 : 0.0;
                    fprintf(g_ior.tsv_fp, "%.3f\t%u\t%u\t%u\t%u\t%u\t%.2f\t%.2f\n",
                            t_s, u_cpu, u_gpu, u_ane, u_dram, u_pkg, soc_temp_c, max_temp_c);
                    fflush(g_ior.tsv_fp);
                }
                CFRelease(delta);
            }
        }
    }

    if (g_ior.prev_sample) CFRelease(g_ior.prev_sample);
    g_ior.prev_sample = cur;
    g_ior.prev_ns = now_ns;
}

void dm_ioreport_start(void) {
    const char *env = getenv("DM_IOREPORT");
    if (env && strcmp(env, "0") == 0) return;

    pthread_mutex_lock(&g_ior_mu);
    if (g_ior.active || g_ior.stopping) {
        pthread_mutex_unlock(&g_ior_mu);
        return;
    }
    void *dl = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY | RTLD_LOCAL);
    if (!dl) {
        pthread_mutex_unlock(&g_ior_mu);
        return;
    }
    g_ior.dl = dl;
    g_ior.copy_group = (ior_copy_group_fn)dlsym(dl, "IOReportCopyChannelsInGroup");
    g_ior.create_sub = (ior_create_sub_fn)dlsym(dl, "IOReportCreateSubscription");
    g_ior.create_samples = (ior_create_samples_fn)dlsym(dl, "IOReportCreateSamples");
    g_ior.create_delta = (ior_create_delta_fn)dlsym(dl, "IOReportCreateSamplesDelta");
    g_ior.iterate = (ior_iterate_fn)dlsym(dl, "IOReportIterate");
    g_ior.get_name = (ior_str_fn)dlsym(dl, "IOReportChannelGetChannelName");
    g_ior.get_unit = (ior_str_fn)dlsym(dl, "IOReportChannelGetUnitLabel");
    g_ior.get_simple = (ior_simple_fn)dlsym(dl, "IOReportSimpleGetIntegerValue");

    if (!g_ior.copy_group || !g_ior.create_sub || !g_ior.create_samples ||
        !g_ior.create_delta || !g_ior.iterate || !g_ior.get_name ||
        !g_ior.get_unit || !g_ior.get_simple) {
        dlclose(dl);
        memset(&g_ior, 0, sizeof g_ior);
        pthread_mutex_unlock(&g_ior_mu);
        return;
    }

    CFDictionaryRef energy = g_ior.copy_group(CFSTR("Energy Model"), NULL, 0, 0, 0);
    if (!energy) {
        dlclose(dl);
        memset(&g_ior, 0, sizeof g_ior);
        pthread_mutex_unlock(&g_ior_mu);
        return;
    }
    CFMutableDictionaryRef mdict = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, energy);
    CFRelease(energy);
    if (!mdict) {
        dlclose(dl);
        memset(&g_ior, 0, sizeof g_ior);
        pthread_mutex_unlock(&g_ior_mu);
        return;
    }
    CFMutableDictionaryRef sub_ch = NULL;
    void *sub = g_ior.create_sub(NULL, mdict, &sub_ch, 0, NULL);
    CFRelease(mdict);
    if (!sub || !sub_ch) {
        if (sub_ch) CFRelease(sub_ch);
        if (sub) CFRelease((CFTypeRef)sub);
        dlclose(dl);
        memset(&g_ior, 0, sizeof g_ior);
        pthread_mutex_unlock(&g_ior_mu);
        return;
    }

    g_ior.sub = sub;
    g_ior.sub_ch = sub_ch;
    g_ior.start_ns = ior_now_ns();
    g_ior.active = 1;
    ior_init_die_temps_locked();
    const char *tsv_path = getenv("DM_IOREPORT_TSV");
    if (tsv_path && tsv_path[0]) {
        g_ior.tsv_fp = fopen(tsv_path, "w");
        if (g_ior.tsv_fp) {
            fputs("t_s\tcpu_mw\tgpu_mw\tane_mw\tdram_mw\tpkg_mw\tsoc_temp_c\tmax_temp_c\n", g_ior.tsv_fp);
            fflush(g_ior.tsv_fp);
        }
    }
    // Take baseline sample immediately so first read after 100 ms+ produces a valid delta.
    ior_sample_once_locked();

    dispatch_queue_attr_t qa = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    g_ior.queue = dispatch_queue_create("org.nx18.ioreport", qa);
    g_ior.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_ior.queue);
    if (g_ior.timer) {
        dispatch_source_set_timer(g_ior.timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC),
                                  NSEC_PER_SEC,
                                  200ULL * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(g_ior.timer, ^{
            pthread_mutex_lock(&g_ior_mu);
            ior_sample_once_locked();
            pthread_mutex_unlock(&g_ior_mu);
        });
        dispatch_resume(g_ior.timer);
    }
    pthread_mutex_unlock(&g_ior_mu);
}

void dm_ioreport_stop(void) {
    pthread_mutex_lock(&g_ior_mu);
    if (!g_ior.active || g_ior.stopping) {
        pthread_mutex_unlock(&g_ior_mu);
        return;
    }
    g_ior.active = 0;
    g_ior.stopping = 1;
    dispatch_source_t tm = g_ior.timer;
    dispatch_queue_t q = g_ior.queue;
    g_ior.timer = NULL;
    g_ior.queue = NULL;
    pthread_mutex_unlock(&g_ior_mu);

    if (tm) dispatch_source_cancel(tm);
    if (q) dispatch_sync(q, ^{});
    if (tm) dispatch_release(tm);
    if (q) dispatch_release(q);

    pthread_mutex_lock(&g_ior_mu);
    if (g_ior.tsv_fp) { fclose(g_ior.tsv_fp); g_ior.tsv_fp = NULL; }
    for (int i = 0; i < g_ior.temp_svc_count; i++) {
        if (g_ior.temp_svcs[i]) CFRelease((CFTypeRef)g_ior.temp_svcs[i]);
    }
    g_ior.temp_svc_count = 0;
    if (g_ior.hid_client) { CFRelease((CFTypeRef)g_ior.hid_client); g_ior.hid_client = NULL; }
    if (g_ior.iokit_dl) { dlclose(g_ior.iokit_dl); g_ior.iokit_dl = NULL; }
    if (g_ior.prev_sample) { CFRelease(g_ior.prev_sample); g_ior.prev_sample = NULL; }
    if (g_ior.sub_ch) { CFRelease(g_ior.sub_ch); g_ior.sub_ch = NULL; }
    if (g_ior.sub) { CFRelease((CFTypeRef)g_ior.sub); g_ior.sub = NULL; }
    if (g_ior.dl) { dlclose(g_ior.dl); g_ior.dl = NULL; }
    memset(&g_ior, 0, sizeof g_ior);
    ior_publish_snapshot(0, 0, 0, 0, 0, 0, 0, 0.0f, 0.0f);
    pthread_mutex_unlock(&g_ior_mu);
}

int dm_ioreport_read(dm_ioreport_sample_t *out) {
    if (!out) return 0;
    // Allow an opportunistic delta update if caller invokes read right after start() in short-lived tests.
    if (!atomic_load_explicit(&g_ior_avail, memory_order_acquire)) {
        pthread_mutex_lock(&g_ior_mu);
        if (g_ior.active && g_ior.prev_sample && ior_now_ns() - g_ior.prev_ns >= 50000000ULL) {
            ior_sample_once_locked();
        }
        pthread_mutex_unlock(&g_ior_mu);
    }
    for (;;) {
        uint32_t seq1 = atomic_load_explicit(&g_ior_seq, memory_order_acquire);
        if (seq1 & 1u) { sched_yield(); continue; }
        dm_ioreport_sample_t snap;
        snap.available = atomic_load_explicit(&g_ior_avail, memory_order_relaxed);
        snap.cpu_mw = atomic_load_explicit(&g_ior_cpu_mw, memory_order_relaxed);
        snap.gpu_mw = atomic_load_explicit(&g_ior_gpu_mw, memory_order_relaxed);
        snap.ane_mw = atomic_load_explicit(&g_ior_ane_mw, memory_order_relaxed);
        snap.dram_mw = atomic_load_explicit(&g_ior_dram_mw, memory_order_relaxed);
        snap.pkg_mw = atomic_load_explicit(&g_ior_pkg_mw, memory_order_relaxed);
        snap.updated_ns = atomic_load_explicit(&g_ior_updated_ns, memory_order_relaxed);
        snap.soc_temp_c = ior_bits_to_f32(atomic_load_explicit(&g_ior_soc_temp_bits, memory_order_relaxed));
        snap.max_temp_c = ior_bits_to_f32(atomic_load_explicit(&g_ior_max_temp_bits, memory_order_relaxed));
        atomic_thread_fence(memory_order_acquire);
        uint32_t seq2 = atomic_load_explicit(&g_ior_seq, memory_order_acquire);
        if (seq1 == seq2) {
            *out = snap;
            return out->available != 0;
        }
    }
}

#else

void dm_ioreport_start(void) {}
void dm_ioreport_stop(void) {}
int dm_ioreport_read(dm_ioreport_sample_t *out) {
    if (out) memset(out, 0, sizeof *out);
    return 0;
}

#endif
