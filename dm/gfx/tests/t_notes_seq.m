// The look at a submission's start for CPU writes to packaged textures the pool tables took (treg_sampled_pkg_notes, DM_NVN_NOTES_SEQ).
// Every guest write anywhere sent every listed texture ID to a scan of all its pages at the next submission's start: Ocarina of Time's field lists thousands of IDs and writes
// between nearly all of its submissions, and the scans were 10.3% of the replay thread in a Time Profiler trace (M4 Max, 2026-12-01). With the switch on the look keeps the
// tracked range's write sequence with the ID (nvn_dirty_since_seq, as a binding's look does) and passes over an ID whose range took no write since its pages were found clean.
// Checked here, with the switch on and off: the same IDs noted (none after a write in another pool or beside the textures; exactly the texture written into, which is then
// uploaded again, and only it; every ID of a pool whose range was removed); on, a write in another pool reads no page, one beside textures reads only that pool's IDs, once.
// Bench: looks with a write before each, off and on (best of 5)
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#undef nvn_game_fps
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft
#include <sys/mman.h>
uint64_t g_t0_ns;
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } } while (0)

enum { P = 96, PER = 2, N = P * PER, TW = 256, POOL = 1 << 20, TOFF = 256 << 10, DATA = 1 << 20, ROUNDS = 48 };   // P pools of PER 256x256 RGBA8 textures (256 KB) at 0 and 256 KB; a data pool
static uint8_t *g_pmem[P], *g_dmem; static pool_t g_pool[P], g_dpool; static NVNtexture g_tex[N];
static size_t g_pg;

static void pool_make(pool_t *pool, uint8_t **mem, size_t len) {
    *mem = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (*mem == MAP_FAILED) abort();
    pool_builder_t pb = {.mem=*mem, .size=len, .flags=NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)pool, (const NVNmemoryPoolBuilder *)&pb), "CPU-cached pool initialized");
}
static void tex_make(NVNtexture *tex, pool_t *pool, ptrdiff_t off, uint8_t fill) {
    NVNtextureBuilder tb; h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetTarget(&tb, NVN_TEXTURE_TARGET_2D); h_nvnTextureBuilderSetWidth(&tb, TW); h_nvnTextureBuilderSetHeight(&tb, TW); h_nvnTextureBuilderSetDepth(&tb, 1);
    h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8); h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)pool, off);
    CHECK(h_nvnTextureInitialize(tex, &tb), "texture initialized");
    static uint8_t px[TW * TW * 4]; memset(px, fill, sizeof px);
    NVNcopyRegion r = {0, 0, 0, TW, TW, 1}; h_nvnTextureWriteTexels(tex, NULL, &r, px);   // CPU-written: a packaged texture's path
}
// A guest write the dirty tracking sees (a fault's effect): the page protected, then written through the host's pre-write hook
static void gwrite(void *p) { void *pg = (void *)((uintptr_t)p & ~(g_pg - 1)); nvn_dirty_protect(pg, g_pg); dm_guest_write_prepare(p, 16); memset(p, 0x5a, 16); }
// Every ID resolved as a binding would (the resource IDs kept in rid when not NULL), then listed as a pool table's walk lists the IDs it took
static void resolve_all(uint64_t *rid) {
    rmu_lock();
    for (int i = 1; i <= N; i++) { void *tv = NULL; uint64_t r = tex_fast_rid(i, &tv); if (rid) rid[i] = r; treg_sampled_pkg_add(i); }
    os_unfair_lock_unlock(&g_rmu);
}
typedef struct { uint64_t scans, kept, noted; } cnt;
static cnt counts(void) { return (cnt){g_stat_pkg_note_scans, g_stat_pkg_note_kept, g_stat_pkg_note_noted}; }
static cnt since(cnt a) { cnt b = counts(); return (cnt){b.scans - a.scans, b.kept - a.kept, b.noted - a.noted}; }
// rounds of looks with a write before each: where = 0 the data pool, 1 a page of texture pool (round % P) beside its textures. Returns the ns per look
static double looks(int where, int rounds) {
    uint64_t t = 0;
    for (int k = 0; k < rounds; k++) {
        gwrite(where ? g_pmem[k % P] + 3 * TOFF + 64 : g_dmem + (size_t)(k % 32) * g_pg + 64);
        uint64_t t0 = bp_now(); treg_sampled_pkg_notes(); t += bp_now() - t0;
    }
    return (double)t / (double)rounds;
}
// The switch as its first look reads it: off, no ID keeps a pair this look left (a binding's look, DM_NVN_TEX_SEQ, leaves its own either way)
static void mode(int on) { g_notes_seq = on; }

int main(void) { @autoreleasepool {
    alarm(300);
    setenv("DM_PSO_ARCHIVE", "off", 1); setenv("DM_PSO_PREBUILD", "0", 1); setenv("DM_PSO_MANIFEST", "off", 1); setenv("DM_PSO_USER", "/dev/null", 1); setenv("DM_PSO_RECORD", "/dev/null", 1);
    g_pg = (size_t)getpagesize();
    mtl_init();
    pool_make(&g_dpool, &g_dmem, DATA);
    for (int p = 0; p < P; p++) { pool_make(&g_pool[p], &g_pmem[p], POOL); for (int j = 0; j < PER; j++) tex_make(&g_tex[p * PER + j], &g_pool[p], (ptrdiff_t)j * TOFF, (uint8_t)(p * PER + j)); }
    for (int i = 1; i <= N; i++) mtl_reg_tex(i, (const tex_t *)&g_tex[i - 1], NULL);
    mtl_sub_begin(); resolve_all(NULL); CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "first uploads completed");
    for (int i = 1; i <= N; i++) CHECK(g_treg[i].view && g_treg[i].view_pkg && g_treg[i].view_span && g_treg[i].sampled_pkg, "each ID holds a packaged view with its tracked range and is listed");
    CHECK(g_sampled_pkg_n == N, "every ID listed once");

    // 1. writes in another pool and beside the textures in theirs: nothing noted either way; the pages read
    for (int on = 0; on < 2; on++) {
        mode(on); looks(0, 2); looks(1, P);   // settle: every ID looked at once in this mode, each pool written beside once
        cnt c0 = counts(); looks(0, ROUNDS); cnt a = since(c0);
        c0 = counts(); looks(1, ROUNDS); cnt b = since(c0);
        printf("DM_NVN_NOTES_SEQ=%d: %d looks over %d listed IDs, a write before each: in another pool %llu IDs' pages read (%llu passed over, %llu noted); beside textures in their pool %llu (%llu, %llu)\n",
               on, ROUNDS, N, (unsigned long long)a.scans, (unsigned long long)a.kept, (unsigned long long)a.noted, (unsigned long long)b.scans, (unsigned long long)b.kept, (unsigned long long)b.noted);
        CHECK(a.noted == 0 && b.noted == 0, "no ID noted for a write outside every texture");
        if (!on) CHECK(a.scans == (uint64_t)ROUNDS * N && b.scans == (uint64_t)ROUNDS * N && a.kept == 0 && b.kept == 0, "off: every listed ID's pages read at every look");
        else CHECK(a.scans == 0 && a.kept == (uint64_t)ROUNDS * N && b.scans == (uint64_t)ROUNDS * PER && b.kept == (uint64_t)ROUNDS * (N - PER),
                   "on: a write in another pool reads no page; one beside textures reads only that pool's IDs");
    }

    // 2. a write into a texture's own pages, after writes elsewhere and before more: that ID noted, and only it; its texture uploaded again, and only it. Both ways
    for (int on = 0; on < 2; on++) {
        mode(on); static uint64_t r0[N + 1], r1[N + 1];
        mtl_sub_begin(); resolve_all(r0); looks(0, 4);
        const int victim = (5 + on) * PER + 1;   // the second texture of a pool: its pool-mate stays
        const uint64_t vser = g_treg[victim].t.serial;
        gwrite(((tex_t *)&g_tex[victim - 1])->mem + 4096);
        cnt c0 = counts(); const uint64_t sg0 = g_ser_gen; treg_sampled_pkg_notes(); cnt c = since(c0);
        char l[200]; snprintf(l, sizeof l, "DM_NVN_NOTES_SEQ=%d: a write into a listed texture notes it, and only it", on);
        CHECK(c.noted == 1 && g_ser_gen == sg0 + 1 && g_nsnote >= 1 && g_snote[g_nsnote - 1] == vser, l);
        looks(0, 3); resolve_all(r1);
        int changed = 0; for (int i = 1; i <= N; i++) changed += r0[i] != r1[i];
        snprintf(l, sizeof l, "DM_NVN_NOTES_SEQ=%d: the next resolve uploads that texture again, and only it", on);
        CHECK(r0[victim] != r1[victim] && changed == 1, l);
        c0 = counts(); looks(0, 2); c = since(c0);
        CHECK(c.noted == 0, "the texture uploaded again is clean at the next looks");
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "re-upload submitted");
    }

    // 3. a kept pair never hides a write: every ID passed over on has its pages clean by the old scan too (checked for all, after a mix of writes)
    {
        mode(1); looks(0, 3); looks(1, 7);
        gwrite(((tex_t *)&g_tex[20])->mem + 8192); gwrite(((tex_t *)&g_tex[77])->mem + 64);   // two textures written, not looked at yet
        int bad = 0, held = 0, wr = 0;
        rmu_lock();
        for (int i = 1; i <= N; i++) { treg_t *r = &g_treg[i]; int w = nvn_dirty_since_span(r->view_span, r->t.mem, r->t.L.size, r->view_stamp), k = nvn_dirty_seq_same(r->view_wp, r->view_w);
            held += k; wr += w; bad += k && w; }
        os_unfair_lock_unlock(&g_rmu);
        CHECK(wr == 2 && bad == 0 && held > 0, "no ID whose pair still holds has a page written since its stamp");
        cnt c0 = counts(); treg_sampled_pkg_notes(); cnt c = since(c0);
        CHECK(c.noted == 2, "the two written textures are noted at the next look");
        mtl_sub_begin(); resolve_all(NULL); CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "re-uploads submitted");
    }

    // 4. a pool's tracked range removed (the pool's memory no longer tracked): its IDs are noted, both ways, and no other
    for (int on = 0; on < 2; on++) {
        mode(on); looks(0, 2);
        uint8_t *m = g_pmem[40 + on]; nvn_dirty_remove_range(m); nvn_dirty_tick();
        cnt c0 = counts(); treg_sampled_pkg_notes(); cnt c = since(c0);
        char l[200]; snprintf(l, sizeof l, "DM_NVN_NOTES_SEQ=%d: the IDs of a pool whose range was removed are noted, and no other", on);
        CHECK(c.noted == PER, l);
        nvn_dirty_add_range(m, POOL);
        mtl_sub_begin(); resolve_all(NULL); CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "submitted");
    }

    // bench: looks with a write before each, best of 5
    {
        double best[2][2] = {{1e9, 1e9}, {1e9, 1e9}};
        for (int rep = 0; rep < 5; rep++) for (int on = 0; on < 2; on++) {
            mode(on); looks(0, 2); looks(1, P);
            for (int w = 0; w < 2; w++) { double ns = looks(w, 200); if (ns < best[on][w]) best[on][w] = ns; }
        }
        printf("t_notes_seq bench (%d listed IDs, %d KB each, in %d pools, a guest write before each look, best of 5): write in another pool %.0f ns a look off / %.0f ns on; "
               "write beside textures in one of their pools %.0f ns off / %.0f ns on\n", N, TW * TW * 4 / 1024, P, best[0][0], best[1][0], best[0][1], best[1][1]);
        CHECK(best[1][0] < best[0][0], "on: a look after a write elsewhere is cheaper");
    }
    printf("t_notes_seq: %d checks, %d failed\n", checks, failed); return failed != 0;
} }
