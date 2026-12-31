// Memory accounting: when DM_MEMSTAT=<tsv path> is set, one line is logged per second (common to Mac / iOS).
//   Totals: phys_footprint (task_info TASK_VM_INFO, which the iOS memory limit is based on), os_proc_available_memory (iOS only), Metal currentAllocatedSize
//   Breakdown: walk this process's VM regions (vm_region_recurse_64, VM_REGION_SUBMAP_INFO_64), classify by region, and for each class record
//         virtual = address space size (reserved-only counts too), resident = pages_resident, charged = dirty pages + compressed/swapped-out pages, deduplicated by VM object (≈ the part that goes into phys_footprint)
//         dedup key = (object id, offset within the object); reason for dedup: Metal wraps the guest memory pool with "no copy", so the same object is mapped in several places (share_mode TRUESHARED, ref_count>1), and summing region by region would double count;
// measured on Mac, after per-object dedup Σcharged is 2,139 MiB against phys_footprint 2,111 MiB (+1.3%)
//   Classes: guest (the whole guest address space block, including the SetHeapSize heap, alias, stacks; data read from RomFS through pread also lands here), code (embedded / loaded module images),
//         malloc (host heap), gpu (IOAccelerator / IOSurface / Metal tagged regions), stack, file (file mappings), other
//   The part where charged ≠ phys_footprint (GPU private memory accounted by IOKit is not in any VM region) is listed separately as "unattributed" = footprint − Σcharged.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <TargetConditionals.h>
#include <mach/mach.h>
#include <mach/vm_statistics.h>
#include <errno.h>
#include <limits.h>
#include <stdatomic.h>
#if TARGET_OS_IPHONE
#include <os/proc.h>
#endif
#include "dm.h"

void svc_guest_range(uint8_t **base, size_t *size);
__attribute__((weak)) int dm_gpu_owner_ledger(dm_gpu_owner_ledger_t *out) {
    if (out) memset(out, 0, sizeof *out);
    return 0;
}
enum { C_GUEST, C_CODE, C_MALLOC, C_GPU, C_STACK, C_FILE, C_OTHER, NC };
enum { C_SYS = NC, NCC };   // "system": the dyld shared cache's span and any submap (the census and the region dump; the per-second line keeps its NC classes)
static const char *k_cls[NCC] = {"guest", "code", "malloc", "gpu", "stack", "file", "other", "system"};

static int classify(vm_address_t a, const vm_region_submap_info_data_64_t *in) {
    uint8_t *gb; size_t gs; svc_guest_range(&gb, &gs);
    if (gb && a >= (vm_address_t)gb && a < (vm_address_t)gb + gs) return C_GUEST;
    for (int i = 0; i < g_nmod; i++)
        if (a >= (vm_address_t)g_mod[i].base && a < (vm_address_t)g_mod[i].base + g_mod[i].size) return C_CODE;
    switch (in->user_tag) {
        case VM_MEMORY_MALLOC: case VM_MEMORY_MALLOC_SMALL: case VM_MEMORY_MALLOC_LARGE: case VM_MEMORY_MALLOC_HUGE:
        case VM_MEMORY_MALLOC_TINY: case VM_MEMORY_MALLOC_LARGE_REUSABLE: case VM_MEMORY_MALLOC_LARGE_REUSED:
        case VM_MEMORY_MALLOC_NANO: case VM_MEMORY_MALLOC_MEDIUM: return C_MALLOC;
        case VM_MEMORY_IOACCELERATOR: case VM_MEMORY_IOSURFACE: case VM_MEMORY_IOKIT: return C_GPU;
        case VM_MEMORY_STACK: return C_STACK;
    }
    if (in->external_pager) return C_FILE;
    return C_OTHER;
}

// The dyld shared cache's span at the top level: [lowest, highest) of the VM_MEMORY_SHARED_PMAP / VM_MEMORY_UNSHARED_PMAP submaps. The census and the region dump walk the top level
// (depth 0 at every call): a depth kept from one submap's descent silently went into the next adjacent submap, whose is_submap then never showed, so about 55 GB of the shared cache
// was counted as "file" and "other" tag 0, crowding the real mappings out of the dump (upstream fd64dd0a5, issue #3240). Only mach calls: safe in the crash signal handler
static void shared_pmap_span(uint64_t *lo_out, uint64_t *hi_out) {
    uint64_t lo = UINT64_MAX, hi = 0;
    vm_address_t a = 0; vm_size_t sz;
    for (;;) {
        natural_t depth = 0;
        vm_region_submap_info_data_64_t in; mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &a, &sz, &depth, (vm_region_recurse_info_t)&in, &cnt) != KERN_SUCCESS) break;
        if (in.is_submap && (in.user_tag == VM_MEMORY_SHARED_PMAP || in.user_tag == VM_MEMORY_UNSHARED_PMAP)) {
            uint64_t s = (uint64_t)a, e = s + (uint64_t)sz;
            if (s < lo) lo = s;
            if (e > hi) hi = e;
        }
        if (!sz || sz > UINT64_MAX - (uint64_t)a) break;
        a += sz;
    }
    *lo_out = lo < hi ? lo : 0; *hi_out = lo < hi ? hi : 0;
}
// A top-level region's class: guest and code first, then a submap or a region inside the shared cache's span is "system", then classify's
static int classify_top(vm_address_t a, vm_size_t sz, const vm_region_submap_info_data_64_t *in, uint64_t sh_lo, uint64_t sh_hi) {
    int c = classify(a, in);
    if (c == C_GUEST || c == C_CODE) return c;
    uint64_t s = (uint64_t)a, e = s + (uint64_t)sz;
    if (in->is_submap || (sh_hi > sh_lo && s >= sh_lo && e <= sh_hi)) return C_SYS;
    return c;
}

// DM_MEMSTAT_DUMP=seconds: once that much time has passed, every top-level VM region of 1 MiB or more, virtual or resident, line by line to <tsv>.regions (for diagnosing the accounting
// method and the address space: a clean mapped file or a reservation counts too; it was 64 MiB virtual). 1 when written
int dm_memstat_dump_regions(const char *path) {
    FILE *f = fopen(path, "w"); if (!f) return 0;
    fprintf(f, "start\tsize MiB\tclass\tuser_tag\tshare_mode\tobj_id\tref_count\tresident MiB\tdirty MiB\tswapped MiB\tfile\n");
    uint64_t sh_lo = 0, sh_hi = 0; shared_pmap_span(&sh_lo, &sh_hi);
    vm_address_t a = 0; vm_size_t sz; vm_size_t pg = vm_page_size;
    for (;;) {
        natural_t depth = 0;
        vm_region_submap_info_data_64_t in; mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &a, &sz, &depth, (vm_region_recurse_info_t)&in, &cnt) != KERN_SUCCESS) break;
        if (sz >= (1ull << 20) || ((uint64_t)in.pages_resident * pg >> 20) >= 1)
            fprintf(f, "%#lx\t%lu\t%s\t%u\t%u\t%#x\t%u\t%llu\t%llu\t%llu\t%d\n", a, sz >> 20, k_cls[classify_top(a, sz, &in, sh_lo, sh_hi)], in.user_tag, in.share_mode,
                    in.object_id, in.ref_count, (uint64_t)in.pages_resident * pg >> 20, (uint64_t)in.pages_dirtied * pg >> 20, (uint64_t)in.pages_swapped_out * pg >> 20, in.external_pager);
        if (!sz || sz > UINT64_MAX - (uint64_t)a) break;
        a += sz;
    }
    fclose(f);
    return 1;
}

// The address-space census the crash handler writes after every crash and abort (crash.c on_crash): how much of the process's address space each class holds, the largest free gaps
// between the lowest and highest address the task may use (TASK_VM_INFO min / max_address) and the thread count. An iPhone without the extended-virtual-addressing entitlement has
// a few GB of address space (docs/reference/memory.md): a thread's stack, a realloc or a Metal heap that finds no room aborts there with the footprint far below the memory limit
// (GitHub issue #2444). The top level only: a submap and the shared cache's span (shared_pmap_span) are "system" here and never a gap. Only mach calls and fprintf: it runs in the signal handler
void dm_vm_census(FILE *f) {
    uint64_t virt[NCC] = {0}, gap[3] = {0}, gap_at = 0, prev = 0, lo = 0, hi = 0, nreg = 0, tag[256] = {0};   // tag: "other" by VM user tag
    task_vm_info_data_t vi = {0};   // zero when task_info fails: the footprint then reads 0
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) == KERN_SUCCESS && n >= TASK_VM_INFO_REV2_COUNT) { lo = vi.min_address; hi = vi.max_address; }
    prev = lo;
    uint64_t sh_lo = 0, sh_hi = 0; shared_pmap_span(&sh_lo, &sh_hi);
    vm_address_t a = 0; vm_size_t sz;
    for (;;) {
        natural_t depth = 0;
        vm_region_submap_info_data_64_t in; mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &a, &sz, &depth, (vm_region_recurse_info_t)&in, &cnt) != KERN_SUCCESS) break;
        uint64_t s = a, e = (uint64_t)a + sz;
        if (s > prev) {   // free address space between the last region and this one: keep the three largest
            uint64_t g = s - prev;
            if (g > gap[0]) { gap[2] = gap[1]; gap[1] = gap[0]; gap[0] = g; gap_at = prev; } else if (g > gap[1]) { gap[2] = gap[1]; gap[1] = g; } else if (g > gap[2]) gap[2] = g;
        }
        if (e > prev) prev = e;
        int c = classify_top(a, sz, &in, sh_lo, sh_hi); virt[c] += sz; nreg++;
        if (c == C_OTHER) tag[in.user_tag & 255] += sz;
        if (!sz || sz > UINT64_MAX - (uint64_t)a) break;
        a += sz;
    }
    if (hi > prev) { uint64_t g = hi - prev; if (g > gap[0]) { gap[2] = gap[1]; gap[1] = gap[0]; gap[0] = g; gap_at = prev; } else if (g > gap[1]) { gap[2] = gap[1]; gap[1] = g; } else if (g > gap[2]) gap[2] = g; }
    uint64_t used = 0; for (int c = 0; c < NCC; c++) used += virt[c];
    thread_act_array_t th; mach_msg_type_number_t nt = 0; int threads = -1;
    if (task_threads(mach_task_self(), &th, &nt) == KERN_SUCCESS) {
        threads = (int)nt;
        for (mach_msg_type_number_t i = 0; i < nt; i++) mach_port_deallocate(mach_task_self(), th[i]);
        vm_deallocate(mach_task_self(), (vm_address_t)th, nt * sizeof *th);
    }
    const double G = 1073741824.0;
    fprintf(f, "[dm] address space: %.2f GB in %llu regions between %#llx and %#llx (%.2f GB); largest free %.2f GB at %#llx, then %.2f and %.2f GB; threads %d\n",
            used / G, (unsigned long long)nreg, (unsigned long long)lo, (unsigned long long)hi, (hi - lo) / G, gap[0] / G, (unsigned long long)gap_at, gap[1] / G, gap[2] / G, threads);
    fprintf(f, "[dm] address space by class (GB):");
    for (int c = 0; c < NCC; c++) fprintf(f, " %s %.2f", k_cls[c], virt[c] / G);
    fprintf(f, "; footprint %.2f GB; other by VM tag:", vi.phys_footprint / G);
    for (int k = 0; k < 3; k++) {   // the three largest tags of "other" (mach/vm_statistics.h VM_MEMORY_*; 0 = untagged, which holds plain mmap reservations)
        int best = -1; for (int t = 0; t < 256; t++) if (tag[t] && (best < 0 || tag[t] > tag[best])) best = t;
        if (best < 0) break;
        fprintf(f, " %d %.2f", best, tag[best] / G); tag[best] = 0;
    }
    fputc('\n', f);
}

static void sample(FILE *f, double t, id<MTLDevice> dev) {
    task_vm_info_data_t vi; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    uint64_t fp = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) == KERN_SUCCESS ? vi.phys_footprint : 0;
    uint64_t avail = 0;
#if TARGET_OS_IPHONE
    avail = os_proc_available_memory();
#endif
    uint64_t virt[NC] = {0}, res[NC] = {0}, bill[NC] = {0};
    static uint32_t seen[1 << 16]; static uint32_t gen; gen++; if (!gen) { memset(seen, 0, sizeof seen); gen = 1; }   // Objects already counted in this sample (open addressing)
    vm_address_t a = 0; vm_size_t sz; natural_t depth = 0; vm_size_t pg = vm_page_size;
    for (;;) {
        vm_region_submap_info_data_64_t in; mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &a, &sz, &depth, (vm_region_recurse_info_t)&in, &cnt) != KERN_SUCCESS) break;
        if (in.is_submap) { depth++; continue; }
        int c = classify(a, &in);
        virt[c] += sz; res[c] += (uint64_t)in.pages_resident * pg;
        if (!in.external_pager) {                             // File pages are reclaimable and do not count toward footprint
            static uint64_t key[1 << 16];                     // Key = (object id, offset within the object): the pieces of one object split apart by mprotect cover different pages and must not be merged
            uint64_t k = (uint64_t)in.object_id << 32 ^ (in.offset >> 14);
            uint32_t h = (uint32_t)((k * 0x9E3779B97F4A7C15ull) >> 48), dup = 0, probes = 0;
            while (seen[h] == gen && probes < (1u << 16)) { if (key[h] == k) { dup = 1; break; } h = (h + 1) & 0xFFFF; probes++; }
            if (!dup) {
                if (probes < (1u << 16)) { seen[h] = gen; key[h] = k; }
                bill[c] += ((uint64_t)in.pages_dirtied + in.pages_swapped_out) * pg;
            }
        }
        if (!sz || sz > UINT64_MAX - a) break;
        a += sz; continue;
    }
    uint64_t sum = 0; for (int c = 0; c < NC; c++) sum += bill[c];
    fprintf(f, "%.0f\t%llu\t%llu\t%llu\t%llu\t%llu\t%lld\t%lld", t, fp >> 20, avail >> 20, (unsigned long long)(dev.currentAllocatedSize >> 20),
            vi.internal >> 20, vi.compressed >> 20, (vi.ledger_tag_graphics_footprint + vi.ledger_tag_graphics_footprint_compressed) >> 20,
            (long long)(vi.limit_bytes_remaining >> 20));
    for (int c = 0; c < NC; c++) fprintf(f, "\t%llu/%llu/%llu", virt[c] >> 20, res[c] >> 20, bill[c] >> 20);
    dm_gpu_owner_ledger_t gl = {0};
    (void)dm_gpu_owner_ledger(&gl);
    fprintf(f, "\t%llu\t%lld\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\n", sum >> 20, ((int64_t)fp - (int64_t)sum) >> 20,
            (unsigned long long)(gl.rt_bytes >> 20), (unsigned long long)(gl.tex_bytes >> 20),
            (unsigned long long)(gl.tex_ane_bytes >> 20), (unsigned long long)(gl.heap_bytes >> 20),
            (unsigned long long)(gl.buf_bytes >> 20), (unsigned long long)(gl.defer_bytes >> 20));
    fflush(f);
}

// DM_MEMSTAT_DUMP's second: digits only (no sign, space or suffix), within an int; -1 for none or anything else (atoi took "20s" as 20 and "abc" as 0)
int dm_memstat_dump_at(const char *s) {
    if (!s || s[0] < '0' || s[0] > '9') return -1;
    errno = 0; char *end = NULL; long v = strtol(s, &end, 10);
    if (errno || !end || *end || v < 0 || v > INT_MAX) return -1;
    return (int)v;
}
// Whether the dump is due: by elapsed time, as memstat.tsv's %.0f seconds round it, not by the loop's count. A walk plus the second's sleep takes more than a second on a big
// address space, so the count fell behind the time and a run whose memstat.tsv reached the second wrote no .regions (upstream fd64dd0a5)
int dm_memstat_should_dump(int dump_at, double elapsed_s) { return dump_at >= 0 && elapsed_s + 0.5 >= (double)dump_at; }

static void *memstat_thread(void *p) {
#if defined(__APPLE__)
    (void)pthread_set_qos_class_self_np(QOS_CLASS_BACKGROUND, 0);
#endif
    FILE *f = fopen((const char *)p, "w");
    if (!f) { LOG("memstat: cannot open %s", (const char *)p); free(p); return NULL; }
    fprintf(f, "# unit MiB; kernel accounting internal / compressed / graphics ledger / headroom to the limit; class columns = virtual/resident/charged (deduplicated per object); charged total = Σ private charged; unattributed = phys_footprint − charged total\nseconds\tphys_footprint\tavailable\tmetal_alloc\tinternal\tcompressed\tgraphics\theadroom");
    for (int c = 0; c < NC; c++) fprintf(f, "\t%s", k_cls[c]);
    fprintf(f, "\tcharged total\tunattributed\tgpu_rt\tgpu_tex\tgpu_ane\tgpu_heap\tgpu_buf\tgpu_defer\n");
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();   // The same device object as the graphics backend (the system default device singleton)
    uint64_t t0 = now_ns();
    int dump_at = dm_memstat_dump_at(getenv("DM_MEMSTAT_DUMP")), dumped = 0;
    char dp[1100]; snprintf(dp, sizeof dp, "%s.regions", (const char *)p);
    free(p);
    for (;;) {
        double el = (now_ns() - t0) / 1e9;
        sample(f, el, dev);
        if (!dumped && dm_memstat_should_dump(dump_at, el)) {
            dumped = 1;
            if (dm_memstat_dump_regions(dp)) LOG("memstat: wrote the VM regions at %.0f s", el);   // no path: the log names no folder
            else LOG("memstat: cannot write the VM regions file (errno=%d)", errno);
        }
        sleep(1);
    }
    return NULL;
}

static void memstat_start(void) {
    const char *p = getenv("DM_MEMSTAT");
    if (!p || !*p) return;
    char *path = NULL;
#if TARGET_OS_IPHONE
    if (*p != '/') {
        const char *home = getenv("HOME");
        size_t n = strlen(home ? home : "") + strlen(p) + 16;
        path = malloc(n);
        if (path) snprintf(path, n, "%s/Documents/%s", home ? home : "", p);   // Relative name → the container's Documents (the container path is not known before launch)
    }
#endif
    if (!path) path = strdup(p);
    if (!path) return;
    pthread_t th;
    if (pthread_create(&th, NULL, memstat_thread, path) != 0) { free(path); return; }
    pthread_detach(th);
}

// ---------- Per-thread CPU: DM_THRCPU=<tsv path>[,interval in seconds (default 10)] (common to Mac / iOS; on iOS a relative name → the container's Documents) ----------
// Every interval, walk all threads of this process (task_threads), take the thread name and user + system CPU time (ns) from THREAD_EXTENDED_INFO, and difference them by thread id:
// each line is "seconds, thread id, thread name, CPU% (100 = one core)"; the last line is "seconds, -, total, CPU%". Used for heat attribution (which thread eats CPU); enable together with DM_HEAT to compare against thermal state.
#include <mach/thread_info.h>
#define THR_MAX 512
static void *thrcpu_thread(void *p) {
#if defined(__APPLE__)
    (void)pthread_set_qos_class_self_np(QOS_CLASS_BACKGROUND, 0);
#endif
    char path[1024]; int iv = 10; { const char *c = strchr((const char *)p, ','); snprintf(path, sizeof path, "%.*s", c ? (int)(c - (const char *)p) : (int)strlen(p), (const char *)p); if (c) iv = atoi(c + 1); }
    if (iv < 1) iv = 1;
    free(p);
    FILE *f = fopen(path, "w"); if (!f) return NULL;
    fprintf(f, "seconds\tthread ID\tthread name\tCPU%%\n"); fflush(f);
    static uint64_t ids[THR_MAX], last[THR_MAX]; static uint8_t alive[THR_MAX]; int n = 0; uint64_t t0 = now_ns(), tl = t0;
    for (;;) {
        sleep(iv); uint64_t t = now_ns(); double dt = (t - tl) / 1e9, tot = 0; tl = t;
        thread_act_array_t th; mach_msg_type_number_t nt = 0;
        if (task_threads(mach_task_self(), &th, &nt) != KERN_SUCCESS) continue;
        memset(alive, 0, (size_t)n);
        for (mach_msg_type_number_t i = 0; i < nt; i++) {
            thread_extended_info_data_t ei; mach_msg_type_number_t c1 = THREAD_EXTENDED_INFO_COUNT;
            thread_identifier_info_data_t ii; mach_msg_type_number_t c2 = THREAD_IDENTIFIER_INFO_COUNT;
            if (thread_info(th[i], THREAD_EXTENDED_INFO, (thread_info_t)&ei, &c1) == KERN_SUCCESS && thread_info(th[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&ii, &c2) == KERN_SUCCESS) {
                uint64_t cpu = ei.pth_user_time + ei.pth_system_time; int k = 0; while (k < n && ids[k] != ii.thread_id) k++;
                if (k == n && n < THR_MAX) { ids[n] = ii.thread_id; last[n] = cpu; alive[n] = 1; n++; }   // New thread: only record the baseline this round
                else if (k < n) { alive[k] = 1; double pct = (cpu - last[k]) / 1e9 / dt * 100; last[k] = cpu; tot += pct;
                    if (pct >= 0.5) { char gn[96]; int thr_name_of(pthread_t, char *, size_t); pthread_t pt = pthread_from_mach_thread_np(th[i]);
                        const char *nm = pt && thr_name_of(pt, gn, sizeof gn) ? gn : ei.pth_name[0] ? ei.pth_name : "-";   // Guest thread: handle + guest name; host thread: pthread name
                        fprintf(f, "%.0f\t%llu\t%s\t%.1f\n", (t - t0) / 1e9, ii.thread_id, nm, pct); } }
            }
            mach_port_deallocate(mach_task_self(), th[i]);
        }
        int wn = 0;
        for (int k = 0; k < n; k++) {
            if (alive[k]) { ids[wn] = ids[k]; last[wn] = last[k]; wn++; }
        }
        n = wn;
        vm_deallocate(mach_task_self(), (vm_address_t)th, nt * sizeof *th);
        fprintf(f, "%.0f\t-\ttotal\t%.1f\n", (t - t0) / 1e9, tot); fflush(f);
    }
    return NULL;
}
static void thrcpu_start(void) {
    const char *p = getenv("DM_THRCPU");
    if (!p || !*p) return;
    char *spec = NULL;
#if TARGET_OS_IPHONE
    if (*p != '/') {
        const char *home = getenv("HOME");
        size_t n = strlen(home ? home : "") + strlen(p) + 16;
        spec = malloc(n);
        if (spec) snprintf(spec, n, "%s/Documents/%s", home ? home : "", p);
    }
#endif
    if (!spec) spec = strdup(p);
    if (!spec) return;
    pthread_t th;
    if (pthread_create(&th, NULL, thrcpu_thread, spec) != 0) { free(spec); return; }
    pthread_detach(th);
}
// DM_MEMSTAT and DM_THRCPU, started once by the host's loading (main.c host_preload), not by a constructor: on iOS a constructor runs before the app's main() sets what Documents/env.txt
// holds (dm/ios/Sources/main.m), so either switch set there did nothing
void dm_diag_samplers_start(void) {
    static atomic_int once;
    if (atomic_exchange(&once, 1)) return;
    memstat_start(); thrcpu_start();
}
