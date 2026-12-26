// NVN null device unit tests: look up addresses from nvnBootstrapLoader the way the game does and go all the way to present; all expected values are hand-calculated, without calling the implementation under test.
// For build and run see dm/gfx/tests/Makefile (make -C dm/gfx/tests).
#include "../nvn/hle_nvn.c"
#include "../tex/nvn_deswizzle.h"
#include <time.h>
void *front_metal_layer(void) { return NULL; }   // no window in unit tests: present only counts
module_t *module_of(const void *p) { (void)p; return NULL; }   // no guest modules in unit tests
module_t *g_mod; int g_nmod;                            // host symbols that crash.c depends on
void svc_thread_dump(void) {}
void crash_install(void);
void nvn_present_config(int hz, int display_mode);
#include <fcntl.h>
#include <sys/mman.h>
#include <errno.h>
#include <unistd.h>
#include <sys/wait.h>
uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }   // the host's clock (hle_os.c: Mach absolute time), which Metal's timestamps are on
// A fake guest stack (6g): while set, the big-stack entry (hle_bigstack.c) takes a call made on it as a game thread's and switches to the host stack, as on the device
static uintptr_t g_guest_lo, g_guest_hi;
int dm_guest_as_contains(uintptr_t a) { return a >= g_guest_lo && a < g_guest_hi; }   // over t_host_stubs.c's weak one (no guest address space)
// call_on(x0, x1, top, fn): fn(x0, x1) with sp = top; call_on_site is the return address the call leaves, the "game's call site"
void call_on(uint64_t a, uint64_t b, uintptr_t top, const void *fn);
extern const char call_on_site[];
__asm__(".text\n.p2align 2\n.globl _call_on\n_call_on:\n"
        "    stp x29, x30, [sp, #-16]!\n    mov x29, sp\n    mov sp, x2\n    blr x3\n"
        ".globl _call_on_site\n_call_on_site:\n"
        "    mov sp, x29\n    ldp x29, x30, [sp], #16\n    ret\n");

static int g_fail, g_n;
#define EXPECT(name, want, got) do { long long w_ = (long long)(want), g_ = (long long)(got); g_n++;                 \
    printf("%-44s expected %-12lld → got %-12lld %s\n", name, w_, g_, w_ == g_ ? "✓" : "✗"); if (w_ != g_) g_fail++; } while (0)

#define P(name) ((NVNT_##name)proc(#name))
static PFNNVNDEVICEGETPROCADDRESSPROC gpa; static NVNdevice dev;
static void *proc(const char *n) { void *p = (void *)gpa(&dev, n); if (!p) { printf("address lookup failed %s\n", n); exit(1); } return p; }
// CRC-16 with the reflected polynomial 0xA001, from 0: the hash Super Mario Odyssey's sampler cache takes of a sampler's bytes 8 on (main+0x96e400)
static uint16_t crc16_a001(const uint8_t *p, size_t n) {
    uint16_t c = 0;
    while (n--) { c ^= *p++; for (int k = 0; k < 8; k++) c = c & 1 ? (uint16_t)((c >> 1) ^ 0xA001) : (uint16_t)(c >> 1); }
    return c;
}

// A recording's control list entry (nvn_obj.h ctl_e) at a handle, and whether it is one piece of n record bytes at p, the last entry
static uint64_t ctl_at(NVNcommandHandle h, int i) { uint64_t v; memcpy(&v, (const uint8_t *)(uintptr_t)h + 8 * i, 8); return v; }
// A recording's records as the queue submits them (compact ones expanded); kept until the next call
static uint8_t *lin(NVNcommandHandle h) { static uint8_t *b; free(b); return b = nvn_rec_linear(h, NULL); }
static int one_piece(NVNcommandHandle h, const void *p, size_t n) { uint64_t v = ctl_at(h, 0); return ctl_kind(v) == CTL_CHUNK && (v & CTL_LAST) && ctl_addr(v) == p && ctl_len(v) == n; }

// Command memory callback: hands out a new 256-byte memory segment each time (forces a recording of many pieces); control memory it leaves to the host's own blocks
static uint8_t g_cmdmem[64 * 1024]; static size_t g_cmdoff; static int g_cb_calls; static NVNmemoryPool g_cmdpool;
static void mem_cb(NVNcommandBuffer *c, NVNcommandBufferMemoryEvent ev, size_t minsz, void *data) {
    (void)data; g_cb_calls++;
    if (ev != NVN_COMMAND_BUFFER_MEMORY_EVENT_OUT_OF_COMMAND_MEMORY) return;
    size_t n = minsz > 256 ? minsz : 256;
    P(nvnCommandBufferAddCommandMemory)(c, &g_cmdpool, (ptrdiff_t)g_cmdoff, n); g_cmdoff += n;
}

// Callback handing out 64-byte blocks of g_blkpool in turn (Pokémon's 1 KB blocks, scaled to the test's records): a record larger than a block takes two of them, then a host-lent segment
static uint8_t g_blkmem[8192] __attribute__((aligned(4096))); static size_t g_blkoff; static NVNmemoryPool g_blkpool;
static void blk_cb(NVNcommandBuffer *c, NVNcommandBufferMemoryEvent ev, size_t minsz, void *data) {
    (void)data; (void)minsz; if (ev != NVN_COMMAND_BUFFER_MEMORY_EVENT_OUT_OF_COMMAND_MEMORY) return;
    P(nvnCommandBufferAddCommandMemory)(c, &g_blkpool, (ptrdiff_t)g_blkoff, 64); g_blkoff += 64;
}
typedef struct { NVNmemoryPool *pool; NVNsync *sync; size_t off, cap, seg_off; int calls, wraps; } ring_cb_ctx;
static void ring_fence_cb(NVNcommandBuffer *c, NVNcommandBufferMemoryEvent ev, size_t minsz, void *data) {
    (void)minsz;
    ring_cb_ctx *ctx = (ring_cb_ctx *)data;
    if (ev != NVN_COMMAND_BUFFER_MEMORY_EVENT_OUT_OF_COMMAND_MEMORY) return;
    ctx->calls++;
    size_t used = P(nvnCommandBufferGetCommandMemoryUsed)(c);
    size_t pos = ctx->seg_off + used;
    if (ctx->sync) P(nvnCommandBufferFenceSync)(c, ctx->sync, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
    size_t rem = pos < ctx->cap ? ctx->cap - pos : 0;
    if (rem < 512) { pos = 0; rem = ctx->cap; ctx->wraps++; }
    ctx->seg_off = pos;
    P(nvnCommandBufferAddCommandMemory)(c, ctx->pool, (ptrdiff_t)pos, rem);
}
// A list of an optional bind first (lead), a 400-byte SetViewports (larger than 64 bytes), then VP_NB binds of fragment UBO i & 15 at 0x10000 × (i + 1) + tag; and how many of those binds it replays
enum { VP_NB = 40 };
static NVNcommandHandle rec_vp_binds(NVNcommandBuffer *c, int lead, uint64_t tag) {
    static const float vp[16 * 4]; P(nvnCommandBufferBeginRecording)(c);
    if (lead) P(nvnCommandBufferBindUniformBuffer)(c, NVN_SHADER_STAGE_VERTEX, 15, 0x9990000, 0x100);
    P(nvnCommandBufferSetViewports)(c, 0, 16, vp);
    for (int i = 0; i < VP_NB; i++) P(nvnCommandBufferBindUniformBuffer)(c, NVN_SHADER_STAGE_FRAGMENT, i & 15, UINT64_C(0x10000) * (uint64_t)(i + 1) + tag, 0x100);
    return P(nvnCommandBufferEndRecording)(c);
}
static int vp_binds_ok(NVNcommandHandle h, uint64_t tag) {
    int good = 0; size_t ln; uint8_t *L = nvn_rec_linear(h, &ln);
    for (const uint8_t *p = L; p < L + ln; ) {
        op_hdr hd; memcpy(&hd, p, sizeof hd); if (!hd.size) break;
        if (hd.op == OP_BIND_UBO || hd.op == OP_BIND_UBO_SMALL) {
            p_bind_buf tmp; const p_bind_buf *b = bind_buf_rec(hd.op, p + 8, &tmp);
            if (b->stage == NVN_SHADER_STAGE_FRAGMENT) {
                if (b->index != (good & 15) || b->addr != UINT64_C(0x10000) * (uint64_t)(good + 1) + tag || b->size != 0x100) break;
                good++;
            }
        }
        p += hd.size;
    }
    free(L); return good;
}

// Counts the out-of-memory callbacks of a command buffer that should need none (the copy strides test)
static int g_nocb_calls;
static void no_mem_cb(NVNcommandBuffer *c, NVNcommandBufferMemoryEvent ev, size_t minsz, void *data) { (void)c; (void)ev; (void)minsz; (void)data; g_nocb_calls++; }

// Control memory callback for the list-overflow test: hands out 32-byte control blocks in turn; command memory from g_cmdpool as mem_cb
static uint8_t g_ctlmem[4096] __attribute__((aligned(8))); static size_t g_ctloff; static int g_ctl_calls;
static void ctl_cb(NVNcommandBuffer *c, NVNcommandBufferMemoryEvent ev, size_t minsz, void *data) {
    if (ev == NVN_COMMAND_BUFFER_MEMORY_EVENT_OUT_OF_COMMAND_MEMORY) { mem_cb(c, ev, minsz, data); return; }
    g_ctl_calls++; size_t n = minsz > 32 ? minsz : 32;
    P(nvnCommandBufferAddControlMemory)(c, g_ctlmem + g_ctloff, n); g_ctloff += n;
}

// Suspend unit test: do the submit on another thread
static _Atomic int g_sstarted, g_sdone; static pthread_mutex_t g_smu = PTHREAD_MUTEX_INITIALIZER; static pthread_cond_t g_scv = PTHREAD_COND_INITIALIZER;
static NVNqueue *g_sq; static NVNcommandHandle g_sh; static NVNT_nvnQueueSubmitCommands g_sub;
static void *susp_thr(void *a) { (void)a; pthread_mutex_lock(&g_smu); atomic_store(&g_sstarted, 1); pthread_cond_broadcast(&g_scv); pthread_mutex_unlock(&g_smu); g_sub(g_sq, 1, &g_sh); atomic_store(&g_sdone, 1); return NULL; }
static int wait_started(void) { struct timespec dl; clock_gettime(CLOCK_REALTIME, &dl); dl.tv_sec += 10; pthread_mutex_lock(&g_smu); while (!atomic_load(&g_sstarted) && pthread_cond_timedwait(&g_scv, &g_smu, &dl) == 0) {} int ok = atomic_load(&g_sstarted); pthread_mutex_unlock(&g_smu); return ok; }

static size_t tex_size3(int target, int fmt, int w, int h, int depth) {   // a layered or 3D texture's storage size
    NVNtextureBuilder tb;
    P(nvnTextureBuilderSetDevice)(&tb, &dev); P(nvnTextureBuilderSetDefaults)(&tb); P(nvnTextureBuilderSetTarget)(&tb, target);
    P(nvnTextureBuilderSetSize3D)(&tb, w, h, depth); P(nvnTextureBuilderSetFormat)(&tb, fmt);
    return P(nvnTextureBuilderGetStorageSize)(&tb);
}
static size_t tex_size(int fmt, int w, int h, int flags, size_t *align) {
    NVNtextureBuilder tb;
    P(nvnTextureBuilderSetDevice)(&tb, &dev); P(nvnTextureBuilderSetDefaults)(&tb);
    P(nvnTextureBuilderSetFlags)(&tb, flags); P(nvnTextureBuilderSetTarget)(&tb, NVN_TEXTURE_TARGET_2D);
    P(nvnTextureBuilderSetWidth)(&tb, w); P(nvnTextureBuilderSetHeight)(&tb, h); P(nvnTextureBuilderSetFormat)(&tb, fmt);
    if (align) *align = P(nvnTextureBuilderGetStorageAlignment)(&tb);
    return P(nvnTextureBuilderGetStorageSize)(&tb);
}

// 5d's recorder: records small draws into one command buffer, re-adding the same memory well before it is full (so it never needs a host-lent segment), until told to stop
#define CMDSIZE_MARGIN 512   // room left for one more draw record and the END, whatever their sizes
typedef struct { NVNcommandBuffer *c; NVNmemoryPool *mp; size_t n; _Atomic int stop; _Atomic long recs; } cmdsize_rec_t;
static void *cmdsize_recorder(void *a) {
    cmdsize_rec_t *r = a;
    while (!atomic_load_explicit(&r->stop, memory_order_relaxed)) {
        P(nvnCommandBufferAddCommandMemory)(r->c, r->mp, 0, r->n); P(nvnCommandBufferBeginRecording)(r->c);
        while (P(nvnCommandBufferGetCommandMemoryFree)(r->c) >= CMDSIZE_MARGIN) {
            P(nvnCommandBufferDrawElementsBaseVertex)(r->c, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_SHORT, 36, 0x10000, 5);
            atomic_fetch_add_explicit(&r->recs, 1, memory_order_relaxed);
        }
        P(nvnCommandBufferEndRecording)(r->c);
    }
    return NULL;
}
// The thread policy line (rt_policy_line) reads the thread the time-constraint policy was set on, not the one writing the line: Ocarina of Time acquires the window texture on its
// main thread and presents on 'Presentation Thread', and X1.0's line read the presenting thread, 'not in effect, current priority 47', in every window
static dispatch_semaphore_t rt_set_done, rt_may_end;
static void *rt_acquirer(void *arg) { (void)arg; pthread_setname_np("0x1001 main thread"); set_time_constraint_comp(16666667ull, 2000000ull); dispatch_semaphore_signal(rt_set_done); dispatch_semaphore_wait(rt_may_end, DISPATCH_TIME_FOREVER); return NULL; }
static int rt_set_on(mach_port_t p) { thread_time_constraint_policy_data_t tp; mach_msg_type_number_t tc = THREAD_TIME_CONSTRAINT_POLICY_COUNT; boolean_t def = 0;
    return thread_policy_get(p, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&tp, &tc, &def) != KERN_SUCCESS ? -1 : !def; }
// The replay threads' time-constraint policy (nvn_rt.h, nvn_rtw_tick): a thread named as the replay ticks its frames, each about 0.3 ms of CPU. Its first tick declares half the period;
// a frame that goes back is ignored; after 120 frames the computation is sized to them (the floor here, 0.1 of the period), on that thread, read through its own port. Then one frame of
// 3 ms, past that: raised at once to 1.1 x it, not at the window's end; the window holding it keeps that size (its peak), and the next window of 0.3 ms frames lowers it to the floor again
static nvn_rtw rtw_test = {.name = "NVN queue replay"};
static double rtw_first_ms, rtw_floor_ms, rtw_single_ms, rtw_step_per, rtw_step_ms, rtw_kept_ms; static int rtw_back_ignored; static uint64_t rtw_over_floor, rtw_over_step;
static void rtw_spin_ms(double ms) { uint64_t c0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID); volatile double x = 1; while (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - c0 < (uint64_t)(ms * 1e6)) x *= 1.0000001; }
static void *rtw_thread(void *arg) {
    (void)arg; pthread_setname_np("NVN queue replay");
    nvn_rtw_tick(&rtw_test, 10); rtw_first_ms = rtw_test.comp_ms;
    nvn_rtw_tick(&rtw_test, 9); rtw_back_ignored = rtw_test.frame == 10 && rtw_test.n == 0;
    for (uint64_t f = 11; f <= 130; f++) { rtw_spin_ms(0.3); nvn_rtw_tick(&rtw_test, f); usleep(200); }   // it sleeps between frames, as the replay does between nodes
    rtw_floor_ms = rtw_test.comp_ms; rtw_over_floor = rtw_test.over;
    rtw_spin_ms(3); nvn_rtw_tick(&rtw_test, 131); rtw_single_ms = rtw_test.comp_ms;
    uint64_t c0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID); rtw_spin_ms(3); nvn_rtw_tick(&rtw_test, 132);
    rtw_step_per = (double)(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - c0) / 1e6; rtw_step_ms = rtw_test.comp_ms; rtw_over_step = rtw_test.over;
    for (uint64_t f = 133; f <= 146; f++) { rtw_spin_ms(0.3); nvn_rtw_tick(&rtw_test, f); usleep(200); }
    rtw_kept_ms = rtw_test.comp_ms;
    for (uint64_t f = 147; f <= 266; f++) { rtw_spin_ms(0.3); nvn_rtw_tick(&rtw_test, f); usleep(200); }
    dispatch_semaphore_signal(rt_set_done); dispatch_semaphore_wait(rt_may_end, DISPATCH_TIME_FOREVER); return NULL;
}

// NVN defaults are checked through public setters and getters, including reset
// of previously assigned state; see docs/reference/nvn-objects.md.
static void native_defaults(void) {
    NVNmemoryPoolBuilder pb = {0}; uint8_t storage[16];
    P(nvnMemoryPoolBuilderSetDevice)(&pb, &dev);
    P(nvnMemoryPoolBuilderSetStorage)(&pb, storage, sizeof storage);
    P(nvnMemoryPoolBuilderSetFlags)(&pb, NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_UNCACHED);
    P(nvnMemoryPoolBuilderSetDefaults)(&pb);
    EXPECT("pool defaults retain device", 1, P(nvnMemoryPoolBuilderGetDevice)(&pb) == &dev);
    EXPECT("pool defaults clear storage", 1, P(nvnMemoryPoolBuilderGetMemory)(&pb) == NULL && P(nvnMemoryPoolBuilderGetSize)(&pb) == 0);
    EXPECT("pool default flags CPU_NO_ACCESS/GPU_CACHED", 0x21, P(nvnMemoryPoolBuilderGetFlags)(&pb));

    NVNsamplerBuilder sb = {0}; NVNsampler sampler = {0};
    P(nvnSamplerBuilderSetDevice)(&sb, &dev);
    P(nvnSamplerBuilderSetMinMagFilter)(&sb, NVN_MIN_FILTER_NEAREST_MIPMAP_LINEAR, NVN_MAG_FILTER_NEAREST);
    P(nvnSamplerBuilderSetLodClamp)(&sb, -4.f, 8.f);
    P(nvnSamplerBuilderSetDefaults)(&sb);
    NVNminFilter min; NVNmagFilter mag; float lo, hi;
    P(nvnSamplerBuilderGetMinMagFilter)(&sb, &min, &mag);
    EXPECT("sampler default minification is linear", NVN_MIN_FILTER_LINEAR, min);
    EXPECT("sampler default magnification is linear", NVN_MAG_FILTER_LINEAR, mag);
    P(nvnSamplerBuilderGetLodClamp)(&sb, &lo, &hi);
    EXPECT("sampler default LOD clamp is [0,1000]", 1, lo == 0.f && hi == 1000.f);
    EXPECT("default sampler initializes", 1, P(nvnSamplerInitialize)(&sampler, &sb));
    P(nvnSamplerGetMinMagFilter)(&sampler, &min, &mag);
    P(nvnSamplerGetLodClamp)(&sampler, &lo, &hi);
    EXPECT("sampler keeps default filtering and LOD", 1,
           min == NVN_MIN_FILTER_LINEAR && mag == NVN_MAG_FILTER_LINEAR && lo == 0.f && hi == 1000.f);
    P(nvnSamplerFinalize)(&sampler);

    NVNtextureBuilder tb = {0};
    P(nvnTextureBuilderSetDevice)(&tb, &dev);
    P(nvnTextureBuilderSetSize3D)(&tb, 7, 9, 11); P(nvnTextureBuilderSetLevels)(&tb, 4);
    P(nvnTextureBuilderSetDefaults)(&tb);
    EXPECT("texture default width is unset", 0, P(nvnTextureBuilderGetWidth)(&tb));
    EXPECT("texture default height is unset", 0, P(nvnTextureBuilderGetHeight)(&tb));
    EXPECT("texture default depth is unset", 0, P(nvnTextureBuilderGetDepth)(&tb));
    EXPECT("texture default has one level", 1, P(nvnTextureBuilderGetLevels)(&tb));

    NVNmultisampleState ms = {0};
    P(nvnMultisampleStateSetAlphaToCoverageDither)(&ms, 0);
    P(nvnMultisampleStateSetDefaults)(&ms);
    EXPECT("default alpha-to-coverage dither enabled", 1, P(nvnMultisampleStateGetAlphaToCoverageDither)(&ms));
}

static void builder_queries(void) {
    // Builder setters/getters retain full pointer, size and offset values. No allocation
    // or Initialize is needed to inspect a builder's proposed storage.
    NVNdeviceBuilder db = {0}; NVNmemoryPool pool = {0}; uint8_t storage[16];
    const size_t size = 0x200000080ull; const ptrdiff_t offset = 0x100000028ll;
    P(nvnDeviceBuilderSetFlags)(&db, 0x40000002);
    EXPECT("device builder flags round trip", 0x40000002, P(nvnDeviceBuilderGetFlags)(&db));
    P(nvnDeviceBuilderSetDefaults)(&db);
    EXPECT("device builder reset clears flags", 0, P(nvnDeviceBuilderGetFlags)(&db));
    NVNmemoryPoolBuilder pb = {0};
    P(nvnMemoryPoolBuilderSetDevice)(&pb, &dev); P(nvnMemoryPoolBuilderSetDefaults)(&pb);
    P(nvnMemoryPoolBuilderSetStorage)(&pb, storage, size); P(nvnMemoryPoolBuilderSetFlags)(&pb, 0x24);
    EXPECT("pool builder storage pointer round trip", 1, P(nvnMemoryPoolBuilderGetMemory)(&pb) == storage);
    EXPECT("pool builder full 64-bit size", size, P(nvnMemoryPoolBuilderGetSize)(&pb));
    EXPECT("pool builder flags round trip", 0x24, P(nvnMemoryPoolBuilderGetFlags)(&pb));
    NVNbufferBuilder bb = {0};
    P(nvnBufferBuilderSetDevice)(&bb, &dev); P(nvnBufferBuilderSetDefaults)(&bb);
    P(nvnBufferBuilderSetStorage)(&bb, &pool, offset, size);
    EXPECT("buffer builder retains device", 1, P(nvnBufferBuilderGetDevice)(&bb) == &dev);
    EXPECT("buffer builder returns pool pointer", 1, P(nvnBufferBuilderGetMemoryPool)(&bb) == &pool);
    EXPECT("buffer builder full 64-bit offset", offset, P(nvnBufferBuilderGetMemoryOffset)(&bb));
    EXPECT("buffer builder full 64-bit size", size, P(nvnBufferBuilderGetSize)(&bb));
    P(nvnBufferBuilderSetDefaults)(&bb);
    EXPECT("buffer builder reset retains device", 1, P(nvnBufferBuilderGetDevice)(&bb) == &dev);
    EXPECT("buffer builder reset clears storage", 1, P(nvnBufferBuilderGetMemoryPool)(&bb) == NULL &&
           P(nvnBufferBuilderGetMemoryOffset)(&bb) == 0 && P(nvnBufferBuilderGetSize)(&bb) == 0);
    NVNtextureBuilder tb = {0};
    P(nvnTextureBuilderSetDevice)(&tb, &dev); P(nvnTextureBuilderSetDefaults)(&tb);
    P(nvnTextureBuilderSetStorage)(&tb, &pool, offset); P(nvnTextureBuilderSetPackagedTextureData)(&tb, storage);
    EXPECT("texture builder returns pool pointer", 1, P(nvnTextureBuilderGetMemoryPool)(&tb) == &pool);
    EXPECT("texture builder full 64-bit offset", offset, P(nvnTextureBuilderGetMemoryOffset)(&tb));
    EXPECT("texture builder packaged-data pointer", 1, P(nvnTextureBuilderGetPackagedTextureData)(&tb) == storage);
    P(nvnTextureBuilderSetDepthStencilMode)(&tb, NVN_TEXTURE_DEPTH_STENCIL_MODE_STENCIL);
    EXPECT("texture builder stencil mode", NVN_TEXTURE_DEPTH_STENCIL_MODE_STENCIL, P(nvnTextureBuilderGetDepthStencilMode)(&tb));
    const int channels[][4] = {{1,0,5,2}, {0,0,0,0}};
    for (unsigned i=0;i<2;i++) {
        const int *c=channels[i]; NVNtextureSwizzle r=-1,g=-1,b=-1,a=-1;
        P(nvnTextureBuilderSetSwizzle)(&tb,c[0],c[1],c[2],c[3]); P(nvnTextureBuilderGetSwizzle)(&tb,&r,&g,&b,&a);
        EXPECT("texture builder swizzle round trip", 1, r==c[0] && g==c[1] && b==c[2] && a==c[3]);
    }
    P(nvnTextureBuilderSetDefaults)(&tb);
    EXPECT("texture builder reset retains device", 1, P(nvnTextureBuilderGetDevice)(&tb) == &dev);
    EXPECT("texture builder reset clears storage", 1, P(nvnTextureBuilderGetMemoryPool)(&tb) == NULL && P(nvnTextureBuilderGetMemoryOffset)(&tb) == 0);
    EXPECT("texture builder reset clears packaged data", 1, P(nvnTextureBuilderGetPackagedTextureData)(&tb) == NULL);
    EXPECT("texture builder reset selects depth", NVN_TEXTURE_DEPTH_STENCIL_MODE_DEPTH, P(nvnTextureBuilderGetDepthStencilMode)(&tb));
    NVNtextureSwizzle r=-1,g=-1,b=-1,a=-1; P(nvnTextureBuilderGetSwizzle)(&tb,&r,&g,&b,&a);
    EXPECT("texture builder reset restores RGBA", 1, r==2 && g==3 && b==4 && a==5);
    NVNsamplerBuilder sb = {0}; P(nvnSamplerBuilderSetDevice)(&sb, &dev); P(nvnSamplerBuilderSetDefaults)(&sb);
    EXPECT("sampler builder reset retains device", 1, P(nvnSamplerBuilderGetDevice)(&sb) == &dev);
}

static void pool_access(void) {
    const size_t size=65536; const ptrdiff_t offset=4096;
    uint8_t *mem=mmap(NULL,size,PROT_READ|PROT_WRITE,MAP_ANON|MAP_PRIVATE,-1,0);
    if (mem==MAP_FAILED) abort();
    const int flags[]={NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS, NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED, NVN_MEMORY_POOL_FLAGS_CPU_CACHED};
    NVNmemoryPoolBuilder pb={0}; P(nvnMemoryPoolBuilderSetDevice)(&pb,&dev); P(nvnMemoryPoolBuilderSetDefaults)(&pb);
    P(nvnMemoryPoolBuilderSetStorage)(&pb,mem,size);
    NVNbufferBuilder bb={0}; P(nvnBufferBuilderSetDevice)(&bb,&dev); P(nvnBufferBuilderSetDefaults)(&bb);
    for (unsigned i=0;i<3;i++) {
        NVNmemoryPool pool={0}; NVNbuffer buf={0};
        P(nvnMemoryPoolBuilderSetFlags)(&pb,flags[i]|NVN_MEMORY_POOL_FLAGS_GPU_CACHED);
        EXPECT("mapping test pool initializes",1,P(nvnMemoryPoolInitialize)(&pool,&pb));
        P(nvnBufferBuilderSetStorage)(&bb,&pool,offset,512);
        EXPECT("mapping test buffer initializes",1,P(nvnBufferInitialize)(&buf,&bb));
        EXPECT("pool map respects CPU access",1,P(nvnMemoryPoolMap)(&pool)==(i ? mem : NULL));
        EXPECT("buffer map respects CPU access and offset",1,P(nvnBufferMap)(&buf)==(i ? mem+offset : NULL));
        EXPECT("GPU address survives CPU_NO_ACCESS",(uintptr_t)mem+offset,P(nvnBufferGetAddress)(&buf));
        P(nvnBufferFinalize)(&buf); P(nvnMemoryPoolFinalize)(&pool);
    }
    NVNmemoryPool physical={0}, virtual_pool={0}; NVNbuffer buf;
    P(nvnMemoryPoolBuilderSetFlags)(&pb,NVN_MEMORY_POOL_FLAGS_PHYSICAL|NVN_MEMORY_POOL_FLAGS_CPU_CACHED|NVN_MEMORY_POOL_FLAGS_GPU_NO_ACCESS);
    EXPECT("physical backing pool initializes",1,P(nvnMemoryPoolInitialize)(&physical,&pb));
    EXPECT("physical backing remains CPU-mappable",1,P(nvnMemoryPoolMap)(&physical)==mem);
    P(nvnBufferBuilderSetStorage)(&bb,&physical,offset,512); memset(&buf,0xa5,sizeof buf);
    EXPECT("physical pool cannot directly back a buffer",0,P(nvnBufferInitialize)(&buf,&bb));
    EXPECT("failed physical-buffer init clears object",0,((const buf_t *)&buf)->magic);
    P(nvnMemoryPoolBuilderSetFlags)(&pb,NVN_MEMORY_POOL_FLAGS_VIRTUAL|NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS|NVN_MEMORY_POOL_FLAGS_GPU_CACHED);
    P(nvnMemoryPoolBuilderSetStorage)(&pb,NULL,size);
    EXPECT("virtual address pool initializes",1,P(nvnMemoryPoolInitialize)(&virtual_pool,&pb));
    EXPECT("virtual address range is not a CPU mapping",1,P(nvnMemoryPoolMap)(&virtual_pool)==NULL);
    P(nvnBufferBuilderSetStorage)(&bb,&virtual_pool,offset,512);
    EXPECT("virtual pool can back a buffer",1,P(nvnBufferInitialize)(&buf,&bb));
    EXPECT("unmapped virtual buffer has no CPU mapping",1,P(nvnBufferMap)(&buf)==NULL);
    map_req map={&physical,0,0,size,0,0};
    EXPECT("virtual pool maps physical backing",1,P(nvnMemoryPoolMapVirtual)(&virtual_pool,1,(const NVNmappingRequest *)&map));
    EXPECT("mapped virtual pool still has no CPU mapping",1,P(nvnMemoryPoolMap)(&virtual_pool)==NULL);
    EXPECT("mapped virtual buffer still has no CPU mapping",1,P(nvnBufferMap)(&buf)==NULL);
    EXPECT("virtual mapping does not hide physical CPU mapping",1,P(nvnMemoryPoolMap)(&physical)==mem);
    P(nvnBufferFinalize)(&buf); P(nvnMemoryPoolFinalize)(&virtual_pool); P(nvnMemoryPoolFinalize)(&physical); munmap(mem,size);
}

// A sparse pool's texture read through its page table (hle_nvn.c nvn_sparse_copy): physical pages that follow one another are copied as one run (dm_copy_big), a jump in the
// physical pool starts another, an unmapped page reads 0 and counts as missed; a start and an end inside pages
static void sparse_gather(void) {
    const size_t psize = 1u << 20, vsize = 1u << 20;
    uint8_t *mem = mmap(NULL, psize, PROT_READ|PROT_WRITE, MAP_ANON|MAP_PRIVATE, -1, 0); if (mem == MAP_FAILED) abort();
    for (size_t i = 0; i < psize; i++) mem[i] = (uint8_t)(i * 7 + (i >> 12));
    NVNmemoryPoolBuilder pb = {0}; P(nvnMemoryPoolBuilderSetDevice)(&pb, &dev); P(nvnMemoryPoolBuilderSetDefaults)(&pb);
    NVNmemoryPool physical = {0}, vp = {0};
    P(nvnMemoryPoolBuilderSetFlags)(&pb, NVN_MEMORY_POOL_FLAGS_PHYSICAL|NVN_MEMORY_POOL_FLAGS_CPU_CACHED|NVN_MEMORY_POOL_FLAGS_GPU_NO_ACCESS); P(nvnMemoryPoolBuilderSetStorage)(&pb, mem, psize);
    EXPECT("sparse gather: physical pool", 1, P(nvnMemoryPoolInitialize)(&physical, &pb));
    P(nvnMemoryPoolBuilderSetFlags)(&pb, NVN_MEMORY_POOL_FLAGS_VIRTUAL|NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS|NVN_MEMORY_POOL_FLAGS_GPU_CACHED); P(nvnMemoryPoolBuilderSetStorage)(&pb, NULL, vsize);
    EXPECT("sparse gather: virtual pool", 1, P(nvnMemoryPoolInitialize)(&vp, &pb));
    // virtual 0-192 KB <- physical 64-256 KB (one run), 192-320 KB <- 512-640 KB (a jump), 320-384 KB unmapped, 384-448 KB <- 0-64 KB
    map_req m[3] = {{&physical, 0x10000, 0, 0x30000, 0, 0}, {&physical, 0x80000, 0x30000, 0x20000, 0, 0}, {&physical, 0, 0x60000, 0x10000, 0, 0}};
    EXPECT("sparse gather: mapped", 1, P(nvnMemoryPoolMapVirtual)(&vp, 3, (const NVNmappingRequest *)m));
    EXPECT("sparse gather: a page table", 1, nvn_sparse_pool(&vp));
    uint64_t base = (uint64_t)P(nvnMemoryPoolGetBufferAddress)(&vp), a = base + 0x123, n = 0x70000 - 0x123 - 5;
    uint8_t *want = malloc(n), *got = malloc(n);
    for (uint64_t i = 0; i < n; i++) { uint64_t v = 0x123 + i; want[i] = v < 0x30000 ? mem[0x10000 + v] : v < 0x50000 ? mem[0x80000 + v - 0x30000] : v < 0x60000 ? 0 : mem[v - 0x60000]; }
    for (int pass = 0; pass < 2; pass++) {   // streamed where the CPU can, then memcpy only
        dm_copy_big_force(pass ? 0 : 1); memset(got, 0xEE, n); char line[512]; dm_copy_big_text(line, sizeof line);
        EXPECT("sparse gather: missed bytes = the unmapped page", 0x10000, nvn_sparse_copy(&vp, got, a, n));
        EXPECT("sparse gather: bytes", 0, memcmp(got, want, n));
        EXPECT("sparse gather: two runs of 64 KB or more through dm_copy_big", 1, dm_copy_big_text(line, sizeof line) && strstr(line, "sparse gathers 2, ") != NULL);
    }
    dm_copy_big_force(-1);
    free(want); free(got); P(nvnMemoryPoolFinalize)(&vp); P(nvnMemoryPoolFinalize)(&physical); munmap(mem, psize);
}

// cap_rec_fields walks with a spy (DM_NVN_NQ_BULK's plain op check): whether the walk named an object the queue snapshots
static int g_spy_obj;
static int spy_addr(void *ctx, uint64_t *f, uint64_t len, int w) { (void)ctx; (void)f; (void)len; (void)w; return 1; }
static int spy_objf(void *ctx, int kind, uint64_t *f, uint8_t *payload, uint32_t size) { (void)ctx; (void)f; (void)payload; (void)size; if (kind == CAP_K_PROG || kind == CAP_K_TEX) g_spy_obj = 1; return 1; }
static const cap_ops spy_ops = {spy_addr, spy_objf};
int main(void) {
    // An empty DM_NVN_TSV (set but empty, as an `env NAME=` line or iOS's env.txt can leave it) must count as off: no
    // counting trampolines. nvn_counting caches its answer at the first call, so read it in a child forked before this
    // process's first address lookup; this process's own first call must still see DM_NVN_COUNT=1 for the checks below.
    { pid_t p = fork();
      if (!p) { unsetenv("DM_NVN_COUNT"); setenv("DM_NVN_TSV", "", 1); _exit(nvn_counting() == 0 ? 0 : 1); }
      int st = -1; if (p > 0) waitpid(p, &st, 0);
      EXPECT("empty DM_NVN_TSV: call counts off", 0, WIFEXITED(st) ? WEXITSTATUS(st) : -1); }
    setenv("DM_NVN_COUNT", "1", 1);
    setenv("DM_REPLAY_RT", "1", 1);   // the thread policy lines below name the replay threads (rtw_states)
    setenv("DM_FRAME_WG", "0", 1);   // the frame workgroup off whatever the profile says: t_nvn_framewg checks it on
    {   rt_set_done = dispatch_semaphore_create(0); rt_may_end = dispatch_semaphore_create(0);
        pthread_t th; pthread_create(&th, NULL, rt_acquirer, NULL); dispatch_semaphore_wait(rt_set_done, DISPATCH_TIME_FOREVER);
        mach_port_t self = pthread_mach_thread_np(pthread_self());
        EXPECT("thread policy: the thread it was set on is kept", 1, g_rt_port != 0 && g_rt_port != self && pthread_equal(g_rt_th, th));
        EXPECT("  its name", 0, strcmp(g_rt_name, "0x1001 main thread"));
        EXPECT("  read there, the policy is set", 1, rt_set_on(g_rt_port));
        EXPECT("  read on this other thread (X1.0's line), it is not", 0, rt_set_on(self));
        rt_policy_line(0, 0);   // in effect, read on the main thread; this thread presents
        dispatch_semaphore_signal(rt_may_end); pthread_join(th, NULL);
        int ended = 0;   // the kernel ends the thread a moment after pthread_join returns
        for (int i = 0; i < 200 && !ended; i++) { thread_extended_info_data_t xi; mach_msg_type_number_t xc = THREAD_EXTENDED_INFO_COUNT; ended = thread_info(g_rt_port, THREAD_EXTENDED_INFO, (thread_info_t)&xi, &xc) != KERN_SUCCESS; if (!ended) usleep(5000); }
        EXPECT("  a thread that ended reads as ended, through our own send right", 1, ended);
        rt_policy_line(0, 0);   // unknown (the thread it was set on has ended)
    }
    {   // The replay threads' time-constraint policy: the size, the switch, a thread's declarations
        double v[120], v2[120], P = 16.6667;
        for (int i = 0; i < 120; i++) v[i] = v2[i] = 5; v[7] = 9; v2[7] = 9; v2[42] = 9;
        EXPECT("replay rt: 1-spike rejected (1.20 x p90), 2-spike peak (1.08 x s[n-2]) (us)", 1,
               llround(nvn_rtw_size_ms(v, 120, P) * 1000) == 6000 && llround(nvn_rtw_size_ms(v2, 120, P) * 1000) == 9720);
        for (int i = 0; i < 120; i++) v[i] = i < 12 ? 8.5 : 8;
        EXPECT("  1.20 x p90 over 1.08 x peak (us)", 9600, llround(nvn_rtw_size_ms(v, 120, P) * 1000));
        for (int i = 0; i < 120; i++) v[i] = 15;
        EXPECT("  capped at 0.9 of the period (us)", 15000, llround(nvn_rtw_size_ms(v, 120, P) * 1000));
        for (int i = 0; i < 120; i++) v[i] = 0.1;
        EXPECT("  at least 0.04 of the period (us)", 667, llround(nvn_rtw_size_ms(v, 120, P) * 1000));
        EXPECT("  and 0.65 ms at a short period, 1.25 ms cap at long period (us)", 1,
               llround(nvn_rtw_size_ms(v, 120, 8.3333) * 1000) == 650 && llround(nvn_rtw_size_ms(v, 120, 33.3333) * 1000) == 1250);
        EXPECT("  0.20 of the period before a window is measured (us)", 3333, llround(nvn_rtw_size_ms(NULL, 0, P) * 1000));
        EXPECT("replay rt: DM_REPLAY_RT=1 over a profile without it", 1, replay_rt_mode("1", 0));
        EXPECT("  DM_REPLAY_RT=0 over a profile with it", 0, replay_rt_mode("0", 1));
        EXPECT("  unset or empty: the profile's", 1, replay_rt_mode(NULL, 1) && replay_rt_mode("", 1) && !replay_rt_mode(NULL, 0) && !replay_rt_mode("", 0));
        { const char *src = NULL;
          EXPECT("  iOS default on when profile key unset", 1, replay_rt_pick(NULL, 0, 0, 1, &src) == 1 && !strcmp(src, "the iOS default"));
          EXPECT("  iOS explicit profile off respected", 1, replay_rt_pick(NULL, 0, 1, 1, &src) == 0 && !strcmp(src, "game profile replay_rt"));
          EXPECT("  iOS DM_REPLAY_RT=0 overrides iOS default", 1, replay_rt_pick("0", 0, 0, 1, &src) == 0 && !strcmp(src, "DM_REPLAY_RT"));
          EXPECT("  macOS unset stays off", 1, replay_rt_pick(NULL, 0, 0, 0, &src) == 0);
        }
        if (!strcmp(DM_GAME_ID, "0400486024DEC000")) EXPECT("  Ocarina of Time's profile sets replay_rt", 1, DM_GAME_REPLAY_RT);
        EXPECT("  this run's switch", 1, nvn_replay_rt());
        EXPECT("frame wg: DM_FRAME_WG=1 over a profile without it", 1, frame_wg_mode("1", 0));
        EXPECT("  DM_FRAME_WG=0 over a profile with it", 0, frame_wg_mode("0", 1));
        EXPECT("  unset or empty: the profile's", 1, frame_wg_mode(NULL, 1) && frame_wg_mode("", 1) && !frame_wg_mode(NULL, 0) && !frame_wg_mode("", 0));
        { const char *src = NULL;
          EXPECT("  iOS default on when profile key unset", 1, frame_wg_pick(NULL, 0, 0, 1, &src) == 1 && !strcmp(src, "the iOS default"));
          EXPECT("  iOS explicit profile off respected", 1, frame_wg_pick(NULL, 0, 1, 1, &src) == 0 && !strcmp(src, "game profile frame_wg"));
          EXPECT("  iOS DM_FRAME_WG=0 overrides iOS default", 1, frame_wg_pick("0", 0, 0, 1, &src) == 0 && !strcmp(src, "DM_FRAME_WG"));
          EXPECT("  macOS unset stays off", 1, frame_wg_pick(NULL, 0, 0, 0, &src) == 0);
        }
        EXPECT("  DM_FRAME_WG=0 in this run: off", 0, frame_wg_on());
        EXPECT("  no tick before a window gave a period", 0, (nvn_rtw_tick(&rtw_test, 5), rtw_test.started));
        atomic_store(&g_rt_frame_ns, 16666667ull);
        pthread_t th; pthread_create(&th, NULL, rtw_thread, NULL); dispatch_semaphore_wait(rt_set_done, DISPATCH_TIME_FOREVER);
        EXPECT("  its first tick declares 0.20 of the period (us)", 3333, llround(rtw_first_ms * 1000));
        EXPECT("  a frame that goes back is ignored", 1, rtw_back_ignored);
        EXPECT("  120 frames of 0.3 ms: sized to the floor (us)", 667, llround(rtw_floor_ms * 1000));
        EXPECT("  none of them past the declaration", 0, rtw_over_floor);
        EXPECT("  1 overrun holds floor; 2 consecutive 3 ms overruns raise to 1.1 x it", 1,
               rtw_single_ms == rtw_floor_ms && rtw_step_ms >= rtw_step_per * 1.1 - 0.05 && rtw_step_ms <= rtw_step_per * 1.1 + 0.05 && rtw_step_ms > 3.2);
        EXPECT("  and both counted", 2, rtw_over_step);
        EXPECT("  the window holding both keeps the elevated size", 1, rtw_kept_ms >= 3.1 && rtw_kept_ms <= rtw_step_ms + 0.05);
        EXPECT("  adaptive window decay lowers it back to the floor (us)", 667, llround(rtw_test.comp_ms * 1000));
        EXPECT("  set on that thread, read through its own port", 1, rtw_test.port && rt_set_on(rtw_test.port) == 1);
        EXPECT("  registered for the policy line", 1, g_nrtw == 1 && g_rtw[0] == &rtw_test);
        char st[512]; rtw_states(st, sizeof st);
        EXPECT("  the line says it is in effect", 1, strstr(st, "NVN queue replay real-time computation 0.67 ms / period 16.67 ms, in effect") != NULL);
        EXPECT("  and counts the frames past it", 1, strstr(st, "(policy 2), 2 frames past it since the last line") != NULL);
        rtw_states(st, sizeof st);
        EXPECT("  once: the next line counts none", 1, strstr(st, ", 0 frames past it since the last line") != NULL);
        rt_policy_line(0, 0);
        dispatch_semaphore_signal(rt_may_end); pthread_join(th, NULL);
        int ended = 0; for (int i = 0; i < 200 && !ended; i++) { rtw_states(st, sizeof st); ended = strstr(st, "unknown (the thread has ended)") != NULL; if (!ended) usleep(5000); }
        EXPECT("  a replay thread that ended reads as ended", 1, ended);
        pthread_mutex_lock(&g_rt_mu); g_nrtw = 0; pthread_mutex_unlock(&g_rt_mu); atomic_store(&g_rt_frame_ns, 0);
    }   // the call-count checks below need the counting trampolines (off by default)
    {   // A missing control section must not publish uninitialized bytes or poison a serial's key cache.
        uint8_t control[0x880] = {0}, key[8];
        const uint8_t expected[8] = {0x56, 0x26, 0xd9, 0xa8, 0xf1, 0xd7, 0x36, 0x4b}; // SHA-256 of 0x880 zero bytes
        prog_t p = {.nstage=1};
        for (int cached = 0; cached < 2; cached++) {
            p.serial = cached ? nvn_new_serial() : 0; p.sd[0].control = NULL;
            memset(key, 0xa5, sizeof key);
            EXPECT("missing shader control has no key", 0, prog_key(&p, 0, key));
            EXPECT("a failed key leaves the output untouched", 0xa5, key[0]);
            p.sd[0].control = control;
            EXPECT("supplying control after failure hashes it", 1, prog_key(&p, 0, key));
            EXPECT("a failed key was not cached as zero", 0, memcmp(key, expected, sizeof key));
        }
    }
    {   // Shader bytes the CPU cannot read are not keyed (keys_hash; ported from S2Arm 2ec0fcea, aad3c740): no fault, no key, the stage reported missing
        size_t pg = (size_t)getpagesize();
        uint8_t *m = mmap(NULL, 3 * pg, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0); if (m == MAP_FAILED) abort();
        uint8_t *ctl = m, *code = m + pg; uint32_t ncode = 64; memset(ctl, 0, 0x880); memcpy(ctl + 0x704, &ncode, 4); memset(code, 0x3c, 64);
        uint8_t key[8], good[8];
        prog_t p = {.nstage = 1}; p.sd[0].control = ctl; p.sd[0].data = (uint64_t)(uintptr_t)code;
        EXPECT("readable control and code: keyed", 1, prog_key(&p, 0, good));
        p.sd[0].data = 0x100;   // a finalized buffer's address 0 plus 0x100
        EXPECT("a code area at 0x100: no key, no fault", 0, prog_key(&p, 0, key));
        p.sd[0].data = (uint64_t)(uintptr_t)(m + 2 * pg); mprotect(m + 2 * pg, pg, PROT_NONE);
        EXPECT("a code area on a page without access: no key, no fault", 0, prog_key(&p, 0, key));
        p.sd[0].data = (uint64_t)(uintptr_t)code; mprotect(ctl, pg, PROT_NONE);
        EXPECT("a control section without access: no key, no fault", 0, prog_key(&p, 0, key));
        mprotect(ctl, pg, PROT_READ | PROT_WRITE);
        EXPECT("readable again: the same key", 1, prog_key(&p, 0, key) && !memcmp(key, good, 8));
        munmap(m, 3 * pg);
    }
    {   // Finalize and flushes of objects never initialized, or finalized twice (ported from S2Arm 120d56ff, 81f4a9b8): nothing read through their fields, no fault
        NVNbuffer buf; NVNmemoryPool pool; memset(&buf, 0xa5, sizeof buf); memset(&pool, 0xa5, sizeof pool);
        h_nvnBufferFlushMappedRange(&buf, 0, 64); h_nvnMemoryPoolFlushMappedRange(&pool, 0, 64);
        h_nvnMemoryPoolFinalize(&pool); h_nvnMemoryPoolFinalize(&pool);
        EXPECT("flushes and Finalize of uninitialized objects: no fault", 1, 1);
        uint8_t *mem = aligned_alloc(4096, 65536); memset(mem, 0, 65536);
        NVNmemoryPoolBuilder pb; h_nvnMemoryPoolBuilderSetDefaults(&pb); h_nvnMemoryPoolBuilderSetDevice(&pb, &dev);
        h_nvnMemoryPoolBuilderSetStorage(&pb, mem, 65536); h_nvnMemoryPoolBuilderSetFlags(&pb, NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED);
        EXPECT("a pool initializes", 1, h_nvnMemoryPoolInitialize(&pool, &pb));
        h_nvnMemoryPoolFinalize(&pool);
        EXPECT("finalized: its magic is gone", 0, ((pool_t *)&pool)->magic);
        h_nvnMemoryPoolFinalize(&pool); h_nvnMemoryPoolFlushMappedRange(&pool, 0, 64);
        EXPECT("a second Finalize and a flush after it: no fault", 1, 1);
        free(mem);
    }
    {   // A null pool asked for its flags, size, address or mapping (ported from S2Arm 05b91f86c): 0 / NULL, nothing read; a buffer in a null pool is refused
        EXPECT("null pool: flags 0", 0, (int)h_nvnMemoryPoolGetFlags(NULL));
        EXPECT("null pool: size 0", 0, (int)h_nvnMemoryPoolGetSize(NULL));
        EXPECT("null pool: buffer address 0", 1, h_nvnMemoryPoolGetBufferAddress(NULL) == 0);
        EXPECT("null pool: no mapping", 1, h_nvnMemoryPoolMap(NULL) == NULL);
        NVNbufferBuilder bb; h_nvnBufferBuilderSetDefaults(&bb); h_nvnBufferBuilderSetDevice(&bb, &dev); h_nvnBufferBuilderSetStorage(&bb, NULL, 0, 0x170);
        NVNbuffer nb; EXPECT("null pool: BufferInitialize refuses", 0, h_nvnBufferInitialize(&nb, &bb));
    }
    // Engine-native limiters have no FPS state page. Their launcher cap must
    // still pace presents and select the display-link rate in display mode.
    { win_t w={.interval=1};nvn_present_config(60,1);dm_fps_state=NULL;
      setenv("DM_FPS_TARGET","30",1);g_present_cap=-1;
      EXPECT("native 30 cap: display interval",2,present_itv(&w));
      EXPECT("native 30 cap: period ns",33333333,present_period(&w));
      EXPECT("native 30 cap: display-link target",30,nvn_game_fps());
      EXPECT("native cap does not enable frame-step stubs",0,fstep_on());
      setenv("DM_FPS_TARGET","60",1);g_present_cap=-1;
      EXPECT("native 60 cap: period ns",16666666,present_period(&w));
      EXPECT("native 60 cap: display-link target",60,nvn_game_fps());
      setenv("DM_FPS_TARGET","0",1);g_present_cap=-1;w.interval=2;
      EXPECT("no cap preserves display pacing",1,present_itv(&w));
      EXPECT("display mode: the game reads back the interval the window presents at",1,window_interval(&w));
      setenv("DM_FPS_TARGET","30",1);g_present_cap=-1;
      EXPECT("display mode under a 30 cap: the game reads back 2",2,window_interval(&w));
      setenv("DM_FPS_TARGET","0",1);g_present_cap=-1;nvn_present_config(60,0);
      EXPECT("no cap preserves game pacing",2,present_itv(&w));
      EXPECT("game mode: the game reads back the interval it set",2,window_interval(&w));
      // the 30 Hz link only for even intervals: interval 3 (20 fps) has no whole number of 30 Hz ticks and stays on the 60 Hz link
      w.interval=1;present_period(&w);w.interval=2;present_period(&w);g_itv2_since=(now_ns()-2000000000ull)|1;
      EXPECT("interval 2 held a second: 30 Hz link",30,nvn_game_fps());
      w.interval=3;present_period(&w);
      EXPECT("interval 3: 60 Hz link",60,nvn_game_fps());
      w.interval=4;present_period(&w);g_itv2_since=(now_ns()-2000000000ull)|1;
      EXPECT("interval 4 held a second: 30 Hz link",30,nvn_game_fps());
      w.interval=2;present_period(&w);
      EXPECT("4 to 2 keeps the run",30,nvn_game_fps());
      w.interval=3;present_period(&w);w.interval=2;present_period(&w);
      EXPECT("back to 2 from 3 waits a second again",60,nvn_game_fps());
      _Alignas(8) uint8_t state[64]={0};float cap=60;memcpy(state,&cap,4);dm_fps_state=state;
      EXPECT("stub state takes precedence over env",60,fps_present_cap());
      *(uint32_t *)(state+4)=1;
      EXPECT("the state page's movie flag is the host's copy, not read for the cap",60,fps_present_cap());
      *(uint32_t *)(state+4)=0;
      // a page in ticks of 1/120 s (+0x38 120, a FRAME_STEP_120 stub; headless: no window): 40 fps is 3 ticks, 25 ms; 60 and 30 are 2 and 4 ticks (upstream 5fc927d5e)
      uint32_t unit=120;memcpy(state+FSTEP_UNIT_OFF,&unit,4);nvn_present_config(120,0);w.interval=1;
      cap=40;memcpy(state,&cap,4);
      EXPECT("ticks 40: present cap",40,fps_present_cap());
      EXPECT("ticks 40: three ticks a frame",3,present_itv(&w));
      EXPECT("ticks 40: period ns",25000000,present_period(&w));
      EXPECT("ticks 40: display-link target",40,nvn_game_fps());
      EXPECT("ticks 40: graphics layer's target (statistics, link)",40,mtl_fps_target());
      cap=60;memcpy(state,&cap,4);
      EXPECT("ticks 60: two ticks a frame",2,present_itv(&w));
      EXPECT("ticks 60: period ns",16666666,present_period(&w));
      EXPECT("ticks 60: graphics layer's target",60,mtl_fps_target());
      cap=30;memcpy(state,&cap,4);
      EXPECT("ticks 30: four ticks a frame",4,present_itv(&w));
      EXPECT("ticks 30: graphics layer's target",30,mtl_fps_target());
      unit=0;memcpy(state+FSTEP_UNIT_OFF,&unit,4);
      dm_fps_state=NULL;unsetenv("DM_FPS_TARGET");g_present_cap=-1;nvn_present_config(0,0);
    }
    // No frame step page and no engine limiter the host writes (a main the profile's
    // stubs or limiter rows do not know): nothing makes the game follow the cap, so
    // presentation keeps the game's own interval (Tears of the Kingdom 1.4.2 at 2x).
    { win_t w={.interval=2};nvn_present_config(60,0);dm_fps_state=NULL;g_engine_stub=0;
      setenv("DM_FPS_TARGET","60",1);g_present_cap=-1;
      EXPECT("no limiter: the 60 cap is not applied",0,fps_present_cap());
      EXPECT("no limiter: the game's present interval stays",2,present_itv(&w));
      setenv("DM_FPS_TARGET","30",1);g_present_cap=-1;w.interval=1;
      EXPECT("no limiter: the 30 cap is not applied",1,present_itv(&w));
      _Alignas(8) uint8_t state[64]={0};float cap=60;memcpy(state,&cap,4);dm_fps_state=state;
      EXPECT("a frame step page needs no limiter",60,fps_present_cap());
      dm_fps_state=NULL;unsetenv("DM_FPS_TARGET");g_present_cap=-1;g_engine_stub=1;nvn_present_config(0,0);
    }
    // Display mode with no engine limiter (Red Dead Redemption: interval 2 set once, steps by time): the cap is the present interval alone
    { win_t w={.interval=2};nvn_present_config(60,1);dm_fps_state=NULL;g_engine_stub=0;
      setenv("DM_FPS_TARGET","60",1);g_present_cap=-1;
      EXPECT("display mode, no limiter: the 60 cap is applied",60,fps_present_cap());
      EXPECT("display mode, no limiter: one vsync a frame",1,present_itv(&w));
      EXPECT("display mode, no limiter: the game reads back 1",1,window_interval(&w));
      setenv("DM_FPS_TARGET","30",1);g_present_cap=-1;
      EXPECT("display mode, no limiter: the 30 cap is applied",30,fps_present_cap());
      EXPECT("display mode, no limiter: two vsyncs a frame",2,present_itv(&w));
      EXPECT("display mode, no limiter: 30 Hz display-link target",30,nvn_game_fps());
      setenv("DM_FPS_TARGET","0",1);g_present_cap=-1;
      EXPECT("display mode, no limiter, no cap: one frame per tick",1,present_itv(&w));
      nvn_present_config(-1,0);setenv("DM_PRESENT_INTERVAL","display",1);setenv("DM_FPS_TARGET","30",1);g_present_cap=-1;
      EXPECT("the cap asked for before the window's first interval: display mode from the environment",30,fps_present_cap());
      unsetenv("DM_PRESENT_INTERVAL");unsetenv("DM_FPS_TARGET");g_present_cap=-1;g_engine_stub=1;nvn_present_config(0,0);
    }
    crash_install();   // the same SIGSEGV / SIGBUS handling as production (the page-fault hook is dispatched from within it)
    // 1. Bootstrap address lookup: bootstrap gets GetProcAddress, then uses it to get all the names
    PFNNVNBOOTSTRAPLOADERPROC boot = (PFNNVNBOOTSTRAPLOADERPROC)h_nvnBootstrapLoader;
    gpa = (PFNNVNDEVICEGETPROCADDRESSPROC)boot("nvnDeviceGetProcAddress");
    EXPECT("bootstrap GetProcAddress is non-null", 1, gpa != NULL);
    int nonnull = 0; for (unsigned i = 0; i < NVN_NFUNC; i++) nonnull += gpa(NULL, nvn_names[i]) != NULL;
    EXPECT("every name in the name table resolves (NVN_NFUNC)", NVN_NFUNC, nonnull);   // used to be hard-coded 523 and kept failing once the name table grew to 536
    EXPECT("unknown name resolves to null", 0, gpa(NULL, "nvnNoSuchFunction") != NULL);

    // 2. Device
    NVNdeviceBuilder db; P(nvnDeviceBuilderSetDefaults)(&db); P(nvnDeviceBuilderSetFlags)(&db, 0);
    EXPECT("DeviceInitialize succeeds", 1, P(nvnDeviceInitialize)(&dev, &db));
    int v; P(nvnDeviceGetInteger)(&dev, NVN_DEVICE_INFO_UNIFORM_BUFFER_ALIGNMENT, &v);
    EXPECT("uniform buffer alignment (256 measured on X1)", 256, v);
    P(nvnDeviceGetInteger)(&dev, NVN_DEVICE_INFO_TEXTURE_DESCRIPTOR_SIZE, &v); EXPECT("texture descriptor size (32)", 32, v);
    P(nvnDeviceGetInteger)(&dev, NVN_DEVICE_INFO_QUEUE_COMMAND_MEMORY_MIN_SIZE, &v); EXPECT("queue command memory minimum (65536)", 65536, v);
    // Precompiled shaders need not match the linked SDK: ASTRAL CHAIN (SDK 6.4)
    // ships GPU code 1.15. Advertise the translator's supported range even with no SDK.
    P(nvnDeviceGetInteger)(&dev, (NVNdeviceInfo)0x2E, &v); EXPECT("newest GPU code major", 1, v);
    P(nvnDeviceGetInteger)(&dev, (NVNdeviceInfo)0x30, &v); EXPECT("newest GPU code minor", 16, v);
    P(nvnDeviceGetInteger)(&dev, (NVNdeviceInfo)0x2F, &v); EXPECT("oldest GPU code major", 1, v);
    P(nvnDeviceGetInteger)(&dev, (NVNdeviceInfo)0x31, &v); EXPECT("oldest GPU code minor", 5, v);
    // The X1 driver's own constants past the measured table (SDK 19.3's sdk): Frostpunk sizes a 32-slot binding table per stage to min(separate textures, separate samplers) and clears that
    // many slots every frame, so 4096 samplers ran it past its end; the rest answered 0 with a red line before
    P(nvnDeviceGetInteger)(&dev, NVN_DEVICE_INFO_SEPARATE_TEXTURE_BINDINGS_PER_STAGE, &v); EXPECT("separate texture bindings per stage (128 measured on X1)", 128, v);
    P(nvnDeviceGetInteger)(&dev, NVN_DEVICE_INFO_SEPARATE_SAMPLER_BINDINGS_PER_STAGE, &v); EXPECT("separate sampler bindings per stage (32, the driver's)", 32, v);
    P(nvnDeviceGetInteger)(&dev, (NVNdeviceInfo)0x60, &v); EXPECT("X1 item 0x60 (65535, the driver's)", 65535, v);
    P(nvnDeviceGetInteger)(&dev, (NVNdeviceInfo)0x67, &v); EXPECT("X1 item 0x67, shader code alignment (256)", 256, v);
    P(nvnDeviceGetInteger)(&dev, (NVNdeviceInfo)0x68, &v); EXPECT("X1 item 0x68 (16383, the driver's last)", 16383, v);
    P(nvnDeviceGetInteger)(&dev, (NVNdeviceInfo)0x62, &v); EXPECT("X1 item 0x62 (32: the driver's table, the device's value read at init)", 32, v);
    v = -1; P(nvnDeviceGetInteger)(&dev, (NVNdeviceInfo)0x69, &v); EXPECT("X1 items past 0x68 answer 0", 0, v);
    native_defaults(); builder_queries(); pool_access(); sparse_gather();
    // The Switch 2 table (NVN2's own constants: the newest seen, SDK 21.4.4's, as an older sdk's own switch answers its older versions through dm_sdk_nvn2_item): its GPU code range and Ampere's limits, the host's 16 vertex slots, and the run-time items
    EXPECT("NVN2: API 231.39", 231 * 100 + 39, g_devinfo2[0] * 100 + g_devinfo2[1]);
    EXPECT("NVN2: GPU code 201.0 to 201.20", 1, g_devinfo2[0x2E] == 201 && g_devinfo2[0x30] == 20 && g_devinfo2[0x2F] == 201 && g_devinfo2[0x31] == 0);
    EXPECT("NVN2: 1,024 compute threads, an unbounded dispatch width", 1, g_devinfo2[0x1F] == 1024 && g_devinfo2[0x20] == 2147483647);
    EXPECT("NVN2: the host's 16 vertex bindings, not Ampere's 32, and its 32 attributes", 1, g_devinfo2[0x06] == 16 && g_devinfo2[0x0E] == 32);
    EXPECT("NVN2: the memory pool page size is read at run time", DEVINFO_RT, g_devinfo2[NVN_DEVICE_INFO_MEMORY_POOL_PAGE_SIZE]);
    EXPECT("NVN2: items up to 0xA9", 0xAA, (int)(sizeof g_devinfo2 / sizeof *g_devinfo2));

    {   // upstream #872: renderer setup reads its builder back through the exported NVN ABI.
        NVNsamplerBuilder builders[2] = {0};
        for (int i = 0; i < 2; i++) P(nvnSamplerBuilderSetDefaults)(&builders[i]);
        const float border[4] = {-0.25f, 0.5f, 0.75f, 1.f};
        P(nvnSamplerBuilderSetLodBias)(&builders[0], -2.25f);
        P(nvnSamplerBuilderSetCompare)(&builders[0], NVN_COMPARE_MODE_COMPARE_R_TO_TEXTURE, NVN_COMPARE_FUNC_GEQUAL);
        P(nvnSamplerBuilderSetBorderColor)(&builders[0], border);
        P(nvnSamplerBuilderSetMaxAnisotropy)(&builders[0], 8.f);
        P(nvnSamplerBuilderSetReductionFilter)(&builders[0], NVN_SAMPLER_REDUCTION_MAX);
        // Query a changed builder, an independent default builder, then the changed one after SetDefaults. Expected values do not read host state.
        for (int i = 0; i < 3; i++) {
            if (i == 2) P(nvnSamplerBuilderSetDefaults)(&builders[0]);
            const NVNsamplerBuilder *b = &builders[i == 1];
            NVNcompareMode mode = NVN_COMPARE_MODE_LARGE;
            NVNcompareFunc func = NVN_COMPARE_FUNC_LARGE;
            float color[6] = {13.f, 17.f, 19.f, 23.f, 29.f, 31.f};
            const float want[6] = {13.f, i ? 0.f : -0.25f, i ? 0.f : 0.5f, i ? 0.f : 0.75f, i ? 0.f : 1.f, 31.f};
            EXPECT("builder LOD bias returned in float register", 1, P(nvnSamplerBuilderGetLodBias)(b) == (i ? 0.f : -2.25f));
            P(nvnSamplerBuilderGetCompare)(b, &mode, &func);
            EXPECT("builder compare mode written to caller", i ? NVN_COMPARE_MODE_NONE : NVN_COMPARE_MODE_COMPARE_R_TO_TEXTURE, mode);
            EXPECT("builder compare function written to caller", i ? NVN_COMPARE_FUNC_LESS : NVN_COMPARE_FUNC_GEQUAL, func);
            P(nvnSamplerBuilderGetBorderColor)(b, color + 1);
            int equal = 1; for (int j = 0; j < 6; j++) if (color[j] != want[j]) equal = 0;
            EXPECT("builder border writes exactly four floats", 1, equal);
            EXPECT("builder anisotropy returned in float register", 1, P(nvnSamplerBuilderGetMaxAnisotropy)(b) == (i ? 1.f : 8.f));
            EXPECT("builder reduction returned as enum", i ? NVN_SAMPLER_REDUCTION_AVERAGE : NVN_SAMPLER_REDUCTION_MAX, P(nvnSamplerBuilderGetReductionFilter)(b));
        }
    }

    NVNsamplerBuilder sb; NVNsampler sampler;
    P(nvnSamplerBuilderSetDefaults)(&sb);
    const uint32_t opaque_black[4] = {0, 0, 0, 1};
    P(nvnSamplerBuilderSetBorderColorui)(&sb, opaque_black);
    P(nvnSamplerInitialize)(&sampler, &sb);
    EXPECT("unsigned integer border alpha is numeric", 1, ((samp_t *)&sampler)->p.border[3] == 1.f);
    P(nvnSamplerFinalize)(&sampler);
    const int opaque_white[4] = {1, 1, 1, 1};
    P(nvnSamplerBuilderSetBorderColori)(&sb, opaque_white);
    P(nvnSamplerInitialize)(&sampler, &sb);
    EXPECT("signed integer border RGB is numeric", 1, ((samp_t *)&sampler)->p.border[0] == 1.f && ((samp_t *)&sampler)->p.border[2] == 1.f);
    P(nvnSamplerFinalize)(&sampler);
    {   // Games tell samplers apart by their bytes from 8 on: Super Mario Odyssey's sampler cache keys entries by a CRC-16 (polynomial 0xA001) of them alone (nvn_obj.h samp_t)
        NVNsampler s2;
        #define SAMP_CRC(s) crc16_a001((const uint8_t *)&(s) + 8, sizeof(NVNsampler) - 8)
        P(nvnSamplerBuilderSetDefaults)(&sb);
        memset(&sampler, 0xA5, sizeof sampler); memset(&s2, 0x5A, sizeof s2);   // object memory with different old bytes
        P(nvnSamplerInitialize)(&sampler, &sb); P(nvnSamplerInitialize)(&s2, &sb);
        EXPECT("equal samplers: equal bytes from 8 on", 1, !memcmp((const uint8_t *)&sampler + 8, (const uint8_t *)&s2 + 8, sizeof sampler - 8));
        uint16_t base = SAMP_CRC(s2);   // the same object for the base and the changes, so only the state differs
        P(nvnSamplerBuilderSetMinMagFilter)(&sb, NVN_MIN_FILTER_NEAREST, NVN_MAG_FILTER_NEAREST); P(nvnSamplerInitialize)(&s2, &sb);
        EXPECT("filter alone changes the bytes from 8 on", 1, SAMP_CRC(s2) != base);
        P(nvnSamplerBuilderSetDefaults)(&sb); P(nvnSamplerBuilderSetWrapMode)(&sb, NVN_WRAP_MODE_CLAMP_TO_EDGE, NVN_WRAP_MODE_MIRRORED_REPEAT, NVN_WRAP_MODE_REPEAT);
        P(nvnSamplerInitialize)(&s2, &sb);
        EXPECT("wrap alone changes the bytes from 8 on", 1, SAMP_CRC(s2) != base);
        #undef SAMP_CRC
        P(nvnSamplerFinalize)(&sampler); P(nvnSamplerFinalize)(&s2);
    }

    // 3. Memory pool: GPU address = the storage address given by the game
    static uint8_t poolmem[1 << 20] __attribute__((aligned(4096)));
    NVNmemoryPoolBuilder pb; NVNmemoryPool pool;
    P(nvnMemoryPoolBuilderSetDevice)(&pb, &dev); P(nvnMemoryPoolBuilderSetDefaults)(&pb);
    P(nvnMemoryPoolBuilderSetStorage)(&pb, poolmem, sizeof poolmem); P(nvnMemoryPoolBuilderSetFlags)(&pb, 0x24);
    EXPECT("MemoryPoolInitialize succeeds", 1, P(nvnMemoryPoolInitialize)(&pool, &pb));
    EXPECT("pool GPU address = storage address", (long long)(uintptr_t)poolmem, P(nvnMemoryPoolGetBufferAddress)(&pool));

    // Engines may retarget a ring buffer with raw stores instead of SetStorage.
    // These SDK offsets come from the guest writes reported in issue #723;
    // deliberately do not use buf_t or its offsets to construct the writes.
    {
        NVNbufferBuilder bb = {0};
        struct { uint64_t before; NVNbuffer buffer; uint64_t after; } guarded = {
            .before = UINT64_C(0x1122334455667788), .after = UINT64_C(0x8877665544332211)
        };
        NVNbuffer *buffer = &guarded.buffer;
        P(nvnBufferBuilderSetDevice)(&bb, &dev); P(nvnBufferBuilderSetDefaults)(&bb);
        P(nvnBufferBuilderSetStorage)(&bb, &pool, 0x100, 0x200);
        EXPECT("ring buffer initializes", 1, P(nvnBufferInitialize)(buffer, &bb));
        EXPECT("initial buffer address", (uintptr_t)poolmem + 0x100, P(nvnBufferGetAddress)(buffer));
        EXPECT("initial buffer size", 0x200, P(nvnBufferGetSize)(buffer));
        uint64_t initial_offset, initial_size;
        memcpy(&initial_offset, (uint8_t *)buffer + 0x18, 8);
        memcpy(&initial_size, (uint8_t *)buffer + 0x20, 8);
        EXPECT("initialized guest offset field", 0x100, initial_offset);
        EXPECT("initialized guest size field", 0x200, initial_size);
        const struct { uint64_t offset, size; } allocations[] = {{0x4000, 0x100}, {0x8000, 0x300}, {0, 0}};
        for (unsigned i = 0; i < sizeof allocations / sizeof allocations[0]; i++) {
            memcpy((uint8_t *)buffer + 0x18, &allocations[i].offset, 8);
            memcpy((uint8_t *)buffer + 0x20, &allocations[i].size, 8);
            EXPECT("guest ring store changes address", (uintptr_t)poolmem + allocations[i].offset, P(nvnBufferGetAddress)(buffer));
            EXPECT("guest ring store changes map", (uintptr_t)poolmem + allocations[i].offset, (uintptr_t)P(nvnBufferMap)(buffer));
            EXPECT("guest ring store changes offset", allocations[i].offset, P(nvnBufferGetMemoryOffset)(buffer));
            EXPECT("guest ring store changes size", allocations[i].size, P(nvnBufferGetSize)(buffer));
            EXPECT("guest ring store preserves pool", (uintptr_t)&pool, (uintptr_t)P(nvnBufferGetMemoryPool)(buffer));
        }
        EXPECT("ring stores preserve builder offset", 0x100, P(nvnBufferBuilderGetMemoryOffset)(&bb));
        EXPECT("ring stores preserve builder size", 0x200, P(nvnBufferBuilderGetSize)(&bb));
        P(nvnBufferFinalize)(buffer);
        EXPECT("buffer leaves preceding object intact", UINT64_C(0x1122334455667788), guarded.before);
        EXPECT("buffer leaves following object intact", UINT64_C(0x8877665544332211), guarded.after);

        static uint8_t private_mem[4096] __attribute__((aligned(4096)));
        NVNmemoryPoolBuilder private_pb = {0}; NVNmemoryPool private_pool;
        P(nvnMemoryPoolBuilderSetDevice)(&private_pb, &dev); P(nvnMemoryPoolBuilderSetDefaults)(&private_pb);
        P(nvnMemoryPoolBuilderSetStorage)(&private_pb, private_mem, sizeof private_mem);
        P(nvnMemoryPoolBuilderSetFlags)(&private_pb, NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED);
        EXPECT("GPU-only pool initializes", 1, P(nvnMemoryPoolInitialize)(&private_pool, &private_pb));
        P(nvnBufferBuilderSetStorage)(&bb, &private_pool, 0x100, 0x200);
        EXPECT("GPU-only buffer initializes", 1, P(nvnBufferInitialize)(buffer, &bb));
        uint64_t offset = 0x400, size = 0x80;
        memcpy((uint8_t *)buffer + 0x18, &offset, 8); memcpy((uint8_t *)buffer + 0x20, &size, 8);
        EXPECT("GPU-only retargeted address", (uintptr_t)private_mem + 0x400, P(nvnBufferGetAddress)(buffer));
        EXPECT("GPU-only retargeted size", 0x80, P(nvnBufferGetSize)(buffer));
        EXPECT("GPU-only buffer stays unmappable", 0, (uintptr_t)P(nvnBufferMap)(buffer));
        P(nvnBufferFinalize)(buffer); P(nvnMemoryPoolFinalize)(&private_pool);
    }

    // 4. Texture storage size (block-linear: GOB = 64 B × 8 rows; block height from the GOB count of "height × 1.5": ≥16→16, ≥8→8 ...)
    //    256×256 RGBA8: 1024 B per row = 16 GOBs; height 256 rows = 32 GOB rows, block height 16 GOBs → 2 blocks; 16×2×(512×16) = 262144
    size_t al; EXPECT("256x256 RGBA8 size", 262144, tex_size(NVN_FORMAT_RGBA8, 256, 256, 0, &al));
    EXPECT("block-linear alignment", 512, al);
    //    100×100 RGBA8: 400 B → 7 GOBs wide; height 100 → 13 GOB rows, ×1.5 = 150 rows = 19 GOBs → block height 16 → 1 block; 7×1×8192 = 57344
    EXPECT("100x100 RGBA8 size", 57344, tex_size(NVN_FORMAT_RGBA8, 100, 100, 0, NULL));
    //    128×128 DXT1: 32×32 blocks, 8 B/block → 256 B = 4 GOBs wide; 32 rows → ×1.5 = 48 rows = 6 GOBs → block height 4 → 4 GOB rows = 1 block; 4×1×2048 = 8192
    EXPECT("128x128 DXT1 size", 8192, tex_size(NVN_FORMAT_RGBA_DXT1, 128, 128, 0, NULL));
    //    LINEAR 100×100 RGBA8: row pitch 400 aligned to 32 = 416; 416×100 = 41600, aligned to 32
    EXPECT("linear 100x100 RGBA8 size", 41600, tex_size(NVN_FORMAT_RGBA8, 100, 100, NVN_TEXTURE_FLAGS_LINEAR, &al));
    EXPECT("linear alignment", 32, al);
    // A cube array's depth counts layer-faces, as in OpenGL: 12 = two cubes, the size of a 12-layer 2D array (it used to be read as 12 cubes, six times the storage)
    EXPECT("64x64 RGBA8 cube array of depth 12 = 2D array of 12 layers", tex_size3(NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA8, 64, 64, 12),
           tex_size3(NVN_TEXTURE_TARGET_CUBEMAP_ARRAY, NVN_FORMAT_RGBA8, 64, 64, 12));

    // A channel change on the same storage must survive the game's descriptor
    // deduplication. Exercise the public builder/init/compare API, including
    // default versus explicitly specified identity channel selection.
    {
        NVNtextureBuilder tb; NVNtexture original = {0}, replacement = {0};
        P(nvnTextureBuilderSetDevice)(&tb, &dev); P(nvnTextureBuilderSetDefaults)(&tb);
        NVNtextureSwizzle swz[4] = {0};
        P(nvnTextureBuilderGetSwizzle)(&tb, &swz[0], &swz[1], &swz[2], &swz[3]);
        EXPECT("TextureBuilderGetSwizzle default identity", 1, swz[0] == 2 && swz[1] == 3 && swz[2] == 4 && swz[3] == 5);
        P(nvnTextureBuilderSetSize2D)(&tb, 4, 4);
        P(nvnTextureBuilderSetFormat)(&tb, NVN_FORMAT_R8);
        P(nvnTextureBuilderSetStorage)(&tb, &pool, 0);
        P(nvnTextureInitialize)(&original, &tb);
        P(nvnTextureBuilderSetSwizzle)(&tb, 2, 3, 4, 5);
        P(nvnTextureInitialize)(&replacement, &tb);
        EXPECT("TextureCompare implicit/explicit identity", 1, P(nvnTextureCompare)(&original, &replacement));
        P(nvnTextureFinalize)(&replacement);
        P(nvnTextureBuilderSetSwizzle)(&tb, 1, 1, 1, 2);
        P(nvnTextureBuilderGetSwizzle)(&tb, &swz[0], &swz[1], &swz[2], &swz[3]);
        EXPECT("TextureBuilderGetSwizzle reads what was set", 1, swz[0] == 1 && swz[1] == 1 && swz[2] == 1 && swz[3] == 2);
        P(nvnTextureInitialize)(&replacement, &tb);
        EXPECT("TextureCompare A8 channel replacement", 0, P(nvnTextureCompare)(&original, &replacement));
        EXPECT("TextureCompare channel replacement symmetric", 0, P(nvnTextureCompare)(&replacement, &original));
        P(nvnTextureFinalize)(&original); P(nvnTextureFinalize)(&replacement);
        P(nvnTextureBuilderSetFormat)(&tb, NVN_FORMAT_RGB10A2);
        P(nvnTextureBuilderSetSwizzle)(&tb, 2, 3, 4, 0);
        P(nvnTextureInitialize)(&original, &tb);
        P(nvnTextureBuilderSetSwizzle)(&tb, 2, 3, 4, 1);
        P(nvnTextureInitialize)(&replacement, &tb);
        EXPECT("TextureCompare capture alpha zero/one", 0, P(nvnTextureCompare)(&original, &replacement));
        EXPECT("TextureCompare same capture descriptor", 1, P(nvnTextureCompare)(&replacement, &replacement));
        P(nvnTextureFinalize)(&original); P(nvnTextureFinalize)(&replacement);
    }

    // Flushed ranges (nvn_flushed): a texture's storage flushed before its first use is filled from memory (tex_init_fill). Spans merge when they overlap or touch, and go with their pool
    {
        P(nvnMemoryPoolFlushMappedRange)(&pool, 0x1000, 0x100);
        EXPECT("flushed: the flushed range", 1, nvn_flushed(poolmem + 0x1000, 0x100));
        EXPECT("flushed: its last byte", 1, nvn_flushed(poolmem + 0x10ff, 1));
        EXPECT("flushed: a range ending at its start", 0, nvn_flushed(poolmem + 0xf00, 0x100));
        EXPECT("flushed: a range starting at its end", 0, nvn_flushed(poolmem + 0x1100, 0x100));
        P(nvnMemoryPoolFlushMappedRange)(&pool, 0x1100, 0x100);
        EXPECT("flushed: a touching flush merges (1 span)", 1, (long long)g_nfl);
        P(nvnMemoryPoolFlushMappedRange)(&pool, 0x3000, 0x10);
        EXPECT("flushed: a separate flush (2 spans)", 2, (long long)g_nfl);
        EXPECT("flushed: the gap between them", 0, nvn_flushed(poolmem + 0x1200, 0x1e00));
        P(nvnMemoryPoolFlushMappedRange)(&pool, 0x1080, 0x40);
        EXPECT("flushed: a flush inside a span (still 2)", 2, (long long)g_nfl);
        P(nvnMemoryPoolFlushMappedRange)(&pool, 0, 0x4000);
        EXPECT("flushed: a flush over both (1 span)", 1, (long long)g_nfl);
        fl_drop(poolmem + 0x1000, 0x1000);   // a pool inside the span: split
        EXPECT("flushed: a pool dropped from inside a span (2 spans)", 2, (long long)g_nfl);
        EXPECT("flushed: the dropped part", 0, nvn_flushed(poolmem + 0x1000, 0x1000));
        EXPECT("flushed: before it", 1, nvn_flushed(poolmem + 0xfff, 1));
        EXPECT("flushed: after it", 1, nvn_flushed(poolmem + 0x2000, 1));
        static uint8_t smem[0x2000] __attribute__((aligned(4096))); NVNmemoryPool sp;
        P(nvnMemoryPoolBuilderSetStorage)(&pb, smem, sizeof smem);
        P(nvnMemoryPoolInitialize)(&sp, &pb);
        P(nvnMemoryPoolFlushMappedRange)(&sp, 0x800, 0x800);
        EXPECT("flushed: a second pool's flush", 1, nvn_flushed(smem + 0x800, 1));
        P(nvnMemoryPoolFinalize)(&sp);
        EXPECT("flushed: gone with its pool", 0, nvn_flushed(smem, sizeof smem));
        fl_drop(poolmem, sizeof poolmem);
        EXPECT("flushed: the first pool's spans dropped", 0, (long long)g_nfl);
        P(nvnMemoryPoolBuilderSetStorage)(&pb, poolmem, sizeof poolmem);
    }

    // Buffer flushes name a subrange relative to the buffer, not to its memory pool.
    {
        NVNbufferBuilder bb = {0}; NVNbuffer buffer = {0};
        P(nvnBufferBuilderSetDevice)(&bb, &dev); P(nvnBufferBuilderSetDefaults)(&bb);
        P(nvnBufferBuilderSetStorage)(&bb, &pool, 0x4000, 0x400);
        EXPECT("flush buffer initializes", 1, P(nvnBufferInitialize)(&buffer, &bb));
        P(nvnBufferFlushMappedRange)(&buffer, 0x80, 0x40);
        EXPECT("buffer flush includes both offsets", 1, nvn_flushed(poolmem + 0x4080, 0x40));
        EXPECT("buffer flush excludes preceding byte", 0, nvn_flushed(poolmem + 0x407f, 1));
        EXPECT("buffer flush excludes following byte", 0, nvn_flushed(poolmem + 0x40c0, 1));
        EXPECT("buffer flush excludes unadjusted offset", 0, nvn_flushed(poolmem + 0x80, 0x40));
        P(nvnBufferFlushMappedRange)(&buffer, 0x200, 0);
        EXPECT("zero-length buffer flush adds no span", 0, nvn_flushed(poolmem + 0x4200, 1));
        P(nvnBufferFinalize)(&buffer); fl_drop(poolmem, sizeof poolmem);
    }

    // 5. Command buffer: record uniform updates / events / counters / buffer copies / nested calls, with memory in 256 B segments to force multi-segment linking
    NVNcommandBuffer cb; P(nvnCommandBufferInitialize)(&cb, &dev);
    NVNmemoryPoolBuilder cpb; P(nvnMemoryPoolBuilderSetDefaults)(&cpb); P(nvnMemoryPoolBuilderSetStorage)(&cpb, g_cmdmem, sizeof g_cmdmem);
    P(nvnMemoryPoolInitialize)(&g_cmdpool, &cpb);
    P(nvnCommandBufferSetMemoryCallback)(&cb, mem_cb); P(nvnCommandBufferSetMemoryCallbackData)(&cb, NULL);
    NVNeventBuilder eb; NVNevent ev; P(nvnEventBuilderSetDefaults)(&eb); P(nvnEventBuilderSetStorage)(&eb, &pool, 0x1000);
    P(nvnEventInitialize)(&ev, &eb);
    EXPECT("EventGetMemoryPool: the storage pool", 1, ((NVNmemoryPool *(*)(const NVNevent *))proc("nvnEventGetMemoryPool"))(&ev) == &pool);
    EXPECT("EventGetMemoryOffset: the storage offset", 0x1000, ((int64_t (*)(const NVNevent *))proc("nvnEventGetMemoryOffset"))(&ev));
    uint8_t *ub = poolmem + 0x2000, *cnt = poolmem + 0x3000, *src = poolmem + 0x4000, *dst = poolmem + 0x5000;
    for (int i = 0; i < 64; i++) src[i] = (uint8_t)(i * 3 + 1);
    uint32_t data[16];

    P(nvnCommandBufferBeginRecording)(&cb);
    EXPECT("recording", 1, P(nvnCommandBufferIsRecording)(&cb));
    for (int k = 0; k < 20; k++) {                        // 20 updates to different offsets of the same buffer, 64 B of data each
        for (int i = 0; i < 16; i++) data[i] = k * 100 + i;
        P(nvnCommandBufferUpdateUniformBuffer)(&cb, (NVNbufferAddress)ub, 4096, k * 64, 64, data);
        memset(data, 0xEE, sizeof data);                  // modify the original data after recording: the submit must use the values copied in at record time
    }
    P(nvnCommandBufferSignalEvent)(&cb, &ev, NVN_EVENT_SIGNAL_MODE_WRITE, NVN_EVENT_SIGNAL_LOCATION_BOTTOM, 0, 7);
    P(nvnCommandBufferSignalEvent)(&cb, &ev, NVN_EVENT_SIGNAL_MODE_ADD, NVN_EVENT_SIGNAL_LOCATION_BOTTOM, 0, 5);
    P(nvnCommandBufferReportCounter)(&cb, NVN_COUNTER_TYPE_TIMESTAMP, (NVNbufferAddress)cnt);
    {   // Discards record nothing (keeping the content is what a discard allows) and are counted for the residency set line's attachment part
        uint64_t c0 = g_discard_color, d0 = g_discard_ds;
        P(nvnCommandBufferDiscardColor)(&cb, 0); P(nvnCommandBufferDiscardColor)(&cb, 3); P(nvnCommandBufferDiscardDepthStencil)(&cb);
        EXPECT("discards counted: colour", 2, g_discard_color - c0); EXPECT("  depth / stencil", 1, g_discard_ds - d0); EXPECT("  the colour targets named", 0x9, g_discard_cmask & 0x9);
    }
    NVNcommandHandle h1 = P(nvnCommandBufferEndRecording)(&cb);
    EXPECT("not recording after EndRecording", 0, P(nvnCommandBufferIsRecording)(&cb));
    P(nvnCommandBufferBeginRecording)(&cb);
    P(nvnCommandBufferCopyBufferToBuffer)(&cb, (NVNbufferAddress)src, (NVNbufferAddress)dst, 64, 0);
    P(nvnCommandBufferCopyCommands)(&cb, 1, &h1);         // nested: execute h1 once more (event 7 → +5 → write 7 again → +5)
    NVNcommandHandle h2 = P(nvnCommandBufferEndRecording)(&cb);
    printf("(command memory callback called %d times, %zu B used)\n", g_cb_calls, g_cmdoff);
    EXPECT("command memory callback at least twice (multi-segment)", 1, g_cb_calls >= 2);
    EXPECT("event value still 0 before submit", 0, P(nvnEventGetValue)(&ev));

    NVNqueueBuilder qb; NVNqueue q; static uint8_t qmem[1 << 19];
    P(nvnQueueBuilderSetDevice)(&qb, &dev); P(nvnQueueBuilderSetDefaults)(&qb);
    size_t qsz = P(nvnQueueBuilderGetQueueMemorySize)(&qb);
    EXPECT("queue memory = 64K+256K+16K rounded to 4K", 65536 + 262144 + 16384, qsz);
    P(nvnQueueBuilderSetQueueMemory)(&qb, qmem, qsz);
    EXPECT("QueueInitialize succeeds", 1, P(nvnQueueInitialize)(&q, &qb));
    NVNcommandHandle hs[2] = {h1, h2};
    uint64_t counter_before = now_ns();
    P(nvnQueueSubmitCommands)(&q, 2, hs);
    NVNsync sf; P(nvnSyncInitialize)(&sf, &dev); P(nvnQueueFenceSync)(&q, &sf, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
    int wr = P(nvnSyncWait)(&sf, 5000000000ull);
    uint64_t counter_after = now_ns();
    EXPECT("fence wait after submit succeeds (0 or 1)", 1, wr == 0 || wr == 1);
    int ub_ok = 1;
    for (int k = 0; k < 20; k++) for (int i = 0; i < 16; i++) { uint32_t w; memcpy(&w, ub + k * 64 + i * 4, 4); ub_ok &= w == (uint32_t)(k * 100 + i); }
    EXPECT("uniform buffer 20×16 words equal the recorded values", 1, ub_ok);
    EXPECT("event value: h1(7,+5), then h2 copies and runs h1(7,+5) again = 12", 12, P(nvnEventGetValue)(&ev));
    EXPECT("buffer copy 64 B identical", 0, memcmp(src, dst, 64));
    uint64_t ts[2]; memcpy(ts, cnt, 16);
    EXPECT("counter timestamp written (non-zero)", 1, ts[1] != 0);
    EXPECT("its counter field: the time, 0 with the profile's render_cond (as on the GPU)", DM_GAME_RENDER_COND ? 0 : ts[1], ts[0]);
    NVNcounterData fixed_counter = {0, 614400};
    EXPECT("614400 raw counter ticks = 1 ms", 1000000, P(nvnDeviceGetTimestampInNanoseconds)(&dev, &fixed_counter));
    NVNcounterData reported_counter; memcpy(&reported_counter, cnt, sizeof reported_counter);
    uint64_t counter_ns = P(nvnDeviceGetTimestampInNanoseconds)(&dev, &reported_counter);
    EXPECT("report converted to ns lies inside submit/wait", 1, counter_ns + 2 >= counter_before && counter_ns <= counter_after);

    // 5c. Copy strides are command buffer state (NVN): setting them takes no command memory, Get reads them back, and a copy recorded after them carries them.
    //     Super Smash Bros. Ultimate records one upload in 256 bytes of command memory and 256 of control memory (main+0x3664960): SetCopyRowStride, SetCopyImageStride,
    //     CopyBufferToTexture, on a command buffer whose out-of-memory handler is null; recorded as two 24-byte records, the copy overflowed and the game's callback jumped to 0
    {
        static uint8_t m[256] __attribute__((aligned(4096))), ctl[256]; NVNmemoryPoolBuilder mb; NVNmemoryPool mp; NVNcommandBuffer c3;
        P(nvnMemoryPoolBuilderSetDefaults)(&mb); P(nvnMemoryPoolBuilderSetStorage)(&mb, m, sizeof m); P(nvnMemoryPoolInitialize)(&mp, &mb);
        NVNtextureBuilder tb; NVNtexture tx = {0}; P(nvnTextureBuilderSetDevice)(&tb, &dev); P(nvnTextureBuilderSetDefaults)(&tb);
        P(nvnTextureBuilderSetSize2D)(&tb, 8, 8); P(nvnTextureBuilderSetFormat)(&tb, NVN_FORMAT_RGBA8); P(nvnTextureBuilderSetStorage)(&tb, &pool, 0); P(nvnTextureInitialize)(&tx, &tb);
        P(nvnCommandBufferInitialize)(&c3, &dev); P(nvnCommandBufferSetMemoryCallback)(&c3, no_mem_cb); P(nvnCommandBufferSetMemoryCallbackData)(&c3, NULL); g_nocb_calls = 0;
        EXPECT("copy row stride starts at 0", 0, P(nvnCommandBufferGetCopyRowStride)(&c3));
        P(nvnCommandBufferAddControlMemory)(&c3, ctl, sizeof ctl);
        P(nvnCommandBufferAddCommandMemory)(&c3, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&c3);
        P(nvnCommandBufferSetCopyRowStride)(&c3, 64); P(nvnCommandBufferSetCopyImageStride)(&c3, 512);
        EXPECT("setting the copy strides takes no command memory", 0, P(nvnCommandBufferGetCommandMemoryUsed)(&c3));
        EXPECT("GetCopyRowStride reads the row stride back", 64, P(nvnCommandBufferGetCopyRowStride)(&c3));
        EXPECT("GetCopyImageStride reads the image stride back", 512, P(nvnCommandBufferGetCopyImageStride)(&c3));
        NVNcopyRegion rg = {0, 0, 0, 8, 8, 1};
        P(nvnCommandBufferCopyBufferToTexture)(&c3, 0x10000, &tx, NULL, &rg, 0);
        P(nvnCommandBufferEndRecording)(&c3);
        EXPECT("one upload with strides fits 256 bytes without the out-of-memory callback", 0, g_nocb_calls);
        op_hdr rh; memcpy(&rh, m, sizeof rh); const p_copy_strides *cs = copy_strides(m + 8, rh.size);
        EXPECT("the copy carries the strides: 64 per row, 512 per image", 1, rh.op == OP_COPY_B2T && cs && cs->row == 64 && cs->image == 512);
        P(nvnCommandBufferSetCopyRowStride)(&c3, 0); P(nvnCommandBufferSetCopyImageStride)(&c3, 0);
        P(nvnCommandBufferAddControlMemory)(&c3, ctl, sizeof ctl);
        P(nvnCommandBufferAddCommandMemory)(&c3, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&c3);
        P(nvnCommandBufferCopyBufferToTexture)(&c3, 0x10000, &tx, NULL, &rg, 0); P(nvnCommandBufferEndRecording)(&c3);
        memcpy(&rh, m, sizeof rh);
        EXPECT("a copy with the default strides keeps its size and has no strides", 1, rh.size == 8 + COPY_STRIDES_OFF && !copy_strides(m + 8, rh.size));
        P(nvnTextureFinalize)(&tx); P(nvnCommandBufferFinalize)(&c3);
    }

    // 5d. GetCommandMemorySize is the size of the memory the game last added, stable while another thread records into the buffer (GitHub issue #768): Super Smash Bros. Ultimate
    //     sorts its pool of command buffers by it while its other render dispatch thread records into buffers of that pool. Summed per call, a reader saw sizes torn by the records
    {
        static uint8_t m[4096] __attribute__((aligned(4096))); NVNmemoryPoolBuilder mb; NVNmemoryPool mp; NVNcommandBuffer c4;
        P(nvnMemoryPoolBuilderSetDefaults)(&mb); P(nvnMemoryPoolBuilderSetStorage)(&mb, m, sizeof m); P(nvnMemoryPoolInitialize)(&mp, &mb);
        P(nvnCommandBufferInitialize)(&c4, &dev);
        P(nvnCommandBufferAddCommandMemory)(&c4, &mp, 0, sizeof m);
        EXPECT("size after AddCommandMemory: the memory added", sizeof m, P(nvnCommandBufferGetCommandMemorySize)(&c4));
        P(nvnCommandBufferBeginRecording)(&c4);
        P(nvnCommandBufferDrawElementsBaseVertex)(&c4, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_SHORT, 36, 0x10000, 5);
        EXPECT("size unchanged by a record", sizeof m, P(nvnCommandBufferGetCommandMemorySize)(&c4));
        EXPECT("size = used + free in the memory the game added", 1, P(nvnCommandBufferGetCommandMemorySize)(&c4) == P(nvnCommandBufferGetCommandMemoryUsed)(&c4) + P(nvnCommandBufferGetCommandMemoryFree)(&c4));
        // Past the memory added (no callback): the recording goes on in a host-lent segment, which is not the game's memory and leaves the size as the game set it
        for (int i = 0; i < 200; i++) P(nvnCommandBufferDrawElementsBaseVertex)(&c4, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_SHORT, 36, 0x10000, 5);
        EXPECT("in a host-lent segment: size is still the memory added", 1, P(nvnCommandBufferGetCommandMemorySize)(&c4) == sizeof m && P(nvnCommandBufferGetCommandMemoryUsed)(&c4) > sizeof m);
        P(nvnCommandBufferEndRecording)(&c4);
        // Memory added at an offset the host aligns past: the size is the bytes the game passed, not the host's segment
        P(nvnCommandBufferAddCommandMemory)(&c4, &mp, 4, sizeof m - 4);
        EXPECT("memory added at offset 4: size is the bytes passed", sizeof m - 4, P(nvnCommandBufferGetCommandMemorySize)(&c4));
        // Memory added in the middle of a recording (a game's out-of-memory callback): the size is the new memory's
        P(nvnCommandBufferBeginRecording)(&c4);
        P(nvnCommandBufferDrawElementsBaseVertex)(&c4, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_SHORT, 36, 0x10000, 5);
        P(nvnCommandBufferAddCommandMemory)(&c4, &mp, 0, sizeof m);
        EXPECT("memory added during a recording: size is that memory", sizeof m, P(nvnCommandBufferGetCommandMemorySize)(&c4));
        P(nvnCommandBufferEndRecording)(&c4);
        // Another thread records into the same memory over and over: every size read here is the memory added
        cmdsize_rec_t r = { .c = &c4, .mp = &mp, .n = sizeof m }; pthread_t th; long torn = 0;
        P(nvnCommandBufferAddCommandMemory)(&c4, &mp, 0, sizeof m);
        EXPECT("the recorder thread starts", 0, pthread_create(&th, NULL, cmdsize_recorder, &r));
        for (uint64_t w = now_ns(); !atomic_load_explicit(&r.recs, memory_order_relaxed) && now_ns() - w < 2000000000ull; ) {}
        for (uint64_t t0 = now_ns(); now_ns() - t0 < 200000000ull; )
            for (int i = 0; i < 4096; i++) torn += P(nvnCommandBufferGetCommandMemorySize)(&c4) != sizeof m;
        atomic_store_explicit(&r.stop, 1, memory_order_relaxed); pthread_join(th, NULL);
        EXPECT("the recorder recorded while the sizes were read", 1, atomic_load_explicit(&r.recs, memory_order_relaxed) > 0);
        EXPECT("size reads during another thread's recording: none torn", 0, torn);
        P(nvnCommandBufferFinalize)(&c4); P(nvnMemoryPoolFinalize)(&mp);
    }

    // 5a. Command memory per recording, as GetCommandMemoryUsed reports it (games size prerecorded command blocks by it: Breath of the Wild records one scratch draw per mesh):
    //     no BEGIN record and no END in command memory, a plain indexed draw without the indirect / multi-draw fields; the handle is the recording's control list, in the control
    //     memory the game added (one 8-byte entry for a recording in one piece); an indirect draw keeps its address
    {
        static uint8_t m[4096] __attribute__((aligned(4096))); NVNmemoryPoolBuilder mb; NVNmemoryPool mp; NVNcommandBuffer c2;
        P(nvnMemoryPoolBuilderSetDefaults)(&mb); P(nvnMemoryPoolBuilderSetStorage)(&mb, m, sizeof m); P(nvnMemoryPoolInitialize)(&mp, &mb);
        P(nvnCommandBufferInitialize)(&c2, &dev);
        static uint8_t ctl[512] __attribute__((aligned(8)));
        EXPECT("control free before AddControlMemory", 0, P(nvnCommandBufferGetControlMemoryFree)(&c2));
        P(nvnCommandBufferAddControlMemory)(&c2, ctl, sizeof ctl);
        EXPECT("control block size after grant", sizeof ctl, P(nvnCommandBufferGetControlMemorySize)(&c2));
        EXPECT("control block free after grant", sizeof ctl, P(nvnCommandBufferGetControlMemoryFree)(&c2));
        P(nvnCommandBufferAddCommandMemory)(&c2, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&c2);
        P(nvnCommandBufferDrawElementsBaseVertex)(&c2, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_SHORT, 36, 0x10000, 5);
        NVNcommandHandle hd = P(nvnCommandBufferEndRecording)(&c2);
        EXPECT("plain indexed draw recording: 24 bytes (the driver's 48-72), no END", 24, P(nvnCommandBufferGetCommandMemoryUsed)(&c2));
        EXPECT("its control list: one entry", 8, P(nvnCommandBufferGetControlMemoryUsed)(&c2));
        EXPECT("control free = size - used", sizeof ctl - 8, P(nvnCommandBufferGetControlMemoryFree)(&c2));
        op_hdr rh; memcpy(&rh, m, sizeof rh); int compact = rec_compact(rh.op);
        uint8_t *L = lin(hd); memcpy(&rh, L, sizeof rh); p_draw_idx dt; const p_draw_idx *d = draw_idx_rec(L + 8, rh.size, &dt);
        EXPECT("its handle is its control list, one piece: the compact draw, expanded to OP_DRAW_IDX", 1, (const uint8_t *)hd == ctl && one_piece(hd, m, 24) && compact && rh.op == OP_DRAW_IDX);
        P(nvnCommandBufferAddControlMemory)(&c2, ctl, 128);
        EXPECT("new control block replaces capacity", 128, P(nvnCommandBufferGetControlMemoryFree)(&c2));
        EXPECT("draw read back: count, base vertex, no indirect address", 1, d->count == 36 && d->base_vertex == 5 && d->ibuf == 0x10000 && !d->ind && !d->mdi_cnt);
        P(nvnCommandBufferAddCommandMemory)(&c2, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&c2); NVNcommandHandle he = P(nvnCommandBufferEndRecording)(&c2);
        EXPECT("empty recording: no command memory", 0, P(nvnCommandBufferGetCommandMemoryUsed)(&c2));
        EXPECT("empty recording: one control entry, an empty piece", 1, P(nvnCommandBufferGetControlMemoryUsed)(&c2) == 8 && (const uint8_t *)he == ctl && one_piece(he, NULL, 0));
        P(nvnCommandBufferAddCommandMemory)(&c2, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&c2);
        P(nvnCommandBufferDrawElementsIndirect)(&c2, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_SHORT, 0x10000, 0x20000);
        NVNcommandHandle hi = P(nvnCommandBufferEndRecording)(&c2);
        EXPECT("indirect indexed draw: 24 bytes (the driver's 36)", 24, P(nvnCommandBufferGetCommandMemoryUsed)(&c2));
        L = lin(hi); memcpy(&rh, L, sizeof rh); d = draw_idx_rec(L + 8, rh.size, &dt);
        EXPECT("indirect draw keeps its address", 0x20000, d->ind);
        // A single texture bind keeps its handle 16 bytes into the command, where a game that patches recorded commands writes a new one (Luigi's Mansion 3: base + GetCommandMemoryUsed + 0x10)
        P(nvnCommandBufferAddCommandMemory)(&c2, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&c2);
        size_t at = P(nvnCommandBufferGetCommandMemoryUsed)(&c2);
        P(nvnCommandBufferBindTexture)(&c2, NVN_SHADER_STAGE_FRAGMENT, 3, (NVNtextureHandle)(0x1ff00000u | 1234));
        P(nvnCommandBufferEndRecording)(&c2);
        EXPECT("single texture bind recording, first pools: 0x18", 0x18, P(nvnCommandBufferGetCommandMemoryUsed)(&c2));
        uint32_t patched = 0x1ff00000u | 1235; memcpy(m + at + 0x10, &patched, 4);
        memcpy(&rh, m, sizeof rh); p_bind_handles bt; const p_bind_handles *bh = bind_rec(rh.op, m + 8, &bt);
        EXPECT("the bind reads the handle patched at its start + 0x10: slot 3, texture 1235, sampler 511", 1, rh.op == OP_BIND_TEX1 && bh->n == 1 && bh->first == 3 && bh->stage == NVN_SHADER_STAGE_FRAGMENT && bh->h[0] == patched);
        // With another pool bound the record keeps the pool bases after the handle, and the read adds them
        P(nvnCommandBufferAddCommandMemory)(&c2, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&c2);
        ((cmd_t *)&c2)->tex_base = 7; ((cmd_t *)&c2)->samp_base = 3;
        P(nvnCommandBufferBindTexture)(&c2, NVN_SHADER_STAGE_VERTEX, 2, (NVNtextureHandle)(5u << 20 | 1234));
        P(nvnCommandBufferEndRecording)(&c2); ((cmd_t *)&c2)->tex_base = ((cmd_t *)&c2)->samp_base = 0;
        EXPECT("single texture bind recording, other pools: 0x20", 0x20, P(nvnCommandBufferGetCommandMemoryUsed)(&c2));
        memcpy(&rh, m, sizeof rh); bh = bind_rec(rh.op, m + 8, &bt);
        EXPECT("the bind adds the pool bases: stage, slot 2, texture 1241, sampler 8", 1, bh->stage == NVN_SHADER_STAGE_VERTEX && bh->first == 2 && bh->h[0] == (8u << 20 | 1241));
        // State binds carry only the state object's bytes: 16 bytes for a 4-byte state, 24 for an 8-byte one or the multisample state
        P(nvnCommandBufferAddCommandMemory)(&c2, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&c2);
        NVNpolygonState ps; P(nvnPolygonStateSetDefaults)(&ps); P(nvnPolygonStateSetCullFace)(&ps, NVN_FACE_BACK); P(nvnCommandBufferBindPolygonState)(&c2, &ps);
        NVNdepthStencilState dss; P(nvnDepthStencilStateSetDefaults)(&dss); P(nvnDepthStencilStateSetDepthFunc)(&dss, NVN_DEPTH_FUNC_GREATER); P(nvnCommandBufferBindDepthStencilState)(&c2, &dss);
        NVNmultisampleState mss; P(nvnMultisampleStateSetDefaults)(&mss); P(nvnMultisampleStateSetSamples)(&mss, 4); P(nvnCommandBufferBindMultisampleState)(&c2, &mss);
        NVNcommandHandle hs3 = P(nvnCommandBufferEndRecording)(&c2);
        EXPECT("polygon, depth-stencil and multisample binds: 8 + 16 + 24 (compact; the driver's 20-24, 8 and 80)", 48, P(nvnCommandBufferGetCommandMemoryUsed)(&c2));
        {   const uint8_t *L3 = lin(hs3); op_hdr h1, h2, h3; memcpy(&h1, L3, 8); memcpy(&h2, L3 + 16, 8); memcpy(&h3, L3 + 40, 8);   // expanded: the canonical 16 + 24 + 24
            const p_bind_state *s1 = (const p_bind_state *)(L3 + 8), *s2 = (const p_bind_state *)(L3 + 24), *s3 = (const p_bind_state *)(L3 + 48);
            poly_st pr; ds_st dr; ms_st mr; memcpy(&pr, s1->bytes, sizeof pr); memcpy(&dr, s2->bytes, sizeof dr); memcpy(&mr, s3->bytes, sizeof mr);
            EXPECT("the state records read back: kinds, cull, depth function, samples", 1, h1.op == OP_BIND_STATE && h1.size == 16 && s1->kind == 4 && pr.cull == NVN_FACE_BACK
                   && h2.op == OP_BIND_STATE && h2.size == 24 && s2->kind == 5 && dr.df == NVN_DEPTH_FUNC_GREATER && h3.op == OP_BIND_STATE && h3.size == 24 && s3->kind == 3 && mr.samples == 4); }
        P(nvnCommandBufferFinalize)(&c2); P(nvnMemoryPoolFinalize)(&mp);
    }
    // Uniform bindings are measured into resource budgets too. A bounded binding needs
    // 8 header bytes plus 16 payload bytes; keep the full record for larger ranges.
    {
        static uint8_t m[4096] __attribute__((aligned(4096))); NVNmemoryPoolBuilder mb; NVNmemoryPool mp; NVNcommandBuffer c2;
        P(nvnMemoryPoolBuilderSetDefaults)(&mb); P(nvnMemoryPoolBuilderSetStorage)(&mb, m, sizeof m); P(nvnMemoryPoolInitialize)(&mp, &mb);
        P(nvnCommandBufferInitialize)(&c2, &dev);
        P(nvnCommandBufferAddCommandMemory)(&c2, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&c2);
        P(nvnCommandBufferBindUniformBuffer)(&c2, NVN_SHADER_STAGE_FRAGMENT, 13, UINT64_C(0x123456789abc0000), 65536);
        NVNcommandHandle first = P(nvnCommandBufferEndRecording)(&c2);
        size_t first_size = P(nvnCommandBufferGetCommandMemoryUsed)(&c2);
        EXPECT("maximum uniform range: 24-byte bind", 24, first_size);
        op_hdr rh; memcpy(&rh, m, sizeof rh);
        EXPECT("bounded uniform record is 24 bytes", 24, rh.size);
        p_bind_buf decoded; const p_bind_buf *b = bind_buf_rec(rh.op, m + 8, &decoded);
        EXPECT("bounded uniform decode keeps stage, index, address, size", 1,
               b->stage == NVN_SHADER_STAGE_FRAGMENT && b->index == 13 && b->addr == UINT64_C(0x123456789abc0000) && b->size == 65536);
        EXPECT("uniform bind recording: one piece of 24 bytes", 1, one_piece(first, m, 24));
        uint8_t saved[64]; memcpy(saved, m, first_size);
        P(nvnCommandBufferAddCommandMemory)(&c2, &mp, (ptrdiff_t)first_size, sizeof m - first_size); P(nvnCommandBufferBeginRecording)(&c2);
        NVNbufferRange ranges[] = {{UINT64_C(0xfedcba9876540000), 256}, {UINT64_C(0x1122334455660000), 0}};
        P(nvnCommandBufferBindUniformBuffers)(&c2, NVN_SHADER_STAGE_VERTEX, 2, 2, ranges);
        NVNcommandHandle plural = P(nvnCommandBufferEndRecording)(&c2);
        memset(ranges, 0, sizeof ranges);
        EXPECT("plural uniform binds: one compact record, 8 + 2 x 12", 32, P(nvnCommandBufferGetCommandMemoryUsed)(&c2));
        EXPECT("independent uniform recording preserves predecessor", 0, memcmp(saved, m, first_size));
        const uint8_t *L = lin(plural); size_t pos = 0;   // expanded: one OP_BIND_UBO_SMALL a binding, as when recorded one by one
        memcpy(&rh, L + pos, sizeof rh); b = bind_buf_rec(rh.op, L + pos + 8, &decoded);
        EXPECT("plural first uniform keeps copied range and slot", 1,
               b->stage == NVN_SHADER_STAGE_VERTEX && b->index == 2 && b->addr == UINT64_C(0xfedcba9876540000) && b->size == 256);
        pos += rh.size;
        memcpy(&rh, L + pos, sizeof rh); b = bind_buf_rec(rh.op, L + pos + 8, &decoded);
        EXPECT("plural second uniform preserves zero range and next slot", 1,
               b->stage == NVN_SHADER_STAGE_VERTEX && b->index == 3 && b->addr == UINT64_C(0x1122334455660000) && b->size == 0);
        EXPECT("plural uniform binds: one piece", 1, one_piece(plural, m + first_size, 32));
        P(nvnCommandBufferAddCommandMemory)(&c2, &mp, 512, sizeof m - 512); P(nvnCommandBufferBeginRecording)(&c2);
        P(nvnCommandBufferBindUniformBuffer)(&c2, NVN_SHADER_STAGE_COMPUTE, 3, UINT64_C(0xffff123456780000), UINT64_C(0x100000001));
        P(nvnCommandBufferEndRecording)(&c2);
        memcpy(&rh, m + 512, sizeof rh);
        EXPECT("wide uniform range keeps full record", 32, P(nvnCommandBufferGetCommandMemoryUsed)(&c2));
        EXPECT("wide uniform range keeps full opcode and size", 1, rh.op == OP_BIND_UBO && rh.size == 32);
        b = bind_buf_rec(rh.op, m + 520, &decoded);
        EXPECT("wide uniform decode preserves all 64 bits", 1,
               b->stage == NVN_SHADER_STAGE_COMPUTE && b->index == 3 && b->addr == UINT64_C(0xffff123456780000) && b->size == UINT64_C(0x100000001));
        P(nvnCommandBufferFinalize)(&c2); P(nvnMemoryPoolFinalize)(&mp);
    }
    // One vertex range needs 8 header bytes plus 16 payload bytes; arrays and
    // ranges wider than 32 bits retain the general representation.
    {
        static uint8_t m[4096] __attribute__((aligned(4096))); NVNmemoryPoolBuilder mb; NVNmemoryPool mp; NVNcommandBuffer c2;
        P(nvnMemoryPoolBuilderSetDefaults)(&mb); P(nvnMemoryPoolBuilderSetStorage)(&mb, m, sizeof m); P(nvnMemoryPoolInitialize)(&mp, &mb);
        P(nvnCommandBufferInitialize)(&c2, &dev);
        P(nvnCommandBufferAddCommandMemory)(&c2, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&c2);
        P(nvnCommandBufferBindVertexBuffer)(&c2, 15, UINT64_C(0xfedcba9876540000), UINT32_MAX);
        NVNcommandHandle hv = P(nvnCommandBufferEndRecording)(&c2);
        EXPECT("single vertex buffer: 24-byte bind", 24, P(nvnCommandBufferGetCommandMemoryUsed)(&c2));
        op_hdr rh; memcpy(&rh, m, sizeof rh);
        EXPECT("single vertex binding record is 24 bytes", 24, rh.size);
        EXPECT("single vertex binding recording: one piece", 1, one_piece(hv, m, 24));
        p_bind_vbuf tmp; const p_bind_vbuf *b = vbuf_rec(rh.op, m + 8, &tmp);
        EXPECT("single vertex decode preserves slot, full address, maximum size", 1,
               b->first == 15 && b->n == 1 && b->r[0].address == UINT64_C(0xfedcba9876540000) && b->r[0].size == UINT32_MAX);
        NVNbufferRange ranges[] = {{UINT64_C(0x1122334455660000), 0}, {UINT64_C(0x9988776655440000), 256}};
        P(nvnCommandBufferAddCommandMemory)(&c2, &mp, 128, sizeof m - 128); P(nvnCommandBufferBeginRecording)(&c2);
        P(nvnCommandBufferBindVertexBuffers)(&c2, 3, 1, ranges); P(nvnCommandBufferEndRecording)(&c2);
        EXPECT("one-element vertex array: 24-byte bind", 24, P(nvnCommandBufferGetCommandMemoryUsed)(&c2));
        memcpy(&rh, m + 128, sizeof rh); b = vbuf_rec(rh.op, m + 136, &tmp);
        EXPECT("one-element vertex array decode preserves zero range", 1,
               b->first == 3 && b->n == 1 && b->r[0].address == UINT64_C(0x1122334455660000) && b->r[0].size == 0);
        P(nvnCommandBufferAddCommandMemory)(&c2, &mp, 256, sizeof m - 256); P(nvnCommandBufferBeginRecording)(&c2);
        P(nvnCommandBufferBindVertexBuffers)(&c2, 4, 2, ranges); NVNcommandHandle hv2 = P(nvnCommandBufferEndRecording)(&c2);
        memset(ranges, 0, sizeof ranges);
        EXPECT("two vertex ranges: one compact record, 8 + 2 x 12 (the driver's 40)", 32, P(nvnCommandBufferGetCommandMemoryUsed)(&c2));
        const uint8_t *L = lin(hv2); memcpy(&rh, L, sizeof rh);
        EXPECT("two vertex ranges expand to the array record", OP_BIND_VBUF, rh.op);
        b = vbuf_rec(rh.op, L + 8, &tmp);
        EXPECT("vertex array decode preserves both copied ranges", 1,
               b->first == 4 && b->n == 2 && b->r[0].address == UINT64_C(0x1122334455660000) && !b->r[0].size &&
               b->r[1].address == UINT64_C(0x9988776655440000) && b->r[1].size == 256);
        P(nvnCommandBufferAddCommandMemory)(&c2, &mp, 384, sizeof m - 384); P(nvnCommandBufferBeginRecording)(&c2);
        P(nvnCommandBufferBindVertexBuffer)(&c2, 7, UINT64_C(0xabcd123456780000), UINT64_C(0x100000001)); P(nvnCommandBufferEndRecording)(&c2);
        EXPECT("wide vertex range retains full record", 32, P(nvnCommandBufferGetCommandMemoryUsed)(&c2));
        memcpy(&rh, m + 384, sizeof rh);
        EXPECT("wide vertex range retains array opcode", OP_BIND_VBUF, rh.op);
        b = vbuf_rec(rh.op, m + 392, &tmp);
        EXPECT("wide vertex range decode preserves all 64 bits", 1,
               b->first == 7 && b->n == 1 && b->r[0].address == UINT64_C(0xabcd123456780000) && b->r[0].size == UINT64_C(0x100000001));
        P(nvnCommandBufferFinalize)(&c2); P(nvnMemoryPoolFinalize)(&mp);
    }
    // 5b'. Fixed slots sized by GetCommandMemoryUsed, as Tears of the Kingdom gives each model's prerecorded lists (GitHub issue #61): a list measured at S bytes is recorded
    //      into slot k = base + S × k with AddCommandMemory(max(S, 512)), and slot k + 1 is recorded right after it. The list here is an uniform update of n bytes and a
    //      uniform buffer bind (the last record before the END in the crash), the next slot's starts with a call. Slot 0 must still be its two records, in one piece inside
    //      its S bytes, after slot 1 is recorded: when the host linked pieces with JUMPs in command memory, S = 496 put a JUMP at 488 whose target slot 1 overwrote
    {
        static uint8_t m[8192] __attribute__((aligned(4096))); NVNmemoryPoolBuilder mb; NVNmemoryPool mp; NVNcommandBuffer c3;
        P(nvnMemoryPoolBuilderSetDefaults)(&mb); P(nvnMemoryPoolBuilderSetStorage)(&mb, m, sizeof m); P(nvnMemoryPoolInitialize)(&mp, &mb);
        P(nvnCommandBufferInitialize)(&c3, &dev);
        static uint8_t ub[1024]; NVNcommandBuffer co; P(nvnCommandBufferInitialize)(&co, &dev);
        P(nvnCommandBufferBeginRecording)(&co); NVNcommandHandle other = P(nvnCommandBufferEndRecording)(&co);   // an empty recording to call
        int broken = 0, lists = 0, first_bad = -1;
        for (int n = 0; n <= 1000; n += 8, lists++) {
            P(nvnCommandBufferAddCommandMemory)(&c3, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&c3);   // measure, in ample memory
            P(nvnCommandBufferUpdateUniformBuffer)(&c3, 0x10000, 0x1000, 0, (size_t)n, ub); P(nvnCommandBufferBindUniformBuffer)(&c3, NVN_SHADER_STAGE_FRAGMENT, 4, 0x20000, 0x100);
            P(nvnCommandBufferEndRecording)(&c3);
            size_t S = P(nvnCommandBufferGetCommandMemoryUsed)(&c3), give = S > 512 ? S : 512;
            memset(m, 0, sizeof m);
            P(nvnCommandBufferAddCommandMemory)(&c3, &mp, 0, give); P(nvnCommandBufferBeginRecording)(&c3);
            P(nvnCommandBufferUpdateUniformBuffer)(&c3, 0x10000, 0x1000, 0, (size_t)n, ub); P(nvnCommandBufferBindUniformBuffer)(&c3, NVN_SHADER_STAGE_FRAGMENT, 4, 0x20000, 0x100);
            NVNcommandHandle h0 = P(nvnCommandBufferEndRecording)(&c3);
            P(nvnCommandBufferAddCommandMemory)(&c3, &mp, (ptrdiff_t)S, give); P(nvnCommandBufferBeginRecording)(&c3);   // the next slot, right behind
            P(nvnCommandBufferCallCommands)(&c3, 1, &other);
            int call_free = P(nvnCommandBufferGetCommandMemoryUsed)(&c3) == 0;   // a call takes no command memory
            P(nvnCommandBufferEndRecording)(&c3);
            int ok = call_free && one_piece(h0, m, S), k = 0, ops[3] = {0};
            size_t ln; uint8_t *L0 = nvn_rec_linear(h0, &ln);   // the records as submitted (compact ones expanded), less the END
            for (const uint8_t *p = L0; ok && p < L0 + ln - 8; k++) {
                op_hdr h; memcpy(&h, p, sizeof h); uint32_t op = h.op;
                if (op == OP_BIND_UBO || op == OP_BIND_UBO_SMALL) {
                    p_bind_buf tmp; const p_bind_buf *b = bind_buf_rec(op, p + 8, &tmp);
                    ok &= b->stage == NVN_SHADER_STAGE_FRAGMENT && b->index == 4 && b->addr == 0x20000 && b->size == 0x100;
                    op = OP_BIND_UBO;
                }
                if (k < 3) ops[k] = (int)op;
                if (!h.size) ok = 0; else p += h.size;
            }
            free(L0);
            ok &= n ? (k == 2 && ops[0] == OP_UPDATE_UB && ops[1] == OP_BIND_UBO) : (k == 1 && ops[0] == OP_BIND_UBO);
            if (!ok) { broken++; if (first_bad < 0) first_bad = (int)S; }
        }
        printf("(first broken slot size %d)\n", first_bad);
        EXPECT("slotted lists stay whole in their slots after the next slot is recorded", 0, broken);
        EXPECT("lists checked", 126, lists);
        P(nvnCommandBufferFinalize)(&c3); P(nvnMemoryPoolFinalize)(&mp);
    }
    // Small real grants are guest memory too (Borderlands 3's UE callback gives 40/56 bytes). Keep an overflow's guest origin, but a regrant alone must keep its live list.
    {
        static uint8_t m[8192] __attribute__((aligned(4096))); NVNmemoryPoolBuilder mb; NVNmemoryPool mp; NVNcommandBuffer tiny, other;
        P(nvnMemoryPoolBuilderSetDefaults)(&mb); P(nvnMemoryPoolBuilderSetStorage)(&mb, m, sizeof m); P(nvnMemoryPoolInitialize)(&mp, &mb);
        P(nvnCommandBufferInitialize)(&tiny, &dev); P(nvnCommandBufferInitialize)(&other, &dev);
        const size_t grants[] = {8, 40, 56};
        for (size_t k = 0; k < sizeof grants / sizeof grants[0]; k++) {
            size_t n = grants[k];
            P(nvnCommandBufferAddCommandMemory)(&tiny, &mp, 0, n);
            EXPECT("small grant uses the guest pool", (uintptr_t)m, (uintptr_t)CB(&tiny)->cur);
            P(nvnCommandBufferBeginRecording)(&tiny); P(nvnCommandBufferBarrier)(&tiny, 1);
            NVNcommandHandle h = P(nvnCommandBufferEndRecording)(&tiny);
            EXPECT("8-byte barrier fits a small guest grant", 1, one_piece(h, m, 8));
            EXPECT("small grant size is what the game added", n, P(nvnCommandBufferGetCommandMemorySize)(&tiny));
            EXPECT("small guest grant counts the record only", 8, P(nvnCommandBufferGetCommandMemoryUsed)(&tiny));
            EXPECT("small guest grant reports its remaining bytes", n - 8, P(nvnCommandBufferGetCommandMemoryFree)(&tiny));
        }
        for (size_t k = 1; k < sizeof grants / sizeof grants[0]; k++) for (int lead = 0; lead < 2; lead++) {
            size_t n = grants[k];
            P(nvnCommandBufferAddCommandMemory)(&tiny, &mp, 0, n);
            NVNcommandHandle h = rec_vp_binds(&tiny, lead, 0);
            int segment = -1;
            for (int i = 0; i < g_nhostseg; i++) if (g_hostseg[i].busy && g_hostseg[i].rec_id == CB(&tiny)->rec_id) segment = i;
            EXPECT("small-grant overflow retains its guest origin", 1, segment >= 0 && g_hostseg[segment].org_lo == (uintptr_t)m &&
                   g_hostseg[segment].org_hi > (uintptr_t)m && g_hostseg[segment].org_hi <= (uintptr_t)(m + n));
            P(nvnCommandBufferAddCommandMemory)(&tiny, &mp, 0, n);
            EXPECT("regrant alone keeps small-grant overflow live", 1, segment >= 0 && g_hostseg[segment].busy);
            P(nvnCommandBufferBeginRecording)(&tiny); P(nvnCommandBufferEndRecording)(&tiny);
            EXPECT("empty recording keeps small-grant overflow live", 1, segment >= 0 && g_hostseg[segment].busy);
            P(nvnCommandBufferAddCommandMemory)(&other, &mp, 4096, n); rec_vp_binds(&other, 0, 0xdead);
            EXPECT("small-grant list survives another buffer's overflow", VP_NB, vp_binds_ok(h, 0));
            P(nvnCommandBufferBeginRecording)(&tiny); P(nvnCommandBufferBarrier)(&tiny, 1); P(nvnCommandBufferEndRecording)(&tiny);
            EXPECT("writing over the small grant reclaims its overflow", 0, segment >= 0 ? g_hostseg[segment].busy : -1);
            int nseg = g_nhostseg, good = 1;
            for (int frame = 0; frame < 16; frame++) {
                P(nvnCommandBufferAddCommandMemory)(&tiny, &mp, 0, n);
                h = rec_vp_binds(&tiny, lead, (uint64_t)frame << 32);
                good &= vp_binds_ok(h, (uint64_t)frame << 32) == VP_NB;
            }
            EXPECT("reused small grants replay each recording whole", 1, good);
            EXPECT("reused small grants need no additional host segments", nseg, g_nhostseg);
            // Retire the final lists by writing their guest bytes, before reusing this fixture's pool.
            P(nvnCommandBufferAddCommandMemory)(&tiny, &mp, 0, n);
            P(nvnCommandBufferBeginRecording)(&tiny); P(nvnCommandBufferBarrier)(&tiny, 1); P(nvnCommandBufferEndRecording)(&tiny);
            P(nvnCommandBufferAddCommandMemory)(&other, &mp, 4096, n);
            P(nvnCommandBufferBeginRecording)(&other); P(nvnCommandBufferBarrier)(&other, 1); P(nvnCommandBufferEndRecording)(&other);
        }
        P(nvnCommandBufferFinalize)(&tiny); P(nvnCommandBufferFinalize)(&other); P(nvnMemoryPoolFinalize)(&mp);
    }
    // 5b''. A grant is not a write. Slot A (at 512) overflows its 64 bytes into a host-lent segment; slot B before it is then re-recorded with a grant of 512 bytes that
    //       reaches over A's bytes but writes only one record (max(S, 512), as above). A is still live: another buffer's overflow must not be handed A's segment
    {
        static uint8_t m[8192] __attribute__((aligned(4096))); NVNmemoryPoolBuilder mb; NVNmemoryPool mp; NVNcommandBuffer ca, cb, cx;
        P(nvnMemoryPoolBuilderSetDefaults)(&mb); P(nvnMemoryPoolBuilderSetStorage)(&mb, m, sizeof m); P(nvnMemoryPoolInitialize)(&mp, &mb);
        P(nvnCommandBufferInitialize)(&ca, &dev); P(nvnCommandBufferInitialize)(&cb, &dev); P(nvnCommandBufferInitialize)(&cx, &dev);   // no callbacks: an overflow goes to a host segment
        enum { NB = 40 };
        P(nvnCommandBufferAddCommandMemory)(&ca, &mp, 512, 64); P(nvnCommandBufferBeginRecording)(&ca);
        for (int i = 0; i < NB; i++) P(nvnCommandBufferBindUniformBuffer)(&ca, NVN_SHADER_STAGE_FRAGMENT, i & 15, UINT64_C(0x10000) * (uint64_t)(i + 1), 0x100);
        NVNcommandHandle ha = P(nvnCommandBufferEndRecording)(&ca);
        P(nvnCommandBufferAddCommandMemory)(&cb, &mp, 0, 1024); P(nvnCommandBufferBeginRecording)(&cb);   // B's grant covers A's slot; B writes 24 bytes at 0
        P(nvnCommandBufferBindUniformBuffer)(&cb, NVN_SHADER_STAGE_VERTEX, 1, 0x7770000, 0x100); P(nvnCommandBufferEndRecording)(&cb);
        P(nvnCommandBufferAddCommandMemory)(&cx, &mp, 4096, 64); P(nvnCommandBufferBeginRecording)(&cx);   // another overflow, which takes a free segment of the same size
        for (int i = 0; i < NB; i++) P(nvnCommandBufferBindUniformBuffer)(&cx, NVN_SHADER_STAGE_COMPUTE, 0, 0xdead0000, 0x40);
        P(nvnCommandBufferEndRecording)(&cx);
        int good = 0; size_t ln; uint8_t *L = nvn_rec_linear(ha, &ln);
        for (const uint8_t *p = L; p < L + ln; ) {
            op_hdr h; memcpy(&h, p, sizeof h); if (!h.size) break;
            if (h.op == OP_BIND_UBO || h.op == OP_BIND_UBO_SMALL) {
                p_bind_buf tmp; const p_bind_buf *b = bind_buf_rec(h.op, p + 8, &tmp);
                if (b->stage == NVN_SHADER_STAGE_FRAGMENT && b->index == (good & 15) && b->addr == UINT64_C(0x10000) * (uint64_t)(good + 1) && b->size == 0x100) good++;
                else break;
            }
            p += h.size;
        }
        free(L);
        EXPECT("live list keeps its lent segment after a wider grant", NB, good);
        // A recorded again in place: its old records are overwritten, so its segment is free, and the next overflow of that size takes it instead of a new one
        uint8_t *a_seg = NULL; pthread_mutex_lock(&g_hostseg_mu);
        for (int i = 0; i < g_nhostseg; i++) if (g_hostseg[i].busy && g_hostseg[i].org_lo == (uintptr_t)(m + 512)) a_seg = g_hostseg[i].mem;
        pthread_mutex_unlock(&g_hostseg_mu);
        EXPECT("the lent segment is A's", 1, a_seg != NULL);
        P(nvnCommandBufferAddCommandMemory)(&ca, &mp, 512, 64); P(nvnCommandBufferBeginRecording)(&ca);
        P(nvnCommandBufferBindUniformBuffer)(&ca, NVN_SHADER_STAGE_FRAGMENT, 0, 0x5550000, 0x100); P(nvnCommandBufferEndRecording)(&ca);
        int a_busy = 1, nseg = g_nhostseg; pthread_mutex_lock(&g_hostseg_mu);
        for (int i = 0; i < g_nhostseg; i++) if (g_hostseg[i].mem == a_seg) a_busy = g_hostseg[i].busy;
        pthread_mutex_unlock(&g_hostseg_mu);
        EXPECT("re-recording A in place frees its segment", 0, a_busy);
        P(nvnCommandBufferAddCommandMemory)(&cx, &mp, 4096, 64); P(nvnCommandBufferBeginRecording)(&cx);
        for (int i = 0; i < NB; i++) P(nvnCommandBufferBindUniformBuffer)(&cx, NVN_SHADER_STAGE_COMPUTE, 0, 0xdead0000, 0x40);
        P(nvnCommandBufferEndRecording)(&cx);
        EXPECT("the next overflow reuses it: no new segment", nseg, g_nhostseg);
        P(nvnCommandBufferFinalize)(&ca); P(nvnCommandBufferFinalize)(&cb); P(nvnCommandBufferFinalize)(&cx); P(nvnMemoryPoolFinalize)(&mp);
    }
    // 5b''''. A record that does not fit claims its position (Pokémon Legends: Z-A, Legends: Arceus and Violet: 1 KB blocks, a 1,400-byte SET_RT first). Each frame a buffer is given the
    //        same block, and its first record takes two callback blocks and then a lent segment, writing nothing in the game's memory; the next frame's attempt in the same
    //        blocks shows the last list dead, so its segment is taken again instead of a new one
    {
        static uint8_t m[8192] __attribute__((aligned(4096))); NVNmemoryPoolBuilder mb; NVNmemoryPool mp; NVNcommandBuffer ca, cb, cx, cv;
        P(nvnMemoryPoolBuilderSetDefaults)(&mb); P(nvnMemoryPoolBuilderSetStorage)(&mb, m, sizeof m); P(nvnMemoryPoolInitialize)(&mp, &mb);
        P(nvnMemoryPoolBuilderSetStorage)(&mb, g_blkmem, sizeof g_blkmem); P(nvnMemoryPoolInitialize)(&g_blkpool, &mb);
        P(nvnCommandBufferInitialize)(&ca, &dev); P(nvnCommandBufferSetMemoryCallback)(&ca, blk_cb); P(nvnCommandBufferSetMemoryCallbackData)(&ca, NULL);
        P(nvnCommandBufferInitialize)(&cb, &dev); P(nvnCommandBufferInitialize)(&cx, &dev); P(nvnCommandBufferInitialize)(&cv, &dev);   // no callbacks: an overflow goes to a host segment at once
        int nseg = -1, good = 1;
        for (int frame = 0; frame < 100; frame++) {
            g_blkoff = 64; P(nvnCommandBufferAddCommandMemory)(&ca, &g_blkpool, 0, 64);
            NVNcommandHandle h = rec_vp_binds(&ca, 0, (uint64_t)frame << 32);
            good &= vp_binds_ok(h, (uint64_t)frame << 32) == VP_NB;
            if (frame == 0) nseg = g_nhostseg;
        }
        EXPECT("an overflow before the first record: each frame's list replays whole", 1, good);
        EXPECT("the next attempt in the same block takes its segment again: no new one", nseg, g_nhostseg);
        // The two ways a live list lost its segment. A: its first record overflowed its 64-byte grant at 2048, so nothing is written there. B, the slot before, is granted
        // [1536, 2560) (max(S, 512)) and writes one record at 1536: a grant is no write. Then another overflow, which takes a free segment of that size
        P(nvnCommandBufferAddCommandMemory)(&cv, &mp, 2048, 64); NVNcommandHandle ha = rec_vp_binds(&cv, 0, 0);
        P(nvnCommandBufferAddCommandMemory)(&cb, &mp, 1536, 1024); P(nvnCommandBufferBeginRecording)(&cb);
        P(nvnCommandBufferBindUniformBuffer)(&cb, NVN_SHADER_STAGE_VERTEX, 1, 0x7770000, 0x100); P(nvnCommandBufferEndRecording)(&cb);
        P(nvnCommandBufferAddCommandMemory)(&cx, &mp, 6144, 64); rec_vp_binds(&cx, 0, 0xdead);
        EXPECT("a wider grant over an overflowed list's byte keeps its segment", VP_NB, vp_binds_ok(ha, 0));
        // C wrote a record at 1024 and ran short in the callback blocks at 4096; D re-records 2048, between the two but none of C's
        P(nvnCommandBufferAddCommandMemory)(&ca, &g_blkpool, 1024, 64); g_blkoff = 4096; NVNcommandHandle hc = rec_vp_binds(&ca, 1, 0);
        P(nvnCommandBufferAddCommandMemory)(&cb, &g_blkpool, 2048, 64); P(nvnCommandBufferBeginRecording)(&cb);
        P(nvnCommandBufferBindUniformBuffer)(&cb, NVN_SHADER_STAGE_VERTEX, 1, 0x7770000, 0x100); P(nvnCommandBufferEndRecording)(&cb);
        P(nvnCommandBufferAddCommandMemory)(&cx, &mp, 7168, 64); rec_vp_binds(&cx, 0, 0xdead);
        EXPECT("a write between a list's first block and its callback block keeps its segment", VP_NB, vp_binds_ok(hc, 0));
        P(nvnCommandBufferFinalize)(&ca); P(nvnCommandBufferFinalize)(&cb); P(nvnCommandBufferFinalize)(&cx); P(nvnCommandBufferFinalize)(&cv);
        P(nvnMemoryPoolFinalize)(&mp); P(nvnMemoryPoolFinalize)(&g_blkpool);
    }
    // 5b'''. Calls and copies (NVN): CallCommands copies the called list's pieces into the caller's list, as the driver copies a command set's GPU FIFO entries, so the called
    //        recording's control memory may be given out again once the call is recorded (Donkey Kong Bananza resets its control arena twice per command arena: when a call
    //        pointed at the called list, the caller replayed whatever the next recordings wrote there); CopyCommands copies the records, so its command memory may go too
    {
        static uint8_t cm[4096] __attribute__((aligned(4096))), ctl_a[256] __attribute__((aligned(8))), ctl_b[256] __attribute__((aligned(8)));
        static uint8_t d1[16], d2[16];
        NVNmemoryPoolBuilder mb; NVNmemoryPool mp; P(nvnMemoryPoolBuilderSetDefaults)(&mb); P(nvnMemoryPoolBuilderSetStorage)(&mb, cm, sizeof cm); P(nvnMemoryPoolInitialize)(&mp, &mb);
        NVNmemoryPoolBuilder db; NVNmemoryPool dp; static uint8_t dpool[4096] __attribute__((aligned(4096)));
        P(nvnMemoryPoolBuilderSetDefaults)(&db); P(nvnMemoryPoolBuilderSetStorage)(&db, dpool, sizeof dpool); P(nvnMemoryPoolInitialize)(&dp, &db);
        uint8_t *dst = dpool; enum { DSTN = 64 };
        NVNcommandBuffer ca, cc; P(nvnCommandBufferInitialize)(&ca, &dev); P(nvnCommandBufferInitialize)(&cc, &dev);
        memset(d1, 0x11, sizeof d1); memset(d2, 0x22, sizeof d2);
        #define CALLEE() do { P(nvnCommandBufferAddCommandMemory)(&ca, &mp, 0, 1024); P(nvnCommandBufferAddControlMemory)(&ca, ctl_a, sizeof ctl_a); \
            P(nvnCommandBufferBeginRecording)(&ca); P(nvnCommandBufferUpdateUniformBuffer)(&ca, (uintptr_t)dst, DSTN, 0, sizeof d1, d1); hc = P(nvnCommandBufferEndRecording)(&ca); } while (0)
        NVNcommandHandle hc; CALLEE(); size_t rec_sz = P(nvnCommandBufferGetCommandMemoryUsed)(&ca);
        P(nvnCommandBufferAddCommandMemory)(&cc, &mp, 1024, 1024); P(nvnCommandBufferAddControlMemory)(&cc, ctl_b, sizeof ctl_b);
        P(nvnCommandBufferBeginRecording)(&cc); P(nvnCommandBufferCallCommands)(&cc, 1, &hc);
        EXPECT("a call takes no command memory", 0, P(nvnCommandBufferGetCommandMemoryUsed)(&cc));
        P(nvnCommandBufferUpdateUniformBuffer)(&cc, (uintptr_t)dst, DSTN, 16, sizeof d2, d2);
        NVNcommandHandle hcall = P(nvnCommandBufferEndRecording)(&cc);
        uint64_t e0 = ctl_at(hcall, 0), e1 = ctl_at(hcall, 1);
        EXPECT("the caller's list: the called piece, then its own", 1, ctl_kind(e0) == CTL_CHUNK && !(e0 & CTL_LAST) && ctl_addr(e0) == cm && ctl_len(e0) == rec_sz
               && ctl_kind(e1) == CTL_CHUNK && (e1 & CTL_LAST) && ctl_addr(e1) == cm + 1024 && ctl_len(e1) == rec_sz);
        memset(ctl_a, 0, sizeof ctl_a);   // the called recording's control memory is given out again
        memset(dst, 0, DSTN); P(nvnQueueSubmitCommands)(&q, 1, &hcall); P(nvnQueueFinish)(&q);
        EXPECT("the call replays after the called list's control memory is reused", 1, !memcmp(dst, d1, 16) && !memcmp(dst + 16, d2, 16));
        CALLEE();
        P(nvnCommandBufferAddCommandMemory)(&cc, &mp, 2048, 1024); P(nvnCommandBufferAddControlMemory)(&cc, ctl_b, sizeof ctl_b);
        P(nvnCommandBufferBeginRecording)(&cc); P(nvnCommandBufferCopyCommands)(&cc, 1, &hc);
        EXPECT("a copy takes the copied records' command memory", rec_sz, P(nvnCommandBufferGetCommandMemoryUsed)(&cc));
        NVNcommandHandle hcopy = P(nvnCommandBufferEndRecording)(&cc);
        EXPECT("the copy is the caller's own piece", 1, one_piece(hcopy, cm + 2048, rec_sz));
        memset(cm, 0, 1024); memset(ctl_a, 0, sizeof ctl_a);   // both of the source's memories are given out again
        memset(dst, 0, DSTN); P(nvnQueueSubmitCommands)(&q, 1, &hcopy); P(nvnQueueFinish)(&q);
        EXPECT("the copy replays after the source's command and control memory are reused", 0, memcmp(dst, d1, 16));
        #undef CALLEE
        // A list that outgrows its control memory goes on in the block the game's callback adds, through a CTL_LINK, and replays whole
        NVNcommandBuffer cl; P(nvnCommandBufferInitialize)(&cl, &dev); P(nvnCommandBufferSetMemoryCallback)(&cl, ctl_cb); P(nvnCommandBufferSetMemoryCallbackData)(&cl, NULL);
        P(nvnCommandBufferAddCommandMemory)(&ca, &mp, 0, 1024); P(nvnCommandBufferAddControlMemory)(&ca, ctl_a, sizeof ctl_a);
        P(nvnCommandBufferBeginRecording)(&ca); P(nvnCommandBufferUpdateUniformBuffer)(&ca, (uintptr_t)dst, DSTN, 0, sizeof d1, d1); hc = P(nvnCommandBufferEndRecording)(&ca);
        g_ctloff = 0; g_ctl_calls = 0;
        P(nvnCommandBufferAddCommandMemory)(&cl, &mp, 1024, 2048); P(nvnCommandBufferAddControlMemory)(&cl, g_ctlmem + 3072, 16);
        P(nvnCommandBufferBeginRecording)(&cl);
        for (int k = 0; k < 8; k++) { P(nvnCommandBufferCallCommands)(&cl, 1, &hc); P(nvnCommandBufferUpdateUniformBuffer)(&cl, (uintptr_t)dst, DSTN, 16 + (k & 1) * 16, sizeof d2, d2); }
        NVNcommandHandle hl = P(nvnCommandBufferEndRecording)(&cl);
        int links = 0, pieces = 0; const uint8_t *e = (const uint8_t *)(uintptr_t)hl;
        for (int g = 0; g < 64; g++) { uint64_t v; memcpy(&v, e, 8); if (ctl_kind(v) == CTL_LINK) { links++; e = ctl_addr(v); continue; } pieces++; e += 8; if (v & CTL_LAST) break; }
        EXPECT("16 pieces, linked across the callback's blocks", 1, pieces == 16 && links >= 2 && g_ctl_calls >= 2);
        size_t ln; uint8_t *lin = nvn_rec_linear(hl, &ln); free(lin);
        EXPECT("the linked list holds all 16 records", 16 * rec_sz + 8, ln);
        EXPECT("control used: the entries in the last block", 1, P(nvnCommandBufferGetControlMemoryUsed)(&cl) > 0 && P(nvnCommandBufferGetControlMemoryUsed)(&cl) <= 32);
        memset(dst, 0, DSTN); P(nvnQueueSubmitCommands)(&q, 1, &hl); P(nvnQueueFinish)(&q);
        EXPECT("the linked list replays", 1, !memcmp(dst, d1, 16) && !memcmp(dst + 16, d2, 16) && !memcmp(dst + 32, d2, 16));
        // A called recording recorded over before the caller is submitted (Advance Wars 1+2's rendering plugin re-adds its block for each event): the piece runs what its
        // command memory holds then, as the GPU runs a command set's bytes. A record that does not fit in the piece ends it; records that fit run
        {
            static uint8_t d3[48]; memset(d3, 0x33, sizeof d3);
            #define CALLEE_AT0(sz, data) do { P(nvnCommandBufferAddCommandMemory)(&ca, &mp, 0, 1024); P(nvnCommandBufferAddControlMemory)(&ca, ctl_a, sizeof ctl_a); \
                P(nvnCommandBufferBeginRecording)(&ca); P(nvnCommandBufferUpdateUniformBuffer)(&ca, (uintptr_t)dst, DSTN, 0, (sz), (data)); hc = P(nvnCommandBufferEndRecording)(&ca); } while (0)
            #define CALLER() do { P(nvnCommandBufferAddCommandMemory)(&cc, &mp, 1024, 1024); P(nvnCommandBufferAddControlMemory)(&cc, ctl_b, sizeof ctl_b); \
                P(nvnCommandBufferBeginRecording)(&cc); P(nvnCommandBufferCallCommands)(&cc, 1, &hc); P(nvnCommandBufferUpdateUniformBuffer)(&cc, (uintptr_t)dst, DSTN, 48, 16, d2); \
                hcall = P(nvnCommandBufferEndRecording)(&cc); } while (0)
            CALLEE_AT0(16, d1); CALLER();
            CALLEE_AT0(sizeof d3, d3);   // a longer record over the called piece's head
            size_t ln; free(nvn_rec_linear(hcall, &ln));
            EXPECT("recorded over by a longer record: the linear copy holds the caller's own record", rec_sz + 8, ln);
            memset(dst, 0, DSTN); P(nvnQueueSubmitCommands)(&q, 1, &hcall); P(nvnQueueFinish)(&q);
            static const uint8_t zero[48];
            EXPECT("recorded over by a longer record: the piece is skipped, the caller's own record runs", 1, !memcmp(dst, zero, 48) && !memcmp(dst + 48, d2, 16));
            CALLEE_AT0(16, d1); CALLER();
            CALLEE_AT0(16, d3);   // a record of the same size: it fits, and runs as the GPU would run those bytes
            memset(dst, 0, DSTN); P(nvnQueueSubmitCommands)(&q, 1, &hcall); P(nvnQueueFinish)(&q);
            EXPECT("recorded over by a record that fits: it runs", 1, !memcmp(dst, d3, 16) && !memcmp(dst + 48, d2, 16));
            #undef CALLEE_AT0
            #undef CALLER
        }
        P(nvnCommandBufferFinalize)(&ca); P(nvnCommandBufferFinalize)(&cc); P(nvnCommandBufferFinalize)(&cl); P(nvnMemoryPoolFinalize)(&mp); P(nvnMemoryPoolFinalize)(&dp);
    }
    // 5b''''. Compact records (nvn_obj.h OPC_*): each call recorded both ways expands to exactly the canonical records, in no more command memory
    {
        static uint8_t m[16384] __attribute__((aligned(4096))); NVNmemoryPoolBuilder mb; NVNmemoryPool mp; NVNcommandBuffer ce;
        P(nvnMemoryPoolBuilderSetDefaults)(&mb); P(nvnMemoryPoolBuilderSetStorage)(&mb, m, sizeof m); P(nvnMemoryPoolInitialize)(&mp, &mb);
        P(nvnCommandBufferInitialize)(&ce, &dev);
        NVNbufferRange r3[3] = {{0x20000, 0x100}, {0x21000, 0}, {0x22000, 0x300}}, rbig[2] = {{0x20000, 0x100}, {0x21000, UINT64_C(0x100000001)}};
        NVNtextureHandle th[3] = {0x1ff00001, 0x00100002, 3}; NVNimageHandle ih[3] = {7, 8, 9}; NVNseparateSamplerHandle sh[2] = {{4}, {5}};
        float vp[12] = {0, 0, 1280, 720, 10, 20, 30, 40, -1, -2, 3.5f, 4.5f};
        NVNvertexAttribState va[17]; for (int i = 0; i < 17; i++) { P(nvnVertexAttribStateSetDefaults)(&va[i]); P(nvnVertexAttribStateSetFormat)(&va[i], NVN_FORMAT_RGBA32F, 4 * i); }
        NVNvertexStreamState vs[3]; for (int i = 0; i < 3; i++) { P(nvnVertexStreamStateSetDefaults)(&vs[i]); P(nvnVertexStreamStateSetStride)(&vs[i], 16 + i); }
        int bad = 0, smaller = 0, cases = 0; size_t saved = 0;
        #define EQ(...) do { size_t u[2]; uint8_t *l[2]; size_t ln[2]; \
            for (int k = 0; k < 2; k++) { g_rec_compact = !k; P(nvnCommandBufferAddCommandMemory)(&ce, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&ce); __VA_ARGS__; \
                NVNcommandHandle hh = P(nvnCommandBufferEndRecording)(&ce); u[k] = P(nvnCommandBufferGetCommandMemoryUsed)(&ce); l[k] = nvn_rec_linear(hh, &ln[k]); } \
            g_rec_compact = 1; cases++; smaller += u[0] < u[1]; saved += u[1] - u[0]; \
            if (ln[0] != ln[1] || memcmp(l[0], l[1], ln[0]) || u[0] > u[1]) { bad++; printf("compact mismatch at line %d: %zu / %zu bytes, linear %zu / %zu\n", __LINE__, u[0], u[1], ln[0], ln[1]); } \
            free(l[0]); free(l[1]); } while (0)
        #define CB_ &ce
        EQ(P(nvnCommandBufferDrawArrays)(CB_, NVN_DRAW_PRIMITIVE_TRIANGLES, 3, 36));
        EQ(P(nvnCommandBufferDrawArraysInstanced)(CB_, NVN_DRAW_PRIMITIVE_TRIANGLE_STRIP, 0, 4, 3, 2));
        EQ(P(nvnCommandBufferDrawArraysInstanced)(CB_, NVN_DRAW_PRIMITIVE_POINTS, 1, 4, 0, 0));
        EQ(P(nvnCommandBufferDrawArraysIndirect)(CB_, NVN_DRAW_PRIMITIVE_LINES, 0x30000));
        EQ(h_nvnCommandBufferDrawMeshTasks(CB_, 2, 9));
        EQ(h_nvnCommandBufferDrawMeshTasksIndirect(CB_, 0x30040));
        EQ(P(nvnCommandBufferDrawElements)(CB_, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_INT, 99, UINT64_C(0x1234567890)));
        EQ(P(nvnCommandBufferDrawElementsBaseVertex)(CB_, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_BYTE, 6, 0x10000, -7));
        EQ(P(nvnCommandBufferDrawElementsInstanced)(CB_, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_SHORT, 6, 0x10000, 5, 1, 3));
        EQ(P(nvnCommandBufferDrawElementsIndirect)(CB_, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_SHORT, 0x10000, 0x20000));
        EQ(P(nvnCommandBufferSetViewport)(CB_, 1, 2, 300, 400));
        EQ(P(nvnCommandBufferSetViewports)(CB_, 2, 3, vp));
        EQ(P(nvnCommandBufferSetStencilRef)(CB_, NVN_FACE_FRONT_AND_BACK, 0x80));
        EQ(P(nvnCommandBufferSetStencilMask)(CB_, NVN_FACE_BACK, 0xff));
        EQ(P(nvnCommandBufferSetStencilValueMask)(CB_, NVN_FACE_FRONT, 0));
        EQ(P(nvnCommandBufferSetStencilRef)(CB_, NVN_FACE_FRONT, 1 << 20));   // past the compact form: canonical both ways
        EQ(P(nvnCommandBufferBindImage)(CB_, NVN_SHADER_STAGE_COMPUTE, 3, 12));
        EQ(P(nvnCommandBufferBindImages)(CB_, NVN_SHADER_STAGE_FRAGMENT, 1, 3, ih));
        EQ(P(nvnCommandBufferBindTextures)(CB_, NVN_SHADER_STAGE_FRAGMENT, 2, 3, th));
        EQ(CB(&ce)->tex_base = 5; CB(&ce)->samp_base = 2; P(nvnCommandBufferBindTextures)(CB_, NVN_SHADER_STAGE_VERTEX, 0, 3, th); CB(&ce)->tex_base = CB(&ce)->samp_base = 0);
        EQ(P(nvnCommandBufferBindSeparateSamplers)(CB_, NVN_SHADER_STAGE_FRAGMENT, 0, 2, sh));
        EQ(P(nvnCommandBufferBindSeparateTexture)(CB_, NVN_SHADER_STAGE_FRAGMENT, 4, (NVNseparateTextureHandle){77}));
        EQ(h_nvnCommandBufferBindTexturesDeferred(CB_, NVN_SHADER_STAGE_FRAGMENT, 0, 2, th));
        EQ(P(nvnCommandBufferBindUniformBuffers)(CB_, NVN_SHADER_STAGE_VERTEX, 4, 3, r3));
        EQ(P(nvnCommandBufferBindUniformBuffers)(CB_, NVN_SHADER_STAGE_VERTEX, 14, 3, r3));   // past slot 16: the two slots inside it
        EQ(P(nvnCommandBufferBindUniformBuffers)(CB_, NVN_SHADER_STAGE_FRAGMENT, 0, 2, rbig));
        EQ(P(nvnCommandBufferBindStorageBuffer)(CB_, NVN_SHADER_STAGE_COMPUTE, 5, 0x40000, 0x1000));
        EQ(P(nvnCommandBufferBindStorageBuffers)(CB_, NVN_SHADER_STAGE_COMPUTE, 1, 3, r3));
        EQ(P(nvnCommandBufferBindStorageBuffers)(CB_, NVN_SHADER_STAGE_COMPUTE, 0, 2, rbig));
        EQ(P(nvnCommandBufferBindVertexBuffers)(CB_, 1, 3, r3));
        EQ(P(nvnCommandBufferBindVertexBuffers)(CB_, 0, 2, rbig));
        EQ(P(nvnCommandBufferBindVertexAttribState)(CB_, 17, va));
        EQ(P(nvnCommandBufferBindVertexStreamState)(CB_, 3, vs));
        EQ(P(nvnCommandBufferBindVertexBuffer)(CB_, 0, 0x20000, 0x1000); P(nvnCommandBufferBindUniformBuffer)(CB_, NVN_SHADER_STAGE_VERTEX, 3, 0x30000, 0x100);
           P(nvnCommandBufferBindTexture)(CB_, NVN_SHADER_STAGE_FRAGMENT, 0, 0x1ff00002); P(nvnCommandBufferDrawElementsBaseVertex)(CB_, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_SHORT, 300, 0x10000, 7));
        NVNbufferRange ua[3] = {{0x30000, 0x100}, {0x30100, 0x10000}, {0x7fff00, 0}}, un[2] = {{0x30010, 0x100}, {0x30000, 0x40000}};
        EQ(P(nvnCommandBufferBindUniformBuffer)(CB_, NVN_SHADER_STAGE_FRAGMENT, 13, UINT64_C(0xfedcba987600), 0x3ffff));
        EQ(P(nvnCommandBufferBindUniformBuffer)(CB_, NVN_SHADER_STAGE_FRAGMENT, 2, 0x30010, 0x100));   // not 256-aligned: the 24-byte form
        EQ(P(nvnCommandBufferBindUniformBuffers)(CB_, NVN_SHADER_STAGE_GEOMETRY, 1, 3, ua));
        EQ(P(nvnCommandBufferBindUniformBuffers)(CB_, NVN_SHADER_STAGE_VERTEX, 0, 2, un));
        NVNcolorState cs; P(nvnColorStateSetDefaults)(&cs); P(nvnColorStateSetBlendEnable)(&cs, 3, 1); P(nvnColorStateSetLogicOp)(&cs, NVN_LOGIC_OP_XOR);
        NVNdepthStencilState dss; P(nvnDepthStencilStateSetDefaults)(&dss); P(nvnDepthStencilStateSetDepthFunc)(&dss, NVN_DEPTH_FUNC_GEQUAL); P(nvnDepthStencilStateSetStencilTestEnable)(&dss, 1);
        NVNblendState bls; P(nvnBlendStateSetDefaults)(&bls); P(nvnBlendStateSetBlendTarget)(&bls, 2);
        NVNchannelMaskState cms; P(nvnChannelMaskStateSetDefaults)(&cms); P(nvnChannelMaskStateSetChannelMask)(&cms, 7, 1, 0, 1, 0);
        NVNpolygonState pls; P(nvnPolygonStateSetDefaults)(&pls); P(nvnPolygonStateSetCullFace)(&pls, NVN_FACE_BACK);
        NVNmultisampleState mss; P(nvnMultisampleStateSetDefaults)(&mss); P(nvnMultisampleStateSetSamples)(&mss, 4);
        EQ(P(nvnCommandBufferBindColorState)(CB_, &cs)); EQ(P(nvnCommandBufferBindDepthStencilState)(CB_, &dss)); EQ(P(nvnCommandBufferBindBlendState)(CB_, &bls));
        EQ(P(nvnCommandBufferBindChannelMaskState)(CB_, &cms)); EQ(P(nvnCommandBufferBindPolygonState)(CB_, &pls)); EQ(P(nvnCommandBufferBindMultisampleState)(CB_, &mss));
        EQ(P(nvnCommandBufferBarrier)(CB_, 0x1f)); EQ(P(nvnCommandBufferBarrier)(CB_, 1 << 30));
        EQ(P(nvnCommandBufferSetPrimitiveRestart)(CB_, 1, -1)); EQ(P(nvnCommandBufferSetPrimitiveRestart)(CB_, 1, 0xffff)); EQ(P(nvnCommandBufferSetPrimitiveRestart)(CB_, 0, 0x7fffffff));
        EQ(P(nvnCommandBufferSetScissor)(CB_, 0, 0, 1920, 1080)); EQ(P(nvnCommandBufferSetScissor)(CB_, -4, 0, 70000, 8));
        // NVN polygons (9; Metal has none) are recorded as triangle fans (6), both ways and through every draw call, and other primitives keep theirs
        for (int k = 0; k < 2; k++) {
            g_rec_compact = !k; P(nvnCommandBufferAddCommandMemory)(&ce, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&ce);
            P(nvnCommandBufferDrawArrays)(CB_, NVN_DRAW_PRIMITIVE_POLYGON, 0, 5);
            P(nvnCommandBufferDrawArraysInstanced)(CB_, NVN_DRAW_PRIMITIVE_POLYGON, 0, 5, 1, 2);
            P(nvnCommandBufferDrawArraysIndirect)(CB_, NVN_DRAW_PRIMITIVE_POLYGON, 0x30000);
            P(nvnCommandBufferDrawElements)(CB_, NVN_DRAW_PRIMITIVE_POLYGON, NVN_INDEX_TYPE_UNSIGNED_SHORT, 6, 0x10000);
            P(nvnCommandBufferDrawElementsIndirect)(CB_, NVN_DRAW_PRIMITIVE_POLYGON, NVN_INDEX_TYPE_UNSIGNED_SHORT, 0x10000, 0x20000);
            P(nvnCommandBufferDrawTransformFeedback)(CB_, NVN_DRAW_PRIMITIVE_POLYGON, 0x40000);
            P(nvnCommandBufferDrawArrays)(CB_, NVN_DRAW_PRIMITIVE_QUADS, 0, 4);
            // quad strips (8; Metal has none) are recorded as triangle strips (5), the same coverage
            P(nvnCommandBufferDrawArrays)(CB_, NVN_DRAW_PRIMITIVE_QUAD_STRIP, 0, 7);   // 7: the odd last vertex is dropped (GL draws 2 quads, the strip would draw 5 triangles)
            P(nvnCommandBufferDrawElements)(CB_, NVN_DRAW_PRIMITIVE_QUAD_STRIP, NVN_INDEX_TYPE_UNSIGNED_SHORT, 6, 0x10000);
            P(nvnCommandBufferDrawElementsIndirect)(CB_, NVN_DRAW_PRIMITIVE_QUAD_STRIP, NVN_INDEX_TYPE_UNSIGNED_SHORT, 0x10000, 0x20000);
            size_t ln; uint8_t *l = nvn_rec_linear(P(nvnCommandBufferEndRecording)(&ce), &ln);
            int fans = 0, quads = 0, strips = 0, other = 0, odd = 0;
            for (size_t o = 0; o + 8 <= ln; ) { op_hdr hh; memcpy(&hh, l + o, 8); if (!hh.size) break;
                if (hh.op == OP_DRAW || hh.op == OP_DRAW_IDX) { int32_t pr; memcpy(&pr, l + o + 8, 4); if (pr == 6) fans++; else if (pr == 7) quads++; else if (pr == 5) strips++; else other++;
                    if (hh.op == OP_DRAW && pr == 5) { p_draw dd = {0}; memcpy(&dd, l + o + 8, MIN(sizeof dd, (size_t)hh.size - 8)); odd += dd.count != 6; } }
                o += hh.size; }
            free(l);
            EXPECT(k ? "polygon draws recorded as fans (canonical)" : "polygon draws recorded as fans (compact)", 6, fans);
            EXPECT(k ? "quads keep their primitive (canonical)" : "quads keep their primitive (compact)", 10, quads * 10 + other);
            EXPECT(k ? "quad strips recorded as triangle strips (canonical)" : "quad strips recorded as triangle strips (compact)", 3, strips);
            EXPECT(k ? "a quad strip's odd last vertex dropped (canonical)" : "a quad strip's odd last vertex dropped (compact)", 0, odd);
        }
        g_rec_compact = 1;
        // A range a stage's table does not hold records nothing, either way (SetViewports with first -1 wrote S.vp[-1] at replay; a first near INT_MAX overflowed first + n)
        size_t ln0; { P(nvnCommandBufferAddCommandMemory)(&ce, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&ce); free(nvn_rec_linear(P(nvnCommandBufferEndRecording)(&ce), &ln0)); }
        #define NONE(...) do { for (int k = 0; k < 2; k++) { size_t ln; g_rec_compact = !k; P(nvnCommandBufferAddCommandMemory)(&ce, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&ce); __VA_ARGS__; \
                free(nvn_rec_linear(P(nvnCommandBufferEndRecording)(&ce), &ln)); if (ln != ln0) { bad++; printf("out-of-range bind recorded at line %d (%s): %zu bytes\n", __LINE__, k ? "canonical" : "compact", ln); } } \
            g_rec_compact = 1; } while (0)
        NVNviewportSwizzle sw4[4] = {0};
        NONE(P(nvnCommandBufferSetViewports)(CB_, -1, 1, vp)); NONE(P(nvnCommandBufferSetViewports)(CB_, 0x7fffffff, 1, vp)); NONE(P(nvnCommandBufferSetViewportSwizzles)(CB_, -1, 1, sw4));
        NONE(P(nvnCommandBufferBindVertexBuffers)(CB_, -1, 1, r3)); NONE(P(nvnCommandBufferBindVertexBuffers)(CB_, 0x7fffffff, 2, r3));
        NONE(P(nvnCommandBufferBindTextures)(CB_, NVN_SHADER_STAGE_FRAGMENT, -1, 1, th)); NONE(P(nvnCommandBufferBindTextures)(CB_, NVN_SHADER_STAGE_FRAGMENT, 0x7fffffff, 3, th));
        NONE(P(nvnCommandBufferBindSeparateSamplers)(CB_, NVN_SHADER_STAGE_FRAGMENT, -2, 2, sh)); NONE(P(nvnCommandBufferBindImages)(CB_, NVN_SHADER_STAGE_FRAGMENT, 32, 1, ih));
        NONE(h_nvnCommandBufferBindTexturesDeferred(CB_, NVN_SHADER_STAGE_FRAGMENT, -1, 1, th)); NONE(P(nvnCommandBufferBindTextures)(CB_, (NVNshaderStage)-1, 0, 1, th));
        NONE(P(nvnCommandBufferBindUniformBuffer)(CB_, NVN_SHADER_STAGE_VERTEX, -1, 0x20000, 0x100)); NONE(P(nvnCommandBufferBindUniformBuffers)(CB_, (NVNshaderStage)-1, 0, 2, r3));
        NONE(P(nvnCommandBufferBindStorageBuffer)(CB_, NVN_SHADER_STAGE_COMPUTE, 16, 0x40000, 0x1000)); NONE(P(nvnCommandBufferBindStorageBuffers)(CB_, NVN_SHADER_STAGE_COMPUTE, -1, 2, r3));
        #undef NONE
        #undef EQ
        #undef CB_
        printf("(compact records: %d cases, %d smaller, %zu bytes saved)\n", cases, smaller, saved);
        EXPECT("compact records expand to the canonical ones, in no more bytes", 0, bad);
        EXPECT("compact records are smaller in most cases", 1, smaller >= 35);
        P(nvnCommandBufferFinalize)(&ce); P(nvnMemoryPoolFinalize)(&mp);
    }
    // 5c. DM_NVN_NQ_BULK (upstream 6ccaca8e2): every op nq_flatten copies whole names no object the queue snapshots and passes cap_rec_fields on any payload (NX 18's own op list);
    //     a list of plain, compact and special records flattens to the same nodes, bytes and signals either way. DM_NVN_REC_FAST: a recording through small segments (host-lent
    //     ones past the first) comes out the same records and memory used either way
    {
        int plain_bad = 0, nplain = 0;
        #define NQ_PLAIN_CHECK(mask, bad) do { (bad) = 0; for (uint32_t op = 0; op < OP_COUNT_; op++) { if ((mask) >> op & 1) continue; \
            for (int pat = 0; pat < 2; pat++) { static uint8_t pl[1024]; memset(pl, pat ? 0x01 : 0, sizeof pl); g_spy_obj = 0; \
                int ok = cap_rec_fields(op, pl, sizeof pl + 8, &spy_ops, NULL); if (!ok || g_spy_obj) { (bad)++; if ((mask) == NQ_SPECIAL) printf("op %u is not plain (cap_rec_fields %d, snapshots an object %d)\n", op, ok, g_spy_obj); } } } } while (0)
        NQ_PLAIN_CHECK(NQ_SPECIAL, plain_bad);
        for (uint32_t op = 0; op < OP_COUNT_; op++) nplain += nq_plain_op(op);
        EXPECT("NQ_BULK: every plain op names no queue-snapshotted object and is never refused by cap_rec_fields", 0, plain_bad);
        EXPECT("NQ_BULK: most ops are plain", 1, nplain >= 40 && !nq_plain_op(OP_COUNT_) && !nq_plain_op(OPC_BASE));
        int ctl_bad; NQ_PLAIN_CHECK(NQ_SPECIAL & ~(1ull << OP_BIND_PROGRAM) & ~(1ull << OP_SET_RT), ctl_bad);
        EXPECT("NQ_BULK negative control: a mask without BIND_PROGRAM and SET_RT fails the walk", 1, ctl_bad >= 2);
        #undef NQ_PLAIN_CHECK
        static uint32_t ev_w[1024] __attribute__((aligned(4096)));
        NVNmemoryPoolBuilder eb; NVNmemoryPool ep; P(nvnMemoryPoolBuilderSetDefaults)(&eb); P(nvnMemoryPoolBuilderSetStorage)(&eb, ev_w, sizeof ev_w); P(nvnMemoryPoolInitialize)(&ep, &eb);
        NVNeventBuilder evb; NVNevent ev[2]; P(nvnEventBuilderSetDefaults)(&evb); P(nvnEventBuilderSetStorage)(&evb, &ep, 0); P(nvnEventInitialize)(&ev[0], &evb); P(nvnEventBuilderSetStorage)(&evb, &ep, 64); P(nvnEventInitialize)(&ev[1], &evb);
        static uint8_t m[1 << 16] __attribute__((aligned(4096))); NVNmemoryPoolBuilder mb; NVNmemoryPool mp; NVNcommandBuffer ce;
        P(nvnMemoryPoolBuilderSetDefaults)(&mb); P(nvnMemoryPoolBuilderSetStorage)(&mb, m, sizeof m); P(nvnMemoryPoolInitialize)(&mp, &mb);
        P(nvnCommandBufferInitialize)(&ce, &dev);
        NVNcolorState cs; P(nvnColorStateSetDefaults)(&cs); P(nvnColorStateSetBlendEnable)(&cs, 1, 1);
        float bc[4] = {0.25f, 0.5f, 0.75f, 1};
        NVNbufferRange vb3[3] = {{0x40000, 0x100}, {0x41000, 0x200}, {0x42000, UINT64_C(0x100000001)}};   // one too large for a compact record: a canonical BIND_VBUF
        // the recording: runs of plain records, compact records, ops 58 / 59 (depth bounds, line width), signals (some a second signal of a word, which cuts the node), a canonical vertex bind
        #define NQ_LIST(cb) do { for (int i = 0; i < 40; i++) { \
                P(nvnCommandBufferSetScissor)(cb, i, 0, 1280, 720); P(nvnCommandBufferSetDepthBounds)(cb, 1, 0.1f, 0.9f); P(nvnCommandBufferSetLineWidth)(cb, 2.0f + i); P(nvnCommandBufferSetBlendColor)(cb, bc); \
                P(nvnCommandBufferBindUniformBuffer)(cb, NVN_SHADER_STAGE_FRAGMENT, i & 7, 0x30000 + 0x100 * (uint64_t)i, 0x100); P(nvnCommandBufferBindColorState)(cb, &cs); \
                if (i % 9 == 4) P(nvnCommandBufferSignalEvent)(cb, &ev[i & 1], NVN_EVENT_SIGNAL_MODE_WRITE, NVN_EVENT_SIGNAL_LOCATION_BOTTOM, 0, (uint32_t)i); \
                if (i % 13 == 6) P(nvnCommandBufferBindVertexBuffers)(cb, 0, 3, vb3); \
                P(nvnCommandBufferDrawElementsBaseVertex)(cb, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_SHORT, 12 + i, 0x10000, 3); P(nvnCommandBufferSetDepthClamp)(cb, i & 1); \
                P(nvnCommandBufferClearBuffer)(cb, 0x50000, 16, (uint32_t)i); } } while (0)
        P(nvnCommandBufferAddCommandMemory)(&ce, &mp, 0, sizeof m); P(nvnCommandBufferBeginRecording)(&ce); NQ_LIST(&ce);
        NVNcommandHandle hm = P(nvnCommandBufferEndRecording)(&ce);
        nq_job jb[2]; int saved_bulk = nq_bulk; uint64_t runs0 = atomic_load(&nq_stat_bulk_runs);
        for (int k = 0; k < 2; k++) { memset(&jb[k], 0, sizeof jb[k]); jb[k].objects.klen = 16; nq_bulk = !k; nq_flatten(&jb[k], (const uint8_t *)(uintptr_t)hm); nq_end(&jb[k]); }
        nq_bulk = saved_bulk;
        int same = 1, nodes = 0, sigs = 0;
        for (nq_node *a = jb[0].first, *b = jb[1].first; a || b; a = a ? a->next : NULL, b = b ? b->next : NULL) {
            if (!a || !b || a->kind != b->kind || a->length != b->length || a->nsignals != b->nsignals || a->closed != b->closed || (a->length && memcmp(a->bytes, b->bytes, a->length))) { same = 0; break; }
            for (unsigned i = 0; i < a->nsignals; i++) same &= a->signals[i].word == b->signals[i].word && a->signals[i].value == b->signals[i].value && a->signals[i].mode == b->signals[i].mode;
            nodes++; sigs += a->nsignals; }
        EXPECT("NQ_BULK: the list flattens to the same nodes, bytes and signals as record by record", 1, same && nodes >= 2 && sigs >= 4);
        EXPECT("NQ_BULK: runs were copied whole", 1, atomic_load(&nq_stat_bulk_runs) - runs0 >= 40);
        // negative control: a CLEAR_TEX record copied whole keeps the game's texture object pointer, where nq_record_one puts the queue's snapshot
        {   static tex_t tx; memset(&tx, 0, sizeof tx); tx.magic = MAGIC('T', 'E', 'X', 0); tx.serial = 0x7f000001;
            uint32_t rsz = (uint32_t)((8 + sizeof(p_clear_tex) + 7) & ~7u); uint8_t *rp = calloc(1, rsz); op_hdr h0 = {OP_CLEAR_TEX, rsz}; memcpy(rp, &h0, 8); const tex_t *tp = &tx; memcpy(rp + 8, &tp, 8);
            nq_job *jp = calloc(1, sizeof *jp); jp->objects.klen = 16; nq_record_one(jp, rp, h0); nq_end(jp);
            nq_job jr = {0}; jr.objects.klen = 16; nq_node *rn = nq_open_commands(&jr); nq_bytes(rn, rp, h0.size); nq_end(&jr);
            const tex_t *snap, *raw; memcpy(&snap, jp->first->bytes + 8, 8); memcpy(&raw, jr.first->bytes + 8, 8);
            EXPECT("NQ_BULK negative control: a texture clear copied whole would name the game's object, not the snapshot", 1, raw == &tx && snap != raw && snap && snap->serial == tx.serial);
            nq_node_free(jr.first); free(jr.objects.keys); free(jr.objects.vals); for (nq_node *n = jp->first, *nx; n; n = nx) { nx = n->next; nq_node_free(n); } nq_job_free(jp); free(rp); }
        for (int k = 0; k < 2; k++) { for (nq_node *n = jb[k].first, *nx; n; n = nx) { nx = n->next; nq_node_free(n); } free(jb[k].objects.keys); free(jb[k].objects.vals); }
        // DM_NVN_REC_FAST: the same list twice through 1 KB of the game's memory and host-lent segments past it, both ways
        { size_t u[2], ln[2]; uint8_t *l[2]; int saved = g_rec_fast;
          for (int k = 0; k < 2; k++) { g_rec_fast = !k; P(nvnCommandBufferAddCommandMemory)(&ce, &mp, 0, 1024); P(nvnCommandBufferBeginRecording)(&ce); NQ_LIST(&ce); NQ_LIST(&ce);
              NVNcommandHandle hh = P(nvnCommandBufferEndRecording)(&ce); u[k] = P(nvnCommandBufferGetCommandMemoryUsed)(&ce); l[k] = nvn_rec_linear(hh, &ln[k]); }
          g_rec_fast = saved;
          EXPECT("REC_FAST: the same records and memory used with the fast cases as through the full paths", 1, ln[0] == ln[1] && !memcmp(l[0], l[1], ln[0]) && u[0] == u[1] && ln[0] > 8192);
          free(l[0]); free(l[1]); }
        // T_NQ_BENCH=1: flattening and recording one list of 50 rounds of the above, best of 9, both ways
        if (getenv("T_NQ_BENCH")) {
            static uint8_t big[4 << 20] __attribute__((aligned(4096))); NVNmemoryPoolBuilder bb; NVNmemoryPool bp; P(nvnMemoryPoolBuilderSetDefaults)(&bb); P(nvnMemoryPoolBuilderSetStorage)(&bb, big, sizeof big); P(nvnMemoryPoolInitialize)(&bp, &bb);
            P(nvnCommandBufferAddCommandMemory)(&ce, &bp, 0, sizeof big); P(nvnCommandBufferBeginRecording)(&ce); for (int r = 0; r < 50; r++) NQ_LIST(&ce);
            NVNcommandHandle hb = P(nvnCommandBufferEndRecording)(&ce); size_t nb; free(nvn_rec_linear(hb, &nb));
            double best[2] = {1e9, 1e9}, rbest[2] = {1e9, 1e9}; int saved2 = nq_bulk, saved3 = g_rec_fast;
            for (int it = 0; it < 9; it++) for (int k = 0; k < 2; k++) {
                nq_bulk = !k; nq_job jj = {0}; jj.objects.klen = 16; struct timespec t0, t1; clock_gettime(CLOCK_MONOTONIC, &t0);
                nq_flatten(&jj, (const uint8_t *)(uintptr_t)hb); nq_end(&jj); clock_gettime(CLOCK_MONOTONIC, &t1);
                double us = (t1.tv_sec - t0.tv_sec) * 1e6 + (t1.tv_nsec - t0.tv_nsec) / 1e3; if (us < best[k]) best[k] = us;
                for (nq_node *n = jj.first, *nx; n; n = nx) { nx = n->next; nq_node_free(n); } free(jj.objects.keys); free(jj.objects.vals);
                g_rec_fast = !k; clock_gettime(CLOCK_MONOTONIC, &t0); P(nvnCommandBufferAddCommandMemory)(&ce, &bp, 0, sizeof big); P(nvnCommandBufferBeginRecording)(&ce); for (int r = 0; r < 50; r++) NQ_LIST(&ce); P(nvnCommandBufferEndRecording)(&ce); clock_gettime(CLOCK_MONOTONIC, &t1);
                us = (t1.tv_sec - t0.tv_sec) * 1e6 + (t1.tv_nsec - t0.tv_nsec) / 1e3; if (us < rbest[k]) rbest[k] = us; }
            double dbest[2] = {1e9, 1e9};   // draws, uniform binds and scissors alone, through entry points looked up once: the record paths without the lookups or the calls' own work
            NVNT_nvnCommandBufferBindUniformBuffer f_ubo = P(nvnCommandBufferBindUniformBuffer); NVNT_nvnCommandBufferSetScissor f_sc = P(nvnCommandBufferSetScissor); NVNT_nvnCommandBufferDrawElementsBaseVertex f_dr = P(nvnCommandBufferDrawElementsBaseVertex);
            for (int it = 0; it < 9; it++) for (int k = 0; k < 2; k++) { g_rec_fast = !k; struct timespec t0, t1; clock_gettime(CLOCK_MONOTONIC, &t0);
                P(nvnCommandBufferAddCommandMemory)(&ce, &bp, 0, sizeof big); P(nvnCommandBufferBeginRecording)(&ce);
                for (int i = 0; i < 20000; i++) { f_ubo(&ce, NVN_SHADER_STAGE_FRAGMENT, i & 7, 0x30000 + 0x100 * (uint64_t)(i & 63), 0x100); f_sc(&ce, i & 255, 0, 1280, 720); f_dr(&ce, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_SHORT, 12, 0x10000, 3); }
                P(nvnCommandBufferEndRecording)(&ce); clock_gettime(CLOCK_MONOTONIC, &t1);
                double us = (t1.tv_sec - t0.tv_sec) * 1e6 + (t1.tv_nsec - t0.tv_nsec) / 1e3; if (us < dbest[k]) dbest[k] = us; }
            nq_bulk = saved2; g_rec_fast = saved3;
            printf("t_nvn bench: %zu KB of records, flatten %.0f us record by record (DM_NVN_NQ_BULK=0) vs %.0f us in runs; recording them through name lookups %.0f us full paths (DM_NVN_REC_FAST=0) vs %.0f us; 60,000 uniform binds, scissors and draws %.0f vs %.0f us\n", nb >> 10, best[1], best[0], rbest[1], rbest[0], dbest[1], dbest[0]);
            P(nvnMemoryPoolFinalize)(&bp);
        }
        #undef NQ_LIST
        P(nvnCommandBufferFinalize)(&ce); P(nvnMemoryPoolFinalize)(&mp); P(nvnEventFinalize)(&ev[0]); P(nvnEventFinalize)(&ev[1]); P(nvnMemoryPoolFinalize)(&ep);
    }
    // 5b''. Host segment sizes (hostseg_size), as Super Mario Odyssey grants 512 bytes from an empty pool before recording: such a grant gets a HOSTSEG_SMALL segment; a recording
    //       that outgrows it with no callback goes on in a full one, as a second piece of its control list, and replays whole through its handle; a record larger than HOSTSEG_SZ gets a segment that holds it;
    //       a free small segment is not taken for a full one, and the cap counts every segment's bytes
    {
        NVNcommandBuffer c4, c5; P(nvnCommandBufferInitialize)(&c4, &dev); P(nvnCommandBufferInitialize)(&c5, &dev);
        EXPECT("empty pool, 512 bytes, outside a recording: a small segment", HOSTSEG_SMALL, hostseg_size(CB(&c4), 1, 512));
        EXPECT("empty pool, 0 bytes: a full segment", HOSTSEG_SZ, hostseg_size(CB(&c4), 1, 0));
        EXPECT("empty pool, more than HOSTSEG_SMALL: a full segment", HOSTSEG_SZ, hostseg_size(CB(&c4), 1, HOSTSEG_SMALL + 1));
        EXPECT("a record larger than HOSTSEG_SZ: a segment that holds it", 1, hostseg_size(CB(&c4), 0, HOSTSEG_SZ + 64) >= HOSTSEG_SZ + 64);
        P(nvnCommandBufferAddCommandMemory)(&c4, NULL, 0, 512);
        uint8_t *small = CB(&c4)->cur;
        EXPECT("the grant lends HOSTSEG_SMALL bytes", HOSTSEG_SMALL, CB(&c4)->end - small);
        P(nvnCommandBufferBeginRecording)(&c4);
        EXPECT("empty pool, 512 bytes, inside a recording: a full segment", HOSTSEG_SZ, hostseg_size(CB(&c4), 1, 512));
        static uint8_t dst[8192] __attribute__((aligned(4096))), d1[32], d2[HOSTSEG_SMALL + 256];
        memset(dst, 0, sizeof dst); memset(d1, 0x35, sizeof d1); memset(d2, 0x6A, sizeof d2);
        NVNmemoryPoolBuilder db; NVNmemoryPool dp; P(nvnMemoryPoolBuilderSetDefaults)(&db); P(nvnMemoryPoolBuilderSetStorage)(&db, dst, sizeof dst); P(nvnMemoryPoolInitialize)(&dp, &db);
        P(nvnCommandBufferUpdateUniformBuffer)(&c4, (uintptr_t)dst, sizeof dst, 0, sizeof d1, d1);
        P(nvnCommandBufferUpdateUniformBuffer)(&c4, (uintptr_t)dst, sizeof dst, 64, sizeof d2, d2);
        NVNcommandHandle h4 = P(nvnCommandBufferEndRecording)(&c4);
        op_hdr h0; memcpy(&h0, small, sizeof h0); uint64_t e0 = ctl_at(h4, 0), e1 = ctl_at(h4, 1);
        EXPECT("the list's first piece is the first record, in the small segment", 1, ctl_kind(e0) == CTL_CHUNK && !(e0 & CTL_LAST) && ctl_addr(e0) == small && ctl_len(e0) == h0.size);
        EXPECT("the record that does not fit is the last piece, elsewhere", 1, ctl_kind(e1) == CTL_CHUNK && (e1 & CTL_LAST) && (ctl_addr(e1) < small || ctl_addr(e1) >= small + HOSTSEG_SMALL));
        P(nvnQueueSubmitCommands)(&q, 1, &h4); P(nvnQueueFinish)(&q);
        EXPECT("the first record replays", 0, memcmp(dst, d1, sizeof d1));
        EXPECT("the record in the second piece replays", 0, memcmp(dst + 64, d2, sizeof d2));
        P(nvnCommandBufferBeginRecording)(&c4);
        uint8_t *big = cmd_alloc(CB(&c4), HOSTSEG_SZ + 64);
        EXPECT("a record larger than HOSTSEG_SZ fits its segment", 1, CB(&c4)->end - big >= HOSTSEG_SZ + 64);
        P(nvnCommandBufferEndRecording)(&c4);
        pthread_mutex_lock(&g_hostseg_mu); int si = -1; for (int i = 0; i < g_nhostseg; i++) if (g_hostseg[i].mem == small) si = i; if (si >= 0) g_hostseg[si].busy = 0; pthread_mutex_unlock(&g_hostseg_mu);
        P(nvnCommandBufferAddCommandMemory)(&c5, NULL, 0, 0);
        EXPECT("a free small segment is not taken for a full one", 1, si >= 0 && CB(&c5)->cur != small && CB(&c5)->end - CB(&c5)->cur == HOSTSEG_SZ);
        P(nvnCommandBufferAddCommandMemory)(&c5, NULL, 0, 512);
        EXPECT("but is taken again for a small one", 1, CB(&c5)->cur == small);
        uint64_t sum = 0; for (int i = 0; i < g_nhostseg; i++) sum += g_hostseg[i].n;
        EXPECT("the cap counts every segment's bytes", sum, g_hostseg_bytes);
        P(nvnCommandBufferFinalize)(&c4); P(nvnCommandBufferFinalize)(&c5); P(nvnMemoryPoolFinalize)(&dp);
    }

    // 5b'''. FenceSync / WaitSync record as CTL_SYNC control entries (no command memory): a game whose OUT_OF_COMMAND_MEMORY callback calls
    //        nvnCommandBufferFenceSync before AddCommandMemory (Cars 3: Driven to Win) must not recurse, and CallCommands / CopyCommands /
    //        nvn_rec_linear / queue replay must preserve the sync tokens in order.
    {
        static uint8_t rmem[16384] __attribute__((aligned(4096))), rctl[4096], rctl2[4096], rctl3[4096], dst_b[4096] __attribute__((aligned(4096)));
        NVNmemoryPoolBuilder mb; NVNmemoryPool rp, dp;
        P(nvnMemoryPoolBuilderSetDefaults)(&mb); P(nvnMemoryPoolBuilderSetStorage)(&mb, rmem, sizeof rmem); P(nvnMemoryPoolInitialize)(&rp, &mb);
        P(nvnMemoryPoolBuilderSetStorage)(&mb, dst_b, sizeof dst_b); P(nvnMemoryPoolInitialize)(&dp, &mb);
        NVNsync sf, sw; P(nvnSyncInitialize)(&sf, &dev); P(nvnSyncInitialize)(&sw, &dev);
        ring_cb_ctx rctx = { &rp, &sf, 0, sizeof rmem, sizeof rmem - 832, 0, 0 };
        NVNcommandBuffer cr, ccall, ccopy;
        P(nvnCommandBufferInitialize)(&cr, &dev); P(nvnCommandBufferAddControlMemory)(&cr, rctl, sizeof rctl);
        P(nvnCommandBufferSetMemoryCallback)(&cr, ring_fence_cb); P(nvnCommandBufferSetMemoryCallbackData)(&cr, &rctx);
        // Grant an 832 B (0x340) tail (>= 512 B MIN_COMMAND_SIZE), then issue a 1,856 B UpdateUniformBuffer (Cars 3's exact pattern):
        // UpdateUniformBuffer must split within MIN_COMMAND_SIZE so the callback sees remaining < 512, fences without recursing, and wraps cleanly with 0 host segments.
        size_t hostseg_before = g_nhostseg;
        P(nvnCommandBufferAddCommandMemory)(&cr, &rp, (ptrdiff_t)rctx.seg_off, 832);
        P(nvnCommandBufferBeginRecording)(&cr);
        P(nvnCommandBufferWaitSync)(&cr, &sw);
        EXPECT("WaitSync takes no command memory", 0, P(nvnCommandBufferGetCommandMemoryUsed)(&cr));
        uint8_t pat[1856]; for (size_t i = 0; i < sizeof pat; i++) pat[i] = (uint8_t)((i * 37 + 13) & 0xff);
        memset(dst_b, 0, sizeof dst_b);
        P(nvnCommandBufferUpdateUniformBuffer)(&cr, (NVNbufferAddress)(uintptr_t)dst_b, sizeof dst_b, 0, sizeof pat, pat);
        NVNcommandHandle hr = P(nvnCommandBufferEndRecording)(&cr);
        EXPECT("ring callback ran once without recursing on FenceSync", 1, rctx.calls);
        EXPECT("ring callback wrapped cleanly once remaining < 512 B", 1, rctx.wraps);
        EXPECT("splitting UpdateUniformBuffer lent no host segment", hostseg_before, g_nhostseg);
        // Verify nvn_rec_linear preserves OP_WAIT_SYNC, OP_FENCE_SYNC, and OP_UPDATE_UB
        size_t lsz = 0; uint8_t *lin = nvn_rec_linear(hr, &lsz);
        int saw_wait = 0, saw_fence = 0, saw_ub = 0;
        for (size_t off = 0; off + 8 <= lsz; ) {
            op_hdr h; memcpy(&h, lin + off, 8);
            if (h.op == OP_END) break;
            if (h.op == OP_WAIT_SYNC) saw_wait++;
            if (h.op == OP_FENCE_SYNC) saw_fence++;
            if (h.op == OP_UPDATE_UB) saw_ub++;
            off += h.size;
        }
        free(lin);
        EXPECT("linearized list has 1 WaitSync", 1, saw_wait);
        EXPECT("linearized list has 1 FenceSync", 1, saw_fence);
        EXPECT("linearized list split UpdateUniformBuffer into >= 2 chunks", 1, saw_ub >= 2);
        // Verify CallCommands and CopyCommands both preserve CTL_SYNC and replay writes all 1,856 bytes
        P(nvnCommandBufferInitialize)(&ccall, &dev); P(nvnCommandBufferAddControlMemory)(&ccall, rctl2, sizeof rctl2);
        P(nvnCommandBufferBeginRecording)(&ccall); P(nvnCommandBufferCallCommands)(&ccall, 1, &hr);
        NVNcommandHandle hcall = P(nvnCommandBufferEndRecording)(&ccall);
        P(nvnQueueSubmitCommands)(&q, 1, &hcall); P(nvnQueueFinish)(&q);
        EXPECT("CallCommands + split UpdateUniformBuffer copied all 1,856 bytes", 0, memcmp(dst_b, pat, sizeof pat));
        EXPECT("FenceSync in CTL_SYNC signaled the sync object", 0, P(nvnSyncWait)(&sf, 0));
        memset(dst_b, 0, sizeof dst_b);
        NVNsync sf2; P(nvnSyncInitialize)(&sf2, &dev);
        P(nvnCommandBufferInitialize)(&ccopy, &dev); P(nvnCommandBufferAddControlMemory)(&ccopy, rctl3, sizeof rctl3);
        P(nvnCommandBufferAddCommandMemory)(&ccopy, &rp, 4096, 4096);
        P(nvnCommandBufferBeginRecording)(&ccopy); P(nvnCommandBufferCopyCommands)(&ccopy, 1, &hr);
        P(nvnCommandBufferFenceSync)(&ccopy, &sf2, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
        NVNcommandHandle hcopy = P(nvnCommandBufferEndRecording)(&ccopy);
        P(nvnQueueSubmitCommands)(&q, 1, &hcopy); P(nvnQueueFinish)(&q);
        EXPECT("CopyCommands preserved split UpdateUniformBuffer bytes", 0, memcmp(dst_b, pat, sizeof pat));
        EXPECT("FenceSync after CopyCommands signaled sf2", 0, P(nvnSyncWait)(&sf2, 0));
        P(nvnCommandBufferFinalize)(&cr); P(nvnCommandBufferFinalize)(&ccall); P(nvnCommandBufferFinalize)(&ccopy);
        P(nvnSyncFinalize)(&sf); P(nvnSyncFinalize)(&sf2); P(nvnSyncFinalize)(&sw);
        P(nvnMemoryPoolFinalize)(&rp); P(nvnMemoryPoolFinalize)(&dp);
    }

    // 5b. Sync must hold the CPU back: first queue 24 copies of 64 MiB to keep the GPU busy, with the last one copying src to dst;
    //     the CPU rewrites src only after the fence wait returns. If the wait is released early, that last copy reads the rewritten src.
    {
        size_t big = 64u << 20, pgsz = 16384;
        uint8_t *heap; posix_memalign((void **)&heap, pgsz, 4 * big);
        uint8_t *busy_a = heap, *busy_b = heap + big, *bsrc = heap + 2 * big, *bdst = heap + 3 * big;
        memset(heap, 0, 4 * big); memset(bsrc, 0x5A, big);
        NVNmemoryPoolBuilder hb; NVNmemoryPool hp; P(nvnMemoryPoolBuilderSetDefaults)(&hb); P(nvnMemoryPoolBuilderSetStorage)(&hb, heap, 4 * big);
        P(nvnMemoryPoolInitialize)(&hp, &hb);
        P(nvnCommandBufferBeginRecording)(&cb);
        for (int i = 0; i < 24; i++) P(nvnCommandBufferCopyBufferToBuffer)(&cb, (NVNbufferAddress)busy_a, (NVNbufferAddress)busy_b, big, 0);
        P(nvnCommandBufferCopyBufferToBuffer)(&cb, (NVNbufferAddress)bsrc, (NVNbufferAddress)bdst, big, 0);
        NVNcommandHandle hb2 = P(nvnCommandBufferEndRecording)(&cb);
        NVNsync sb; P(nvnSyncInitialize)(&sb, &dev);
        uint64_t t0 = now_ns();
        P(nvnQueueSubmitCommands)(&q, 1, &hb2); P(nvnQueueFenceSync)(&q, &sb, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
        int w0 = P(nvnSyncWait)(&sb, 0);
        int w1 = P(nvnSyncWait)(&sb, 10000000000ull);
        double ms = (now_ns() - t0) / 1e6;
        memset(bsrc, 0xC3, big);                                       // rewrite only after the wait is released
        size_t bad = 0; for (size_t i = 0; i < big; i += 4096) bad += bdst[i] != 0x5A;
        printf("(GPU busy for about %.1f ms)\n", ms);
        EXPECT("zero-timeout wait right after submit = timeout (2)", 2, w0);
        EXPECT("long wait = condition satisfied (1)", 1, w1);
        EXPECT("dst holds only the pre-rewrite value (16384 samples)", 0, bad);
        P(nvnMemoryPoolFinalize)(&hp); free(heap);
    }

    // 6. Sync / window / present
    NVNsync s1, s2; P(nvnSyncInitialize)(&s1, &dev); P(nvnSyncInitialize)(&s2, &dev);
    EXPECT("wait on a sync never fenced since Initialize = already signaled (0)", 0, P(nvnSyncWait)(&s1, 0));   // the console's driver initializes it signalled (docs/reference/nvn-objects.md)
    P(nvnQueueFenceSync)(&q, &s1, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
    EXPECT("wait after fence = already signaled (0)", 0, P(nvnSyncWait)(&s1, 0));
    NVNtexture sc[2]; NVNtextureBuilder tb; P(nvnTextureBuilderSetDevice)(&tb, &dev); P(nvnTextureBuilderSetDefaults)(&tb);
    P(nvnTextureBuilderSetWidth)(&tb, 1280); P(nvnTextureBuilderSetHeight)(&tb, 720); P(nvnTextureBuilderSetFormat)(&tb, NVN_FORMAT_RGBA8);
    P(nvnTextureBuilderSetStorage)(&tb, &pool, 0); P(nvnTextureInitialize)(&sc[0], &tb); P(nvnTextureInitialize)(&sc[1], &tb);
    EXPECT("texture width", 1280, P(nvnTextureGetWidth)(&sc[0]));
    NVNtexture *scp[2] = {&sc[0], &sc[1]};
    NVNwindowBuilder wb; NVNwindow win; P(nvnWindowBuilderSetDevice)(&wb, &dev); P(nvnWindowBuilderSetDefaults)(&wb);
    NVNtexture *missing_first[2] = {NULL, &sc[1]};
    P(nvnWindowBuilderSetTextures)(&wb, 2, missing_first);
    EXPECT("WindowInitialize with null first texture", 1, P(nvnWindowInitialize)(&win, &wb));
    P(nvnWindowBuilderSetTextures)(&wb, 2, scp); EXPECT("WindowInitialize succeeds", 1, P(nvnWindowInitialize)(&win, &wb));
    int idx[4]; unsigned bi = 0; while (strcmp(nvn_names[bi], "nvnCommandBufferBarrier")) bi++; uint64_t barriers0 = nvn_slot[bi].cnt;   // earlier tests bind barriers too
    for (int f = 0; f < 4; f++) {
        P(nvnWindowAcquireTexture)(&win, &s2, &idx[f]);
        for (int b = 0; b < 5; b++) P(nvnCommandBufferBarrier)(&cb, 0);
        P(nvnQueuePresentTexture)(&q, &win, idx[f]);
    }
    EXPECT("swapchain rotates 0,1,0,1", 0x0101, idx[0] << 12 | idx[1] << 8 | idx[2] << 4 | idx[3]);
    // The acquire's sync is the GPU end of the present after the image's last one (DM_NVN_ACQ_NEXT), which can still be replaying here: a wait, then signalled
    NVNsyncWaitResult awr = P(nvnSyncWait)(&s2, 5000000000ull);
    EXPECT("wait on the acquire sync succeeds (0 or 1)", 1, awr == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || awr == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED);
    EXPECT("sync signaled after the acquire wait (0)", 0, P(nvnSyncWait)(&s2, 0));
    EXPECT("Barrier count = 4 frames × 5", 20, nvn_slot[bi].cnt - barriers0);

    // 6a. An acquired image's sync is the GPU end of the present after the image's last one (DM_NVN_ACQ_NEXT, hle_nvn.c win_t.next_ticket; upstream 1999cbd1f's cases)
    {
        NVNeventBuilder eb; NVNevent ev;
        static uint32_t ev_mem[4096] __attribute__((aligned(16384)));
        NVNmemoryPoolBuilder epb; NVNmemoryPool ep;
        P(nvnMemoryPoolBuilderSetDefaults)(&epb); P(nvnMemoryPoolBuilderSetStorage)(&epb, ev_mem, sizeof ev_mem);
        P(nvnMemoryPoolInitialize)(&ep, &epb);
        P(nvnEventBuilderSetDefaults)(&eb); P(nvnEventBuilderSetStorage)(&eb, &ep, 0);
        P(nvnEventInitialize)(&ev, &eb);
        NVNsync s_acq; P(nvnSyncInitialize)(&s_acq, &dev);
        P(nvnQueueFinish)(&q);
        // An image comes back once the present after its last one has run (hle_nvn.c win_t.next_ticket):
        // (a) 2-image CPU SyncWait (including zero-timeout poll): acquiring A again waits for B's held present
        // (b) Distinct-queue nvnQueueWaitSync: q2 waiting on A's acquire sync parks until q's held present of B publishes
        // (c) 3-image swapchain: acquiring 0 waits on 1 (not held 2) for both SyncWait and q2 QueueWaitSync; acquiring 1 waits on held 2
        // (d) nvnWindowSetNumActiveTextures 3->2 and 2->3 preserve each image's successor present
        {
            NVNqueueBuilder qb2; NVNqueue q2;
            P(nvnQueueBuilderSetDevice)(&qb2, &dev); P(nvnQueueBuilderSetDefaults)(&qb2);
            size_t qsz2 = P(nvnQueueBuilderGetQueueMemorySize)(&qb2);
            void *qmem2 = aligned_alloc(4096, qsz2);
            P(nvnQueueBuilderSetQueueMemory)(&qb2, qmem2, qsz2);
            EXPECT("distinct queue q2 initializes", 1, P(nvnQueueInitialize)(&q2, &qb2));
            NVNsync s_q2; P(nvnSyncInitialize)(&s_q2, &dev);
            typedef void (*set_b)(NVNwindowBuilder *, int);
            typedef void (*set_w)(NVNwindow *, int);

            // (a) 2-image CPU SyncWait + zero-timeout poll
            ev_mem[0] = 0;
            int ia = -1, ib = -1, ic = -1;
            P(nvnWindowAcquireTexture)(&win, &s_acq, &ia); P(nvnSyncWait)(&s_acq, UINT64_MAX);
            P(nvnQueuePresentTexture)(&q, &win, ia);
            P(nvnWindowAcquireTexture)(&win, &s_acq, &ib); P(nvnSyncWait)(&s_acq, UINT64_MAX);
            P(nvnCommandBufferBeginRecording)(&cb);
            P(nvnCommandBufferWaitEvent)(&cb, &ev, NVN_EVENT_WAIT_MODE_EQUAL, 1);
            NVNcommandHandle h_hold = P(nvnCommandBufferEndRecording)(&cb);
            P(nvnQueueSubmitCommands)(&q, 1, &h_hold);
            P(nvnQueuePresentTexture)(&q, &win, ib);
            P(nvnWindowAcquireTexture)(&win, &s_acq, &ic);
            EXPECT("2-image: image presented before held one comes back next", ia, ic);
            EXPECT("2-image: zero-timeout SyncWait expires while successor present is held", NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED, P(nvnSyncWait)(&s_acq, 0));
            EXPECT("2-image: finite SyncWait expires while successor present is held", NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED, P(nvnSyncWait)(&s_acq, 200000000ull));
            P(nvnEventSignal)(&ev, NVN_EVENT_SIGNAL_MODE_WRITE, 1);
            NVNsyncWaitResult r_next = P(nvnSyncWait)(&s_acq, 5000000000ull);
            EXPECT("2-image: SyncWait signals once held successor present runs", 1, r_next == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || r_next == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED);
            EXPECT("2-image: repeat zero-timeout SyncWait is already signaled", NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED, P(nvnSyncWait)(&s_acq, 0));
            P(nvnQueuePresentTexture)(&q, &win, ic);
            P(nvnQueueFinish)(&q);

            // (b) 2-image distinct-queue nvnQueueWaitSync waits on successor present
            ev_mem[0] = 0;
            P(nvnWindowAcquireTexture)(&win, &s_acq, &ia); P(nvnSyncWait)(&s_acq, UINT64_MAX);
            P(nvnQueuePresentTexture)(&q, &win, ia);
            P(nvnQueueFinish)(&q);   // ia's own present is already published and finished
            P(nvnWindowAcquireTexture)(&win, &s_acq, &ib); P(nvnSyncWait)(&s_acq, UINT64_MAX);
            P(nvnCommandBufferBeginRecording)(&cb);
            P(nvnCommandBufferWaitEvent)(&cb, &ev, NVN_EVENT_WAIT_MODE_EQUAL, 1);
            h_hold = P(nvnCommandBufferEndRecording)(&cb);
            P(nvnQueueSubmitCommands)(&q, 1, &h_hold);
            P(nvnQueuePresentTexture)(&q, &win, ib);
            P(nvnWindowAcquireTexture)(&win, &s_acq, &ic);
            EXPECT("2-image queue wait: reacquires image A", ia, ic);
            P(nvnQueueWaitSync)(&q2, &s_acq);
            P(nvnQueueFenceSync)(&q2, &s_q2, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
            EXPECT("distinct queue q2 parks on successor present while ev==0", NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED, P(nvnSyncWait)(&s_q2, 200000000ull));
            P(nvnEventSignal)(&ev, NVN_EVENT_SIGNAL_MODE_WRITE, 1);
            NVNsyncWaitResult r_q2 = P(nvnSyncWait)(&s_q2, 5000000000ull);
            EXPECT("distinct queue q2 proceeds once held successor present publishes", 1, r_q2 == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || r_q2 == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED);
            r_next = P(nvnSyncWait)(&s_acq, 5000000000ull);
            EXPECT("2-image queue wait: acquire sync also signals", 1, r_next == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || r_next == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED);
            P(nvnQueuePresentTexture)(&q, &win, ic);
            P(nvnQueueFinish)(&q); P(nvnQueueFinish)(&q2);

            // (c) 3-image swapchain: image 0 depends on present 1 (not held present 2); image 1 depends on held present 2
            NVNwindowBuilder wb3; NVNwindow w3;
            NVNtexture *sc3[3] = {&sc[0], &sc[1], &sc[0]};
            P(nvnWindowBuilderSetDevice)(&wb3, &dev); P(nvnWindowBuilderSetDefaults)(&wb3);
            P(nvnWindowBuilderSetTextures)(&wb3, 3, sc3);
            EXPECT("3-image window initializes", 1, P(nvnWindowInitialize)(&w3, &wb3));
            int i0 = -1, i1 = -1, i2 = -1, r0 = -1, r1 = -1;
            ev_mem[0] = 0;
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &i0); P(nvnSyncWait)(&s_acq, UINT64_MAX);
            P(nvnQueuePresentTexture)(&q, &w3, i0);
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &i1); P(nvnSyncWait)(&s_acq, UINT64_MAX);
            P(nvnQueuePresentTexture)(&q, &w3, i1);
            P(nvnQueueFinish)(&q);   // presents 0 and 1 are done
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &i2); P(nvnSyncWait)(&s_acq, UINT64_MAX);
            P(nvnCommandBufferBeginRecording)(&cb);
            P(nvnCommandBufferWaitEvent)(&cb, &ev, NVN_EVENT_WAIT_MODE_EQUAL, 1);
            h_hold = P(nvnCommandBufferEndRecording)(&cb);
            P(nvnQueueSubmitCommands)(&q, 1, &h_hold);
            P(nvnQueuePresentTexture)(&q, &w3, i2);
            // Acquiring image 0 waits on present 1 (already done), NOT held present 2
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &r0);
            EXPECT("3-image: fourth acquire returns image 0", i0, r0);
            P(nvnQueueWaitSync)(&q2, &s_acq);
            P(nvnQueueFenceSync)(&q2, &s_q2, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
            r_q2 = P(nvnSyncWait)(&s_q2, 2000000000ull);
            EXPECT("3-image: q2 passes image 0 acquire sync while present 2 is held", 1, r_q2 == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || r_q2 == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED);
            r_next = P(nvnSyncWait)(&s_acq, 2000000000ull);
            EXPECT("3-image: CPU SyncWait passes image 0 acquire sync while present 2 is held", 1, r_next == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || r_next == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED);
            // Acquiring image 1 waits on held present 2 (both q2 QueueWaitSync and CPU SyncWait)
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &r1);
            EXPECT("3-image: fifth acquire returns image 1", i1, r1);
            P(nvnQueueWaitSync)(&q2, &s_acq);
            P(nvnQueueFenceSync)(&q2, &s_q2, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
            EXPECT("3-image: q2 parks on image 1 acquire sync while present 2 is held", NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED, P(nvnSyncWait)(&s_q2, 200000000ull));
            EXPECT("3-image: CPU SyncWait expires on image 1 acquire sync while present 2 is held", NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED, P(nvnSyncWait)(&s_acq, 200000000ull));
            P(nvnEventSignal)(&ev, NVN_EVENT_SIGNAL_MODE_WRITE, 1);
            r_q2 = P(nvnSyncWait)(&s_q2, 5000000000ull);
            EXPECT("3-image: q2 proceeds for image 1 once present 2 runs", 1, r_q2 == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || r_q2 == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED);
            r_next = P(nvnSyncWait)(&s_acq, 5000000000ull);
            EXPECT("3-image: CPU SyncWait signals for image 1 once present 2 runs", 1, r_next == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || r_next == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED);
            P(nvnQueueFinish)(&q); P(nvnQueueFinish)(&q2);
            P(nvnWindowFinalize)(&w3);

            // (d1) Image-count change 3 -> 2: oldest active image 0 is free immediately while inactive image 2's present is held, image 1 still waits on held present 2, and image 0 keeps its successor receipt after image 1 is re-presented
            EXPECT("3->2 window initializes", 1, P(nvnWindowInitialize)(&w3, &wb3));
            ev_mem[0] = 0;
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &i0); P(nvnSyncWait)(&s_acq, UINT64_MAX);
            P(nvnQueuePresentTexture)(&q, &w3, i0);
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &i1); P(nvnSyncWait)(&s_acq, UINT64_MAX);
            P(nvnQueuePresentTexture)(&q, &w3, i1);
            P(nvnQueueFinish)(&q);
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &i2); P(nvnSyncWait)(&s_acq, UINT64_MAX);
            P(nvnCommandBufferBeginRecording)(&cb);
            P(nvnCommandBufferWaitEvent)(&cb, &ev, NVN_EVENT_WAIT_MODE_EQUAL, 1);
            h_hold = P(nvnCommandBufferEndRecording)(&cb);
            P(nvnQueueSubmitCommands)(&q, 1, &h_hold);
            P(nvnQueuePresentTexture)(&q, &w3, i2);
            ((set_w)proc("nvnWindowSetNumActiveTextures"))(&w3, 2);
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &r0);   // oldest active image is 0 (successor present 1 is already done)
            EXPECT("3->2: next acquire returns oldest image 0", 0, r0);
            P(nvnQueueWaitSync)(&q2, &s_acq);
            P(nvnQueueFenceSync)(&q2, &s_q2, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
            r_q2 = P(nvnSyncWait)(&s_q2, 2000000000ull);
            r_next = P(nvnSyncWait)(&s_acq, 2000000000ull);
            EXPECT("3->2: image 0 passes while inactive image 2's present is held", 1, (r_q2 == 0 || r_q2 == 1) && (r_next == 0 || r_next == 1));
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &r1);   // next oldest active image is 1 (still waiting on held present 2)
            EXPECT("3->2: following acquire returns image 1", 1, r1);
            P(nvnQueueWaitSync)(&q2, &s_acq);
            P(nvnQueueFenceSync)(&q2, &s_q2, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
            EXPECT("3->2: q2 parks on image 1 acquire sync while inactive image 2's present is held", NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED, P(nvnSyncWait)(&s_q2, 200000000ull));
            EXPECT("3->2: CPU SyncWait expires on image 1 while inactive image 2's present is held", NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED, P(nvnSyncWait)(&s_acq, 200000000ull));
            P(nvnEventSignal)(&ev, NVN_EVENT_SIGNAL_MODE_WRITE, 1);
            r_q2 = P(nvnSyncWait)(&s_q2, 5000000000ull);
            r_next = P(nvnSyncWait)(&s_acq, 5000000000ull);
            EXPECT("3->2: image 1 proceeds once image 2's present runs", 1, (r_q2 == 0 || r_q2 == 1) && (r_next == 0 || r_next == 1));
            P(nvnQueueFinish)(&q); P(nvnQueueFinish)(&q2);
            // Present 0 then 1 (done), then re-present 1 behind an unsignaled event; image 0's successor must stay the finished present of 1, not be lost or replaced by the held re-present
            P(nvnQueuePresentTexture)(&q, &w3, r0);
            P(nvnQueuePresentTexture)(&q, &w3, r1);
            P(nvnQueueFinish)(&q);
            ev_mem[0] = 0;
            P(nvnCommandBufferBeginRecording)(&cb);
            P(nvnCommandBufferWaitEvent)(&cb, &ev, NVN_EVENT_WAIT_MODE_EQUAL, 1);
            h_hold = P(nvnCommandBufferEndRecording)(&cb);
            P(nvnQueueSubmitCommands)(&q, 1, &h_hold);
            P(nvnQueuePresentTexture)(&q, &w3, r1);
            EXPECT("3->2: image 0 retains its own successor receipt after image 1 is re-presented", 1, ((win_t *)&w3)->next_ticket[0] != 0);
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &r0);
            EXPECT("3->2: re-acquire returns image 0", 0, r0);
            r_next = P(nvnSyncWait)(&s_acq, 2000000000ull);
            EXPECT("3->2: image 0 waits on original successor (present 1), not new held present of image 1", 1, r_next == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || r_next == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED);
            P(nvnEventSignal)(&ev, NVN_EVENT_SIGNAL_MODE_WRITE, 1);
            P(nvnQueueFinish)(&q); P(nvnQueueFinish)(&q2);
            P(nvnWindowFinalize)(&w3);

            // (d2) Image-count change 2 -> 3: newly activated image 2 is free immediately; image 0 still waits on present 1; image 1 waits on held present 2
            ((set_b)proc("nvnWindowBuilderSetNumActiveTextures"))(&wb3, 2);
            EXPECT("2->3 window initializes with 2 active", 1, P(nvnWindowInitialize)(&w3, &wb3));
            ev_mem[0] = 0;
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &i0); P(nvnSyncWait)(&s_acq, UINT64_MAX);
            P(nvnQueuePresentTexture)(&q, &w3, i0);
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &i1); P(nvnSyncWait)(&s_acq, UINT64_MAX);
            P(nvnQueuePresentTexture)(&q, &w3, i1);
            P(nvnQueueFinish)(&q);
            ((set_w)proc("nvnWindowSetNumActiveTextures"))(&w3, 3);
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &i2);   // 2 % 3 == 2 (never presented)
            EXPECT("2->3: newly active image 2 is acquired", 2, i2);
            EXPECT("2->3: never-presented image 2 is already signaled", NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED, P(nvnSyncWait)(&s_acq, 0));
            P(nvnCommandBufferBeginRecording)(&cb);
            P(nvnCommandBufferWaitEvent)(&cb, &ev, NVN_EVENT_WAIT_MODE_EQUAL, 1);
            h_hold = P(nvnCommandBufferEndRecording)(&cb);
            P(nvnQueueSubmitCommands)(&q, 1, &h_hold);
            P(nvnQueuePresentTexture)(&q, &w3, i2);
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &r0);   // 3 % 3 == 0: successor is present 1 (done), not held present 2
            EXPECT("2->3: next acquire returns image 0", 0, r0);
            r_next = P(nvnSyncWait)(&s_acq, 2000000000ull);
            EXPECT("2->3: image 0 passes while image 2's present is held", 1, r_next == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || r_next == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED);
            P(nvnQueuePresentTexture)(&q2, &w3, r0);
            P(nvnQueueFinish)(&q2);
            P(nvnWindowAcquireTexture)(&w3, &s_acq, &r1);   // 4 % 3 == 1: successor is held present 2
            EXPECT("2->3: following acquire returns image 1", 1, r1);
            P(nvnQueueWaitSync)(&q2, &s_acq);
            P(nvnQueueFenceSync)(&q2, &s_q2, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
            EXPECT("2->3: q2 parks on image 1 acquire sync while image 2's present is held", NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED, P(nvnSyncWait)(&s_q2, 200000000ull));
            EXPECT("2->3: CPU SyncWait expires on image 1 while image 2's present is held", NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED, P(nvnSyncWait)(&s_acq, 200000000ull));
            P(nvnEventSignal)(&ev, NVN_EVENT_SIGNAL_MODE_WRITE, 1);
            r_q2 = P(nvnSyncWait)(&s_q2, 5000000000ull);
            r_next = P(nvnSyncWait)(&s_acq, 5000000000ull);
            EXPECT("2->3: image 1 proceeds once image 2's present runs", 1, (r_q2 == 0 || r_q2 == 1) && (r_next == 0 || r_next == 1));
            P(nvnQueueFinish)(&q); P(nvnQueueFinish)(&q2);
            P(nvnWindowFinalize)(&w3);

            P(nvnSyncFinalize)(&s_q2);
            P(nvnQueueFinalize)(&q2);
            free(qmem2);
        }
        // 6a2. The deferred acquire (DM_NVN_ACQ_DEFER; upstream c17a54984's cases, hand-ported, and NX 18's): armed by the CPU waits on acquire syncs above, an acquire with a
        // sync returns at once and its waits are the sync's
        {
            win_t *wo = (win_t *)&win; int ia = -1, ib = -1, ic = -1;
            EXPECT("deferral armed by the CPU waits on acquire syncs above", 1, atomic_load(&g_acq_armed));
            P(nvnQueueFinish)(&q);
            // (1) Super Mario Bros. Wonder – Nintendo Switch 2 Edition's order: its present thread presents the acquired image (here behind an event not yet signalled) before
            // the game's CPU nvnSyncWait on the acquire's sync: the wait is for the image's previous present only, so it returns
            ev_mem[0] = 0;
            P(nvnWindowAcquireTexture)(&win, &s_acq, &ia);
            EXPECT("the acquire's sync holds the deferred wait (fenced 4)", 4, ((sync_t *)&s_acq)->fenced);
            P(nvnCommandBufferBeginRecording)(&cb);
            P(nvnCommandBufferWaitEvent)(&cb, &ev, NVN_EVENT_WAIT_MODE_EQUAL, 1);
            NVNcommandHandle h_ev = P(nvnCommandBufferEndRecording)(&cb);
            P(nvnQueueSubmitCommands)(&q, 1, &h_ev);
            P(nvnQueuePresentTexture)(&q, &win, ia);
            NVNsyncWaitResult r = P(nvnSyncWait)(&s_acq, 5000000000ull);
            EXPECT("Wonder's order: the sync wait after the image's own new present (held) does not wait for it", 1, r == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || r == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED);
            P(nvnEventSignal)(&ev, NVN_EVENT_SIGNAL_MODE_WRITE, 1);
            P(nvnQueueFinish)(&q);
            // (2) The game acquires the next image before the present after the last one's last present is made (Wonder's present thread behind): that present, made later
            // while the wait has not run, becomes the image's next present, and the sync waits for its GPU end (the acquire's sync when it waited itself)
            P(nvnWindowAcquireTexture)(&win, &s_acq, &ib); P(nvnSyncWait)(&s_acq, UINT64_MAX);   // image B, not presented yet
            P(nvnWindowAcquireTexture)(&win, &s_acq, &ic);   // image A again: its last present (in (1)) has no present after it
            acq_defer_t *aw = wo->pending_acq;
            EXPECT("image A again", ia, ic);
            EXPECT("its next present is not known yet (want_next)", 1, aw && aw->want_next && !aw->nx);
            ev_mem[0] = 0;
            P(nvnCommandBufferBeginRecording)(&cb);
            P(nvnCommandBufferWaitEvent)(&cb, &ev, NVN_EVENT_WAIT_MODE_EQUAL, 1);
            h_ev = P(nvnCommandBufferEndRecording)(&cb);
            P(nvnQueueSubmitCommands)(&q, 1, &h_ev);
            P(nvnQueuePresentTexture)(&q, &win, ib);   // held behind the event
            EXPECT("B's present becomes A's next present", 1, aw && aw == wo->pending_acq && aw->nx && !aw->want_next);
            EXPECT("the sync waits for that present's GPU end: expires while it is held", NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED, P(nvnSyncWait)(&s_acq, 200000000ull));
            P(nvnEventSignal)(&ev, NVN_EVENT_SIGNAL_MODE_WRITE, 1);
            r = P(nvnSyncWait)(&s_acq, 5000000000ull);
            EXPECT("and is signalled once it has run", 1, r == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || r == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED);
            P(nvnQueuePresentTexture)(&q, &win, ic);
            P(nvnQueueFinish)(&q);
            // (3) A queue wait only (nvnQueueWaitSync, and a command buffer's WaitSync at its submit), no CPU wait: the queue passes, and the window's next acquire runs the wait
            uint64_t dr = g_acq_drained;
            P(nvnWindowAcquireTexture)(&win, &s_acq, &ia);
            P(nvnQueueWaitSync)(&q, &s_acq);
            P(nvnCommandBufferBeginRecording)(&cb);
            P(nvnCommandBufferWaitSync)(&cb, &s_acq);
            h_ev = P(nvnCommandBufferEndRecording)(&cb);
            P(nvnQueueSubmitCommands)(&q, 1, &h_ev);
            P(nvnQueuePresentTexture)(&q, &win, ia);
            P(nvnQueueFinish)(&q);
            EXPECT("queue waits on a deferred acquire's sync pass", 1, 1);
            P(nvnWindowAcquireTexture)(&win, &s_acq, &ib);
            EXPECT("the next acquire runs the wait no CPU wait took", 1, (long long)(g_acq_drained - dr));
            // (4) The sync fenced again while its acquire is pending: it waits as the new fence; the window still runs the acquire's wait at its next acquire
            P(nvnQueueFenceSync)(&q, &s_acq, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
            r = P(nvnSyncWait)(&s_acq, UINT64_MAX);
            EXPECT("a deferred acquire's sync fenced again waits as the new fence", 1, r == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || r == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED);
            EXPECT("the window keeps the acquire", 1, wo->pending_acq != NULL);
            P(nvnQueuePresentTexture)(&q, &win, ib);
            dr = g_acq_drained;
            P(nvnWindowAcquireTexture)(&win, NULL, &ic);
            EXPECT("a null-sync acquire runs it first and waits itself (no deferral)", 1, (long long)(g_acq_drained - dr) == 1 && !wo->pending_acq);
            P(nvnQueuePresentTexture)(&q, &win, ic);
            P(nvnQueueFinish)(&q);
            // (5) The window finalized with an acquire pending: the sync is signalled without a wait
            NVNwindow w5; EXPECT("second window initializes", 1, P(nvnWindowInitialize)(&w5, &wb));
            int i5 = -1;
            P(nvnWindowAcquireTexture)(&w5, &s_acq, &i5);
            P(nvnWindowFinalize)(&w5);
            EXPECT("finalized with an acquire pending: its sync is signalled", NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED, P(nvnSyncWait)(&s_acq, 0));
            // (6) No present after the image's last one (here: never presented), and the game submits its frame before its CPU wait (Wonder's order): the sync is the commits at
            // the acquire, not those at the wait, which would make the game wait for the GPU to finish the frame it has just submitted (every frame with DM_NVN_ACQ_NEXT=0)
            NVNwindow w6; EXPECT("third window initializes", 1, P(nvnWindowInitialize)(&w6, &wb));
            int i6 = -1;
            P(nvnWindowAcquireTexture)(&w6, &s_acq, &i6);
            acq_defer_t *a6 = ((win_t *)&w6)->pending_acq;
            EXPECT("a never-presented image defers with no present to wait for", 1, a6 && !a6->tk && !a6->nx && !a6->want_next);
            if (a6) {
                acq_defer_ref(a6); uint64_t gf6 = a6->gf;
                P(nvnCommandBufferBeginRecording)(&cb); P(nvnCommandBufferBarrier)(&cb, 0); NVNcommandHandle h6 = P(nvnCommandBufferEndRecording)(&cb);
                P(nvnQueueSubmitCommands)(&q, 1, &h6); P(nvnQueueFinish)(&q);
                EXPECT("the frame's submission committed past the acquire's commits", 1, mtl_last_fence() > gf6);
                P(nvnSyncWait)(&s_acq, UINT64_MAX);
                EXPECT("the wait after the game's submission keeps the acquire's commits", (long long)gf6, (long long)a6->gf);
                acq_defer_unref(a6);
            }
            P(nvnWindowFinalize)(&w6);
        }
        P(nvnSyncFinalize)(&s_acq);
        P(nvnEventFinalize)(&ev);
        P(nvnMemoryPoolFinalize)(&ep);
    }

    // 6b. Readback: pixel (x,y) = {x*16+y, y*16+x, 0x55, 0xAA} (expected values computed directly from the formula)
    {
        #define PX(x, y, c) ((uint8_t)((c) == 0 ? (x) * 16 + (y) : (c) == 1 ? (y) * 16 + (x) : (c) == 2 ? 0x55 : 0xAA))
        static uint8_t rb[256 << 10] __attribute__((aligned(16384)));
        NVNmemoryPoolBuilder rpb; NVNmemoryPool rp; P(nvnMemoryPoolBuilderSetDefaults)(&rpb); P(nvnMemoryPoolBuilderSetStorage)(&rpb, rb, sizeof rb);
        P(nvnMemoryPoolInitialize)(&rp, &rpb);
        uint8_t *stage = rb + 0x8000, *outb = rb + 0xC000;
        for (int y = 0; y < 4; y++) for (int x = 0; x < 8; x++) for (int c = 0; c < 4; c++) stage[(y * 8 + x) * 4 + c] = PX(x, y, c);
        NVNtextureBuilder b; NVNtexture ta; P(nvnTextureBuilderSetDevice)(&b, &dev); P(nvnTextureBuilderSetDefaults)(&b);
        P(nvnTextureBuilderSetWidth)(&b, 8); P(nvnTextureBuilderSetHeight)(&b, 4); P(nvnTextureBuilderSetFormat)(&b, NVN_FORMAT_RGBA8);
        P(nvnTextureBuilderSetStorage)(&b, &rp, 0); P(nvnTextureInitialize)(&ta, &b);
        NVNcopyRegion all = {0, 0, 0, 8, 4, 1}, sub = {2, 1, 0, 5, 3, 1}, cp = {1, 0, 0, 4, 2, 1};
        P(nvnCommandBufferBeginRecording)(&cb);
        P(nvnCommandBufferSetCopyRowStride)(&cb, 0);
        P(nvnCommandBufferCopyBufferToTexture)(&cb, (NVNbufferAddress)stage, &ta, NULL, &all, 0);
        P(nvnCommandBufferSetCopyRowStride)(&cb, 64);
        P(nvnCommandBufferCopyTextureToBuffer)(&cb, &ta, NULL, &cp, (NVNbufferAddress)outb, 0);
        NVNcommandHandle hr = P(nvnCommandBufferEndRecording)(&cb);
        memset(outb, 0xEE, 256);
        P(nvnQueueSubmitCommands)(&q, 1, &hr); P(nvnQueueFinish)(&q);
        uint8_t got[5 * 3 * 4]; P(nvnTextureReadTexels)(&ta, NULL, &sub, got);
        int bad = 0; for (int y = 0; y < 3; y++) for (int x = 0; x < 5; x++) for (int c = 0; c < 4; c++) bad += got[(y * 5 + x) * 4 + c] != PX(x + 2, y + 1, c);
        EXPECT("ReadTexels 5x3 sub-region byte for byte (GPU-written texture)", 0, bad);
        uint8_t gs[4 * 40]; memset(gs, 0xEE, sizeof gs); P(nvnTextureReadTexelsStrided)(&ta, NULL, &all, gs, 40, 0);
        bad = 0; for (int y = 0; y < 4; y++) { for (int x = 0; x < 8; x++) for (int c = 0; c < 4; c++) bad += gs[y * 40 + x * 4 + c] != PX(x, y, c); for (int k = 32; k < 40; k++) bad += gs[y * 40 + k] != 0xEE; }
        EXPECT("ReadTexelsStrided stride 40 (row padding untouched)", 0, bad);
        bad = 0; for (int y = 0; y < 2; y++) { for (int x = 0; x < 4; x++) for (int c = 0; c < 4; c++) bad += outb[y * 64 + x * 4 + c] != PX(x + 1, y, c); for (int k = 16; k < 64; k++) bad += outb[y * 64 + k] != 0xEE; }
        EXPECT("CopyTextureToBuffer stride 64 (GPU copy-back)", 0, bad);
        // Packaged texture: the pool memory is the ground truth (block-linear); ReadTexels deswizzles and reads it directly
        uint8_t lin[16 * 8 * 4]; for (int y = 0; y < 8; y++) for (int x = 0; x < 16; x++) for (int c = 0; c < 4; c++) lin[(y * 16 + x) * 4 + c] = PX(x, y, c);
        NVNtexture tb; NVNpackagedTextureLayout lay = {{1, 0, 0, 0, 7, 0, 1, 0}};
        P(nvnTextureBuilderSetDefaults)(&b); P(nvnTextureBuilderSetWidth)(&b, 16); P(nvnTextureBuilderSetHeight)(&b, 8); P(nvnTextureBuilderSetFormat)(&b, NVN_FORMAT_RGBA8);
        P(nvnTextureBuilderSetPackagedTextureLayout)(&b, &lay); P(nvnTextureBuilderSetStorage)(&b, &rp, 0x10000); P(nvnTextureInitialize)(&tb, &b);
        nvn_texdesc dd = ((tex_t *)&tb)->d;
        if (nvn_swizzle(&dd, 0, 0, lin, 64, rb + 0x10000)) { printf("nvn_swizzle failed\n"); g_fail++; }
        NVNcopyRegion s2 = {3, 2, 0, 9, 5, 1}; uint8_t g2[9 * 5 * 4];
        P(nvnTextureReadTexels)(&tb, NULL, &s2, g2);
        bad = 0; for (int y = 0; y < 5; y++) for (int x = 0; x < 9; x++) for (int c = 0; c < 4; c++) bad += g2[(y * 9 + x) * 4 + c] != PX(x + 3, y + 2, c);
        EXPECT("ReadTexels packaged texture 9x5 (block-linear pool memory read directly)", 0, bad);
        P(nvnMemoryPoolFinalize)(&rp);
    }

    // 6b2. MINIMAL_LAYOUT storage: two 320x320 two-byte textures back to back, as before the mesh data in Tears of the Kingdom's Depths (GitHub issue #183). Each takes 204,800 bytes;
    // WriteTexels of the first must leave the second, and the bytes after both, alone
    {
        enum { bytes = 320 * 320 * 2, guard = 65536 };
        static uint8_t ms[2 * bytes + guard] __attribute__((aligned(16384)));
        static uint8_t px[bytes], back[bytes];
        memset(ms, 0xa7, sizeof ms);
        for (int i = 0; i < bytes; i++) px[i] = (uint8_t)(i * 19 + (i >> 8));
        NVNmemoryPoolBuilder mpb; NVNmemoryPool mp; P(nvnMemoryPoolBuilderSetDefaults)(&mpb); P(nvnMemoryPoolBuilderSetStorage)(&mpb, ms, sizeof ms);
        P(nvnMemoryPoolInitialize)(&mp, &mpb);
        NVNtexture mt[2]; NVNtextureBuilder b;
        for (int k = 0; k < 2; k++) {
            P(nvnTextureBuilderSetDevice)(&b, &dev); P(nvnTextureBuilderSetDefaults)(&b);
            P(nvnTextureBuilderSetSize2D)(&b, 320, 320); P(nvnTextureBuilderSetFlags)(&b, NVN_TEXTURE_FLAGS_MINIMAL_LAYOUT);
            P(nvnTextureBuilderSetFormat)(&b, k ? NVN_FORMAT_RGB565 : NVN_FORMAT_RGB5A1);
            P(nvnTextureBuilderSetStorage)(&b, &mp, k * bytes); P(nvnTextureInitialize)(&mt[k], &b);
            EXPECT("MINIMAL_LAYOUT 320x320 two-byte texture takes 204,800 bytes", bytes, P(nvnTextureGetStorageSize)(&mt[k]));
            NVNcopyRegion all = {0, 0, 0, 320, 320, 1};
            P(nvnTextureWriteTexels)(&mt[k], NULL, &all, px);
            int bad = 0; for (int i = (k + 1) * bytes; i < (int)sizeof ms; i++) bad += ms[i] != 0xa7;
            EXPECT("MINIMAL_LAYOUT WriteTexels leaves the storage after the texture alone", 0, bad);
            P(nvnTextureReadTexels)(&mt[k], NULL, &all, back);
            EXPECT("MINIMAL_LAYOUT texels read back as written", 0, memcmp(px, back, bytes));
        }
        P(nvnTextureFinalize)(&mt[0]); P(nvnTextureFinalize)(&mt[1]); P(nvnMemoryPoolFinalize)(&mp);
    }

    // Packaged H/D/W nibbles describe physical pitch independently of API SPARSE.
    {
        NVNtextureBuilder b = {0}; NVNpackagedTextureLayout layout={{3,4,0,0,0,0,0,0}};
        P(nvnTextureBuilderSetDevice)(&b,&dev);
        P(nvnTextureBuilderSetDefaults)(&b); P(nvnTextureBuilderSetSize2D)(&b,2052,1026);
        P(nvnTextureBuilderSetFormat)(&b,NVN_FORMAT_RGBA_ASTC_6x6); P(nvnTextureBuilderSetFlags)(&b,NVN_TEXTURE_FLAGS_IMAGE);
        P(nvnTextureBuilderSetPackagedTextureLayout)(&b,&layout);
        EXPECT("packaged width nibble reaches description",0x404,((tex_builder_t*)&b)->d.pkg_layout);
        EXPECT("packaged full tiles use padded pitch",0x120000,P(nvnTextureBuilderGetStorageSize)(&b));
        EXPECT("packaged pitch leaves public flags unchanged",NVN_TEXTURE_FLAGS_IMAGE,P(nvnTextureBuilderGetFlags)(&b));
        NVNtextureSparseTileLayout sparse; P(nvnTextureBuilderGetSparseTileLayout)(&b,&sparse);
        EXPECT("packaged pitch does not advertise sparse tiles",0,sparse.numTiledLevels);
        layout.layout[1]=0; P(nvnTextureBuilderSetPackagedTextureLayout)(&b,&layout);
        EXPECT("ordinary packaged pitch remains unpadded",0x102000,P(nvnTextureBuilderGetStorageSize)(&b));
        P(nvnTextureBuilderSetPackagedTextureLayout)(&b,NULL);
        EXPECT("clearing packaged layout clears width too",0,((tex_builder_t*)&b)->d.pkg_layout);
    }

    // A fully backed mip chain in a non-virtual pool needs no storage for the sparse tile padding after its last mip.
    {
        static uint8_t storage[2 * 65536] __attribute__((aligned(16384)));
        NVNmemoryPoolBuilder pb; NVNmemoryPool pool;
        P(nvnMemoryPoolBuilderSetDefaults)(&pb); P(nvnMemoryPoolBuilderSetStorage)(&pb, storage, 16384);
        P(nvnMemoryPoolInitialize)(&pool, &pb);
        NVNtextureBuilder b; NVNtexture texture;
        P(nvnTextureBuilderSetDevice)(&b, &dev); P(nvnTextureBuilderSetDefaults)(&b);
        P(nvnTextureBuilderSetSize2D)(&b, 16, 8); P(nvnTextureBuilderSetLevels)(&b, 2);
        P(nvnTextureBuilderSetFormat)(&b, NVN_FORMAT_RGBA8); P(nvnTextureBuilderSetFlags)(&b, NVN_TEXTURE_FLAGS_SPARSE);
        P(nvnTextureBuilderSetStorage)(&b, &pool, 0); P(nvnTextureInitialize)(&texture, &b);
        const tex_t *t = (const tex_t *)&texture;
        EXPECT("sparse builder retains its allocation size", 65536, P(nvnTextureBuilderGetStorageSize)(&b));
        EXPECT("backed sparse mip chain uses two GOBs", 1024, t->L.size);
        EXPECT("backed sparse mip chain retains its second mip offset", 512, nvn_tex_level_offset(&t->d, 1));
        EXPECT("backed sparse mip chain retains its flag", NVN_TEXTURE_FLAGS_SPARSE, P(nvnTextureGetFlags)(&texture));
        EXPECT("backed sparse mip chain is tracked", 1, nvn_dirty_tracked(t->mem, t->L.size));
        P(nvnTextureFinalize)(&texture); P(nvnMemoryPoolFinalize)(&pool);
    }

    // 6c. Write-protected dirty pages: after a packaged texture is uploaded its pool pages are read-only; game write → page fault → mark dirty → re-upload on next use; a direct host read() write needs prepare first
    {
        static uint8_t wb_[256 << 10] __attribute__((aligned(16384)));
        NVNmemoryPoolBuilder wpb; NVNmemoryPool wp; P(nvnMemoryPoolBuilderSetDefaults)(&wpb); P(nvnMemoryPoolBuilderSetStorage)(&wpb, wb_, sizeof wb_);
        P(nvnMemoryPoolInitialize)(&wp, &wpb);
        NVNtextureBuilder b; NVNtexture tw; NVNpackagedTextureLayout lay = {{1, 0, 0, 0, 7, 0, 1, 0}};
        P(nvnTextureBuilderSetDevice)(&b, &dev); P(nvnTextureBuilderSetDefaults)(&b); P(nvnTextureBuilderSetWidth)(&b, 16); P(nvnTextureBuilderSetHeight)(&b, 8);
        P(nvnTextureBuilderSetFormat)(&b, NVN_FORMAT_RGBA8); P(nvnTextureBuilderSetPackagedTextureLayout)(&b, &lay);
        P(nvnTextureBuilderSetStorage)(&b, &wp, 0x10000); P(nvnTextureInitialize)(&tw, &b);
        nvn_texdesc dd = ((tex_t *)&tw)->d;
        uint8_t lin[16 * 8 * 4], *store = wb_ + 0x10000, *outb = wb_ + 0x20000;
        #define FILLPAT(k) for (int y = 0; y < 8; y++) for (int x = 0; x < 16; x++) for (int c = 0; c < 4; c++) lin[(y * 16 + x) * 4 + c] = (uint8_t)(x * 16 + y + (k) * 3 + c * 41)
        FILLPAT(0); nvn_swizzle(&dd, 0, 0, lin, 64, store);
        NVNcopyRegion all = {0, 0, 0, 16, 8, 1};
        // Check the actual GPU-side contents with a GPU copy-back (CopyTextureToBuffer reading the MTLTexture): expected = pattern version k
        #define GPU_READ_EQ(k, name) do { P(nvnCommandBufferBeginRecording)(&cb); P(nvnCommandBufferSetCopyRowStride)(&cb, 0); \
            P(nvnCommandBufferCopyTextureToBuffer)(&cb, &tw, NULL, &all, (NVNbufferAddress)outb, 0); NVNcommandHandle hh = P(nvnCommandBufferEndRecording)(&cb); \
            P(nvnQueueSubmitCommands)(&q, 1, &hh); P(nvnQueueFinish)(&q); FILLPAT(k); EXPECT(name, 0, memcmp(outb, lin, sizeof lin)); } while (0)
        uint64_t up0, re0, fa0, pr0, up, re, fa, pr; mtl_pkg_stats(&up0, &re0); nvn_dirty_stats(&fa0, &pr0);
        GPU_READ_EQ(0, "first upload: GPU-side contents = version 0");
        mtl_pkg_stats(&up, &re); EXPECT("first uploads +1", 1, up - up0);
        FILLPAT(1); nvn_swizzle(&dd, 0, 0, lin, 64, store);          // game-style CPU write: protected page → page fault → hook marks it dirty
        nvn_dirty_stats(&fa, &pr); EXPECT("game write triggers ≥ 1 page fault (caught by the hook, no crash)", 1, fa - fa0 >= 1);
        GPU_READ_EQ(1, "after re-upload: GPU-side contents = version 1");
        mtl_pkg_stats(&up, &re); EXPECT("pool contents changed: re-uploads +1", 1, re - re0);
        uint64_t fa1 = fa; GPU_READ_EQ(1, "reuse with unchanged contents: still version 1");
        nvn_dirty_stats(&fa, &pr); mtl_pkg_stats(&up, &re); EXPECT("unchanged contents: page faults +0", 0, fa - fa1); EXPECT("unchanged contents: re-uploads still 1", 1, re - re0);
        // Pitfall 1: host read() writing directly into protected pages. Without prepare the kernel returns EFAULT (no page fault); after prepare the read succeeds, the pages are marked dirty and re-uploaded next time
        char path[1024]; snprintf(path, sizeof path, "%s/t_nvn_rd_XXXXXX", getenv("TMPDIR") ? getenv("TMPDIR") : "."); int fd = mkstemp(path);   // per-user temp directory, do not write to /tmp
        FILLPAT(2); uint8_t tmpst[sizeof lin * 4]; memset(tmpst, 0, sizeof tmpst);
        static uint8_t full[0x10000]; memcpy(full, store, sizeof full);   // existing storage contents (block-linear); write version 2 into a copy and then save it to a file
        nvn_swizzle(&dd, 0, 0, lin, 64, full); if (write(fd, full, ((tex_t *)&tw)->L.size) < 0) g_fail++;
        ssize_t r0 = pread(fd, store, ((tex_t *)&tw)->L.size, 0); int e0 = errno;
        EXPECT("without prepare: read() into protected pages returns -1 with EFAULT", 1, r0 == -1 && e0 == EFAULT);
        dm_guest_write_prepare(store, ((tex_t *)&tw)->L.size);
        ssize_t r1 = pread(fd, store, ((tex_t *)&tw)->L.size, 0);
        EXPECT("read() succeeds after prepare", (long long)((tex_t *)&tw)->L.size, r1);
        close(fd); unlink(path);
        GPU_READ_EQ(2, "re-upload after host write: GPU-side contents = version 2");
        mtl_pkg_stats(&up, &re); EXPECT("host write triggers a re-upload, 2 in total", 2, re - re0);
        P(nvnMemoryPoolFinalize)(&wp);
    }
    // 6c1. Writes beside a texture (pkg_edges_clean): the texture starts 4 KB into a host page whose first 4 KB hold other data (Pokémon Sword: the pool's object). A write there dirties the
    //      page, but the texture's bytes are as uploaded: protected again, no re-upload; a write into the texture's own bytes in that page still re-uploads
    {
        static uint8_t eb_[256 << 10] __attribute__((aligned(16384)));
        NVNmemoryPoolBuilder epb; NVNmemoryPool ep; P(nvnMemoryPoolBuilderSetDefaults)(&epb); P(nvnMemoryPoolBuilderSetStorage)(&epb, eb_, sizeof eb_);
        P(nvnMemoryPoolInitialize)(&ep, &epb);
        NVNtextureBuilder b; NVNtexture te; NVNpackagedTextureLayout lay = {{1, 0, 0, 0, 7, 0, 1, 0}};
        P(nvnTextureBuilderSetDevice)(&b, &dev); P(nvnTextureBuilderSetDefaults)(&b); P(nvnTextureBuilderSetWidth)(&b, 16); P(nvnTextureBuilderSetHeight)(&b, 8);
        P(nvnTextureBuilderSetFormat)(&b, NVN_FORMAT_RGBA8); P(nvnTextureBuilderSetPackagedTextureLayout)(&b, &lay);
        P(nvnTextureBuilderSetStorage)(&b, &ep, 0x11000); P(nvnTextureInitialize)(&te, &b);
        nvn_texdesc dd = ((tex_t *)&te)->d;
        uint8_t lin[16 * 8 * 4], *store = eb_ + 0x11000, *outb = eb_ + 0x30000;
        FILLPAT(5); nvn_swizzle(&dd, 0, 0, lin, 64, store);
        NVNcopyRegion all = {0, 0, 0, 16, 8, 1};
        #define GPU_READ_EQ_E(k, name) do { P(nvnCommandBufferBeginRecording)(&cb); P(nvnCommandBufferSetCopyRowStride)(&cb, 0); \
            P(nvnCommandBufferCopyTextureToBuffer)(&cb, &te, NULL, &all, (NVNbufferAddress)outb, 0); NVNcommandHandle hh = P(nvnCommandBufferEndRecording)(&cb); \
            P(nvnQueueSubmitCommands)(&q, 1, &hh); P(nvnQueueFinish)(&q); FILLPAT(k); EXPECT(name, 0, memcmp(outb, lin, sizeof lin)); } while (0)
        uint64_t up0, re0, es0, up, re; mtl_pkg_stats(&up0, &re0); es0 = mtl_pkg_edge_skips();
        GPU_READ_EQ_E(5, "texture sharing its host page: first upload = version 5");
        for (int i = 0; i < 3; i++) { eb_[0x10800 + i] ^= 0x5a; GPU_READ_EQ_E(5, "a write beside the texture: still version 5"); }
        mtl_pkg_stats(&up, &re);
        EXPECT("writes beside the texture: no re-upload", 0, re - re0);
        EXPECT("writes beside the texture: found clean (2 before edge-poll promotion, or 3 with DM_NVN_EDGE_POLL=0)", mtl_edge_poll_on() ? 2 : 3, mtl_pkg_edge_skips() - es0);
        FILLPAT(6); nvn_swizzle(&dd, 0, 0, lin, 64, store);
        GPU_READ_EQ_E(6, "a write into the texture's own bytes in that page: version 6");
        mtl_pkg_stats(&up, &re); EXPECT("a write into the texture: re-upload +1", 1, re - re0);
        P(nvnMemoryPoolFinalize)(&ep);
    }

    // 6c2. WriteTexels region writes: the result must be byte-identical to "decode the whole level → patch the region → re-encode" (Metroid Dread's minimap writes one texel at a time, which used to cost a whole-level round trip each).
    //      RGBA8 100×37 (width not a whole number of GOBs), BC1 64×64 (4×4 blocks, 8 bytes per block), RGBA16F 33×17 two-layer array; several regions each, including 1×1, a whole row, GOB-crossing and the whole level
    {
        static uint8_t wtmem[1 << 18] __attribute__((aligned(16384)));
        NVNmemoryPoolBuilder wb2; NVNmemoryPool wtp; P(nvnMemoryPoolBuilderSetDevice)(&wb2, &dev); P(nvnMemoryPoolBuilderSetDefaults)(&wb2);
        P(nvnMemoryPoolBuilderSetStorage)(&wb2, wtmem, sizeof wtmem); P(nvnMemoryPoolBuilderSetFlags)(&wb2, 0x24); P(nvnMemoryPoolInitialize)(&wtp, &wb2);
        struct { int fmt, w, h, layers; int rg[5][4]; } cs[] = {
            {NVN_FORMAT_RGBA8, 100, 37, 1, {{0, 0, 1, 1}, {99, 36, 1, 1}, {13, 5, 40, 9}, {0, 20, 100, 1}, {0, 0, 100, 37}}},
            {NVN_FORMAT_RGBA_DXT1, 64, 64, 1, {{0, 0, 4, 4}, {60, 60, 4, 4}, {16, 8, 32, 20}, {0, 32, 64, 4}, {0, 0, 64, 64}}},
            {NVN_FORMAT_RGBA16F, 33, 17, 2, {{32, 16, 1, 1}, {1, 2, 30, 13}, {0, 0, 33, 1}, {5, 9, 17, 8}, {0, 0, 33, 17}}},
        };
        int bad = 0, n = 0; uint32_t seed = 12345;
        for (unsigned c = 0; c < sizeof cs / sizeof cs[0]; c++) {
            NVNtextureBuilder b; NVNtexture t; P(nvnTextureBuilderSetDevice)(&b, &dev); P(nvnTextureBuilderSetDefaults)(&b);
            P(nvnTextureBuilderSetTarget)(&b, cs[c].layers > 1 ? NVN_TEXTURE_TARGET_2D_ARRAY : NVN_TEXTURE_TARGET_2D);
            P(nvnTextureBuilderSetSize3D)(&b, cs[c].w, cs[c].h, cs[c].layers); P(nvnTextureBuilderSetFormat)(&b, cs[c].fmt);
            P(nvnTextureBuilderSetStorage)(&b, &wtp, 0); P(nvnTextureInitialize)(&t, &b);
            const tex_t *tt = (const tex_t *)&t; int bw, bh, bpb = nvn_fmt_bpb(cs[c].fmt, &bw, &bh);
            size_t lp = (size_t)((cs[c].w + bw - 1) / bw) * bpb, lr = (size_t)(cs[c].h + bh - 1) / bh;
            for (int k = 0; k < 5; k++) {
                for (size_t i = 0; i < tt->L.size; i++) wtmem[i] = (uint8_t)(seed = seed * 1103515245u + 12345u) >> 3;   // random old content
                static uint8_t want[1 << 18], lin[1 << 16], src[1 << 16];
                int x = cs[c].rg[k][0], y = cs[c].rg[k][1], w = cs[c].rg[k][2], h = cs[c].rg[k][3], z = cs[c].layers - 1;
                size_t wbb = (size_t)((w + bw - 1) / bw) * bpb, hbb = (size_t)(h + bh - 1) / bh;
                for (size_t i = 0; i < wbb * hbb; i++) src[i] = (uint8_t)(seed = seed * 1103515245u + 12345u) >> 5;
                memcpy(want, wtmem, tt->L.size);   // expected: decode the whole level, patch, re-encode (only the last layer)
                nvn_deswizzle(&tt->d, 0, (unsigned)z, want, lin, lp);
                for (size_t r = 0; r < hbb; r++) memcpy(lin + ((size_t)y / bh + r) * lp + (size_t)(x / bw) * bpb, src + r * wbb, wbb);
                nvn_swizzle(&tt->d, 0, (unsigned)z, lin, lp, want); (void)lr;
                NVNtextureView vw; P(nvnTextureViewSetDefaults)(&vw); P(nvnTextureViewSetLayers)(&vw, z, 1);
                NVNcopyRegion rg = {x, y, 0, w, h, 1};
                write_texels(tt, cs[c].layers > 1 ? (const view_t *)&vw : NULL, &rg, src, 0, 0);
                n++; if (memcmp(want, wtmem, tt->L.size)) bad++;
            }
            P(nvnTextureFinalize)(&t);
        }
        EXPECT("WriteTexels region write byte-identical to a whole-level round trip (15 cases)", 0, bad); EXPECT("WriteTexels region case count", 15, n);
        P(nvnMemoryPoolFinalize)(&wtp);
    }

    // 6c2b. WriteTexels into linear textures (LINEAR, LINEAR_RENDER_TARGET): rows of the texture's stride, the row padding and the bytes after the texture untouched, and ReadTexels gives
    //       back what was written. The block-linear writes refuse a linear layout and the whole-level path dropped the write (a native-texture movie into LINEAR | VIDEO_DECODE drew black,
    //       nxnative PR #1983). A region outside the rows is refused and writes nothing. A texture a view on its pool's buffer takes stays that view: no CPU-written texture is added
    {
        static uint8_t lmem[1 << 16] __attribute__((aligned(16384)));
        static uint8_t want[1 << 16], src[1 << 14], back[1 << 14];
        NVNmemoryPoolBuilder lb; NVNmemoryPool lpool; P(nvnMemoryPoolBuilderSetDevice)(&lb, &dev); P(nvnMemoryPoolBuilderSetDefaults)(&lb);
        P(nvnMemoryPoolBuilderSetStorage)(&lb, lmem, sizeof lmem); P(nvnMemoryPoolBuilderSetFlags)(&lb, 0x24); P(nvnMemoryPoolInitialize)(&lpool, &lb);
        struct { int flags, w, h, stride; int rg[4][4]; int strided; } cs[] = {
            {NVN_TEXTURE_FLAGS_LINEAR | NVN_TEXTURE_FLAGS_VIDEO_DECODE, 37, 5, 256, {{0, 0, 37, 5}, {3, 1, 10, 2}, {36, 4, 1, 1}, {0, 2, 37, 1}}, 0},
            {NVN_TEXTURE_FLAGS_LINEAR_RENDER_TARGET, 16, 16, 128, {{0, 0, 16, 16}, {5, 7, 9, 6}, {0, 15, 16, 1}, {15, 0, 1, 16}}, 1},
        };
        int bad = 0, n = 0, unwritten = 0, read_bad = 0, made_cpu = 0; uint32_t seed = 777;
        for (unsigned c = 0; c < sizeof cs / sizeof cs[0]; c++) {
            NVNtextureBuilder b; NVNtexture t; P(nvnTextureBuilderSetDevice)(&b, &dev); P(nvnTextureBuilderSetDefaults)(&b);
            P(nvnTextureBuilderSetTarget)(&b, NVN_TEXTURE_TARGET_2D); P(nvnTextureBuilderSetFormat)(&b, NVN_FORMAT_RGBA8); P(nvnTextureBuilderSetFlags)(&b, cs[c].flags);
            P(nvnTextureBuilderSetSize2D)(&b, cs[c].w, cs[c].h); P(nvnTextureBuilderSetStride)(&b, cs[c].stride);
            P(nvnTextureBuilderSetStorage)(&b, &lpool, 0); P(nvnTextureInitialize)(&t, &b);
            const tex_t *tt = (const tex_t *)&t; size_t span = tt->L.size + 512;   // the texture and the bytes after it
            unsigned cpu0 = mtl_cpu_tex_count();
            EXPECT("linear texture stride from the builder", cs[c].stride, (long long)tex_linear_row(tt));
            for (size_t i = 0; i < span; i++) lmem[i] = (uint8_t)((seed = seed * 1103515245u + 12345u) >> 3);   // random old content
            memcpy(want, lmem, span);
            for (int k = 0; k < 4; k++) {
                int x = cs[c].rg[k][0], y = cs[c].rg[k][1], w = cs[c].rg[k][2], h = cs[c].rg[k][3];
                size_t sr = cs[c].strided ? (size_t)w * 4 + 12 : (size_t)w * 4;   // the strided case's source rows carry 12 bytes of padding
                for (size_t i = 0; i < sr * (size_t)h; i++) src[i] = (uint8_t)((seed = seed * 1103515245u + 12345u) >> 5);
                for (int r = 0; r < h; r++) memcpy(want + (size_t)(y + r) * (size_t)cs[c].stride + (size_t)x * 4, src + (size_t)r * sr, (size_t)w * 4);
                NVNcopyRegion rg = {x, y, 0, w, h, 1};
                if (cs[c].strided) P(nvnTextureWriteTexelsStrided)(&t, NULL, &rg, src, (ptrdiff_t)sr, 0); else P(nvnTextureWriteTexels)(&t, NULL, &rg, src);
                n++; bad += memcmp(want, lmem, span) != 0;
            }
            NVNcopyRegion out = {0, cs[c].h - 1, 0, cs[c].w, 2, 1};   // a row past the last: refused, nothing written
            memset(src, 0x5A, (size_t)cs[c].w * 8); P(nvnTextureWriteTexels)(&t, NULL, &out, src);
            unwritten += memcmp(want, lmem, span) != 0;
            NVNcopyRegion all = {0, 0, 0, cs[c].w, cs[c].h, 1};
            P(nvnTextureReadTexels)(&t, NULL, &all, back);
            for (int r = 0; r < cs[c].h; r++) read_bad += memcmp(back + (size_t)r * (size_t)cs[c].w * 4, want + (size_t)r * (size_t)cs[c].stride, (size_t)cs[c].w * 4) != 0;
            made_cpu += (int)(mtl_cpu_tex_count() - cpu0);
            P(nvnTextureFinalize)(&t);
        }
        EXPECT("WriteTexels into linear textures: rows of the stride, padding and the bytes after untouched (8 cases)", 0, bad); EXPECT("linear WriteTexels case count", 8, n);
        EXPECT("WriteTexels into a linear texture past its rows writes nothing", 0, unwritten);
        EXPECT("ReadTexels of a linear texture gives back what WriteTexels wrote (rows)", 0, read_bad);
        EXPECT("linear textures viewed on their pool's buffer are not made CPU-written by WriteTexels", 0, made_cpu);
        P(nvnMemoryPoolFinalize)(&lpool);
    }

    // 6c3. GPU copies stored into the destination's storage on the GPU (nvn_mtl.m gsb_store / gsb_store_buf, the streamer's level copies), run through the queue: a region of a level
    //      copied from a texture of other dimensions (another block height) and a whole level, leaving the pool byte-identical to "decode the source level → patch the destination level →
    //      re-encode", the rest of it untouched; RGBA8 and BC1; the same regions from a buffer in the pool with a padded row stride. The pool is filled
    //      from the generator's high bits: its low byte repeats every 256 bytes, and copies between level-aligned regions then moved bytes equal to those they replaced
    #define STORE_RUN(rec) do { P(nvnCommandBufferBeginRecording)(&cb); P(nvnCommandBufferSetCopyRowStride)(&cb, 0); P(nvnCommandBufferSetCopyImageStride)(&cb, 0); rec; \
        NVNcommandHandle hh = P(nvnCommandBufferEndRecording)(&cb); P(nvnQueueSubmitCommands)(&q, 1, &hh); P(nvnQueueFinish)(&q); } while (0)
    {
        static uint8_t mmem[1 << 18] __attribute__((aligned(16384)));
        NVNmemoryPoolBuilder mb; NVNmemoryPool mp; P(nvnMemoryPoolBuilderSetDevice)(&mb, &dev); P(nvnMemoryPoolBuilderSetDefaults)(&mb);
        P(nvnMemoryPoolBuilderSetStorage)(&mb, mmem, sizeof mmem); P(nvnMemoryPoolBuilderSetFlags)(&mb, 0x24); P(nvnMemoryPoolInitialize)(&mp, &mb);
        struct { int fmt, sw, dw; int rg[2][6]; } cs[] = {   // source sw×sw with 3 levels, destination dw×dw with 4 levels at pool offset 0x20000; regions (sx, sy, dx, dy, w, h): level 0 → 1, then level 1 → 2
            {NVN_FORMAT_RGBA8, 32, 64, {{8, 4, 4, 8, 16, 12}, {0, 0, 0, 0, 16, 16}}},
            {NVN_FORMAT_RGBA_DXT1, 64, 128, {{8, 4, 4, 8, 16, 12}, {0, 0, 0, 0, 32, 32}}},
        };
        int bad = 0, n = 0; uint32_t seed = 777;
        for (unsigned c = 0; c < sizeof cs / sizeof cs[0]; c++) {
            NVNtextureBuilder b; NVNtexture s, d; P(nvnTextureBuilderSetDevice)(&b, &dev); P(nvnTextureBuilderSetDefaults)(&b); P(nvnTextureBuilderSetTarget)(&b, NVN_TEXTURE_TARGET_2D); P(nvnTextureBuilderSetFormat)(&b, cs[c].fmt);
            P(nvnTextureBuilderSetSize3D)(&b, cs[c].sw, cs[c].sw, 1); P(nvnTextureBuilderSetLevels)(&b, 3); P(nvnTextureBuilderSetStorage)(&b, &mp, 0); P(nvnTextureInitialize)(&s, &b);
            P(nvnTextureBuilderSetSize3D)(&b, cs[c].dw, cs[c].dw, 1); P(nvnTextureBuilderSetLevels)(&b, 4); P(nvnTextureBuilderSetStorage)(&b, &mp, 0x20000); P(nvnTextureInitialize)(&d, &b);
            const tex_t *ts = (const tex_t *)&s, *td = (const tex_t *)&d; int bw, bh, bpb = nvn_fmt_bpb(cs[c].fmt, &bw, &bh);
            for (int k = 0; k < 2; k++) {
                static uint8_t want[1 << 18], slin[1 << 16], dlin[1 << 16], src[1 << 16];
                unsigned sl = (unsigned)k, dl = (unsigned)k + 1; int sx = cs[c].rg[k][0], sy = cs[c].rg[k][1], dx = cs[c].rg[k][2], dy = cs[c].rg[k][3], w = cs[c].rg[k][4], h = cs[c].rg[k][5];
                size_t slp = (size_t)(((cs[c].sw >> sl) + bw - 1) / bw) * bpb, dlp = (size_t)(((cs[c].dw >> dl) + bw - 1) / bw) * bpb, wbb = (size_t)((w + bw - 1) / bw) * bpb, hbb = (size_t)(h + bh - 1) / bh;
                NVNcopyRegion sr = {sx, sy, 0, w, h, 1}, dr = {dx, dy, 0, w, h, 1};
                for (size_t i = 0; i < sizeof mmem; i++) mmem[i] = (uint8_t)((seed = seed * 1103515245u + 12345u) >> 16);
                memcpy(want, mmem, sizeof mmem);
                nvn_deswizzle(&ts->d, sl, 0, ts->mem, slin, slp); nvn_deswizzle(&td->d, dl, 0, td->mem, dlin, dlp);
                for (size_t r = 0; r < hbb; r++) memcpy(dlin + ((size_t)dy / bh + r) * dlp + (size_t)(dx / bw) * bpb, slin + ((size_t)sy / bh + r) * slp + (size_t)(sx / bw) * bpb, wbb);
                nvn_swizzle(&td->d, dl, 0, dlin, dlp, want + 0x20000);
                NVNtextureView sv, dv; P(nvnTextureViewSetDefaults)(&sv); P(nvnTextureViewSetLevels)(&sv, (int)sl, 1); P(nvnTextureViewSetDefaults)(&dv); P(nvnTextureViewSetLevels)(&dv, (int)dl, 1);
                STORE_RUN(P(nvnCommandBufferCopyTextureToTexture)(&cb, &s, &sv, &sr, &d, &dv, &dr, 0));
                n++; if (memcmp(want, mmem, sizeof mmem)) { bad++; printf("2D case %u.%d texture copy differs\n", c, k); }
                for (size_t i = 0; i < sizeof mmem; i++) mmem[i] = (uint8_t)((seed = seed * 1103515245u + 12345u) >> 16);
                size_t row = wbb + 16; uint8_t *bsrc = mmem + 0x30000; for (size_t i = 0; i < row * hbb; i++) bsrc[i] = src[i] = (uint8_t)((seed = seed * 1103515245u + 12345u) >> 20);
                memcpy(want, mmem, sizeof mmem);
                nvn_deswizzle(&td->d, dl, 0, td->mem, dlin, dlp);
                for (size_t r = 0; r < hbb; r++) memcpy(dlin + ((size_t)dy / bh + r) * dlp + (size_t)(dx / bw) * bpb, src + r * row, wbb);
                nvn_swizzle(&td->d, dl, 0, dlin, dlp, want + 0x20000);
                STORE_RUN(P(nvnCommandBufferSetCopyRowStride)(&cb, (ptrdiff_t)row); P(nvnCommandBufferSetCopyImageStride)(&cb, (ptrdiff_t)(row * hbb));
                          P(nvnCommandBufferCopyBufferToTexture)(&cb, (NVNbufferAddress)bsrc, &d, &dv, &dr, 0));
                n++; if (memcmp(want, mmem, sizeof mmem)) { bad++; printf("2D case %u.%d buffer copy differs\n", c, k); }
            }
            P(nvnTextureFinalize)(&s); P(nvnTextureFinalize)(&d);
        }
        EXPECT("copies stored into the destination's storage on the GPU, byte-identical to a level round trip (8 cases)", 0, bad); EXPECT("copy store case count", 8, n);
        P(nvnMemoryPoolFinalize)(&mp);
    }

    // 6c4. The same into 3D textures, slice by slice (GitHub #1856: LEGO Star Wars fills BC6H light-probe volumes a slice at a time): a buffer copy into a BC6H MINIMAL_LAYOUT volume (padded row
    //      and image strides) and into level 1 of an RGBA8 volume with a deeper block (its planes interleave in the block), and a 3D → 3D texture copy, each stored on the GPU; and a 3D
    //      WriteTexels region (written in place on the CPU); each byte-identical to "decode the 3D level → patch its slices → re-encode", with the rest of the pool untouched
    {
        static uint8_t vmem[1 << 20] __attribute__((aligned(16384))), want[1 << 20], dlin[1 << 18], slin[1 << 18], src[1 << 16];
        NVNmemoryPoolBuilder mb; NVNmemoryPool mp; P(nvnMemoryPoolBuilderSetDevice)(&mb, &dev); P(nvnMemoryPoolBuilderSetDefaults)(&mb);
        P(nvnMemoryPoolBuilderSetStorage)(&mb, vmem, sizeof vmem); P(nvnMemoryPoolBuilderSetFlags)(&mb, 0x24); P(nvnMemoryPoolInitialize)(&mp, &mb);
        NVNtextureBuilder b; NVNtexture tv[3]; P(nvnTextureBuilderSetDevice)(&b, &dev); P(nvnTextureBuilderSetDefaults)(&b); P(nvnTextureBuilderSetTarget)(&b, NVN_TEXTURE_TARGET_3D);
        P(nvnTextureBuilderSetFormat)(&b, NVN_FORMAT_BPTC_UFLOAT); P(nvnTextureBuilderSetFlags)(&b, NVN_TEXTURE_FLAGS_MINIMAL_LAYOUT); P(nvnTextureBuilderSetSize3D)(&b, 64, 64, 8);
        P(nvnTextureBuilderSetStorage)(&b, &mp, 0); P(nvnTextureInitialize)(&tv[0], &b);
        P(nvnTextureBuilderSetFormat)(&b, NVN_FORMAT_RGBA8); P(nvnTextureBuilderSetFlags)(&b, 0); P(nvnTextureBuilderSetSize3D)(&b, 32, 32, 32); P(nvnTextureBuilderSetLevels)(&b, 2);
        P(nvnTextureBuilderSetStorage)(&b, &mp, 0x40000); P(nvnTextureInitialize)(&tv[1], &b);
        P(nvnTextureBuilderSetSize3D)(&b, 16, 16, 16); P(nvnTextureBuilderSetLevels)(&b, 1); P(nvnTextureBuilderSetStorage)(&b, &mp, 0xc0000); P(nvnTextureInitialize)(&tv[2], &b);
        const tex_t *bc = (const tex_t *)&tv[0], *vol = (const tex_t *)&tv[1], *vsrc = (const tex_t *)&tv[2];
        EXPECT("the RGBA8 volume has a block deeper than one GOB", 1, vol->L.tileD > 0);
        // kind: 0 buffer copy, 1 texture copy from vsrc (level 0, region at sx, sy, sz), 2 WriteTexels; padded strides for the buffer copies
        struct { const tex_t *t; int kind; unsigned level; NVNcopyRegion r; int sx, sy, sz; } cs[] = {
            {bc, 0, 0, {8, 4, 2, 32, 16, 3}, 0, 0, 0}, {bc, 0, 0, {0, 0, 7, 64, 64, 1}, 0, 0, 0},
            {vol, 0, 1, {4, 4, 5, 8, 8, 6}, 0, 0, 0}, {vol, 1, 0, {3, 7, 9, 12, 8, 5}, 2, 1, 4}, {vol, 2, 0, {5, 2, 17, 9, 20, 7}, 0, 0, 0},
        };
        int bad = 0, n = 0; uint32_t seed = 4242;
        for (unsigned c = 0; c < sizeof cs / sizeof cs[0]; c++) {
            const tex_t *t = cs[c].t; const NVNcopyRegion *r = &cs[c].r; int bw, bh, bpb = nvn_fmt_bpb(t->d.format, &bw, &bh);
            unsigned lv = cs[c].level; uint32_t lw = t->d.width >> lv, lh = t->d.height >> lv; uint64_t toff = (uint64_t)(t->mem - vmem);
            size_t lp = (size_t)((lw + bw - 1) / bw) * bpb, lr = (lh + bh - 1) / bh, wbb = (size_t)((r->width + bw - 1) / bw) * bpb, hbb = (size_t)(r->height + bh - 1) / bh;
            size_t row = cs[c].kind == 0 ? wbb + 16 : wbb, img = cs[c].kind == 0 ? row * hbb + 32 : row * hbb;
            for (size_t i = 0; i < sizeof vmem; i++) vmem[i] = (uint8_t)((seed = seed * 1103515245u + 12345u) >> 16);
            if (cs[c].kind == 1) {   // the source's bytes are the source volume's own, region at (sx, sy, sz)
                size_t slp = (size_t)vsrc->d.width * 4, slr = vsrc->d.height;
                nvn_deswizzle(&vsrc->d, 0, 0, vsrc->mem, slin, slp);
                for (int z = 0; z < r->depth; z++) for (size_t y = 0; y < hbb; y++) memcpy(src + z * img + y * row, slin + ((size_t)(cs[c].sz + z) * slr + (size_t)cs[c].sy + y) * slp + (size_t)cs[c].sx * 4, wbb);
            } else for (size_t i = 0; i < img * (size_t)r->depth; i++) src[i] = (uint8_t)((seed = seed * 1103515245u + 12345u) >> 20);
            uint8_t *bsrc = vmem + 0xe0000; if (cs[c].kind == 0) memcpy(bsrc, src, img * (size_t)r->depth);   // the copy's source, in the pool
            memcpy(want, vmem, sizeof vmem);
            nvn_deswizzle(&t->d, lv, 0, t->mem, dlin, lp);
            for (int z = 0; z < r->depth; z++) for (size_t y = 0; y < hbb; y++)
                memcpy(dlin + ((size_t)(r->zoffset + z) * lr + (size_t)r->yoffset / bh + y) * lp + (size_t)(r->xoffset / bw) * bpb, src + z * img + y * row, wbb);
            nvn_swizzle(&t->d, lv, 0, dlin, lp, want + toff);
            NVNcopyRegion sr = {cs[c].sx, cs[c].sy, cs[c].sz, r->width, r->height, r->depth};
            NVNtextureView v; P(nvnTextureViewSetDefaults)(&v); P(nvnTextureViewSetLevels)(&v, (int)lv, 1);
            if (cs[c].kind == 0) STORE_RUN(P(nvnCommandBufferSetCopyRowStride)(&cb, (ptrdiff_t)row); P(nvnCommandBufferSetCopyImageStride)(&cb, (ptrdiff_t)img);
                                           P(nvnCommandBufferCopyBufferToTexture)(&cb, (NVNbufferAddress)bsrc, (const NVNtexture *)t, &v, r, 0));
            else if (cs[c].kind == 1) STORE_RUN(P(nvnCommandBufferCopyTextureToTexture)(&cb, &tv[2], NULL, &sr, (const NVNtexture *)t, &v, r, 0));
            else write_texels(t, NULL, r, src, row, img);
            n++; if (memcmp(want, vmem, sizeof vmem)) { bad++; printf("3D case %u differs\n", c); }
        }
        EXPECT("copies into 3D textures stored slice by slice, byte-identical to a level round trip (5 cases)", 0, bad); EXPECT("3D copy store case count", 5, n);
        #undef STORE_RUN
        for (int i = 0; i < 3; i++) P(nvnTextureFinalize)(&tv[i]);
        P(nvnMemoryPoolFinalize)(&mp);
    }

    // 6d. Lifecycle: in-flight GPU work is 0 when suspend returns; queued replay waits for resume.
    {
        size_t big = 64u << 20; uint8_t *heap; posix_memalign((void **)&heap, 16384, 2 * big);
        uint64_t *hw = (uint64_t *)heap, xs = 0x9e3779b97f4a7c15ull;
        for (size_t i = 0; i < (2 * big) / sizeof(uint64_t); i++) { xs ^= xs << 13; xs ^= xs >> 7; xs ^= xs << 17; hw[i] = xs; }
        NVNmemoryPoolBuilder hb; NVNmemoryPool hp; P(nvnMemoryPoolBuilderSetDefaults)(&hb); P(nvnMemoryPoolBuilderSetStorage)(&hb, heap, 2 * big);
        P(nvnMemoryPoolInitialize)(&hp, &hb);
        P(nvnCommandBufferBeginRecording)(&cb);
        for (int i = 0; i < 128; i++) {
            NVNbufferAddress src_a = (NVNbufferAddress)(heap + ((i & 1) ? big : 0));
            NVNbufferAddress dst_a = (NVNbufferAddress)(heap + ((i & 1) ? 0 : big));
            P(nvnCommandBufferCopyBufferToBuffer)(&cb, src_a, dst_a, big, 0);
        }
        NVNcommandHandle hbusy = P(nvnCommandBufferEndRecording)(&cb);
        P(nvnQueueSubmitCommands)(&q, 1, &hbusy);
        NVNsync busy_sync; P(nvnSyncInitialize)(&busy_sync, &dev);
        P(nvnQueueFenceSync)(&q, &busy_sync, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
        // Submit may return before the worker encodes anything. Observe this
        // queue's receipt before checking its physical GPU completion.
        uint64_t f = 0; int encoded = 0; struct timespec deadline;
        clock_gettime(CLOCK_REALTIME, &deadline); deadline.tv_sec += 5;
        pthread_mutex_lock(&nq_mu);
        while (!(encoded = nq_sync_encoded((const sync_t *)&busy_sync, &f))) {
            nq_waiters++;
            int tw = pthread_cond_timedwait(&nq_cv, &nq_mu, &deadline);
            nq_waiters--;
            if (tw) { encoded = nq_sync_encoded((const sync_t *)&busy_sync, &f); break; }
        }
        pthread_mutex_unlock(&nq_mu);
        int busy_before = (encoded && f > 0) ? !mtl_wait(f, 0) : 0;
        dm_gfx_suspend(1);
        EXPECT("busy submission receives its own physical fence", 1, encoded);
        EXPECT("GPU really busy before suspend (zero-timeout wait not complete)", 1, busy_before);
        EXPECT("in-flight work complete when suspend returns", 1, mtl_wait(f, 0));
        P(nvnCommandBufferBeginRecording)(&cb); P(nvnCommandBufferBarrier)(&cb, 0); NVNcommandHandle hsmall = P(nvnCommandBufferEndRecording)(&cb);
        uint64_t suspended_fence = mtl_last_fence();
        g_sq = &q; g_sh = hsmall; g_sub = P(nvnQueueSubmitCommands); atomic_store(&g_sstarted, 0); atomic_store(&g_sdone, 0);
        pthread_t th; pthread_create(&th, NULL, susp_thr, NULL);
        int started = wait_started();
        EXPECT("during suspend another thread enters submit", 1, started);
        EXPECT("background submission has not reached the GPU", suspended_fence, mtl_last_fence());
        dm_gfx_suspend(0);
        pthread_join(th, NULL);
        EXPECT("that submit is let through and returns after resume", 1, atomic_load(&g_sdone));
        P(nvnQueueFinish)(&q); P(nvnSyncFinalize)(&busy_sync); P(nvnMemoryPoolFinalize)(&hp); free(heap);
    }

    // 6e. Present pacing (real-device semantics): present returns immediately; blocking happens at acquire - swapchain of 3, interval 1, 60 Hz, the 4th acquire waits until texture 0 has been displayed for a full period
    {
        nvn_present_config(60, 0);
        NVNwindowBuilder wb2; NVNwindow w2; P(nvnWindowBuilderSetDevice)(&wb2, &dev); P(nvnWindowBuilderSetDefaults)(&wb2);
        NVNtexture *sc3[3] = {&sc[0], &sc[1], &sc[0]};
        P(nvnWindowBuilderSetTextures)(&wb2, 3, sc3); P(nvnWindowInitialize)(&w2, &wb2); P(nvnWindowSetPresentInterval)(&w2, 1);
        int ix;
        for (int k = 0; k < 3; k++) {
            P(nvnWindowAcquireTexture)(&w2, NULL, &ix);
            P(nvnQueuePresentTexture)(&q, &w2, ix);
        }
        P(nvnWindowAcquireTexture)(&w2, NULL, &ix);
        EXPECT("4th acquire returns texture 0", 0, ix);
        P(nvnQueuePresentTexture)(&q, &w2, ix);
        P(nvnWindowAcquireTexture)(&w2, NULL, &ix);
        EXPECT("5th acquire returns texture 1", 1, ix);
        nvn_present_config(0, 0);
        // A game that changes its interval on alternate frames (Mario Kart World below its 60 fps) does not get a log line for each change: the first 8, then each power of two
        // (upstream NXNative 5cf87e305). Counted from the changes the tests before made
        uint64_t n0 = atomic_load(&g_itv_changes); int want = 0;
        for (uint64_t k = n0 + 1; k <= n0 + 2000; k++) want += itv_log(k);
        fflush(stderr); int keep = dup(2);
        char tp[1024]; snprintf(tp, sizeof tp, "%s/t_nvn_itv_XXXXXX", getenv("TMPDIR") ? getenv("TMPDIR") : ".");
        int fd = mkstemp(tp); EXPECT("temp file opened for interval log check", 1, fd >= 0);
        if (fd >= 0) dup2(fd, 2);
        for (int k = 0; k < 2000; k++) P(nvnWindowSetPresentInterval)(&w2, 2 - (k & 1));   // 2, 1, 2, 1, ...: every call a change (w2 holds 1)
        P(nvnWindowSetPresentInterval)(&w2, 1);   // the same value again: no change, no line
        fflush(stderr); dup2(keep, 2); close(keep);
        static char lb[65536]; ssize_t nb = fd >= 0 ? pread(fd, lb, sizeof lb - 1, 0) : 0; if (fd >= 0) { close(fd); unlink(tp); } lb[nb > 0 ? nb : 0] = 0;
        int lines = 0; for (const char *c = lb; (c = strstr(c, "the game sets present interval")); c++) lines++;
        EXPECT("2,000 interval changes counted", 2000, (int)(atomic_load(&g_itv_changes) - n0));
        EXPECT("... written for the first 8 and each power of two", want, lines);
        EXPECT("... which is 20 lines at most", 1, lines <= 20);
        {   // a game thread's call on its own stack goes through the big-stack entry (nvn_big_entry): the change names the game's call site, not the entry's return
            static uint8_t gst[65536] __attribute__((aligned(16)));
            g_guest_lo = (uintptr_t)gst; g_guest_hi = (uintptr_t)gst + sizeof gst; g_itv_ra = 0;
            call_on((uint64_t)(uintptr_t)&w2, 2, g_guest_hi, proc("nvnWindowSetPresentInterval"));
            g_guest_lo = g_guest_hi = 0;
            EXPECT("present interval: caller through the big-stack entry", 1, g_itv_ra == (uint64_t)(uintptr_t)call_on_site);
            P(nvnWindowSetPresentInterval)(&w2, 1);
        }
    }

    // 6f. Present thread: when the drawable stays unavailable for a long time (the present thread stalls 200 ms each time), the present call still returns immediately;
    //     after the swapchain has gone a full round, re-acquiring texture 0 has to wait until its present has been processed (first enqueue + 200 ms)
    {
        nvn_present_config(0, 0);   // do not wait on the display link; only check that the present thread hands it back
        const double S = 200;
        mtl_present_test_stall((uint64_t)(S * 1e6));
        NVNwindowBuilder wb3; NVNwindow w3; P(nvnWindowBuilderSetDevice)(&wb3, &dev); P(nvnWindowBuilderSetDefaults)(&wb3);
        NVNtexture *sc3[3] = {&sc[0], &sc[1], &sc[0]};
        P(nvnWindowBuilderSetTextures)(&wb3, 3, sc3); P(nvnWindowInitialize)(&w3, &wb3);
        int ix;
        for (int k = 0; k < 3; k++) {
            P(nvnWindowAcquireTexture)(&w3, NULL, &ix);
            P(nvnQueuePresentTexture)(&q, &w3, ix);
        }
        P(nvnWindowAcquireTexture)(&w3, NULL, &ix);
        EXPECT("acquire returns texture 0", 0, ix);
        mtl_present_test_stall(0); mtl_present_flush();
    }

    // 6g. SetNumActiveTextures: acquire hands out the first n of the swap chain (Super Mario Bros. Wonder sets 2 of 3), the window's own call changes it, a count out of range keeps all
    {
        nvn_present_config(0, 0);
        NVNwindowBuilder wb4; NVNwindow w4; P(nvnWindowBuilderSetDevice)(&wb4, &dev); P(nvnWindowBuilderSetDefaults)(&wb4);
        NVNtexture *sc3[3] = {&sc[0], &sc[1], &sc[0]};
        typedef void (*set_b)(NVNwindowBuilder *, int); typedef int (*get_b)(const NVNwindowBuilder *);
        typedef void (*set_w)(NVNwindow *, int); typedef int (*get_w)(const NVNwindow *);
        P(nvnWindowBuilderSetTextures)(&wb4, 3, sc3);
        EXPECT("builder: active defaults to the swap chain", 3, ((get_b)proc("nvnWindowBuilderGetNumActiveTextures"))(&wb4));
        ((set_b)proc("nvnWindowBuilderSetNumActiveTextures"))(&wb4, 2);
        EXPECT("builder: 2 active", 2, ((get_b)proc("nvnWindowBuilderGetNumActiveTextures"))(&wb4));
        atomic_store(&g_wa_log, 1);   // DM_NVN_WIN_ACTIVE_LOG on for this block: changes and the presents at each count
        uint64_t wa_c0 = atomic_load(&g_wa_changes), wa2 = atomic_load(&g_wa_at[2]), wa3 = atomic_load(&g_wa_at[3]);
        P(nvnWindowInitialize)(&w4, &wb4);
        EXPECT("window: 2 active", 2, ((get_w)proc("nvnWindowGetNumActiveTextures"))(&w4));
        int ix, seq = 0;
        for (int k = 0; k < 4; k++) { P(nvnWindowAcquireTexture)(&w4, NULL, &ix); seq = seq * 10 + ix; P(nvnQueuePresentTexture)(&q, &w4, ix); }
        EXPECT("2 of 3 active: textures 0 1 0 1", 101, seq);
        ((set_w)proc("nvnWindowSetNumActiveTextures"))(&w4, 2);   // the same count: no change
        ((set_w)proc("nvnWindowSetNumActiveTextures"))(&w4, 3);
        int seen = 0;
        for (int k = 0; k < 3; k++) {
            P(nvnWindowAcquireTexture)(&w4, NULL, &ix);
            if (!k) EXPECT("2->3 after 0 1 0 1: pick unused texture 2", 2, ix);
            seen |= 1 << ix; P(nvnQueuePresentTexture)(&q, &w4, ix);
        }
        EXPECT("3 active again: every texture handed out", 7, seen);
        ((set_w)proc("nvnWindowSetNumActiveTextures"))(&w4, 4);
        EXPECT("4 of 3 (out of range): all stay active", 3, ((get_w)proc("nvnWindowGetNumActiveTextures"))(&w4));
        EXPECT("DM_NVN_WIN_ACTIVE_LOG: one change (2 -> 3; 2 again and 4 of 3 are none)", 1, atomic_load(&g_wa_changes) - wa_c0);
        EXPECT("DM_NVN_WIN_ACTIVE_LOG: 4 presents at 2, 3 at 3", 43, (atomic_load(&g_wa_at[2]) - wa2) * 10 + atomic_load(&g_wa_at[3]) - wa3);
        {   // a game thread's call on its own stack goes through the big-stack entry (nvn_big_entry): the change line names the game's call site, not the entry's return
            static uint8_t gst[65536] __attribute__((aligned(16)));
            g_guest_lo = (uintptr_t)gst; g_guest_hi = (uintptr_t)gst + sizeof gst; g_wa_ra = 0;
            call_on((uint64_t)(uintptr_t)&w4, 2, g_guest_hi, proc("nvnWindowSetNumActiveTextures"));
            g_guest_lo = g_guest_hi = 0;
            EXPECT("DM_NVN_WIN_ACTIVE_LOG: caller through the big-stack entry", 1, g_wa_ra == (uint64_t)(uintptr_t)call_on_site);
            EXPECT("  that call made 3 -> 2 active", 2, ((get_w)proc("nvnWindowGetNumActiveTextures"))(&w4));
        }
        atomic_store(&g_wa_log, 0);
        P(nvnWindowFinalize)(&w4);
        ((set_b)proc("nvnWindowBuilderSetNumActiveTextures"))(&wb4, 3);
        // 3->2 after 0 1 2: oldest active image is 0 (3 frames old), not 1 (2 frames old)
        P(nvnWindowInitialize)(&w4, &wb4);
        for (int k = 0; k < 3; k++) { P(nvnWindowAcquireTexture)(&w4, NULL, &ix); P(nvnQueuePresentTexture)(&q, &w4, ix); }
        ((set_w)proc("nvnWindowSetNumActiveTextures"))(&w4, 2);
        P(nvnWindowAcquireTexture)(&w4, NULL, &ix);
        EXPECT("3->2 after 0 1 2: pick oldest active image 0", 0, ix);
        P(nvnQueuePresentTexture)(&q, &w4, ix);
        P(nvnWindowFinalize)(&w4);
        // 3->2 after 0 1 2 0 1, then 1 active, then 1->2
        P(nvnWindowInitialize)(&w4, &wb4);
        for (int k = 0; k < 5; k++) { P(nvnWindowAcquireTexture)(&w4, NULL, &ix); P(nvnQueuePresentTexture)(&q, &w4, ix); }
        ((set_w)proc("nvnWindowSetNumActiveTextures"))(&w4, 2);
        P(nvnWindowAcquireTexture)(&w4, NULL, &ix);
        EXPECT("3->2 after 0 1 2 0 1: continue with 0", 0, ix);
        P(nvnQueuePresentTexture)(&q, &w4, ix);
        ((set_w)proc("nvnWindowSetNumActiveTextures"))(&w4, 1);
        P(nvnWindowAcquireTexture)(&w4, NULL, &ix);
        EXPECT("one active image", 0, ix);
        P(nvnQueuePresentTexture)(&q, &w4, ix);
        ((set_w)proc("nvnWindowSetNumActiveTextures"))(&w4, 2);
        P(nvnWindowAcquireTexture)(&w4, NULL, &ix);
        EXPECT("1->2: use the other image", 1, ix);
        P(nvnQueuePresentTexture)(&q, &w4, ix);
        P(nvnWindowFinalize)(&w4);
        // Recurring count changes never reuse an image earlier than the active count allows.
        P(nvnWindowInitialize)(&w4, &wb4);
        int early = 0, last = -1, prior = -1;
        for (int k = 0; k < 30; k++) {
            int count = k == 5 || (k >= 12 && k % 6 < 2) ? 2 : 3;
            ((set_w)proc("nvnWindowSetNumActiveTextures"))(&w4, count);
            P(nvnWindowAcquireTexture)(&w4, NULL, &ix);
            if (k >= 12 && (ix == last || (count == 3 && ix == prior))) early++;
            prior = last; last = ix;
            P(nvnQueuePresentTexture)(&q, &w4, ix);
        }
        EXPECT("reactivation: no early reuse after a prior skip", 0, early);
        P(nvnWindowFinalize)(&w4);
        // Brief and sustained 2->3 expansions immediately use the oldest (unused) third image.
        P(nvnWindowInitialize)(&w4, &wb4);
        int brief_early = 0, used_at[3] = {-100, -100, -100};
        for (int k = 0; k < 24; k++) {
            int count = k >= 6 && k % 6 == 1 ? 3 : 2;
            ((set_w)proc("nvnWindowSetNumActiveTextures"))(&w4, count);
            P(nvnWindowAcquireTexture)(&w4, NULL, &ix);
            if (k == 7) EXPECT("brief 2->3 after odd alternation: pick unused texture 2", 2, ix);
            if (k - used_at[ix] < count) brief_early++;
            used_at[ix] = k;
            P(nvnQueuePresentTexture)(&q, &w4, ix);
        }
        EXPECT("brief 2->3 expansions maintain full age >= active count", 0, brief_early);
        ((set_w)proc("nvnWindowSetNumActiveTextures"))(&w4, 3);
        seen = 0;
        for (int k = 0; k < 3; k++) {
            P(nvnWindowAcquireTexture)(&w4, NULL, &ix);
            seen |= 1 << ix;
            P(nvnQueuePresentTexture)(&q, &w4, ix);
        }
        EXPECT("sustained expansion after alternation uses all three images", 7, seen);
        P(nvnWindowFinalize)(&w4);
        mtl_present_flush();
    }

    // 6h. Present interval past the hardware's 0..5 (a frame-rate mod's 1000): taken as 0 by both setters; 0..5 kept
    {
        NVNwindowBuilder wb5; NVNwindow w5; P(nvnWindowBuilderSetDevice)(&wb5, &dev); P(nvnWindowBuilderSetDefaults)(&wb5);
        NVNtexture *sc2[2] = {&sc[0], &sc[1]}; P(nvnWindowBuilderSetTextures)(&wb5, 2, sc2);
        P(nvnWindowBuilderSetPresentInterval)(&wb5, 1000);
        EXPECT("builder interval 1000 -> 0", 0, P(nvnWindowBuilderGetPresentInterval)(&wb5));
        P(nvnWindowBuilderSetPresentInterval)(&wb5, 5);
        EXPECT("builder interval 5 kept", 5, P(nvnWindowBuilderGetPresentInterval)(&wb5));
        P(nvnWindowInitialize)(&w5, &wb5);
        P(nvnWindowSetPresentInterval)(&w5, 1000);
        EXPECT("window interval 1000 -> 0", 0, ((win_t *)&w5)->interval);
        P(nvnWindowSetPresentInterval)(&w5, -1);
        EXPECT("window interval -1 -> 0", 0, ((win_t *)&w5)->interval);
        P(nvnWindowSetPresentInterval)(&w5, 2);
        EXPECT("window interval 2 kept", 2, ((win_t *)&w5)->interval);
    }

    // 7. Unimplemented functions: return 0, report a failure, report only once
    // Exercise a real thunk while installing a stub only for this test.
    unsigned ui = 0; while (strcmp(nvn_names[ui], "nvnBufferBuilderGetDevice")) ui++;
    void *saved_fn = nvn_slot[ui].fn; uint64_t before = nvn_slot[ui].cnt;
    nvn_slot[ui].fn = (void *)nvn_unimpl_entry;
    EXPECT("unimplemented function returns zero", 1, P(nvnBufferBuilderGetDevice)(NULL) == NULL);
    P(nvnBufferBuilderGetDevice)(NULL);
    EXPECT("unimplemented function marked as reported ([RED]) after a call", 1, g_unimpl_seen[ui] > 0);
    EXPECT("unimplemented function counted twice", 2, nvn_slot[ui].cnt - before);
    for (int i = 0; i < 254; i++) P(nvnBufferBuilderGetDevice)(NULL);   // a one-byte count used to wrap on the 256th call
    EXPECT("unimplemented function counted 256 times", 256, nvn_slot[ui].cnt - before);
    EXPECT("unimplemented function stays reported past 256 calls", 1, g_unimpl_seen[ui]);
    nvn_slot[ui].fn = saved_fn;
    // A command that has nothing to do on the host is still implemented
    ui = 0; while (strcmp(nvn_names[ui], "nvnCommandBufferResolveDepthBuffer")) ui++;
    EXPECT("nvnCommandBufferResolveDepthBuffer is found", 1, P(nvnCommandBufferResolveDepthBuffer) != NULL);
    EXPECT("nvnCommandBufferResolveDepthBuffer is not the red stub", 1, nvn_slot[ui].fn != (void *)nvn_unimpl_entry);

    // 8. A texture buffer as 2D rows for wrapped 1D fetches (x & 0x3FFF, x >> 14; nvn_mtl.m tbuf_as_2d): full rows back to back, one short row rounded to the alignment
    {
        uint32_t w, h, row;
        EXPECT("256 R32 elements: one row", 1, nvn_tbuf_rows(256, 4, 64, &w, &h, &row) && w == 256 && h == 1 && row == 1024);
        EXPECT("10 R32 elements: one row rounded up to the 64-byte alignment", 1, nvn_tbuf_rows(10, 4, 64, &w, &h, &row) && w == 10 && h == 1 && row == 64);
        EXPECT("16384 RGBA32F elements: exactly one full row", 1, nvn_tbuf_rows(16384, 16, 256, &w, &h, &row) && w == 16384 && h == 1 && row == 262144);
        EXPECT("16385 R32 elements: two rows of 16384", 1, nvn_tbuf_rows(16385, 4, 64, &w, &h, &row) && w == 16384 && h == 2 && row == 65536);
        EXPECT("1,048,576 R32 elements: 64 rows", 1, nvn_tbuf_rows(1048576, 4, 64, &w, &h, &row) && w == 16384 && h == 64 && row == 65536);
        EXPECT("no elements: no rows", 0, nvn_tbuf_rows(0, 4, 64, &w, &h, &row));
        EXPECT("several rows whose alignment would break the wrapped address: refused", 0, nvn_tbuf_rows(20000, 4, 3, &w, &h, &row));
    }

    // 9. What the front end had over the game, for the long-frame tag and the 300-frame windows (front_ui; diagnostics only). The unit test links no host: no menu (the weak
    // dm_front_menu_now) and in focus (nvn_mtl.m's weak dm_focus_now), so nothing is tagged. The texts are the ones scripts/devlog.py reads (dm/tools/tests/test_devlog.py)
    {
        EXPECT("front_ui without a host: nothing over the game", 0, front_ui());
        EXPECT("tag of a frame made with nothing over it: none", 1, !strcmp(front_ui_tag(0), ""));
        EXPECT("tag under the in-game menu", 1, !strcmp(front_ui_tag(FRONT_MENU), " (in-game menu open)"));
        EXPECT("tag out of focus", 1, !strcmp(front_ui_tag(FRONT_AWAY), " (not in focus)"));
        EXPECT("tag under both", 1, !strcmp(front_ui_tag(FRONT_MENU | FRONT_AWAY), " (in-game menu open, not in focus)"));
        unsigned n[2] = {0, 0}; char t[96] = "x";
        front_ui_note(t, sizeof t, n); EXPECT("window note with no such frame: empty (the line reads as before)", 1, !strcmp(t, ""));
        front_ui_count(n, 0); front_ui_count(n, FRONT_MENU); front_ui_count(n, FRONT_MENU | FRONT_AWAY); front_ui_count(n, FRONT_AWAY); front_ui_count(n, FRONT_MENU);
        EXPECT("frames counted under the menu", 3, n[0]); EXPECT("frames counted out of focus", 2, n[1]);
        front_ui_note(t, sizeof t, n); EXPECT("window note", 1, !strcmp(t, "; in-game menu open 3 frames, not in focus 2 frames"));
    }

    printf("== %d checks, %d failed ==\n", g_n, g_fail);
    return g_fail != 0;
}
