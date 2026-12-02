// The texture view cache's ways (nvn_mtl.m vc_put / vc_get, DM_NVN_VC_WAYS; adapted from upstream NXNative 7ba14f791's growing sets and S2Arm 1c61e3e2e's empty way first).
// A texture's set grows from 8 ways to 64 as it takes more distinct views, all of them found again; only a full set of 64 evicts, in turn. A way emptied for a replaced base
// texture is filled first: a full 8-way set keeps its 7 live views. Negative control: DM_NVN_VC_WAYS=0 (8 ways in turn, as before) evicts a live view in the same sequence,
// and a 9th view evicts the first. The set's grown arrays go with it (mtl_vc_drop). A finalized texture the ghost table holds keeps its views too (DM_NVN_VC_GHOST): found again
// with the same base texture, not with another, and gone at the submission's end after the ghost entry's eviction; one the table does not hold, or with DM_NVN_VC_GHOST=0, keeps none
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(label, c) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } else printf("ok    %s\n", label); } while (0)
enum { SLICES = 72 };
static id<MTLTexture> g_base, g_base2;
static id<MTLTexture> view_of(id<MTLTexture> base, int slice) { return [base newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2DArray levels:NSMakeRange(0, 1) slices:NSMakeRange((NSUInteger)slice, 1)]; }
static vc_key key_of(int slice) { vc_key k = {0}; k.pf = (uint32_t)MTLPixelFormatRGBA8Unorm; k.nl = 1; k.s0 = (uint32_t)slice; k.ns = 1; k.tt = (uint8_t)MTLTextureType2DArray; return k; }
static void put(uint64_t ser, int slice, id<MTLTexture> base) { vc_key k = key_of(slice); rmu_lock(); vc_put(ser, NULL, &k, view_of(base, slice)); os_unfair_lock_unlock(&g_rmu); }
static int has(uint64_t ser, int slice, id<MTLTexture> base) { vc_key k = key_of(slice); rmu_lock(); id<MTLTexture> v = vc_get(ser, &k, base); os_unfair_lock_unlock(&g_rmu); return v != nil; }
static int count(uint64_t ser, int n) { int c = 0; for (int i = 0; i < n; i++) c += has(ser, i, g_base); return c; }
static vc_set *set_of(uint64_t ser) { return nvn_hm_get(&g_vc, &ser); }
static tex_t live(uint64_t ser) { tex_t t = {.magic = MAGIC('T', 'E', 'X', 0), .serial = ser}; return t; }
int main(void) { @autoreleasepool {
    unsetenv("DM_NVN_VC_WAYS");
    mtl_init();
    MTLTextureDescriptor *d = [MTLTextureDescriptor new]; d.textureType = MTLTextureType2DArray; d.pixelFormat = MTLPixelFormatRGBA8Unorm; d.width = d.height = 4; d.arrayLength = SLICES; d.storageMode = MTLStorageModePrivate;
    g_base = [g_dev newTextureWithDescriptor:d]; g_base2 = [g_dev newTextureWithDescriptor:d];
    static tex_t t[4]; for (int i = 0; i < 4; i++) { t[i] = live(98001 + (uint64_t)i); mtl_tex_init(&t[i]); }
    CHECK("default: up to 64 ways", vc_ways() == 64);
    // 1. one texture, 64 distinct views: every one found again; the set grew 8 -> 16 -> 32 -> 64, nothing evicted
    uint64_t s1 = t[0].serial, g0 = g_vc_grown, e0 = g_vc_evicted;
    for (int i = 0; i < 64; i++) put(s1, i, g_base);
    CHECK("64 views of one texture all found again", count(s1, 64) == 64);
    CHECK("the set grew three times, to 64 ways, and evicted none", g_vc_grown == g0 + 3 && set_of(s1)->cap == 64 && g_vc_evicted == e0);
    put(s1, 64, g_base);
    CHECK("a 65th view evicts the first, in turn", !has(s1, 0, g_base) && has(s1, 64, g_base) && has(s1, 1, g_base) && g_vc_evicted == e0 + 1);
    // 2. a full 8-way set (DM_NVN_VC_WAYS=8) with a way emptied for a replaced base: the next view fills it, the 7 live ones stay
    g_vc_ways = 8;
    uint64_t s2 = t[1].serial; e0 = g_vc_evicted;
    for (int i = 0; i < 8; i++) put(s2, i, g_base);
    CHECK("8 ways: 8 views found", count(s2, 8) == 8 && set_of(s2)->cap == 8);
    CHECK("a lookup against a replaced base texture empties its way", !has(s2, 3, g_base2));
    put(s2, 20, g_base);
    int live7 = 0; for (int i = 0; i < 8; i++) if (i != 3) live7 += has(s2, i, g_base);
    CHECK("the next view fills the emptied way: the 7 live views stay, nothing evicted", live7 == 7 && has(s2, 20, g_base) && g_vc_evicted == e0 && set_of(s2)->n == 8);
    // 3. negative control: as before (DM_NVN_VC_WAYS=0), the same sequence evicts a live view, and a 9th view the first
    g_vc_ways = 0;
    uint64_t s3 = t[2].serial; e0 = g_vc_evicted;
    for (int i = 0; i < 8; i++) put(s3, i, g_base);
    CHECK("as before: 8 views found", count(s3, 8) == 8);
    (void)has(s3, 3, g_base2);
    put(s3, 20, g_base);
    live7 = 0; for (int i = 0; i < 8; i++) if (i != 3) live7 += has(s3, i, g_base);
    CHECK("as before: the next view takes its turn's way and a live view goes", live7 == 6 && has(s3, 20, g_base) && g_vc_evicted == e0 + 1);
    uint64_t s4 = t[3].serial;
    for (int i = 0; i < 9; i++) put(s4, i, g_base);
    CHECK("as before: a 9th view evicts the first", !has(s4, 0, g_base) && has(s4, 8, g_base) && set_of(s4)->cap == 8);
    // 4. the sets go with their arrays
    g_vc_ways = 64;
    for (int i = 0; i < 4; i++) mtl_vc_drop(t[i].serial);
    CHECK("dropped sets are gone", !set_of(s1) && !set_of(s2) && !set_of(s3) && !set_of(s4));
    for (int i = 0; i < 4; i++) mtl_tex_release(&t[i]);
    // 5. finalized textures (DM_NVN_VC_GHOST): serials from 2^61, which no texture object owns, go to the ghost table
    g_vc_ghost = 1;
    uint64_t kg = (1ull << 61) + 1, kn = (1ull << 61) + 2, gs0 = g_vc_ghost_sets;
    tex_put(kg, g_base);
    put(kg, 0, g_base); put(kg, 1, g_base);
    CHECK("a ghost texture's views are found again", has(kg, 0, g_base) && has(kg, 1, g_base) && g_vc_ghost_sets == gs0 + 1);
    CHECK("not against another base texture", !has(kg, 1, g_base2) && has(kg, 0, g_base));
    put(kn, 0, g_base);
    CHECK("a finalized texture the ghost table does not hold keeps no view", !set_of(kn) && !has(kn, 0, g_base));
    pthread_mutex_lock(&g_smu); ghost_evict(kg); pthread_mutex_unlock(&g_smu);
    CHECK("the eviction leaves the set until the submission's end", set_of(kg) != NULL);
    treg_finish_submission();
    CHECK("then the set is gone", !set_of(kg) && !has(kg, 0, g_base) && !g_vc_ghost_pending);
    // negative control: DM_NVN_VC_GHOST=0 keeps live textures' views only, as before
    g_vc_ghost = 0;
    uint64_t k0 = (1ull << 61) + 3;
    tex_put(k0, g_base); put(k0, 0, g_base);
    CHECK("as before: a ghost texture keeps no view", !set_of(k0) && !has(k0, 0, g_base));
    pthread_mutex_lock(&g_smu); ghost_evict(k0); pthread_mutex_unlock(&g_smu);
    CHECK("as before: its eviction lists nothing", !g_vc_ghost_pending);
    mtl_drain();
    printf("t_vc_ways: %d checks, %d failed\n", checks, failed); return failed != 0;
} }
