// Exercise the production dispatcher with real backing, including protection
// failures and concurrent operations. No alternate allocator implementation.
#include "../dm.h"
#include <assert.h>
#include <errno.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

static int memory_mprotect(void *addr, size_t size, int prot);
static void *memory_mmap(void *addr, size_t size, int prot, int flags, int fd, off_t offset);
static _Noreturn void memory_abort(void);
static int memory_getpagesize(void) {
#ifdef TEST_PAGE_16K
    assert(getpagesize() <= 0x4000);
    return 0x4000;
#else
    return getpagesize();
#endif
}
static void *memory_calloc(size_t n, size_t size);
static int memory_pthread_create(pthread_t *thread, const pthread_attr_t *attr, void *(*entry)(void *), void *arg);
#define getpagesize memory_getpagesize
#define pthread_create memory_pthread_create
#define mprotect memory_mprotect
#define mmap memory_mmap
#define abort memory_abort
#define calloc memory_calloc
#include "../hle_svc.c"
#undef pthread_create
#undef calloc
#undef abort
#undef mprotect
#undef mmap
#undef getpagesize
// A memory-pressure sweep (dm_guest_file_trim from the pressure source's queue or DM_CTL, not ordered after mem_init's pthread_once) at each allocation of mem_init_once,
// one of them between the alias region's release bitmap and its aged one: it must find the guest memory not ready yet and return, not read the aged bitmap through NULL
static atomic_int sweep_in_init;
static void *memory_calloc(size_t n, size_t size) {
    if (atomic_load(&sweep_in_init)) guest_file_sweep();
    return calloc(n, size);
}

static module_t test_modules[2];
module_t *g_mod = test_modules;
int g_nmod;
struct dm_flags g_flag;
void hlecount_svc(int num) { (void)num; }
int svc_thread(int num, uint64_t *regs) { (void)num; (void)regs; return 0; }
void dm_backtrace(uint64_t fp) { (void)fp; }
void guest_clock_read_wait(void) {}
uint64_t guest_ns(void) { return 0; }
uint64_t guest_ticks(void) { return 0; }
uint64_t dm_entropy64(void) { return 0; }
int dm_sdk_ounce(void) { return 0; }   // No SDK module is loaded in this fixture (a Switch game).
int thr_limit_used(void) { return 0; }
int dm_ue_heap_owns(uint64_t a, uint64_t n) { (void)a; (void)n; return 0; } // No Unreal allocator is installed in this fixture.
// This fixture calls the SVC dispatcher directly, without rewritten guest gates.
void gate_obs_set(int id, void (*fn)(uint64_t *, int)) { (void)id; (void)fn; }
module_t *module_of(const void *p) {
    uintptr_t a = (uintptr_t)p;
    for (int i = 0; i < g_nmod; ++i) {
        uintptr_t b = (uintptr_t)g_mod[i].base;
        if (a >= b && a - b < g_mod[i].size) return &g_mod[i];
        if (g_mod[i].patch_off < 0 && a >= b + g_mod[i].patch_off && a < b) return &g_mod[i];
    }
    return NULL;
}

#ifdef TEST_REAL_DIRTY
#include "../../gfx/nvn/nvn_dirty.h"
static void (*write_prepare)(void *, size_t);
static int (*fault_hook)(void *, int, void *);
void dm_fault_hook_register(int (*fn)(void *, int, void *)) { fault_hook = fn; }
void dm_guest_write_prep_register(void (*fn)(void *, size_t)) { write_prepare = fn; }
static void memory_fault(int sig, siginfo_t *info, void *ctx) {
    if (fault_hook && fault_hook(info->si_addr, 1, ctx)) return;
    _exit(128 + sig);
}
#endif
static _Atomic unsigned prepares, protects;
static uintptr_t readonly_base;
static size_t readonly_size;
void dm_guest_write_prepare(void *addr, size_t size) {
    atomic_fetch_add(&prepares, 1);
#ifdef TEST_REAL_DIRTY
    if (write_prepare) write_prepare(addr, size);
#endif
    if (readonly_size && (uintptr_t)addr < readonly_base + readonly_size && readonly_base < (uintptr_t)addr + size) {
        assert(!mprotect((void *)readonly_base, readonly_size, PROT_READ | PROT_WRITE));
        readonly_size = 0;
    }
}

static int fail_protect, fail_mmap;
static size_t mmap_size_limit;
static uint64_t *failure_regs, failure_input[3];
static int64_t failure_mapped;
static size_t failure_heap;
static int failure_nmap;
static unsigned failure_prepares;
static int memory_mprotect(void *addr, size_t size, int prot) {
    size_t pg = memory_getpagesize();
    assert(!((uintptr_t)addr & (pg - 1)) && !(size & (pg - 1)) && size);
    atomic_fetch_add(&protects, 1);
    if (fail_protect) { errno = EACCES; return -1; }
    return mprotect(addr, size, prot);
}
static void *memory_mmap(void *addr, size_t size, int prot, int flags, int fd, off_t offset) {
    if (fail_mmap || (mmap_size_limit && size > mmap_size_limit)) { errno = ENOMEM; return MAP_FAILED; }
    return mmap(addr, size, prot, flags, fd, offset);
}
static _Noreturn void memory_abort(void) {
    // Only the production fatal path reaches this wrapper; assertion failures
    // cannot pass these checks. No guest return or metadata publication allowed.
    if (!fail_protect || errno != EACCES || !failure_regs ||
        memcmp(failure_regs, failure_input, sizeof failure_input) ||
        g_alias_mapped != failure_mapped || g_heap_cur != failure_heap ||
        g_nmap != failure_nmap || prepares != failure_prepares) _exit(78);
    _exit(77);
}
enum { P = 0x1000, BAD = 0xd401, OOM = 0xd001, LIMIT = 0x10801 };
static uintptr_t alias, stack, heap;
static uint64_t call(unsigned svc, uint64_t x0, uint64_t x1, uint64_t x2) {
    uint64_t r[31] = {x0, x1, x2}; svc_dispatch(svc, r, 0); return r[0];
}
static uint64_t pages(int commit, uintptr_t a, size_t n) { return call(commit ? 0x2c : 0x2d, a, n, 0); }
static uint64_t resize(size_t n) { return call(1, 0, n, 0); }
static uint64_t map(uintptr_t d, uintptr_t s, size_t n) { return call(4, d, s, n); }
static uint64_t unmap(uintptr_t d, uintptr_t s, size_t n) { return call(5, d, s, n); }
static uint64_t info(unsigned id) {
    uint64_t r[31] = {0, id}; svc_dispatch(0x29, r, 0); assert(!r[0]); return r[1];
}
// An invalid info type answers ResultInvalidEnumValue and leaves the caller's x1 as it was (upstream 499ae2e3b); a real type the host has no answer for is still 0
static void info_invalid(void) {
    uint64_t unknown_info[31] = {0, 0x55};
    svc_dispatch(0x29, unknown_info, 0);
    assert(unknown_info[0] == 0xf001 && unknown_info[1] == 0x55);
    uint64_t idle[31] = {0, 10};
    svc_dispatch(0x29, idle, 0);
    assert(idle[0] == 0 && idle[1] == 0);
}
typedef struct { uint64_t base, size; uint32_t state, attr, perm, ipc, device, reserved; } memory_info;
static memory_info query(uintptr_t a) {
    uint8_t out[57]; memset(out, 0xa7, sizeof out);
    uint64_t r[31] = {(uintptr_t)(out + 1), 0, a}; svc_dispatch(6, r, 0);
    assert(!r[0] && !r[1] && out[0] == 0xa7);
    for (unsigned i = 41; i < sizeof out; ++i) assert(out[i] == 0xa7);
    memory_info m; memcpy(&m, out + 1, sizeof m);
    assert(!m.ipc && !m.device && !m.reserved && m.size && a >= m.base && a - m.base < m.size);
    return m;
}
static void expect(uintptr_t a, uintptr_t base, size_t size, unsigned state, unsigned attr, unsigned perm) {
    memory_info m = query(a);
    assert(m.base == base && m.size == size && m.state == state && m.attr == attr && m.perm == perm);
}
static void fatal(unsigned svc, uint64_t x0, uint64_t x1, uint64_t x2) {
    fflush(NULL); pid_t pid = fork(); assert(pid >= 0);
    if (!pid) {
        alarm(5);
        uint64_t r[31] = {x0, x1, x2}; failure_regs = r;
        memcpy(failure_input, r, sizeof failure_input);
        failure_mapped = g_alias_mapped; failure_heap = g_heap_cur;
        // Releases first replace the mapping, then fall back to mprotect. Both
        // must fail to exercise the fatal path without publishing metadata.
        failure_nmap = g_nmap; failure_prepares = prepares; fail_protect = fail_mmap = 1;
        svc_dispatch(svc, r, 0); _exit(79);
    }
    int status; assert(waitpid(pid, &status, 0) == pid);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 77);
}

static void alias_lifecycle(void) {
    assert(!pages(1, alias + 4 * P, 4 * P));
    memset((void *)(alias + 4 * P), 0x53, 4 * P);
    assert(!pages(1, alias + 6 * P, 4 * P));
    assert(g_alias_mapped == 6 * P);
    expect(alias + 7 * P, alias + 4 * P, 6 * P, 5, 0, 3);
    expect((uintptr_t)g_as, (uintptr_t)g_as, heap - (uintptr_t)g_as, 0, 0, 0);
    expect(stack, heap, alias + 4 * P - heap, 0, 0, 0);
    expect(alias + 10 * P, alias + 10 * P, (uintptr_t)g_as + g_reserve - alias - 10 * P, 0, 0, 0);
    for (size_t i = 0; i < 4 * P; ++i) assert(((uint8_t *)alias)[4 * P + i] == 0x53);
    for (size_t i = 8 * P; i < 10 * P; ++i) assert(((uint8_t *)alias)[i] == 0);
    unsigned before = protects;
    assert(!pages(1, alias + 4 * P, 6 * P) && protects == before);
    assert(!pages(0, alias + 5 * P, P));
    expect(alias + 5 * P, alias + 5 * P, P, 0, 0, 0);
    expect(alias + 6 * P, alias + 6 * P, 4 * P, 5, 0, 3);
    assert(*(uint8_t *)(alias + 4 * P) == 0x53 && *(uint8_t *)(alias + 6 * P) == 0x53);
    assert(!pages(1, alias + 5 * P, P));
    for (size_t i = 0; i < P; ++i) assert(((uint8_t *)alias)[5 * P + i] == 0);
    assert(*(uint8_t *)(alias + 4 * P) == 0x53);
    assert(!pages(0, alias, 16 * P) && !pages(0, alias, 16 * P) && !g_alias_mapped);
    // First commit of a logical sibling after its host page was writable must
    // clear retained bytes, even though that logical page was never committed.
    size_t pg = memory_getpagesize();
    assert(!pages(1, alias, P));
    if (pg > P) {
        memset((void *)(alias + P), 0xa9, P);
        assert(!pages(1, alias + P, P));
        for (size_t i = 0; i < P; ++i) assert(((uint8_t *)alias)[P + i] == 0);
    }
    assert(!pages(0, alias, pg));
    assert(pages(1, alias, 0) == BAD && pages(1, alias + 1, P) == BAD);
    assert(pages(1, alias, P + 1) == BAD && pages(1, alias - P, P) == BAD);
    assert(pages(1, UINTPTR_MAX - P + 1, 2 * P) == BAD);
    assert(pages(1, alias + g_alias_cap - P, 2 * P) == BAD);
}

// Device-shared memory (an NVN memory pool's storage, hle_nvn.c) is not given back: UnmapPhysicalMemory or a shrinking SetHeapSize over any page of it fails with InvalidCurrentMemory and
// leaves every page and byte as it was, as on Horizon; once the pool is gone (each registration removed) both work again (PR #1616, Monster Jam Steel Titans 2)
static void device_shared_refused(void) {
    assert(!pages(1, alias, 16 * P));
    memset((void *)alias, 0x6d, 16 * P);
    int64_t mapped = g_alias_mapped;
    dm_device_share((void *)(alias + 4 * P), 4 * P, 1); dm_device_share((void *)(alias + 4 * P), 4 * P, 1);   // two pools over the same storage
    assert(pages(0, alias + 7 * P, 2 * P) == BAD && pages(0, alias, 16 * P) == BAD && pages(0, alias + 4 * P, 4 * P) == BAD);
    assert(g_alias_mapped == mapped);
    for (size_t i = 0; i < 16 * P; ++i) assert(((uint8_t *)alias)[i] == 0x6d);
    assert(!pages(0, alias + 12 * P, 4 * P) && !pages(0, alias, 2 * P));   // beside it: given back
    assert(!pages(1, alias + 2 * P, 2 * P) && !pages(1, alias + 8 * P, 2 * P));   // touching it on either side: still allowed
    dm_device_share((void *)(alias + 4 * P), 4 * P, 0);
    assert(pages(0, alias + 4 * P, P) == BAD);   // the other pool still holds it
    dm_device_share((void *)(alias + 4 * P), 4 * P, 0);
    assert(!pages(0, alias, 16 * P) && !g_alias_mapped);
    assert(!resize(4 * 1024 * 1024));
    dm_device_share((void *)(heap + 3 * 1024 * 1024), P, 1);
    assert(resize(2 * 1024 * 1024) == BAD && g_heap_cur == 4 * 1024 * 1024);
    dm_device_share((void *)(heap + 3 * 1024 * 1024), P, 0);
    dm_device_share((void *)(heap + 1024 * 1024), P, 1);
    assert(!resize(2 * 1024 * 1024) && g_heap_cur == 2 * 1024 * 1024);   // below the new end: left alone
    assert(resize(0) == BAD);
    dm_device_share((void *)(heap + 1024 * 1024), P, 0);
    assert(!resize(0));
}

static void ownership(void) {
    assert(!pages(1, alias, 16 * P));
    memset((void *)alias, 0x34, 16 * P);
    assert(!map(stack + P, alias + P, 2 * P));
    expect(alias + P, alias + P, 2 * P, 5, 1, 0);
    expect(alias, alias, P, 5, 0, 3);
    expect(alias + 3 * P, alias + 3 * P, 13 * P, 5, 0, 3);
    expect(stack + P, stack + P, 2 * P, 0xb, 0, 3);
    assert(map(stack + 8 * P, alias + 2 * P, P) == BAD);
    assert(map(stack + 2 * P, alias + 8 * P, P) == BAD);
    assert(pages(0, alias, 4 * P) == BAD);
    // SDK StandardAllocator extends committed windows across existing stacks.
    // Recommit must preserve the borrowed source and its authoritative copy.
    assert(!pages(1, alias, 4 * P));
    assert(!pages(0, alias, P));
    assert(!pages(1, alias, 4 * P)); // initializes a hole beside the borrowed source
    assert(!pages(1, alias + 15 * P, 2 * P));
    expect(alias + P, alias + P, 2 * P, 5, 1, 0);
    assert(*(uint8_t *)(alias + P) == 0x34);
    expect(UINTPTR_MAX, UINTPTR_MAX - P + 1, P, 0, 0, 0);
    assert(call(2, alias + P, P, 3) == BAD && call(3, alias + P, P, 0) == BAD);
    assert(unmap(stack + P, alias + P, P) == BAD);
    assert(unmap(stack + P, alias + 4 * P, 2 * P) == BAD);
    assert(!pages(0, alias, P) && !pages(1, alias, P));
    assert(*(uint8_t *)(alias + P) == 0x34);
    memset((void *)(stack + P), 0x76, 2 * P);
    readonly_base = alias; readonly_size = memory_getpagesize();
    assert(!mprotect((void *)readonly_base, readonly_size, PROT_READ));
    assert(!unmap(stack + P, alias + P, 2 * P) && !readonly_size);
    for (size_t i = P; i < 3 * P; ++i) assert(((uint8_t *)alias)[i] == 0x76);
    expect(alias + P, alias, 17 * P, 5, 0, 3);
    assert(!pages(0, alias, 17 * P));
    assert(map(stack, alias, P) == BAD);
    assert(map(stack + 1, alias, P) == 0xcc01 && map(stack, alias, 0) == 0xca01);
    assert(map(alias, alias, P) == 0xdc01 && map(stack, UINTPTR_MAX - P + 1, 2 * P) == BAD);
    assert(!resize(4 * 1024 * 1024));
    assert(!map(stack, heap + 3 * 1024 * 1024, P));
    assert(resize(2 * 1024 * 1024) == BAD && g_heap_cur == 4 * 1024 * 1024);
    assert(!resize(6 * 1024 * 1024));
    *(uint8_t *)stack = 0x91;
    assert(!unmap(stack, heap + 3 * 1024 * 1024, P));
    assert(*(uint8_t *)(heap + 3 * 1024 * 1024) == 0x91);
    assert(!resize(0));
}

static void module_sources(void) {
    uint8_t *b = mmap(NULL, 0x20000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(b != MAP_FAILED);
    g_mod[0] = (module_t){.base=b, .size=0x20000, .text_end=0x2800, .ro_off=0x2800,
        .data_off=0x3000, .patch_off=0x1e000, .key_page_off=0x8000, .key_page_size=0x4000, .loaded=1};
    g_nmod = 1;
    assert(!mprotect(b, 0x4000, PROT_READ));
    assert(!mprotect(b + 0x8000, 0x4000, PROT_READ));
    assert(!mprotect(b + 0x1c000, 0x4000, PROT_READ));
    assert(map(stack, (uintptr_t)b + 0x3000, P) == BAD);
    assert(map(stack, (uintptr_t)b + 0x7000, 2 * P) == BAD);
    assert(map(stack, (uintptr_t)b + 0x1b000, 2 * P) == BAD);
    assert(!map(stack, (uintptr_t)b + 0x4000, P));
    expect((uintptr_t)b + 0x4000, (uintptr_t)b + 0x4000, P, 4, 1, 0);
    expect((uintptr_t)b + 0x8000, (uintptr_t)b + 0x8000, 0x4000, 4, 0, 1);
    *(uint8_t *)stack = 0x62;
    assert(!unmap(stack, (uintptr_t)b + 0x4000, P) && b[0x4000] == 0x62);
    g_mod[0].nro = 1;
    assert(!map(stack, (uintptr_t)b + 0x4000, P));
    assert(!svc_nro_deactivate(&g_mod[0]) && g_mod[0].loaded);
    assert(!unmap(stack, (uintptr_t)b + 0x4000, P));
    assert(svc_nro_deactivate(&g_mod[0]) && !g_mod[0].loaded);
    assert(map(stack, (uintptr_t)b + 0x4000, P) == BAD);
    g_nmod = 0; memset(g_mod, 0, sizeof test_modules); assert(!munmap(b, 0x20000));
}

// A module with the patch area before the base and a second one after the image (patch_nso.py TWO, EA SPORTS FC 27's 185.6 MB of text): data and bss end at the back area,
// which is reported as CodeData+RX and is no mapping source, like a patch area after the image
static void module_back_patch(void) {
    uint8_t *a = mmap(NULL, 0x30000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), *b = a + 0x8000;
    assert(a != MAP_FAILED);
    g_mod[0] = (module_t){.base=b, .size=0x28000, .text_end=0x2800, .ro_off=0x2800, .data_off=0x3000, .patch_off=-0x8000, .patch_len=0x4000, .image_size=0x28000,
        .file_image_len=0x4000, .key_page_off=0x10000, .key_page_size=0x4000, .back_off=0x20000, .back_len=0x8000, .loaded=1};
    g_nmod = 1;
    assert(!mprotect(b, 0x4000, PROT_READ));
    assert(!mprotect(b + 0x10000, 0x4000, PROT_READ));
    assert(!mprotect(b + 0x20000, 0x8000, PROT_READ));
    expect((uintptr_t)b - 0x8000, (uintptr_t)b - 0x8000, 0x4000, 4, 0, 5);
    expect((uintptr_t)b + 0x4000, (uintptr_t)b + 0x4000, 0xc000, 4, 0, 3);
    expect((uintptr_t)b + 0x14000, (uintptr_t)b + 0x14000, 0xc000, 4, 0, 3);
    expect((uintptr_t)b + 0x20000, (uintptr_t)b + 0x20000, 0x8000, 4, 0, 5);
    expect((uintptr_t)b + 0x27000, (uintptr_t)b + 0x20000, 0x8000, 4, 0, 5);
    assert(map(stack, (uintptr_t)b + 0x1f000, 2 * P) == BAD);
    assert(map(stack, (uintptr_t)b + 0x20000, P) == BAD);
    assert(!map(stack, (uintptr_t)b + 0x14000, P));
    assert(!unmap(stack, (uintptr_t)b + 0x14000, P));
    g_nmod = 0; memset(g_mod, 0, sizeof test_modules); assert(!munmap(a, 0x30000));
}

// Apple has no pthread_barrier. The gate makes races deterministic at entry,
// without assumptions about which operation wins the memory-state lock.
typedef struct { pthread_mutex_t mu; pthread_cond_t cv; unsigned waiting; } gate;
static void gate_wait(gate *g) {
    assert(!pthread_mutex_lock(&g->mu));
    if (++g->waiting == 2) assert(!pthread_cond_broadcast(&g->cv));
    else while (g->waiting < 2) assert(!pthread_cond_wait(&g->cv, &g->mu));
    assert(!pthread_mutex_unlock(&g->mu));
}
typedef struct { gate *start; unsigned svc; uint64_t a, b, c, result; } task;
static void *compete(void *arg) {
    task *t = arg; gate_wait(t->start); t->result = call(t->svc, t->a, t->b, t->c); return NULL;
}
static void race(task *a, task *b) {
    gate g = {PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, 0};
    a->start = b->start = &g; pthread_t ta, tb;
    assert(!pthread_create(&ta, NULL, compete, a) && !pthread_create(&tb, NULL, compete, b));
    assert(!pthread_join(ta, NULL) && !pthread_join(tb, NULL));
    assert(!pthread_cond_destroy(&g.cv) && !pthread_mutex_destroy(&g.mu));
}
static void concurrency(void) {
    for (unsigned i = 0; i < 40; ++i) {
        task h = {.svc=1, .b=8 * 1024 * 1024}, p = {.svc=0x2c, .a=alias, .b=8 * 1024 * 1024};
        race(&h, &p);
        if (DM_GAME_MEM_MAP_LIMIT) assert((!h.result && p.result == LIMIT) || (h.result == LIMIT && !p.result));
        else assert(!h.result && !p.result);
        assert(info(I_UsedMem) == DM_GAME_MEM_USED + g_heap_cur + (DM_GAME_MEM_MAP_LIMIT ? g_alias_mapped : 0));
        assert(!pages(0, alias, p.b) && !resize(0));
        assert(!pages(1, alias, P));
        task m = {.svc=4, .a=stack, .b=alias, .c=P}, d = {.svc=0x2d, .a=alias, .b=P};
        race(&m, &d);
        assert((!m.result && d.result == BAD) || (m.result == BAD && !d.result));
        if (!m.result) assert(!unmap(stack, alias, P));
        assert(!pages(0, alias, P));
        assert(!resize(4 * 1024 * 1024));
        m.b = heap + 3 * 1024 * 1024; h.b = 2 * 1024 * 1024;
        race(&m, &h);
        assert((!m.result && h.result == BAD) || (m.result == BAD && !h.result));
        if (!m.result) assert(!unmap(stack, m.b, P));
        assert(!resize(0));
        assert(!pages(1, alias, 2 * P));
        m.b = alias;
        task other = {.svc=4, .a=stack + 0x4000, .b=alias, .c=P};
        race(&m, &other);
        assert((!m.result && other.result == BAD) || (m.result == BAD && !other.result));
        assert(!unmap(m.result ? other.a : m.a, alias, P));
        other.a = stack; other.b = alias + P;
        race(&m, &other);
        assert((!m.result && other.result == BAD) || (m.result == BAD && !other.result));
        assert(!unmap(stack, m.result ? other.b : m.b, P));
        assert(!pages(0, alias, 2 * P));
    }
}
static void fragmented_queries(void) {
    // Independent byte-sized model checks word boundaries and free runs across
    // the alias partition. Preserve every live page's marker on overlapping maps.
    enum { N = 160 };
    unsigned char live[N] = {0}; uint32_t rng = 0x13579b;
    for (unsigned step = 0; step < 1000; ++step) {
        rng = rng * 1664525 + 1013904223; unsigned first = rng % N;
        rng = rng * 1664525 + 1013904223; unsigned n = 1 + rng % (N - first);
        int commit = (rng >> 20) & 1;
        assert(!pages(commit, alias + first * P, n * P));
        for (unsigned i = first; i < first + n; ++i) {
            if (commit) {
                assert(*(uint8_t *)(alias + i * P) == (live[i] ? 0x57 : 0));
                *(uint8_t *)(alias + i * P) = 0x57;
            }
            live[i] = commit;
        }
        unsigned total = 0;
        for (unsigned i = 0; i < N; ++i) {
            total += live[i];
            unsigned lo = i, hi = i + 1;
            while (lo && live[lo - 1] == live[i]) --lo;
            while (hi < N && live[hi] == live[i]) ++hi;
            uintptr_t b = !live[i] && !lo ? heap : alias + lo * P;
            uintptr_t e = !live[i] && hi == N ? (uintptr_t)g_as + g_reserve : alias + hi * P;
            expect(alias + i * P, b, e - b, live[i] ? 5 : 0, 0, live[i] ? 3 : 0);
        }
        assert(g_alias_mapped == total * P);
    }
    assert(!pages(0, alias, N * P));
}
static void lazy_commit(void) {
    size_t n = DM_GAME_APP_POOL - DM_GAME_MEM_USED, pg = memory_getpagesize();
    char *resident = malloc(n / pg); assert(resident);
    assert(!pages(1, alias, n));
    assert(!mincore((void *)alias, n, resident));
    size_t count = 0;
    for (size_t i = 0; i < n / pg; ++i) count += !!(resident[i] & MINCORE_INCORE);
    assert(count < 32); // metadata scans must not fault the anonymous backing in
    ((uint8_t *)alias)[0] = 0x98;
    assert(!pages(0, alias, pg) && !pages(1, alias, pg));
    for (size_t i = 0; i < pg; ++i) assert(((uint8_t *)alias)[i] == 0);
    assert(!pages(0, alias, n)); free(resident);
}
static void metadata_limit(void) {
    assert(!pages(1, alias, (MAX_MAP + 1) * P));
    for (unsigned i = 0; i < MAX_MAP; ++i) assert(!map(stack + i * P, alias + i * P, P));
    unsigned before = protects;
    assert(map(stack + MAX_MAP * P, alias + MAX_MAP * P, P) == 0xce01);
    assert(protects == before && g_nmap == MAX_MAP);
    expect(alias + MAX_MAP * P, alias + MAX_MAP * P, P, 5, 0, 3);
    // Releasing one destination makes its metadata available again.
    assert(!unmap(stack + 123 * P, alias + 123 * P, P));
    assert(!map(stack + 123 * P, alias + MAX_MAP * P, P));
    assert(protects == before + 1);
    for (unsigned i = 0; i < MAX_MAP; ++i)
        assert(!unmap(stack + i * P, alias + (i == 123 ? MAX_MAP : i) * P, P));
    assert(!pages(0, alias, (MAX_MAP + 1) * P));
}
#ifdef TEST_REAL_DIRTY
static _Atomic int dirty_done;
static void *protect_worker(void *unused) {
    (void)unused;
    while (!atomic_load(&dirty_done)) nvn_dirty_protect((void *)alias, P);
    return NULL;
}
static void dirty_integration(void) {
    struct sigaction sa = {.sa_sigaction=memory_fault, .sa_flags=SA_SIGINFO};
    sigemptyset(&sa.sa_mask);
    assert(!sigaction(SIGBUS, &sa, NULL) && !sigaction(SIGSEGV, &sa, NULL));
    size_t pg = memory_getpagesize(); assert(pg > P);
    assert(!pages(1, alias, 2 * pg));
    nvn_dirty_add_range((void *)alias, P);
    nvn_dirty_add_range((void *)(alias + P), P);
    *(uint8_t *)alias = 0x29;
    for (unsigned i = 0; i < 20; ++i) {
        nvn_dirty_protect((void *)alias, P);
        nvn_dirty_protect((void *)(alias + P), P);
        uint64_t stamp = nvn_dirty_now();
        assert(!pages(0, alias + P, P) && !pages(1, alias + P, P));
        assert(nvn_dirty_since((void *)alias, P, stamp));
        assert(nvn_dirty_since((void *)(alias + P), P, stamp));
        assert(*(uint8_t *)alias == 0x29 && *(uint8_t *)(alias + P) == 0);
        assert(!map(stack, alias, P));
        *(uint8_t *)stack = 0x29;
        nvn_dirty_protect((void *)alias, P); stamp = nvn_dirty_now();
        assert(!unmap(stack, alias, P));
        assert(nvn_dirty_since((void *)alias, P, stamp));
    }
    pthread_t thread; assert(!pthread_create(&thread, NULL, protect_worker, NULL));
    for (unsigned i = 0; i < 1000; ++i) {
        assert(!pages(0, alias + P, P) && !pages(1, alias + P, P));
        assert(!map(stack, alias, P)); *(uint8_t *)stack = 0x29;
        assert(!unmap(stack, alias, P));
        assert(*(uint8_t *)alias == 0x29 && *(uint8_t *)(alias + P) == 0);
    }
    atomic_store(&dirty_done, 1); assert(!pthread_join(thread, NULL));
    nvn_dirty_remove_range((void *)alias); nvn_dirty_remove_range((void *)(alias + P));
    assert(!pages(0, alias, 2 * pg));
    puts("real GPU dirty tracking: shared-page recommit, copyback and concurrent protection passed");
}
#endif
static void failures(void) {
    fatal(0x2c, alias, 0x4000, 0);
    assert(!pages(1, alias, 0x4000));
    fatal(0x2d, alias, 0x4000, 0);
    fatal(4, stack, alias, P);
    assert(!pages(0, alias, 0x4000));
    fatal(1, 0, 0x200000, 0);
    assert(!resize(0x200000)); fatal(1, 0, 0, 0); assert(!resize(0));
}
static void release_fallback(void) {
    size_t pg = memory_getpagesize();
    assert(!pages(1, alias, pg));
    memset((void *)alias, 0x53, pg);
    fail_mmap = 1;
    assert(!pages(0, alias, pg));
    assert(!g_alias_mapped);
    expect(alias, heap, (uintptr_t)g_as + g_reserve - heap, 0, 0, 0);
    fail_mmap = 0;
    // The fallback retained the old backing: recommit must still clear it.
    assert(!pages(1, alias, pg));
    for (size_t i = 0; i < pg; ++i) assert(((uint8_t *)alias)[i] == 0);
    assert(!pages(0, alias, pg));
    assert(!resize(0x200000));
    fail_mmap = 1;
    assert(!resize(0) && !g_heap_cur);
    fail_mmap = 0;
}
// A heap given back reads 0 when it grows again: a fresh mapping in anonymous memory, and SetHeapSize's zeroing with the guest in files (DM_GUEST_FILE), where the pages keep their bytes
// The rule that puts the guest in files: the switch when it is set, otherwise a pool and the host's margin over a known room to the memory limit
static void file_rule(void) {
    unsetenv("DM_GUEST_FILE_HOST");
    const uint64_t G = 1ull << 30, M = 1ull << 20, pool9 = 9 * G, pool3 = 0xCD500000, h9 = guest_host_margin(pool9), h3 = guest_host_margin(pool3);
    assert(h9 == pool9 / 2 && h3 == pool3 / 2);   // half the pool
    assert(guest_file_wanted(NULL, pool9, h9, 8 * G) && guest_file_wanted("", pool9, h9, 6 * G));   // Mario Kart World's pool on an 8 and a 6 GiB limit
    assert(guest_file_wanted(NULL, pool9, h9, 11 * G + 993 * M));   // and on the iPad of nxnative issue #1184, where the pool alone fitted and the host's memory did not
    assert(!guest_file_wanted(NULL, pool9, 0, 11 * G + 993 * M));   // the rule before the margin
    assert(!guest_file_wanted(NULL, pool3, h3, 7 * G + 993 * M) && !guest_file_wanted(NULL, pool3, h3, 5 * G + 819 * M));   // a Switch game's pool stays anonymous with 8 and 6 GiB limits
    assert(!guest_file_wanted(NULL, pool9, h9, 0));   // no limit known: the Mac
    assert(!guest_file_wanted("0", pool9, h9, 8 * G) && guest_file_wanted("1", pool3, h3, 12 * G) && guest_file_wanted("1", pool3, h3, 0));
    // The dirty count's interval: every 10 s while the disk, less the whole block, is within a gigabyte of the minimum (or its free space is unknown), else every 60 s
    const double GB = (double)G, blk = 12.5 * GB;
    assert(guest_file_count_every(360 * GB, blk, 2 * G) == GF_COUNT_FAR);   // the round's logs: 360 GB free
    assert(guest_file_count_every(blk + 3 * GB + 1, blk, 2 * G) == GF_COUNT_FAR && guest_file_count_every(blk + 3 * GB - 1, blk, 2 * G) == GF_COUNT_NEAR);   // the edge: min + 1 GB beyond the block
    assert(guest_file_count_every(5 * GB, blk, 2 * G) == GF_COUNT_NEAR && guest_file_count_every(-1, blk, 2 * G) == GF_COUNT_NEAR);   // near, and fstatfs failed
    assert(guest_file_count_every(5 * GB, blk, 0) == GF_COUNT_FAR);   // DM_GUEST_FILE_MIN_FREE=0: nothing to stop
    setenv("DM_GUEST_FILE_HOST", "1G", 1); assert(guest_host_margin(pool9) == G);
    setenv("DM_GUEST_FILE_HOST", "0", 1); assert(!guest_host_margin(pool9));
    unsetenv("DM_GUEST_FILE_HOST");
}
// With the guest in files, what the game gives back in the alias region is punched out by the sweep once it has stayed given back over a whole sweep interval: a page mapped again in between keeps
// its blocks, the rest give theirs back and read 0 when mapped again
static double file_blocks(void) { double b = 0; struct stat st; for (int i = 0; i < g_gf_n; i++) if (!fstat(g_gf_tab[i], &st)) b += st.st_blocks * 512.0; return b; }
static void file_sweep(void) {
    if (!g_gf_n) return;
    size_t pg = memory_getpagesize(); uintptr_t a = alias + 64 * pg;
    guest_file_sweep(); guest_file_sweep();                       // what the tests before gave back
    assert(!pages(1, a, 8 * pg));
    memset((void *)a, 0x77, 8 * pg); assert(!msync((void *)a, 8 * pg, MS_SYNC));
    double b0 = file_blocks(); uint64_t p0 = g_gf_punched;
    assert(b0 >= 8.0 * pg);
    assert(!pages(0, a, 8 * pg));
    guest_file_sweep();                                           // given back since the last sweep: only aged
    assert(g_gf_punched == p0 && file_blocks() == b0);
    assert(!pages(1, a, pg));                                     // in use again: not punched
    guest_file_sweep();
    assert(g_gf_punched == p0 + 7 * pg && file_blocks() <= b0 - 7.0 * pg);
    for (size_t i = 0; i < pg; ++i) assert(((uint8_t *)a)[i] == 0);   // zeroed when mapped again (alias_initialize), as before
    assert(!pages(1, a + pg, 7 * pg));
    for (size_t i = 0; i < 7 * pg; ++i) assert(((uint8_t *)a)[pg + i] == 0);
    assert(!pages(0, a, 8 * pg));
    guest_file_sweep(); guest_file_sweep();
}
// The files' pages under a range asked for ahead (dm_guest_file_advise: a buffer about to join the residency set) come into memory clean; a range across two files is asked of
// both, one partly outside the block only for its part inside, one outside it not at all, and nothing while the guest is anonymous
static size_t in_core(uintptr_t a, size_t n, int bit) { size_t pg = (size_t)getpagesize(), c = 0; char v[256]; assert(n / pg <= sizeof v && !mincore((void *)a, n, v)); for (size_t i = 0; i < n / pg; i++) c += (v[i] & bit) != 0; return c; }
static void file_advise(void) {
    size_t pg = memory_getpagesize(), hpg = (size_t)getpagesize(), n = 16 * pg; uintptr_t a = alias + 128 * pg;   // clear of file_sweep's pages
    if (!g_gf_n) { assert(!dm_guest_file_advise((void *)a, n)); return; }
    assert(!pages(1, a, n));
    memset((void *)a, 0x5a, n); assert(!msync((void *)a, n, MS_SYNC)); assert(!msync((void *)a, n, MS_INVALIDATE));
    assert(!in_core(a, n, MINCORE_INCORE));   // written out and dropped: the next touch would be a page-in
    assert(dm_guest_file_advise((void *)a, n) == n);
    for (int i = 0; i < 300 && (in_core(a, n, MINCORE_INCORE) < n / hpg || in_core(a, n, MINCORE_MODIFIED)); i++) usleep(10000);   // a page still being read reads modified
    assert(in_core(a, n, MINCORE_INCORE) == n / hpg && !in_core(a, n, MINCORE_MODIFIED));   // all read in, none dirtied
    assert(((uint8_t *)a)[0] == 0x5a && ((uint8_t *)a)[n - 1] == 0x5a);
    if (g_gf_n > 1) { uintptr_t edge = (uintptr_t)g_as + g_gf_chunk; assert(dm_guest_file_advise((void *)(edge - 2 * hpg), 4 * hpg) == 4 * hpg); }
    uintptr_t end = (uintptr_t)g_as + g_reserve;
    assert(dm_guest_file_advise((void *)(end - hpg), 4 * hpg) == hpg);
    assert(!dm_guest_file_advise((void *)((uintptr_t)g_as - 4 * hpg), 2 * hpg) && !dm_guest_file_advise((void *)end, hpg));
    assert(!pages(0, a, n));
}
// Whether a range is in the guest's files, from the layout (dm_guest_file_backed: the residency's pre-wire asks it for every shared buffer instead of the kernel): 1 inside the
// block with the files, 0 with the guest anonymous, and the kernel agrees (an external pager under the mapping, the short look nvn_mtl.m's fwire_kernel makes) on pages the game
// has mapped, given back (protected and punched) and never touched; -1 for a range not wholly inside the block, which the caller asks the kernel about
#include <mach/mach_vm.h>
static int kernel_says_file(uintptr_t a) {
    mach_vm_address_t ra = a; mach_vm_size_t sz = 0; natural_t depth = 0; vm_region_submap_short_info_data_64_t info; mach_msg_type_number_t c = VM_REGION_SUBMAP_SHORT_INFO_COUNT_64;
    assert(!mach_vm_region_recurse(mach_task_self(), &ra, &sz, &depth, (vm_region_recurse_info_t)&info, &c) && ra <= a);
    return info.external_pager != 0;
}
static void file_backed(void) {
    size_t pg = memory_getpagesize(), hpg = (size_t)getpagesize(), n = 16 * pg; uintptr_t a = alias + 160 * pg, b0 = (uintptr_t)g_as, end = b0 + g_reserve;   // clear of file_advise's pages
    int want = g_gf_n != 0;
    assert(dm_guest_file_backed((void *)b0, g_reserve) == want && dm_guest_file_backed((void *)a, n) == want && dm_guest_file_backed((void *)heap, hpg) == want);
    assert(dm_guest_file_backed((void *)stack, hpg) == want && dm_guest_file_backed((void *)(end - hpg), hpg) == want);
    assert(kernel_says_file(a) == want);   // never touched
    assert(!pages(1, a, n)); memset((void *)a, 0x5a, n);
    assert(kernel_says_file(a) == want && kernel_says_file(a + n - hpg) == want);   // mapped and written
    assert(!pages(0, a, n));
    assert(kernel_says_file(a) == want);   // given back
    assert(dm_guest_file_backed((void *)(end - hpg), 2 * hpg) == -1 && dm_guest_file_backed((void *)end, hpg) == -1);
    assert(dm_guest_file_backed((void *)(b0 - hpg), 2 * hpg) == -1 && dm_guest_file_backed((void *)(b0 - 4 * hpg), hpg) == -1);
    assert(dm_guest_file_backed((void *)b0, g_reserve + 1) == -1);
    int on_heap = 0; assert(dm_guest_file_backed(&on_heap, sizeof on_heap) == -1);
}
static void heap_regrow(void) {
    assert(!resize(4 * 1024 * 1024));
    memset((void *)(heap + 3 * 1024 * 1024), 0x5a, P);
    assert(!resize(2 * 1024 * 1024) && !resize(4 * 1024 * 1024));
    for (size_t i = 0; i < P; ++i) assert(((uint8_t *)heap)[3 * 1024 * 1024 + i] == 0);
    assert(!resize(0));
}
// Exercise the real host helper through SDK-shaped test entry points. Its stack
// allocation must reach MapMemory as guest backing and outlive SDK copyback.
#include "../hle_guestthread.c"
static void (*helper_entry)(void *);
static void *helper_arg, *helper_stack;
static size_t helper_size;
static int helper_started, helper_destroyed, helper_freed;
void dm_thread_mark_host(void) {}
uint32_t thr_cur_handle(void) { return 0x1001; }
static void *helper_malloc(size_t n) {
    assert(n < 0x200000); assert(!resize(0x200000));
    return (void *)(heap + 32); // unaligned allocation, like SDK malloc
}
static void helper_free(void *p) {
    assert(p == (void *)(heap + 32) && helper_destroyed);
    assert(*(uint8_t *)helper_stack == 0x87); // DestroyThread already copied back
    helper_freed = 1; assert(!resize(0));
}
static int helper_create(void *tt, void (*fn)(void *), void *arg, void *source, size_t n, int prio) {
    (void)tt; (void)prio; helper_entry = fn; helper_arg = arg; helper_stack = source; helper_size = n;
    return (int)map(stack, (uintptr_t)source, n);
}
static void helper_start(void *tt) { (void)tt; helper_entry(helper_arg); helper_started = 1; }
static void helper_wait(void *tt) { (void)tt; assert(helper_started); }
static void helper_destroy(void *tt) {
    (void)tt; assert(!unmap(stack, (uintptr_t)helper_stack, helper_size)); helper_destroyed = 1;
}
void *guest_sym(const char *name) {
    if (!strcmp(name, "malloc")) return helper_malloc;
    if (!strcmp(name, "free")) return helper_free;
    if (!strcmp(name, "_ZN2nn2os12CreateThreadEPNS0_10ThreadTypeEPFvPvES3_S3_mi")) return helper_create;
    if (!strcmp(name, "_ZN2nn2os11StartThreadEPNS0_10ThreadTypeE")) return helper_start;
    if (!strcmp(name, "_ZN2nn2os10WaitThreadEPNS0_10ThreadTypeE")) return helper_wait;
    if (!strcmp(name, "_ZN2nn2os13DestroyThreadEPNS0_10ThreadTypeE")) return helper_destroy;
    assert(0); return NULL;
}
static void helper_body(void *arg) { assert(arg == &helper_started); *(uint8_t *)stack = 0x87; }
static void guest_helper(void) {
    void *tt = dm_guest_thread_spawn(helper_body, &helper_started, 9, 0x10000);
    assert(helper_started && !helper_destroyed && !helper_freed);
    assert(resize(0) == BAD);
    dm_guest_thread_join(tt); assert(helper_freed && !g_nmap && !g_heap_cur);
}
// A request the alias region cannot hold is a [RED] line when asked, and one with no address is named at the next request on its thread and in the crash dump
// (Xenoblade Chronicles X Switch 2 Edition: a 60 GB reservation in a 4.375 GB alias region, then a memset to null in nninitStartup)
static void region_refusal(void) {
    uint64_t frame[2] = {0, 0x1234}, r[100] = {0}; r[99] = (uint64_t)(uintptr_t)frame;
    assert(!g_nrgn && alias_free_total() == g_alias_cap - RGN_NODE_AREA);
    r[2] = 0x1000000; region_ask(r, 0);
    assert(atomic_load(&g_rgn_open.size) == 0x1000000 && !atomic_load(&g_rgn_refused) && !strcmp(g_rgn_open.who, "0x1234"));
    r[0] = alias + RGN_NODE_AREA; region_got(r, 0);   // answered: in the table, nothing open
    assert(!atomic_load(&g_rgn_open.size) && g_nrgn == 1 && alias_free_total() == g_alias_cap - RGN_NODE_AREA - 0x1000000);
    char *text = NULL; size_t len = 0; FILE *f = open_memstream(&text, &len);
    dm_region_crash_note(f); fflush(f); assert(!len);   // nothing open: no crash line
    r[2] = g_alias_cap - RGN_NODE_AREA; region_ask(r, 0);   // more than is free in all: refused when asked
    assert(atomic_load(&g_rgn_refused) == 1 && atomic_load(&g_rgn_open.size) == g_alias_cap - RGN_NODE_AREA);
    dm_region_crash_note(f); fclose(f);
    assert(text && strstr(text, "[RED] [mem] the last address region asked") && strstr(text, "returning to 0x1234, got no address before the crash")); free(text);
    r[2] = 0x1000000; region_ask(r, 0);   // the next request on the thread: the refused one got no address
    assert(atomic_load(&g_rgn_unanswered) == 1 && atomic_load(&g_rgn_refused) == 1);
    r[0] = alias + RGN_NODE_AREA + 0x1000000; region_got(r, 0);
    assert(!atomic_load(&g_rgn_open.size) && g_nrgn == 2);
    r[1] = alias + RGN_NODE_AREA; region_free(r, 0); r[1] = alias + RGN_NODE_AREA + 0x1000000; region_free(r, 0);
    assert(!g_nrgn && alias_free_total() == g_alias_cap - RGN_NODE_AREA);
    r[2] = 0x1000000; region_ask(r, 0); r[0] = 0x10; region_got(r, 0);   // an address outside the alias region: answered, not kept
    assert(!atomic_load(&g_rgn_open.size) && !g_nrgn && atomic_load(&g_rgn_unanswered) == 1);
    r[2] = 0x1000000; region_ask(r, 0); r[0] = 0; region_got(r, 0);   // a null stored through the out pointer: still no address, open for the crash dump
    assert(atomic_load(&g_rgn_open.size) == 0x1000000 && !g_nrgn);
    r[0] = alias + RGN_NODE_AREA; region_got(r, 0); r[1] = r[0]; region_free(r, 0);
    assert(!atomic_load(&g_rgn_open.size) && !g_nrgn);
}
static void *init_worker(void *arg) { *(uint64_t *)arg = info(I_AliasAddr); return NULL; }
// The block: 256 MB in front, the heap region, the stack region, the alias region up to its end. The heap and stack sizes are the profile's, whatever the alias region's size
// The guest-file watcher starts only once the layout and the alias bitmaps are set (upstream NXNative 71a9a829d): checked at its creation, so the result does not depend on when it first runs
static int file_worker_starts;
static int memory_pthread_create(pthread_t *thread, const pthread_attr_t *attr, void *(*entry)(void *), void *arg) {
    if (entry == guest_file_thread) {
        assert(g_gf_n > 0);
        assert(g_heap && g_stack && g_alias && g_alias_cap);
        assert(g_alias_bits && g_alias_exposed && g_alias_rel && g_alias_aged);
        ++file_worker_starts;
    }
    return pthread_create(thread, attr, entry, arg);
}
static void layout_order(void) {
    assert(file_worker_starts == (g_gf_n > 0));
    assert(info(I_HeapAddr) == (uint64_t)(uintptr_t)g_as + 0x10000000);
    assert(info(I_HeapSize) == DM_GAME_MEM_RESERVE - DM_GAME_MEM_ALIAS - DM_GAME_MEM_STACK - 0x10000000);
    assert(info(I_StackAddr) == info(I_HeapAddr) + info(I_HeapSize) && info(I_StackSize) == dm_stack_size());
    assert(info(I_AliasAddr) == info(I_StackAddr) + info(I_StackSize));
    if (DM_GAME_MEM_39BIT) assert(info(I_AslrAddr) + info(I_AslrSize) <= UINT64_C(1) << 39);   // mem_39bit: the whole block below 2^39
    assert(info(I_AliasAddr) + info(I_AliasSize) == info(I_AslrAddr) + info(I_AslrSize));
    assert(info(I_AslrAddr) == (uint64_t)(uintptr_t)g_as && info(I_AslrSize) == g_reserve);
}
#if !TARGET_OS_IPHONE && !__has_feature(address_sanitizer)
static void mem_39bit_reservation(void) {
    const uint64_t top = UINT64_C(1) << 39;
    const size_t front = (size_t)2 << 30, gb = (size_t)1 << 30;
    size_t got = 0;
    // Normal Mac probe: shrinks below 64 GB to the largest candidate that fits below 2^39.
    uint8_t *p = reserve_below_2_39(front, 0, SWITCH_ALIAS, 2 * gb, &got);
    assert(p != MAP_FAILED && got >= 2 * gb && got <= SWITCH_ALIAS);
    assert((uint64_t)(uintptr_t)p <= top - (uint64_t)(front + got));
    assert(!munmap(p, front + got));
    // Exact request (want == floor, as when DM_ALIAS_SIZE is set): honors that exact size when it fits below 2^39.
    p = reserve_below_2_39(front, 0, 2 * gb, 2 * gb, &got);
    assert(p != MAP_FAILED && got == 2 * gb && (uint64_t)(uintptr_t)p <= top - (uint64_t)(front + got));
    assert(!munmap(p, front + got));
    // Tight ceiling: steps down to the largest fitting candidate (4 GB under front + 5 GB).
    mmap_size_limit = front + 5 * gb;
    p = reserve_below_2_39(front, 0, SWITCH_ALIAS, 2 * gb, &got);
    assert(p != MAP_FAILED && got == 4 * gb && (uint64_t)(uintptr_t)p <= top - (uint64_t)(front + got));
    assert(!munmap(p, front + got));
    // Nothing fits at or above floor: returns MAP_FAILED cleanly so mem_init_once falls back to reserve_guest_as.
    mmap_size_limit = front + gb;
    got = 0;
    p = reserve_below_2_39(front, 0, SWITCH_ALIAS, 2 * gb, &got);
    assert(p == MAP_FAILED && got == 0);
    mmap_size_limit = 0;
}
#endif
static void re_engine_region_gate(void) {
    // Exercise OBS_RE_ENGINE_REGION across Mac (128 GB Switch 2 alias), entitled iOS (16 GB probed alias
    // with QMI fn 1 before VA and QMI fn 2 after VA), intermediate 8 GB alias, unentitled iOS (4.375 GB),
    // and DM_KEEP_ALIAS_CUTS=1 (region_check).
    size_t saved_cap = g_alias_cap;
    uint64_t saved_va = atomic_load(&g_re_va_size);
    uint64_t saved_gpu = atomic_load(&g_re_gpu_cap);
    int saved_nrgn = g_nrgn;
    region_t *saved_rgn = g_rgn; int saved_rgn_cap = g_rgn_cap;
    const char *prev_keep = getenv("DM_KEEP_ALIAS_CUTS");
    char saved_keep[64]; int had_keep = prev_keep != NULL;
    if (had_keep) snprintf(saved_keep, sizeof saved_keep, "%s", prev_keep);
    unsetenv("DM_KEEP_ALIAS_CUTS");

    uint64_t regs[31];
    const int p_va = 3;                  // x3, is_gpu = 0
    const int p_gpu_pre = 10 | (1 << 5); // x10, is_gpu = 1
    const int p_gpu_ret = 9 | (1 << 5);  // x9, is_gpu = 1

    // 1. Mac 128 GB alias: QMI fn 1 -> VA -> (VA reserved in g_rgn) -> QMI fn 2 all keep native 32 GB / 16 GB.
    g_alias_cap = UINT64_C(0x2000000000);
    atomic_store(&g_re_va_size, 0); atomic_store(&g_re_gpu_cap, 0); g_nrgn = 0;
    memset(regs, 0, sizeof regs);
    re_engine_region(regs, p_gpu_pre);
    re_engine_region(regs, p_va);
    assert(regs[10] == RE_ENGINE_GPU_ORIG && regs[3] == RE_ENGINE_VA_ORIG);
    region_t r_va = {.off = 0x4410000, .size = regs[3]};
    g_rgn = &r_va; g_nrgn = 1; g_rgn_cap = 1;
    re_engine_region(regs, p_gpu_ret);
    assert(regs[9] == RE_ENGINE_GPU_ORIG);
    g_rgn = saved_rgn; g_nrgn = 0; g_rgn_cap = saved_rgn_cap;

    // 2. Entitled iOS 16 GB probed alias: QMI fn 1 and QMI fn 2 agree across VA reservation, and VA + GPU + headroom fit 16 GB.
    g_alias_cap = IOS_PROBE_ALIAS;
    atomic_store(&g_re_va_size, 0); atomic_store(&g_re_gpu_cap, 0); g_nrgn = 0;
    memset(regs, 0, sizeof regs);
    re_engine_region(regs, p_gpu_pre);
    re_engine_region(regs, p_va);
    uint64_t va16 = regs[3], gpu16 = regs[10];
    uint64_t pool_bound = (uint64_t)DM_GAME_APP_POOL;
    if (!pool_bound || pool_bound > RE_ENGINE_GPU_ORIG) pool_bound = RE_ENGINE_GPU_ORIG;
    if (pool_bound == UINT64_C(0x240000000)) {
        // Switch 2 9 GB app_pool: 8.34375 GB VA (0x216000000) + 7.3203125 GB GPU cap (0x1d4800000).
        assert(va16 == UINT64_C(0x216000000) && gpu16 == UINT64_C(0x1d4800000));
    } else {
        assert(va16 > RE_ENGINE_VA_COMPACT && gpu16 >= RE_ENGINE_GPU_COMPACT);
    }
    uint64_t gpu_used16 = gpu16 < pool_bound ? gpu16 : pool_bound;
    assert(0x3e00000 + va16 + gpu_used16 + STDALLOC_LATER <= g_alias_cap);
    r_va.size = va16; g_rgn = &r_va; g_nrgn = 1; g_rgn_cap = 1;
    re_engine_region(regs, p_gpu_ret);
    assert(regs[9] == gpu16);   // post-VA QMI fn 2 gets the exact same cap as pre-VA QMI fn 1
    g_rgn = saved_rgn; g_nrgn = 0; g_rgn_cap = saved_rgn_cap;

    // 3. Intermediate 8 GB alias: scales proportionally and fits inside 8 GB.
    g_alias_cap = UINT64_C(0x200000000);
    atomic_store(&g_re_va_size, 0); atomic_store(&g_re_gpu_cap, 0); g_nrgn = 0;
    memset(regs, 0, sizeof regs);
    re_engine_region(regs, p_va);
    re_engine_region(regs, p_gpu_ret);
    uint64_t gpu_used8 = regs[9] < pool_bound ? regs[9] : pool_bound;
    assert(regs[3] >= RE_ENGINE_VA_COMPACT && regs[9] >= RE_ENGINE_GPU_COMPACT);
    assert(0x3e00000 + regs[3] + gpu_used8 + STDALLOC_LATER <= g_alias_cap);

    // 4. Unentitled iOS 4.375 GB alias: exact compact 1.25 GB VA + 2.75 GB GPU cap.
    g_alias_cap = UINT64_C(0x118000000);
    atomic_store(&g_re_va_size, 0); atomic_store(&g_re_gpu_cap, 0); g_nrgn = 0;
    memset(regs, 0, sizeof regs);
    re_engine_region(regs, p_gpu_pre);
    re_engine_region(regs, p_va);
    re_engine_region(regs, p_gpu_ret);
    assert(regs[3] == RE_ENGINE_VA_COMPACT && regs[10] == RE_ENGINE_GPU_COMPACT && regs[9] == RE_ENGINE_GPU_COMPACT);

    // 5. DM_KEEP_ALIAS_CUTS=1 on 128 GB Mac (region_check): forces compact 1.25 GB VA + 2.75 GB GPU cap.
    g_alias_cap = UINT64_C(0x2000000000);
    setenv("DM_KEEP_ALIAS_CUTS", "1", 1);
    atomic_store(&g_re_va_size, 0); atomic_store(&g_re_gpu_cap, 0); g_nrgn = 0;
    memset(regs, 0, sizeof regs);
    re_engine_region(regs, p_va);
    re_engine_region(regs, p_gpu_pre);
    assert(regs[3] == RE_ENGINE_VA_COMPACT && regs[10] == RE_ENGINE_GPU_COMPACT);
    unsetenv("DM_KEEP_ALIAS_CUTS");

    g_alias_cap = saved_cap;
    atomic_store(&g_re_va_size, saved_va);
    atomic_store(&g_re_gpu_cap, saved_gpu);
    g_rgn = saved_rgn; g_nrgn = saved_nrgn; g_rgn_cap = saved_rgn_cap;
    if (had_keep) setenv("DM_KEEP_ALIAS_CUTS", saved_keep, 1);
}
int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--heap-probe")) {
        mem_init();
        assert(resize(g_heap_cap + 0x200000) == OOM);
        g_nmod = 1; g_mod[0].size = 0xa00000;
        assert(resize(0x800000) == LIMIT);
        return 0;
    }
    if (argc == 2 && !strcmp(argv[1], "--alias-probe")) {   // DM_ALIAS_SIZE sets the alias region; the heap and stacks stay as the profile has them
        mem_init();
        assert(info(I_AliasSize) == 0x10000000);
        layout_order();
        return 0;
    }
    // SVC 0x07 ExitProcess: the SDK's exit/_exit path ends with it, and it must end the process rather than return into nn::diag::Abort
    // (Portal 2's LAN exit, upstream 79c22ce40). A child process checks the exit status: here the weak dm_host_shutdown, _exit(0)
    { pid_t p = fork(); assert(p >= 0);
      if (!p) { uint64_t regs[31] = {0}; svc_dispatch(0x07, regs, 0); _exit(99); }
      int st = 0; assert(waitpid(p, &st, 0) == p && WIFEXITED(st) && WEXITSTATUS(st) == 0);
    }
    pthread_t threads[8]; uint64_t addresses[8];
    { int x = 0; assert(dm_guest_file_backed(&x, sizeof x) == -1); }   // before the guest's memory is made: not known
    atomic_store(&sweep_in_init, 1);
    for (unsigned i = 0; i < 8; ++i) assert(!pthread_create(&threads[i], NULL, init_worker, &addresses[i]));
    for (unsigned i = 0; i < 8; ++i) { assert(!pthread_join(threads[i], NULL)); assert(addresses[i] == addresses[0]); }
    atomic_store(&sweep_in_init, 0);
    alias = addresses[0]; stack = info(I_StackAddr); heap = info(I_HeapAddr);
    assert(info(I_CoreMask) == (dm_sdk_ounce() ? 0x3f : 0x7));
#if !TARGET_OS_IPHONE
    if (!getenv("DM_ALIAS_SIZE")) {
        if (DM_GAME_MEM_39BIT) assert(info(I_AliasSize) >= ((size_t)2 << 30) && info(I_AliasSize) <= SWITCH_ALIAS);   // mem_39bit: what fits below 2^39
        else assert(info(I_AliasSize) == SWITCH_ALIAS);   // the Mac's alias region is a Switch's, whatever the profile can give an iPhone; DM_ALIAS_SIZE=<mem_alias> runs these tests on an iPhone's
    }
#endif
    layout_order();
    lazy_commit(); alias_lifecycle(); device_shared_refused(); ownership(); module_sources(); module_back_patch(); failures(); release_fallback(); file_rule(); file_sweep(); file_advise(); file_backed(); heap_regrow(); concurrency(); fragmented_queries();
    guest_helper(); region_refusal();
    if (!DM_GAME_MEM_MAP_LIMIT) metadata_limit();
#ifdef TEST_REAL_DIRTY
    dirty_integration();
#endif
    assert(!g_nmap && !g_alias_mapped && !g_heap_cur);
    assert(info(I_UsedMem) == DM_GAME_MEM_USED);
    // Offline NRO copies are not extra guest memory: the game allocates their buffers in its heap. Ordinary modules' large bss still counts.
    g_nmod = 2;
    g_mod[0] = (module_t){.size=0x10000000, .file_image_len=0x100000, .patch_off=-0x2000000};
    g_mod[1] = (module_t){.size=0x160000000, .file_image_len=0x100000, .patch_off=-0x2000000, .nro=1};
    assert(info(I_UsedMem) == DM_GAME_MEM_USED + 0xff00000);
    assert(info(I_UsedNonSys) == DM_GAME_MEM_USED + 0xff00000);
    g_mod[0].back_len = 0x40000;   // a back patch area (patch_nso.py TWO) is code from the file, not bss
    assert(info(I_UsedMem) == DM_GAME_MEM_USED + 0xfec0000);
    g_mod[0].back_len = 0;
    assert(image_bytes() == 0x10000000);
    // Rewriter patch areas and host key/state pages do not count against the guest's application pool (Hyrule Warriors: Age of Imprisonment).
    g_mod[0] = (module_t){.size = 0x10100000, .key_page_off = 0x10000000, .file_image_len = 0x100000, .patch_off = -0x2000000, .back_off = 0x10010000, .back_len = 0xf0000};
    g_nmod = 1;
    assert(image_bytes() == 0x10000000 && big_bss_bytes() == 0xff00000);
    g_nmod = 2;
    g_mod[0] = (module_t){.size = 0x240000, .key_page_off = 0x140000, .patch_off = 0x150000};
    g_mod[1] = (module_t){.size = 0x180000, .key_page_off = 0x0a0000, .patch_off = 0x0b0000};
    assert(image_bytes() == 0x200000 && !big_bss_bytes());
    assert(!resize(APP_POOL - DM_GAME_MEM_USED) && !resize(0));
    g_nmod = 1;
    g_mod[0] = (module_t){.size = 0x400000, .patch_off = 0x1c0000};
    assert(image_bytes() == 0x200000);
    g_nmod = 0;
    re_engine_region_gate();
    free(g_alias_bits); free(g_alias_exposed); assert(!munmap(g_as, g_reserve));
#if !TARGET_OS_IPHONE && !__has_feature(address_sanitizer)
    mem_39bit_reservation();
#endif
    {
        // Unimplemented SVCs log a single [RED] line and keep returning 0.
        int pfd[2], saved_err = dup(STDERR_FILENO);
        assert(saved_err >= 0 && !pipe(pfd));
        fflush(stderr);
        assert(dup2(pfd[1], STDERR_FILENO) >= 0);
        close(pfd[1]);
        uint64_t unimpl1[31] = {1, 2, 3}, unimpl2[31] = {4, 5, 6};
        assert(svc_dispatch(0xfe, unimpl1, 0) == 0 && unimpl1[0] == 0);
        assert(svc_dispatch(0xfe, unimpl2, 0) == 0 && unimpl2[0] == 0);
        fflush(stderr);
        assert(dup2(saved_err, STDERR_FILENO) >= 0);
        close(saved_err);
        char buf[512] = {0};
        ssize_t n = read(pfd[0], buf, sizeof buf - 1);
        close(pfd[0]);
        assert(n > 0);
        char *first = strstr(buf, "[RED] SVC 0xfe ");
        assert(first && strstr(first, "(placeholder returns success)"));
        assert(!strstr(first + 1, "[RED] SVC 0xfe "));
    }
    printf("memory SVCs passed (map limit=%d, host page=%d, guest files %d)\n", DM_GAME_MEM_MAP_LIMIT, memory_getpagesize(), g_gf_n);
    info_invalid();
    return 0;
}
