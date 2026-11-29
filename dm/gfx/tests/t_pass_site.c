// Render passes tagged with their guest call site (DM_NVN_PASS_LR; ../nvn/hle_nvn.c site_id, guest_up_ra, nvn_pass_site_text): SetRenderTargets called through its real thunk
// (a tail jump, as the game calls it) from a "game" bind function that two callers use, as Ocarina of Time's main bind (main+0x23dae0) is used by about 60. This test's own code
// stands for the game's main: module_of answers a module "main" over its __TEXT segment. Checked: the record's site names the bind function's call (its return address) and the
// caller one guest frame up; the same caller gives the same id, another caller another; the text the pass dump and the GPU profile print; off by default, on with DM_NVN_PASSDUMP
// or DM_NVN_GPUPROF, DM_NVN_PASS_LR=1 alone, =0 off even with them; a call from outside any module records none. Then a profile's pass_alternate_sites (DM_NVN_PASS_ALT_LR's
// entries, nvn_pass_site_alt): matched by a pass's own call or its caller, as an offset from main's base, on the entries' main build only; they turn the tagging on by themselves.
// Then a profile's pass_lr_skip (site_pick): a pass bound through two wrapper layers is named by the owner's call past them and the owner's caller, on the ranges' main build only.
// Last, nvnSyncWait's call sites (DM_NVN_SYNCWAIT_SITES, DM_NVN_SYNCSPIN_TRACE; nvn_sws_mode, sws_note, nvn_sws_text), through its real thunk from a "game" wait function with two
// callers: off by default; each table by site and caller, a blocked wait with its time, zero-timeout polls of an unreached fence counted and of a reached one not; each line its own window
#include "../nvn/hle_nvn.c"
#include <mach-o/getsect.h>
#include <time.h>
void *front_metal_layer(void) { return NULL; }
static module_t g_main_mod;
module_t *module_of(const void *p) {
    const uint8_t *b = g_main_mod.base;
    return b && (const uint8_t *)p >= b && (const uint8_t *)p < b + g_main_mod.size ? &g_main_mod : NULL;
}
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static int checks, failed;
#define CHECK(name, ok) do { int pass_ = !!(ok); checks++; failed += !pass_; printf("%s: %s\n", name, pass_ ? "PASS" : "FAIL"); } while (0)
#define P(name) ((NVNT_##name)proc(#name))
static PFNNVNDEVICEGETPROCADDRESSPROC gpa; static NVNdevice dev;
static void *proc(const char *n) { void *p = (void *)gpa(&dev, n); if (!p) { printf("address lookup failed %s\n", n); exit(1); } return p; }
static uint8_t g_cmdmem[64 * 1024]; static size_t g_cmdoff; static NVNmemoryPool g_cmdpool;
static void mem_cb(NVNcommandBuffer *c, NVNcommandBufferMemoryEvent ev, size_t minsz, void *data) {
    (void)data; if (ev != NVN_COMMAND_BUFFER_MEMORY_EVENT_OUT_OF_COMMAND_MEMORY) return;
    size_t n = minsz > 4096 ? minsz : 4096; P(nvnCommandBufferAddCommandMemory)(c, &g_cmdpool, (ptrdiff_t)g_cmdoff, n); g_cmdoff += n;
}

// The "game": one bind function and its callers. bind_ra is the bind function's own return address (what the site's caller must be); the call is not a tail call
static uint64_t bind_ra;
static NVNT_nvnCommandBufferSetRenderTargets set_rt;
__attribute__((noinline)) static void game_bind(NVNcommandBuffer *c) {
    bind_ra = (uint64_t)__builtin_return_address(0);
    set_rt(c, 0, NULL, NULL, NULL, NULL);
    __asm__ volatile("" ::: "memory");
}
__attribute__((noinline)) static void game_caller_a(NVNcommandBuffer *c) { game_bind(c); __asm__ volatile("" ::: "memory"); }
// An engine that binds through two layers (pass_lr_skip): owner_x and owner_y call wrap2, which calls game_bind. wrap2_ra: wrap2's own return address, in the owner that called it
static uint64_t wrap2_ra;
__attribute__((noinline)) static void wrap2(NVNcommandBuffer *c) { wrap2_ra = (uint64_t)__builtin_return_address(0); game_bind(c); __asm__ volatile("" ::: "memory"); }
__attribute__((noinline)) static void owner_x(NVNcommandBuffer *c) { wrap2(c); __asm__ volatile("" ::: "memory"); }
__attribute__((noinline)) static void owner_y(NVNcommandBuffer *c) { wrap2(c); __asm__ volatile("" ::: "memory"); }
__attribute__((noinline)) static void game_caller_b(NVNcommandBuffer *c) { game_bind(c); __asm__ volatile("" ::: "memory"); }
// The "game"'s sync wait: one wait function (its call of the thunk is the site) and two callers (the site's caller one frame up); wait_from: the wait function's own return address
static NVNT_nvnSyncWait sync_wait; static uint64_t wait_from;
__attribute__((noinline)) static int game_wait(const NVNsync *s, uint64_t timeout) { wait_from = (uint64_t)__builtin_return_address(0); int r = sync_wait(s, timeout); __asm__ volatile("" ::: "memory"); return r; }
__attribute__((noinline)) static int game_wait_a(const NVNsync *s, uint64_t timeout) { int r = game_wait(s, timeout); __asm__ volatile("" ::: "memory"); return r; }
__attribute__((noinline)) static int game_wait_b(const NVNsync *s, uint64_t timeout) { int r = game_wait(s, timeout); __asm__ volatile("" ::: "memory"); return r; }

// The sites of a recording's SetRenderTargets records, in order
static int sites_of(NVNcommandHandle h, uint32_t *out, int max) {
    size_t ln; uint8_t *L = nvn_rec_linear(h, &ln); int n = 0;
    for (size_t o = 0; o + 8 <= ln && n < max;) { op_hdr hd; memcpy(&hd, L + o, sizeof hd); if (!hd.size) break;
        if (hd.op == OP_SET_RT) { p_set_rt r; memcpy(&r, L + o + 8, sizeof r); out[n++] = r.site; }
        o += hd.size; }
    free(L); return n;
}
static void pass_lr_reset(const char *lr, const char *pd, const char *gp) {
    if (lr) setenv("DM_NVN_PASS_LR", lr, 1); else unsetenv("DM_NVN_PASS_LR");
    if (pd) setenv("DM_NVN_PASSDUMP", pd, 1); else unsetenv("DM_NVN_PASSDUMP");
    if (gp) setenv("DM_NVN_GPUPROF", gp, 1); else unsetenv("DM_NVN_GPUPROF");
    g_pass_lr = -1;
}

int main(void) {
    unsigned long tsz = 0; uint8_t *text = getsegmentdata(&_mh_execute_header, "__TEXT", &tsz);
    g_main_mod = (module_t){0}; strcpy(g_main_mod.name, "main"); g_main_mod.base = text; g_main_mod.size = tsz;
    PFNNVNBOOTSTRAPLOADERPROC boot = (PFNNVNBOOTSTRAPLOADERPROC)h_nvnBootstrapLoader;
    gpa = (PFNNVNDEVICEGETPROCADDRESSPROC)boot("nvnDeviceGetProcAddress");
    NVNdeviceBuilder db; P(nvnDeviceBuilderSetDefaults)(&db); P(nvnDeviceBuilderSetFlags)(&db, 0); P(nvnDeviceInitialize)(&dev, &db);
    NVNcommandBuffer cb; P(nvnCommandBufferInitialize)(&cb, &dev);
    NVNmemoryPoolBuilder cpb; P(nvnMemoryPoolBuilderSetDefaults)(&cpb); P(nvnMemoryPoolBuilderSetStorage)(&cpb, g_cmdmem, sizeof g_cmdmem); P(nvnMemoryPoolInitialize)(&g_cmdpool, &cpb);
    P(nvnCommandBufferSetMemoryCallback)(&cb, mem_cb); P(nvnCommandBufferSetMemoryCallbackData)(&cb, NULL);
    set_rt = P(nvnCommandBufferSetRenderTargets);
    uint32_t s[8] = {0}; int n;

    // Off by default: no site
    pass_lr_reset(NULL, NULL, NULL);
    P(nvnCommandBufferBeginRecording)(&cb); game_caller_a(&cb); n = sites_of(P(nvnCommandBufferEndRecording)(&cb), s, 8);
    CHECK("off by default: the record names no site", n == 1 && s[0] == 0);

    // On (DM_NVN_PASS_LR=1): caller a twice, caller b, caller a
    pass_lr_reset("1", NULL, NULL);
    uint64_t ra_a, ra_b;
    P(nvnCommandBufferBeginRecording)(&cb);
    game_caller_a(&cb); ra_a = bind_ra; game_caller_a(&cb); game_caller_b(&cb); ra_b = bind_ra; game_caller_a(&cb);
    n = sites_of(P(nvnCommandBufferEndRecording)(&cb), s, 8);
    uint64_t lr[4] = {0}, up[4] = {0}; int ok = n == 4;
    for (int i = 0; i < n && ok; i++) ok = nvn_pass_site(s[i], &lr[i], &up[i]);
    CHECK("on: every pass's record names a site", ok);
    CHECK("the site is the bind function's call: its return address lies in game_bind", ok && lr[0] > (uint64_t)(uintptr_t)game_bind && lr[0] < (uint64_t)(uintptr_t)game_bind + 0x100 && lr[0] == lr[2]);
    CHECK("one guest frame up: the bind function's own return address in each caller", ok && up[0] == ra_a && up[2] == ra_b && ra_a != ra_b);
    CHECK("the same caller gives the same id, another caller another", ok && s[0] == s[1] && s[1] == s[3] && s[2] != s[0]);
    char t[96], want[96]; nvn_pass_site_text(s[0], t, sizeof t);
    snprintf(want, sizeof want, " site main+%#llx from main+%#llx", (unsigned long long)(lr[0] - (uint64_t)(uintptr_t)text), (unsigned long long)(ra_a - (uint64_t)(uintptr_t)text));
    printf("  text: \"%s\"\n", t);
    CHECK("the text the pass dump and the GPU profile print: site main+offset from main+offset", !strcmp(t, want));
    nvn_pass_site_text(0, t, sizeof t); CHECK("no site: no text", !t[0]);
    nvn_pass_site_text(s[0] + 1000, t, sizeof t); CHECK("an id the table does not hold (a capture's): no text", !t[0]);

    // From outside any module (the test's main is in __TEXT too, so take the module away for the call): no site
    module_t keep = g_main_mod; g_main_mod.base = NULL;
    P(nvnCommandBufferBeginRecording)(&cb); game_caller_a(&cb); n = sites_of(P(nvnCommandBufferEndRecording)(&cb), s, 8);
    g_main_mod = keep;
    CHECK("a call from no module records no site", n == 1 && s[0] == 0);

    // With the pass dump or the GPU profile on, by itself; =0 off even with them
    pass_lr_reset(NULL, "100", NULL); CHECK("DM_NVN_PASSDUMP turns it on", pass_lr_on() == 1);
    pass_lr_reset(NULL, NULL, "every:600"); CHECK("DM_NVN_GPUPROF turns it on", pass_lr_on() == 1);
    pass_lr_reset("0", "100", "every:600");
    P(nvnCommandBufferBeginRecording)(&cb); game_caller_b(&cb); n = sites_of(P(nvnCommandBufferEndRecording)(&cb), s, 8);
    CHECK("DM_NVN_PASS_LR=0 records none, even with both", n == 1 && s[0] == 0);

    // pass_alternate_sites (nvn_pass_site_alt): the profile's main offsets, on its main build. A site matches by its own return address or its caller's
    static const char B[] = "0123456789abcdef0123456789abcdef";
    strcpy(g_main_mod.build_id, B); g_mod = &g_main_mod; g_nmod = 1;
    static uint32_t ws[2]; ws[0] = (uint32_t)(ra_b - (uint64_t)(uintptr_t)text);   // caller b's call of the bind function, as the profile would name it
    g_pa_sites = ws; g_pa_nsites = 1; g_pa_sites_build = B; atomic_store(&g_pa_sites_ok, -1);
    pass_lr_reset(NULL, NULL, NULL);
    CHECK("a profile with sites for this build tags passes with no dump or profile on", pass_lr_on() == 1 && nvn_pass_site_alt_ok() == 1);
    P(nvnCommandBufferBeginRecording)(&cb); game_caller_a(&cb); game_caller_b(&cb); n = sites_of(P(nvnCommandBufferEndRecording)(&cb), s, 8);
    CHECK("caller a's pass is no site of the profile's, caller b's is (by its caller)", n == 2 && !nvn_pass_site_alt(s[0]) && nvn_pass_site_alt(s[1]) && nvn_pass_site_alt(s[1]));
    uint64_t l0 = 0, u0 = 0; nvn_pass_site(s[0], &l0, &u0);
    memset(g_site_alt, 0, sizeof g_site_alt); ws[0] = (uint32_t)(l0 - (uint64_t)(uintptr_t)text);   // the bind function's own call: both passes
    CHECK("an offset of the pass's own call site matches every caller's pass", nvn_pass_site_alt(s[0]) && nvn_pass_site_alt(s[1]));
    CHECK("no site matches nothing", !nvn_pass_site_alt(0) && !nvn_pass_site_alt(SITE_MAX + 1));
    strcpy(g_main_mod.build_id, "ffffffffffffffffffffffffffffffff"); atomic_store(&g_pa_sites_ok, -1); memset(g_site_alt, 0, sizeof g_site_alt);
    CHECK("another main build: the sites name nothing (its code is elsewhere)", !nvn_pass_site_alt_ok() && !nvn_pass_site_alt(s[0]) && !nvn_pass_site_alt(s[1]));
    pass_lr_reset(NULL, NULL, NULL); CHECK("  and tag no pass by themselves", pass_lr_on() == 0);
    strcpy(g_main_mod.build_id, B); atomic_store(&g_pa_sites_ok, -1); memset(g_site_alt, 0, sizeof g_site_alt);
    g_main_mod.base = text + 4; static uint32_t sh[1]; sh[0] = ws[0] - 4; g_pa_sites = sh;   // the same address under another module base: matched by its offset from main's base, not the address
    CHECK("matched by the offset from main's base", nvn_pass_site_alt(s[0]));
    g_main_mod.base = text; g_pa_nsites = 0; atomic_store(&g_pa_sites_ok, -1); memset(g_site_alt, 0, sizeof g_site_alt);

    // pass_lr_skip (site_pick): without ranges the site is game_bind's call from wrap2, the same for both owners; with game_bind's and wrap2's calls as wrapper ranges it is the
    // owner's call of wrap2 and the owner's caller, one site an owner
    pass_lr_reset("1", NULL, NULL);
    uint64_t wx, wy;
    P(nvnCommandBufferBeginRecording)(&cb); owner_x(&cb); wx = wrap2_ra; owner_y(&cb); wy = wrap2_ra; n = sites_of(P(nvnCommandBufferEndRecording)(&cb), s, 8);
    uint64_t pl[2] = {0}, pu[2] = {0}; ok = n == 2 && nvn_pass_site(s[0], &pl[0], &pu[0]) && nvn_pass_site(s[1], &pl[1], &pu[1]);
    CHECK("no pass_lr_skip: both owners' passes are game_bind's call from wrap2, one site", ok && s[0] == s[1] && pl[0] == lr[0] && pu[0] != wx);
    static uint32_t rg[4]; uint64_t tb = (uint64_t)(uintptr_t)text;
    rg[0] = (uint32_t)(pl[0] - tb - 4); rg[1] = (uint32_t)(pl[0] - tb + 4); rg[2] = (uint32_t)(pu[0] - tb - 4); rg[3] = (uint32_t)(pu[0] - tb + 4);   // the two calls, as a profile would name the wrappers
    if (rg[2] < rg[0]) { uint32_t a = rg[0], b = rg[1]; rg[0] = rg[2]; rg[1] = rg[3]; rg[2] = a; rg[3] = b; }
    g_lr_skip = rg; g_lr_nskip = 2; g_lr_skip_build = B; atomic_store(&g_lr_skip_ok, -1);
    P(nvnCommandBufferBeginRecording)(&cb); for (int i = 0; i < 2; i++) owner_x(&cb); owner_y(&cb); n = sites_of(P(nvnCommandBufferEndRecording)(&cb), s, 8);   // owner_x twice from one call
    uint64_t ql[3] = {0}, qu[3] = {0}; ok = n == 3; for (int i = 0; i < n && ok; i++) ok = nvn_pass_site(s[i], &ql[i], &qu[i]);
    CHECK("pass_lr_skip: the site is the owner's call of wrap2, past both wrappers", ok && ql[0] == wx && ql[1] == wx && ql[2] == wy);
    CHECK("  one site an owner, the same owner the same", ok && s[0] == s[1] && s[2] != s[0]);
    CHECK("  and its caller one frame further up (main's call of the owner)", ok && qu[0] && qu[0] != ql[0] && qu[0] > (uint64_t)(uintptr_t)main && qu[0] < (uint64_t)(uintptr_t)main + 0x4000);
    nvn_pass_site_text(s[0], t, sizeof t); printf("  text: \"%s\"\n", t);
    P(nvnCommandBufferBeginRecording)(&cb); game_caller_a(&cb); n = sites_of(P(nvnCommandBufferEndRecording)(&cb), s, 8);
    uint64_t al = 0, au = 0; ok = n == 1 && nvn_pass_site(s[0], &al, &au);
    CHECK("  a pass bound by game_bind with no wrap2: named past game_bind, at game_caller_a's call", ok && al == ra_a);
    strcpy(g_main_mod.build_id, "ffffffffffffffffffffffffffffffff"); atomic_store(&g_lr_skip_ok, -1);
    P(nvnCommandBufferBeginRecording)(&cb); owner_x(&cb); n = sites_of(P(nvnCommandBufferEndRecording)(&cb), s, 8);
    ok = n == 1 && nvn_pass_site(s[0], &al, &au);
    CHECK("pass_lr_skip on another main build: the SetRenderTargets call as before", ok && al == pl[0]);
    strcpy(g_main_mod.build_id, B); g_lr_nskip = 0; atomic_store(&g_lr_skip_ok, -1);

    // nvnSyncWait's call sites: a sync never fenced is reached (ALREADY_SIGNALED), one fenced far ahead of the GPU is not (a 2 ms wait times out, a poll answers TIMEOUT_EXPIRED)
    sync_wait = P(nvnSyncWait);
    sync_t never = {MAGIC('S', 'Y', 'N', 'C'), 0, 0}, far = {MAGIC('S', 'Y', 'N', 'C'), 1, 1ull << 40};
    char sw[1024]; uint64_t fa, fb;
    unsetenv("DM_NVN_SYNCWAIT_SITES"); unsetenv("DM_NVN_SYNCSPIN_TRACE"); atomic_store(&g_sws_mode, -1);
    for (int i = 0; i < 3; i++) game_wait_a((const NVNsync *)&far, 0);
    CHECK("sync sites: off by default, nothing recorded", nvn_sws_text(sw, sizeof sw) == 0 && !g_sws_mode);
    setenv("DM_NVN_SYNCWAIT_SITES", "1", 1); setenv("DM_NVN_SYNCSPIN_TRACE", "1", 1); atomic_store(&g_sws_mode, -1);
    for (int i = 0; i < 5; i++) game_wait_a((const NVNsync *)&far, 0);
    fa = wait_from;
    for (int i = 0; i < 2; i++) game_wait_b((const NVNsync *)&far, 0);
    fb = wait_from;
    for (int i = 0; i < 10; i++) game_wait_a((const NVNsync *)&never, 0);   // a reached fence: no poll counted
    uint64_t w0 = now_ns(); int wr = game_wait_a((const NVNsync *)&far, 2000000); uint64_t wn = now_ns() - w0;   // blocked about 2 ms, timed out
    game_wait_b((const NVNsync *)&never, 1000000);   // a wait with a timeout that did not block
    size_t swn = nvn_sws_text(sw, sizeof sw); printf("  text: \"%s\"\n", sw);
    char ea[64], eb[64], wa[64]; uint64_t tb2 = (uint64_t)(uintptr_t)text;
    snprintf(ea, sizeof ea, " from main+%#llx 5", (unsigned long long)(fa - tb2)); snprintf(eb, sizeof eb, " from main+%#llx 2", (unsigned long long)(fb - tb2));
    snprintf(wa, sizeof wa, " from main+%#llx 1 waits ", (unsigned long long)(fa - tb2));
    const char *bw = strstr(sw, "blocked waits "), *zp = strstr(sw, "zero-timeout polls of an unreached fence "), *pa = zp ? strstr(zp, ea) : NULL, *pb = zp ? strstr(zp, eb) : NULL, *wa_ = bw ? strstr(bw, wa) : NULL;
    double ms = wa_ ? atof(wa_ + strlen(wa)) : 0;
    CHECK("sync sites: zero-timeout polls of an unreached fence by site and caller, most first; reached ones not counted", swn && zp && pa && pb && pa < pb && !strstr(zp, " 10"));
    CHECK("  a blocked wait named by site and caller with its time, the longest first", wr == NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED && bw && wa_ && wa_ < zp && ms >= 1.5 && ms <= wn / 1e6 + 0.5);
    CHECK("  each line its own window", nvn_sws_text(sw, sizeof sw) == 0);
    unsetenv("DM_NVN_SYNCWAIT_SITES"); unsetenv("DM_NVN_SYNCSPIN_TRACE"); atomic_store(&g_sws_mode, -1);
    printf("%d checks, %d failed\n", checks, failed);
    return failed != 0;
}
