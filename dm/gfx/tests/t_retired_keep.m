// Views of finalized textures that the ghost table holds (nvn_mtl.m treg_keep_until, DM_NVN_RETIRED_KEEP): a texture ID whose texture the game finalized and still reads keeps its
// view to the end of a window of submissions, not of its own, when the ghost table holds the view's root texture. The pool table then keeps its entry across the window without
// taking the ID again, and holds what a table built whole holds; at the window's end the view goes and the next submission takes the ID again. An eviction from the ghost table
// notes the serial: the next table takes the ID again, and its entry names the texture made anew, never the evicted one. treg_keep_until keeps a view only when the ghost entry
// holds that view's root texture, and not for a gone ID. Negative control: DM_NVN_RETIRED_KEEP=1 (as before) drops the view at its submission's end
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#undef nvn_game_fps
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft
uint64_t g_t0_ns;
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } else printf("ok    %s\n", label); } while (0)

enum { LEN = 1 << 20, IDS = 8, K = 4 };
static id<MTLBuffer> table_current(void) {
    __unsafe_unretained id<MTLBuffer> b = nil;
    os_unfair_lock_lock(&g_rmu); pool_gpu(0, MTLTextureType2D, NVN_DPF_FLOAT, 0, &b); os_unfair_lock_unlock(&g_rmu);
    return b;
}
static id<MTLBuffer> table(void) {   // the table, as a draw in a submission of its own asks for it
    mtl_sub_begin();
    id<MTLBuffer> held = table_current();
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "the submission completed");
    return held;
}
static pool_snap *snap(void) { for (int k = 0; k < POOL_SNAPS; k++) if (g_psnap[k].buf && !g_psnap[k].samp && g_psnap[k].dtt == MTLTextureType2D && g_psnap[k].dpf == NVN_DPF_FLOAT && !g_psnap[k].base) return &g_psnap[k]; return NULL; }
static uint64_t entry(id<MTLBuffer> b, int i) { return ((const uint64_t *)((const uint8_t *)b.contents + DMSH_POOL_HEAD))[i]; }
static uint64_t dummy_of(id<MTLBuffer> b) { return entry(b, (int)*(const uint32_t *)b.contents); }
static int lists(const pool_ids *l, int id_) { for (int i = 0; i < l->n; i++) if (l->v[i] == id_) return 1; return 0; }
// The same table built whole (a bump the note ring holds nothing for) in the next submission: every entry the same resource ID
static int same_as_whole(id<MTLBuffer> t) {
    uint64_t builds = g_stat_pool_builds; atomic_fetch_add(&g_reg_gen, 1);
    id<MTLBuffer> w = table();
    int same = g_stat_pool_builds == builds + 1;
    for (int i = 0; i < IDS; i++) same &= (entry(t, i) == dummy_of(t)) == (entry(w, i) == dummy_of(w)) && (entry(w, i) == dummy_of(w) || entry(t, i) == entry(w, i));
    return same;
}
static int ghost_holds(uint64_t ser) { smu_lock(); int h = g_ghost.n && hm_get_id(&g_ghost, &ser) != nil; pthread_mutex_unlock(&g_smu); return h; }
static void to_window_start(void) { while (g_sub_serial % K != K - 1) { mtl_sub_begin(); mtl_wait(mtl_sub_commit(), 5000000000ull); } }   // the next submission is a window's first

int main(void) { @autoreleasepool {
    setenv("DM_NVN_RT_RECYCLE", "0", 1);
    mtl_init();
    g_retired_keep = K;
    // A pool the CPU cannot reach: each texture resolves to a shared texture, and a finalized one to its ghost table entry
    uint8_t *m = mmap(NULL, LEN, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0); if (m == MAP_FAILED) abort();
    pool_t pool = {0}; pool_builder_t pb = {.mem = m, .size = LEN, .flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&pool, (const NVNmemoryPoolBuilder *)&pb), "the pool initialized");
    NVNtextureBuilder tb = {0}; h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetWidth(&tb, 4); h_nvnTextureBuilderSetHeight(&tb, 4); h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    NVNtexture t[3] = {0};
    for (int i = 0; i < 3; i++) { h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, (ptrdiff_t)i * 65536); CHECK(h_nvnTextureInitialize(&t[i], &tb), "a texture initialized"); mtl_reg_tex(1 + i, (const tex_t *)&t[i], NULL); }
    id<MTLBuffer> b0 = table();
    CHECK(entry(b0, 1) != dummy_of(b0) && entry(b0, 2) != dummy_of(b0) && entry(b0, 3) != dummy_of(b0), "each ID holds its texture");

    // 1. Finalized and read again: the view lives to the window's end, the ghost table holding its texture
    for (int i = 0; i < 3; i++) h_nvnTextureFinalize(&t[i]);
    to_window_start();
    uint64_t s1 = ((const tex_t *)&t[0])->serial, s2 = ((const tex_t *)&t[1])->serial;
    mtl_sub_begin();   // the window's first submission
    uint64_t first = g_sub_serial, wend = (first / K + 1) * K - 1;
    id<MTLBuffer> b1 = table_current();
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "the submission completed");
    CHECK(g_treg[1].retired && ghost_holds(s1) && entry(b1, 1) != dummy_of(b1), "finalized, ID 1 resolves through the ghost table");
    CHECK(g_treg[1].view && g_treg[1].transient_sub == wend && wend > first, "its view outlives its submission, to the window's end");
    CHECK(snap()->sub == wend && lists(&snap()->trans, 1), "the table lists it, to be taken again after the window's end");
    void *v1 = g_treg[1].view; uint64_t rid1 = entry(b1, 1);
    uint64_t builds = g_stat_pool_builds, taken, patched = g_stat_pool_patched, schg = g_stat_pool_schg;
    id<MTLBuffer> b2 = table();
    CHECK(b2 == b1 && g_stat_pool_builds == builds && g_stat_pool_patched == patched && g_stat_pool_schg == schg, "the next submission keeps the table (its serial's note from the put patches nothing), no retired ID taken again");
    CHECK(g_treg[1].view == v1 && entry(b2, 1) == rid1, "ID 1 keeps its view and entry");
    CHECK(same_as_whole(b2), "the kept table holds what a table built whole does, resource IDs included");
    // 2. The window's end: the view goes, and the next submission takes the ID again
    while (g_sub_serial < wend - 1) { mtl_sub_begin(); mtl_wait(mtl_sub_commit(), 5000000000ull); }
    table();
    CHECK(g_sub_serial == wend && !g_treg[1].view, "the view went at the window's end");
    schg = g_stat_pool_schg; builds = g_stat_pool_builds;
    id<MTLBuffer> b3 = table();
    CHECK(g_stat_pool_schg == schg + 1 && g_stat_pool_builds == builds && entry(b3, 1) != dummy_of(b3) && g_treg[1].view, "the next submission takes ID 1 again without building the table");
    CHECK(same_as_whole(b3), "and holds what a table built whole does");

    // 3. An eviction from the ghost table: the note sends ID 2 down the slow path in the next table, whose entry names the texture made anew, never the evicted one
    to_window_start();
    id<MTLBuffer> b4 = table();
    void *v2 = g_treg[2].view;
    CHECK(v2 && g_treg[2].transient_sub > g_sub_serial && ghost_holds(s2) && entry(b4, 2) == g_treg[2].view_rid, "ID 2 holds a kept view");
    smu_lock(); ghost_evict(s2); pthread_mutex_unlock(&g_smu);
    CHECK(!ghost_holds(s2), "its ghost entry is evicted");
    taken = g_stat_pool_patched + g_stat_pool_kept;
    mtl_sub_begin();
    id<MTLBuffer> b5 = table_current();
    id<MTLTexture> root2 = (__bridge id<MTLTexture>)g_treg[2].view; while (root2.parentTexture) root2 = root2.parentTexture;
    smu_lock(); id now2 = hm_get_id(&g_ghost, &s2); pthread_mutex_unlock(&g_smu);
    id<MTLTexture> held2 = [now2 isKindOfClass:[NvPkg class]] ? ((NvPkg *)now2)->tex : now2; while (held2.parentTexture) held2 = held2.parentTexture;
    CHECK(g_stat_pool_patched + g_stat_pool_kept == taken + 1, "the next table takes the evicted serial's ID again");
    CHECK(entry(b5, 2) != dummy_of(b5) && entry(b5, 2) == g_treg[2].view_rid, "its entry is its current view");
    CHECK(now2 && held2 == root2, "a view of the texture the ghost table holds now (the shared texture, put again)");
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "the submission completed");
    CHECK(same_as_whole(b5), "and the table holds what a table built whole does");

    // 4. treg_keep_until keeps a view only of the texture the ghost entry holds, and not for a gone ID
    rmu_lock();
    treg_t *r3 = &g_treg[3]; id<MTLTexture> base3 = (__bridge id<MTLTexture>)r3->view; while (base3.parentTexture) base3 = base3.parentTexture;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO]; d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> other = [g_dev newTextureWithDescriptor:d];
    uint64_t wnow = (g_sub_serial / K + 1) * K - 1;
    int k_held = base3 && treg_keep_until(r3, base3) == wnow, k_other = treg_keep_until(r3, other) == g_sub_serial;
    r3->gone = 1; int k_gone = treg_keep_until(r3, base3) == g_sub_serial; r3->gone = 0;
    rmu_unlock();
    CHECK(k_held, "a view of the ghost entry's texture lives to the window's end");
    CHECK(k_other, "a view of another texture goes at its submission's end");
    CHECK(k_gone, "a gone ID's view goes at its submission's end");

    // 5. Negative control: DM_NVN_RETIRED_KEEP=1, as before
    g_retired_keep = 1;
    table(); table();   // the views kept so far go at the window's end; ID 1 is made again
    mtl_sub_begin(); id<MTLBuffer> b6 = table_current(); int listed = snap()->sub == g_sub_serial && lists(&snap()->trans, 1);
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "the submission completed");
    CHECK(entry(b6, 1) != dummy_of(b6) && listed && !g_treg[1].view, "as before: the view goes at its submission's end and the table lists it for that one");
    schg = g_stat_pool_schg; table();
    CHECK(g_stat_pool_schg == schg + 1, "as before: the next submission takes it again");
    unsetenv("DM_NVN_RETIRED_KEEP"); g_retired_keep = -1; CHECK(retired_keep() == RETIRED_KEEP, "unset: windows of 256 submissions");
    setenv("DM_NVN_RETIRED_KEEP", "0", 1); g_retired_keep = -1; CHECK(retired_keep() == 1, "DM_NVN_RETIRED_KEEP=0: as before");
    unsetenv("DM_NVN_RETIRED_KEEP");

    for (int i = 0; i < 3; i++) mtl_reg_tex(1 + i, NULL, NULL);
    table(); table();
    h_nvnMemoryPoolFinalize((NVNmemoryPool *)&pool); defer_drain(); munmap(m, LEN);
    CHECK(!mtl_last_commit_error(), "no GPU error");
    printf("t_retired_keep: %d checks, %d failed\n", checks, failed); return failed != 0;
} }
