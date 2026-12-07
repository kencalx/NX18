// The set of CPU-written textures (mtl_tex_cpu_written, tex_cpu_written, mtl_tex_release): membership, no duplicates, a released texture leaving it, and lookups of textures
// not in it staying cheap with thousands of consecutive serials in it (a CFSet that hashed serials as numbers probed a whole bucket run per miss: half of Batman: Arkham Knight's
// rendering thread with 6,442 CPU-written textures)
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
void crash_install(void);
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)

static void retired_classification(void) {
    uint8_t mem[2]; pool_t pools[2] = {{.mem=&mem[0]}, {.mem=&mem[1]}};
    tex_t a = {.serial=nvn_new_serial(), .pool=&pools[0], .mem=&mem[0]};
    tex_t b = {.serial=nvn_new_serial(), .pool=&pools[1], .mem=&mem[1]};
    mtl_tex_init(&a); mtl_tex_init(&b);
    mtl_tex_cpu_written(&a); mtl_tex_cpu_written(&b);
    mtl_tex_release(&a);
    CHECK(mtl_cpu_tex_count() == 1 && !nvn_hm_get(&g_cpu_tex,&a.serial), "release removes live membership");
    CHECK(tex_cpu_written(a.serial), "recorded snapshots retain CPU classification");
    uint64_t gen = g_ser_gen; mtl_tex_cpu_written(&a);
    CHECK(mtl_cpu_tex_count() == 1 && g_ser_gen == gen, "late repeated marking cannot resurrect a released texture");
    mtl_alias_drop_pool(&pools[0]);
    CHECK(!tex_cpu_written(a.serial) && tex_cpu_written(b.serial), "pool cleanup preserves the other pool's live membership");
    // A poll may first discover CPU writes after another thread finalized the texture.
    tex_t late = {.serial=nvn_new_serial(), .pool=&pools[1], .mem=&mem[1]};
    mtl_tex_init(&late); mtl_tex_release(&late); gen = g_ser_gen; mtl_tex_cpu_written(&late);
    CHECK(tex_cpu_written(late.serial) && mtl_cpu_tex_count() == 1 && g_ser_gen == gen+1, "first marking after release records only retired classification");
    mtl_tex_release(&b); mtl_tex_release(&b);
    CHECK(mtl_cpu_tex_count() == 0 && tex_cpu_written(b.serial), "repeated release keeps retired snapshots classified");
    mtl_alias_drop_pool(&pools[1]);
    CHECK(!tex_cpu_written(b.serial) && !tex_cpu_written(late.serial) && !g_cpu_tex_retired.n, "pool cleanup removes all retired classifications");
}
static void descriptor_replacement(void) {
    tex_t a = {.serial=nvn_new_serial()}, b = {.serial=nvn_new_serial()};
    mtl_tex_init(&a); mtl_tex_init(&b);
    mtl_reg_tex(1,&a,NULL); mtl_reg_tex(2,&a,NULL); mtl_reg_tex(3,&a,NULL);
    mtl_reg_tex(2,&b,NULL); mtl_reg_tex(3,NULL,NULL);
    mtl_tex_release(&a);
    CHECK(g_treg[1].retired && !g_treg[2].retired && !g_treg[3].ok, "replacing middle and head descriptors preserves serial ownership");
    mtl_reg_tex(1,&b,NULL); mtl_reg_tex(2,NULL,NULL);
    CHECK(!nvn_hm_get(&g_treg_serial,&a.serial), "replacing the last descriptor removes the old serial");
    mtl_tex_release(&b);
    CHECK(g_treg[1].retired, "the replacement texture retires its current descriptors");
    mtl_reg_tex(1,NULL,NULL);
    CHECK(!g_treg_serial.n, "clearing descriptors removes serial links");
}
static void finalized_upload(int write_after_record) {
    // DM_NVN_RETIRED_KEEP=0 for this case: it follows each retired registration's view to its own submission's end ("late descriptor views retire at submission end"). By default a
    // view the ghost table holds lives to the end of a window of 256 submissions (ba1a126b1); t_retired_keep takes the windows. The cases after this one run at the default again
    int keep_was = g_retired_keep; g_retired_keep = 1;
    const size_t len = 262144;
    uint8_t *mem = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (mem == MAP_FAILED) abort();
    pool_t pool = {0}; pool_builder_t pb = {.mem=mem, .size=len, .flags=NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&pool, (const NVNmemoryPoolBuilder *)&pb), "CPU-cached pool initialized");
    NVNtextureBuilder tb; NVNtexture tex = {0}; h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetWidth(&tb, 4); h_nvnTextureBuilderSetHeight(&tb, 4); h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, 65536);
    CHECK(h_nvnTextureInitialize(&tex, &tb), "texture without packaged layout initialized");
    uint64_t serial = ((tex_t *)&tex)->serial;
    uint8_t pixels[64]; for (int i=0;i<64;i++) pixels[i]=(uint8_t)(i+32);
    NVNcopyRegion region = {0,0,0,4,4,1};
    if (!write_after_record) h_nvnTextureWriteTexels(&tex, NULL, &region, pixels);
    mtl_reg_tex(1, (const tex_t *)&tex, NULL);
    NVNcommandBuffer cmd; CHECK(h_nvnCommandBufferInitialize(&cmd, NULL), "command buffer initialized");
    h_nvnCommandBufferAddCommandMemory(&cmd, (const NVNmemoryPool *)&pool, 0, 65536); h_nvnCommandBufferBeginRecording(&cmd);
    h_nvnCommandBufferCopyTextureToBuffer(&cmd, &tex, NULL, &region, (uint64_t)mem+131072, 0);
    NVNcommandHandle handle = h_nvnCommandBufferEndRecording(&cmd);
    if (write_after_record) h_nvnTextureWriteTexels(&tex, NULL, &region, pixels);
    // Cached descriptor views must not own every upload after its API object
    // is finalized. Two IDs and a compatible view exercise all lookup caches.
    mtl_reg_tex(2, (const tex_t *)&tex, NULL);
    mtl_sub_begin();
    id<MTLTexture> before = tex_by_id(1), second = tex_by_id(2); uint64_t compatible_id = 0;
    CHECK(before && second && g_treg[1].view && g_treg[2].view, "live descriptors cache their texture");
    CHECK(tex_fit(2, second, MTLTextureType2DArray, NVN_DPF_FLOAT, &compatible_id) && g_treg[2].alt, "live descriptor caches a compatible view");
    CHECK(mtl_wait(mtl_sub_commit(),5000000000ull), "initial descriptor uploads completed");
    h_nvnTextureFinalize(&tex);
    CHECK(mtl_cpu_tex_count() == 0, "finalized texture leaves the live CPU set");
    CHECK(!g_treg[1].view && !g_treg[2].view && !g_treg[2].alt, "finalization retires every descriptor's cached views");
    // Reuse the API object: commands and registered descriptors must use their snapshots.
    memset(&tex, 0xa5, sizeof tex);
    state_reset(); memset(&R,0,sizeof R); mtl_sub_begin(); mtl_exec(nvn_rec_linear(handle, NULL));
    CHECK(mtl_wait(mtl_sub_commit(),5000000000ull), "recorded texture readback completed");
    CHECK(!mtl_last_commit_error(), "recorded texture readback has no GPU error");
    CHECK(!memcmp(mem+131072, pixels, sizeof pixels), "finalized command snapshot uploads CPU-written pixels");
    mtl_sub_begin(); id<MTLTexture> registered = tex_by_id(1);
    CHECK(registered && registered.width == 4, "finalized registered descriptor resolves a Metal texture");
    CHECK(tex_fit(2, tex_by_id(2), MTLTextureType2DArray, NVN_DPF_FLOAT, &compatible_id), "late compatible view resolves");
    CHECK(mtl_wait(mtl_sub_commit(),5000000000ull), "registered descriptor upload completed");
    CHECK(!g_treg[1].view && !g_treg[2].view && !g_treg[2].alt, "late descriptor views retire at submission end");
    // Resolve again: a retired serial may already hold an NvPkg in the ghost cache.
    mtl_sub_begin(); mtl_exec(nvn_rec_linear(handle, NULL));
    CHECK(mtl_wait(mtl_sub_commit(),5000000000ull), "recorded snapshot can be replayed again");
    CHECK(!memcmp(mem+131072, pixels, sizeof pixels), "replayed retired snapshot keeps its CPU content");
    mtl_reg_tex(1,NULL,NULL); mtl_reg_tex(2,NULL,NULL); h_nvnCommandBufferFinalize(&cmd);
    h_nvnMemoryPoolFinalize((NVNmemoryPool *)&pool);
    CHECK(!tex_cpu_written(serial), "pool finalization drops retired CPU classification");
    defer_drain(); munmap(mem,len);
    g_retired_keep = keep_was;
}
// nvnMemoryPoolFinalize on a game thread while the submit thread walks the texture IDs (pool_gpu, holding g_rmu): the finalize dropped the pool's CPU-written classification before it
// marked the pool's IDs gone, so a walk in between found a live ID, a pool still set and a texture no longer CPU-written, and tex_mtl_ handed out its packaged entry (an NvPkg) as the
// texture: "-[NvPkg buffer]: unrecognized selector" in tex_by_id (Ocarina of Time, reference/nvn-objects.md). Here the test holds g_rmu as the walk does while another thread finalizes.
// The finalize also clears the pool's magic before anything else, and marks the IDs gone and ends the textures' entries in one hold of g_rmu: with the entries ended first, in a hold
// of g_smu alone, a resolution in between made the texture again and kept it under its serial until the object's own Finalize (mtl_alias_drop_pool)
static void *finalize_pool(void *pool) { h_nvnMemoryPoolFinalize((NVNmemoryPool *)pool); return NULL; }
static void finalize_during_walk(void) {
    const size_t len = 262144;
    uint8_t *mem = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (mem == MAP_FAILED) abort();
    pool_t pool = {0}; pool_builder_t pb = {.mem=mem, .size=len, .flags=NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&pool, (const NVNmemoryPoolBuilder *)&pb), "CPU-cached pool initialized");
    NVNtextureBuilder tb; NVNtexture tex = {0}; h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetWidth(&tb, 4); h_nvnTextureBuilderSetHeight(&tb, 4); h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, 65536);
    CHECK(h_nvnTextureInitialize(&tex, &tb), "texture initialized");
    uint64_t serial = ((tex_t *)&tex)->serial;
    uint8_t pixels[64]; for (int i=0;i<64;i++) pixels[i]=(uint8_t)(i+32);
    NVNcopyRegion region = {0,0,0,4,4,1};
    h_nvnTextureWriteTexels(&tex, NULL, &region, pixels);
    mtl_reg_tex(1, (const tex_t *)&tex, NULL);
    mtl_sub_begin();
    os_unfair_lock_lock(&g_rmu);
    id<MTLTexture> first = tex_by_id(1);
    CHECK(first && first.width == 4, "the packaged texture resolves");
    id entry = tex_get(serial);
    CHECK([entry isKindOfClass:[NvPkg class]], "its table entry is an NvPkg");
    pthread_t th; pthread_create(&th, NULL, finalize_pool, &pool);
    for (int i = 0; i < 5000 && pool.magic; i++) usleep(1000);   // started: the magic goes first
    usleep(100000);   // the finalize runs as far as it can while the walk holds g_rmu
    CHECK(tex_cpu_written(serial), "the pool's classification stays while a walk can still find its IDs live");
    CHECK(pool.magic == 0 && serial_get(serial) == entry && !g_treg[1].gone, "the finalize has cleared the pool's magic, but marked no ID and ended no entry while the walk holds g_rmu");
    id again = tex_mtl((const tex_t *)&tex);
    CHECK(again && ![again isKindOfClass:[NvPkg class]], "tex_mtl does not hand out the NvPkg during the finalize");
    CHECK(again == first, "it takes the texture the entry has, and makes none");
    os_unfair_lock_unlock(&g_rmu);
    pthread_join(th, NULL);
    CHECK(!tex_cpu_written(serial) && g_treg[1].gone, "after the finalize the ID is gone and the classification dropped");
    CHECK(!serial_get(serial), "and no entry is left under the serial");
    os_unfair_lock_lock(&g_rmu); id after = tex_by_id(1); os_unfair_lock_unlock(&g_rmu);
    CHECK(![after isKindOfClass:[NvPkg class]], "the gone ID does not hand out the NvPkg either");
    CHECK(mtl_wait(mtl_sub_commit(),5000000000ull), "submission completed");
    mtl_reg_tex(1,NULL,NULL); h_nvnTextureFinalize(&tex);
    defer_drain(); munmap(mem,len);
}
#if DM_GAME_TEX_DIRTY_UPLOAD
// nvn_ft_poll: a registered texture whose storage the GPU wrote after the CPU's rewrite is left to the GPU and stays registered, so the CPU's next rewrite is still uploaded
static void poll_asks_again(void) {
    const size_t len = 1 << 20;
    uint8_t *mem = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (mem == MAP_FAILED) abort();
    pool_t pool = {0}; pool_builder_t pb = {.mem=mem, .size=len, .flags=NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&pool, (const NVNmemoryPoolBuilder *)&pb), "CPU-cached pool initialized");
    NVNtextureBuilder tb; NVNtexture tex = {0}; h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetWidth(&tb, 256); h_nvnTextureBuilderSetHeight(&tb, 256); h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, 65536);
    CHECK(h_nvnTextureInitialize(&tex, &tb), "texture initialized");
    tex_t *t = (tex_t *)&tex;
    CHECK(nvn_ft_tracked(t->serial), "the texture is registered");
    dm_guest_write_prepare(t->mem, t->L.size); memset(t->mem, 0x40, t->L.size);
    mtl_tex_gpu_written(t);
    nvn_ft_poll();
    CHECK(!tex_cpu_written(t->serial) && nvn_ft_tracked(t->serial), "a rewrite the GPU wrote over afterwards is left to the GPU, and the texture stays registered");
    dm_guest_write_prepare(t->mem, t->L.size); memset(t->mem, 0x80, t->L.size);
    nvn_ft_poll();
    CHECK(tex_cpu_written(t->serial) && !nvn_ft_tracked(t->serial), "the CPU's next rewrite is uploaded");
    h_nvnTextureFinalize(&tex); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&pool);
    defer_drain(); munmap(mem, len);
}
// Writes beside a registered texture (ft_written): storage 0x200 past a host page shares its first and last pages with other data. A write there leaves the texture registered and
// not CPU-written, at the poll and at first use (nvn_ft_written); a write of the texture's own bytes in those pages, or of a page wholly inside it, is still taken as written.
// The Great Ace Attorney Chronicles' window textures and render targets lie so beside textures it fills from the CPU, and were all made CPU-written
static void poll_beside(void) {
    const size_t len = 4 << 20, pg = (size_t)getpagesize(), off = 4 * pg + 0x200;
    uint8_t *mem = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (mem == MAP_FAILED) abort();
    pool_t pool = {0}; pool_builder_t pb = {.mem=mem, .size=len, .flags=NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&pool, (const NVNmemoryPoolBuilder *)&pb), "CPU-cached pool initialized");
    NVNtextureBuilder tb; NVNtexture a = {0}, b = {0}; h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetWidth(&tb, 256); h_nvnTextureBuilderSetHeight(&tb, 256); h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, (ptrdiff_t)off);
    CHECK(h_nvnTextureInitialize(&a, &tb), "texture a initialized");
    tex_t *ta = (tex_t *)&a;
    size_t boff = (off + ta->L.size + 2 * pg) & ~(pg - 1); boff += 0x200;   // b: two pages on, 0x200 past a page too
    h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, (ptrdiff_t)boff);
    CHECK(h_nvnTextureInitialize(&b, &tb), "texture b initialized");
    tex_t *tb_ = (tex_t *)&b;
    CHECK(ta->L.size > 2 * pg && nvn_ft_tracked(ta->serial) && nvn_ft_tracked(tb_->serial), "both registered, each with pages wholly inside");
    // beside a: the bytes before it in its first page, and after it in its last
    uint8_t *before = ta->mem - 0x100, *after = ta->mem + ta->L.size + 0x40;
    dm_guest_write_prepare(before, 0x100); memset(before, 0x5a, 0x100);
    dm_guest_write_prepare(after, 0x40); memset(after, 0x5a, 0x40);
    nvn_ft_poll();
    CHECK(!tex_cpu_written(ta->serial) && nvn_ft_tracked(ta->serial), "a write beside it, in the pages it shares, does not make it CPU-written (poll)");
    dm_guest_write_prepare(after, 0x40); memset(after, 0x33, 0x40);   // again, after the restamp
    nvn_ft_poll();
    CHECK(!tex_cpu_written(ta->serial) && nvn_ft_tracked(ta->serial), "nor a second write beside it");
    dm_guest_write_prepare(ta->mem + ta->L.size - 4, 4); ta->mem[ta->L.size - 1] ^= 0xff;
    nvn_ft_poll();
    CHECK(tex_cpu_written(ta->serial) && !nvn_ft_tracked(ta->serial), "a write of its own bytes in its last page is uploaded");
    // b at first use: a write beside it, then one into a page wholly inside it
    uint8_t *bb = tb_->mem - 0x80;
    dm_guest_write_prepare(bb, 0x80); memset(bb, 0x11, 0x80);
    CHECK(!nvn_ft_written(tb_) && nvn_ft_tracked(tb_->serial) && !tex_cpu_written(tb_->serial), "a write beside it does not make it CPU-written at first use");
    uint8_t *mid = (uint8_t *)(((uintptr_t)tb_->mem + 2 * pg) & ~(uintptr_t)(pg - 1));
    dm_guest_write_prepare(mid, 1); mid[0] = 1;
    CHECK(nvn_ft_written(tb_) && tex_cpu_written(tb_->serial), "a write of a page wholly inside it does");
    // c: COMPRESSIBLE (out of the first-use rule, as GAAC's targets), resolved as a GPU texture that can be rendered into: a write beside it does not make it CPU-written
    size_t coff = (boff + tb_->L.size + 2 * pg) & ~(pg - 1); coff += 0x200;
    NVNtexture c = {0};
    h_nvnTextureBuilderSetFlags(&tb, NVN_TEXTURE_FLAGS_COMPRESSIBLE); h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, (ptrdiff_t)coff);
    CHECK(h_nvnTextureInitialize(&c, &tb), "texture c initialized");
    tex_t *tc = (tex_t *)&c;
    mtl_sub_begin(); id<MTLTexture> hc = tex_mtl(tc); CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "c resolved");
    CHECK(hc && mtl_tex_gpu_owned(tc->serial) && nvn_ft_tracked(tc->serial), "c is a GPU texture that can be rendered into, still registered");
    uint8_t *cb = tc->mem - 0x80;
    dm_guest_write_prepare(cb, 0x80); memset(cb, 0x22, 0x80);
    nvn_ft_poll();
    CHECK(!tex_cpu_written(tc->serial) && mtl_tex_gpu_owned(tc->serial), "a write beside a GPU texture leaves it the GPU's, not CPU-written");
    h_nvnTextureFinalize(&a); h_nvnTextureFinalize(&b); h_nvnTextureFinalize(&c); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&pool);
    defer_drain(); munmap(mem, len);
}
// No g_ft double-tracking: textures promoted via tex_cpu_content, SetPackagedTextureData, or WriteTexels leave g_ft
static void ft_no_double_track(void) {
    const size_t len = 1 << 20;
    uint8_t *mem = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (mem == MAP_FAILED) abort();
    memset(mem + 65536, 0x77, 4096);
    pool_t pool = {0}; pool_builder_t pb = {.mem = mem, .size = len, .flags = NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&pool, (const NVNmemoryPoolBuilder *)&pb), "no-dup: pool initialized");
    NVNtextureBuilder tb; h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetWidth(&tb, 4); h_nvnTextureBuilderSetHeight(&tb, 4); h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    // 1. Pre-filled texture taken by tex_cpu_content at first use
    NVNtexture t1 = {0}; h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, 65536);
    CHECK(h_nvnTextureInitialize(&t1, &tb), "no-dup: t1 initialized");
    uint64_t s1 = ((const tex_t *)&t1)->serial;
    CHECK(nvn_ft_tracked(s1), "no-dup: t1 starts in g_ft");
    mtl_sub_begin(); id<MTLTexture> mt1 = tex_mtl((const tex_t *)&t1); CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "no-dup: t1 resolved");
    CHECK(mt1 && tex_cpu_written(s1) && !nvn_ft_tracked(s1), "no-dup: tex_cpu_content removes t1 from g_ft");
    // 2. WriteTexels removes from g_ft
    NVNtexture t2 = {0}; h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, 131072);
    CHECK(h_nvnTextureInitialize(&t2, &tb), "no-dup: t2 initialized");
    uint64_t s2 = ((const tex_t *)&t2)->serial;
    uint8_t px[64]; memset(px, 0x33, sizeof px); NVNcopyRegion reg = {0, 0, 0, 4, 4, 1};
    h_nvnTextureWriteTexels(&t2, NULL, &reg, px);
    CHECK(tex_cpu_written(s2) && !nvn_ft_tracked(s2), "no-dup: WriteTexels removes t2 from g_ft");
    // 3. SetPackagedTextureData never enters g_ft
    NVNtexture t3 = {0}; h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, 196608);
    uint8_t pkg_bytes[4096]; memset(pkg_bytes, 0x55, sizeof pkg_bytes);
    h_nvnTextureBuilderSetPackagedTextureData(&tb, pkg_bytes);
    CHECK(h_nvnTextureInitialize(&t3, &tb), "no-dup: t3 initialized with packaged data");
    uint64_t s3 = ((const tex_t *)&t3)->serial;
    CHECK(tex_cpu_written(s3) && !nvn_ft_tracked(s3), "no-dup: SetPackagedTextureData skips g_ft");
    h_nvnTextureFinalize(&t1); h_nvnTextureFinalize(&t2); h_nvnTextureFinalize(&t3);
    h_nvnMemoryPoolFinalize((NVNmemoryPool *)&pool);
    defer_drain(); munmap(mem, len);
}
#else
static void poll_asks_again(void) { printf("poll_asks_again: skipped, the profile has no tex_dirty_upload\n"); }
static void poll_beside(void) { printf("poll_beside: skipped, the profile has no tex_dirty_upload\n"); }
static void ft_no_double_track(void) { printf("ft_no_double_track: skipped, the profile has no tex_dirty_upload\n"); }
#endif
// Adaptive edge-poll promotion (DM_NVN_EDGE_POLL): after PKG_EDGE_POLL_K writes beside an NvPkg in a shared 16 KB host page, the texture promotes to interior-only WP + per-submission edge memcmp:
// subsequent neighbor writes cause 0 WP faults and 0 false bindless ser_notes, while a real CPU write to the texture's own edge bytes (no fault!) or interior page is still detected and re-uploaded
static void edge_poll_stops_fault_storm(void) {
    crash_install();
    int was_ep = g_edge_poll; g_edge_poll = 1;
    const size_t len = 4 << 20, pg = (size_t)getpagesize(), off = 4 * pg + 0x200;
    uint8_t *mem = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (mem == MAP_FAILED) abort();
    pool_t pool = {0}; pool_builder_t pb = {.mem = mem, .size = len, .flags = NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&pool, (const NVNmemoryPoolBuilder *)&pb), "edge-poll: pool initialized");
    NVNtextureBuilder tb; NVNtexture tex = {0}; h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetWidth(&tb, 256); h_nvnTextureBuilderSetHeight(&tb, 256); h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, (ptrdiff_t)off);
    memset(mem + off, 0x22, 256 * 256 * 4);
    CHECK(h_nvnTextureInitialize(&tex, &tb), "edge-poll: texture initialized");
    tex_t *t = (tex_t *)&tex;
    mtl_tex_cpu_written(t); nvn_ft_del(t->serial);
    mtl_reg_tex(5, t, NULL);
    mtl_sub_begin();
    os_unfair_lock_lock(&g_rmu);
    void *v0 = NULL; uint64_t r0 = tex_fast_rid(5, &v0);
    treg_sampled_pkg_add(5);
    os_unfair_lock_unlock(&g_rmu);
    CHECK(v0 && r0, "edge-poll: initial upload + bindless registration");
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "edge-poll: initial submission committed");
    NvPkg *pk = tex_get(t->serial);
    CHECK(pk && [pk isKindOfClass:[NvPkg class]] && !pk->edge_poll && pk->edge_n[0] && pk->edge_n[1], "edge-poll: starts with full WP and both edges captured");
    uint8_t *before = t->mem - 0x100, *after = t->mem + t->L.size + 0x40;
    uint64_t up0, re0; mtl_pkg_stats(&up0, &re0);
    // First PKG_EDGE_POLL_K neighbor writes trigger promotion
    for (int k = 0; k < PKG_EDGE_POLL_K; k++) {
        *before = (uint8_t)(0x10 + k); *after = (uint8_t)(0x20 + k);   // real hardware write faults
        mtl_sub_begin();
        os_unfair_lock_lock(&g_rmu); void *vk = NULL; tex_fast_rid(5, &vk); os_unfair_lock_unlock(&g_rmu);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "edge-poll: promotion submission committed");
    }
    CHECK(pk->edge_poll == 1 && g_treg[5].view_pkg == 2 && g_treg[5].sampled_edge == 1, "edge-poll: promoted to interior-only WP + sampled_edge");
    uint64_t fa_prom, pr_prom; nvn_dirty_stats(&fa_prom, &pr_prom);
    uint64_t notes_prom = g_stat_pkg_note_noted;
    // Next 8 neighbor writes across 8 submissions must cause ZERO WP faults, ZERO false ser_notes, ZERO re-uploads
    for (int k = 0; k < 8; k++) {
        *before = (uint8_t)(0x50 + k); *after = (uint8_t)(0x60 + k);
        mtl_sub_begin();
        os_unfair_lock_lock(&g_rmu); void *vk = NULL; tex_fast_rid(5, &vk); os_unfair_lock_unlock(&g_rmu);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "edge-poll: quiet neighbor submission committed");
    }
    uint64_t fa_after, pr_after, up1, re1; nvn_dirty_stats(&fa_after, &pr_after); mtl_pkg_stats(&up1, &re1);
    CHECK(fa_after == fa_prom, "edge-poll: 8 consecutive neighbor writes caused 0 WP faults");
    CHECK(g_stat_pkg_note_noted == notes_prom, "edge-poll: 0 false bindless ser_notes on neighbor writes");
    CHECK(re1 == re0, "edge-poll: 0 spurious re-uploads on neighbor writes");
    // Now modify the texture's OWN edge byte (without faulting — edge page is writable!)
    t->mem[0] ^= 0xff;
    mtl_sub_begin();   // treg_sampled_pkg_notes MUST detect it and call ser_note!
    CHECK(g_stat_pkg_note_noted > notes_prom, "edge-poll: bindless treg_sampled_pkg_notes catches real edge write without a fault");
    os_unfair_lock_lock(&g_rmu); void *v1 = NULL; tex_fast_rid(5, &v1); os_unfair_lock_unlock(&g_rmu);
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "edge-poll: edge-rewrite submission committed");
    uint64_t up2, re2; mtl_pkg_stats(&up2, &re2);
    CHECK(v1 && v1 != v0 && re2 == re1 + 1, "edge-poll: real edge write re-uploads texture and replaces view");
    // Write to an interior whole page: must STILL fault and re-upload
    uint64_t fa_pre_int, pr_pre_int; nvn_dirty_stats(&fa_pre_int, &pr_pre_int);
    uint8_t *mid = (uint8_t *)(((uintptr_t)t->mem + 2 * pg) & ~(uintptr_t)(pg - 1));
    mid[0] ^= 0xff;
    uint64_t fa_post_int, pr_post_int; nvn_dirty_stats(&fa_post_int, &pr_post_int);
    CHECK(fa_post_int > fa_pre_int, "edge-poll: interior whole page remains write-protected and faults on write");
    mtl_sub_begin();
    os_unfair_lock_lock(&g_rmu); void *v2 = NULL; tex_fast_rid(5, &v2); os_unfair_lock_unlock(&g_rmu);
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "edge-poll: interior-rewrite submission committed");
    uint64_t up3, re3; mtl_pkg_stats(&up3, &re3);
    CHECK(v2 && re3 == re2 + 1, "edge-poll: interior page write triggers re-upload");
    mtl_reg_tex(5, NULL, NULL); h_nvnTextureFinalize(&tex); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&pool);
    defer_drain(); munmap(mem, len);
    g_edge_poll = was_ep;
}
// Shared-page fault dedup: 3 adjacent 4 KB pools inside one 16 KB host page issue only 1 mprotect(RW) on a write fault
static void fault_dedup_shared_page(void) {
    crash_install();
    size_t pg = (size_t)getpagesize();
    if (pg < 16384) return;
    uint8_t *mem = mmap(NULL, pg, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (mem == MAP_FAILED) abort();
    nvn_dirty_add_range(mem, 4096);
    nvn_dirty_add_range(mem + 4096, 4096);
    nvn_dirty_add_range(mem + 8192, 4096);
    uint64_t st = nvn_dirty_now();
    nvn_dirty_protect(mem, 4096);
    nvn_dirty_protect(mem + 4096, 4096);
    nvn_dirty_protect(mem + 8192, 4096);
    uint64_t mp0, pg0, ns0; nvn_dirty_mp_stats(&mp0, &pg0, &ns0);
    mem[0] = 0xab;   // 1 hardware write fault releasing all 3 ranges
    uint64_t mp1, pg1, ns1; nvn_dirty_mp_stats(&mp1, &pg1, &ns1);
    CHECK(mp1 == mp0 + 1, "shared-page fault dedup: 3 overlapping pools take 1 mprotect(RW), not 3");
    CHECK(nvn_dirty_since(mem, 4096, st) && nvn_dirty_since(mem + 4096, 4096, st) && nvn_dirty_since(mem + 8192, 4096, st), "shared-page fault dedup: all 3 ranges stamped dirty");
    nvn_dirty_remove_range(mem); nvn_dirty_remove_range(mem + 4096); nvn_dirty_remove_range(mem + 8192);
    munmap(mem, pg);
}
// Unprotect-on-finalize (nvn_dirty_hold_protect / nvn_dirty_unhold): finalizing the last live handle of an NvPkg immediately releases its write-protection lease and evicts it from
// g_pkg_share (even while defer_obj_release keeps the NvPkg alive for an in-flight GPU submission), so reusing the freed storage for the next streamed texture takes 0 WP faults and
// never resurrects stale pixels from the dying NvPkg. Shared aliases keep protection until the last live holder finalizes.
static void pkg_finalize_unhold(void) {
    crash_install();
    const size_t len = 4 << 20, pg = (size_t)getpagesize(), off = 4 * pg;
    uint8_t *mem = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (mem == MAP_FAILED) abort();
    pool_t pool = {0}; pool_builder_t pb = {.mem = mem, .size = len, .flags = NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&pool, (const NVNmemoryPoolBuilder *)&pb), "pkg-unhold: pool initialized");
    NVNtextureBuilder tb; h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetWidth(&tb, 256); h_nvnTextureBuilderSetHeight(&tb, 256); h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, (ptrdiff_t)off);
    NVNtexture texA = {0};
    memset(mem + off, 0xAA, 256 * 256 * 4);
    CHECK(h_nvnTextureInitialize(&texA, &tb), "pkg-unhold: texA initialized");
    tex_t *tA = (tex_t *)&texA;
    mtl_tex_cpu_written(tA); nvn_ft_del(tA->serial);
    mtl_sub_begin();
    id<MTLTexture> mtA = tex_mtl(tA);
    CHECK(mtA != nil, "pkg-unhold: texA uploaded");
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "pkg-unhold: texA submission committed");
    NvPkg *pkA = tex_get(tA->serial);
    CHECK(pkA && [pkA isKindOfClass:[NvPkg class]] && pkA->wp.span != NULL, "pkg-unhold: texA holds WP lease");
    // Finalize texA WITHOUT draining defer_release: pkA is still alive on the deferred-release queue, yet its pages must already be writable and evicted from g_pkg_share
    uint64_t uhc0, uhp0, uhc1, uhp1, fa0, pr0, fa1, pr1;
    nvn_dirty_unhold_stats(&uhc0, &uhp0); nvn_dirty_stats(&fa0, &pr0);
    h_nvnTextureFinalize(&texA);
    nvn_dirty_unhold_stats(&uhc1, &uhp1);
    CHECK(uhc1 > uhc0 && uhp1 - uhp0 >= (tA->L.size / pg), "pkg-unhold: finalize immediately unheld texA pages");
    // Overwrite all of texA's storage directly on CPU: must take ZERO WP faults
    memset(mem + off, 0xBB, tA->L.size);
    nvn_dirty_stats(&fa1, &pr1);
    CHECK(fa1 == fa0, "pkg-unhold: overwriting finalized texture storage takes 0 WP faults");
    // Create texB at the EXACT same (pool, offset, shape) while pkA is still in defer_release: must NOT resurrect pkA or sample stale 0xAA bytes
    NVNtexture texB = {0};
    CHECK(h_nvnTextureInitialize(&texB, &tb), "pkg-unhold: texB initialized at same storage/shape");
    tex_t *tB = (tex_t *)&texB;
    mtl_tex_cpu_written(tB); nvn_ft_del(tB->serial);
    mtl_sub_begin();
    id<MTLTexture> mtB = tex_mtl(tB);
    CHECK(mtB != nil && mtB != mtA, "pkg-unhold: texB uploaded into fresh MTLTexture (did not resurrect dying pkA)");
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "pkg-unhold: texB submission committed");
    NvPkg *pkB = tex_get(tB->serial);
    CHECK(pkB && pkB != pkA && pkB->wp.span != NULL, "pkg-unhold: texB has its own NvPkg and WP lease");
    id<MTLCommandQueue> q = [g_dev newCommandQueue];
    id<MTLBuffer> rb = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
    [bl copyFromTexture:mtB sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(1, 1, 1) toBuffer:rb destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256];
    [bl endEncoding]; [cb commit]; [cb waitUntilCompleted];
    const uint8_t *px = (const uint8_t *)rb.contents;
    CHECK(px[0] == 0xBB && px[1] == 0xBB && px[2] == 0xBB && px[3] == 0xBB, "pkg-unhold: GPU texture B holds new 0xBB pixels, not stale 0xAA");
    // Shared alias: texC shares pkB via g_pkg_share; finalizing texB keeps pages protected until texC also finalizes
    NVNtexture texC = {0};
    CHECK(h_nvnTextureInitialize(&texC, &tb), "pkg-unhold: texC alias initialized");
    tex_t *tC = (tex_t *)&texC;
    mtl_tex_cpu_written(tC); nvn_ft_del(tC->serial);
    mtl_sub_begin();
    id<MTLTexture> mtC = tex_mtl(tC);
    CHECK(mtC == mtB && tex_get(tC->serial) == pkB, "pkg-unhold: texC adopts live pkB via g_pkg_share");
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "pkg-unhold: texC submission committed");
    h_nvnTextureFinalize(&texB);
    nvn_dirty_stats(&fa0, &pr0);
    mem[off] = 0xCC;   // texC is still live: must fault!
    nvn_dirty_stats(&fa1, &pr1);
    CHECK(fa1 > fa0, "pkg-unhold: finalizing one of two shared aliases keeps pages protected for the remaining live alias");
    h_nvnTextureFinalize(&texC);
    nvn_dirty_stats(&fa0, &pr0);
    memset(mem + off, 0xDD, tC->L.size);
    nvn_dirty_stats(&fa1, &pr1);
    CHECK(fa1 == fa0, "pkg-unhold: finalizing the last shared alias unprotects all pages (0 faults)");
    h_nvnMemoryPoolFinalize((NVNmemoryPool *)&pool);
    defer_drain(); munmap(mem, len);
}
static int resident(id o) { pthread_mutex_lock(&g_res_mu); int r = [g_res_objects containsObject:o]; pthread_mutex_unlock(&g_res_mu); return r; }
static void settle(void) { for (int i = 0; i < 2; i++) { g_fence++; pthread_mutex_lock(&g_mu); g_done = g_fence; pthread_mutex_unlock(&g_mu); defer_drain(); } }   // the GPU passed every fence
// The GPU's first write over a texture taken from its storage (cpu_unc_drop): every serial that held the package now holds its texture, the package goes, and the serials go one by
// one, the last through the ghost table. The texture stays resident while any serial entry, live or finalized, holds it, and leaves the residency set with the last. Ocarina of Time's
// 260x260 terrain tiles handed over this way left the set with the package, or with the first holder a ghost-table eviction dropped, while still drawn: GPU address faults (#1326)
static void handover_holders(void) {
    const size_t len = 262144;
    uint8_t *mem = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (mem == MAP_FAILED) abort();
    memset(mem + 65536, 0x5a, 4096);   // what the CPU wrote before the first use
    pool_t pool = {0}; pool_builder_t pb = {.mem=mem, .size=len, .flags=NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&pool, (const NVNmemoryPoolBuilder *)&pb), "hand-over: pool initialized");
    NVNtextureBuilder tb; NVNtexture a = {0}, b = {0}; h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetWidth(&tb, 4); h_nvnTextureBuilderSetHeight(&tb, 4); h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, 65536);
    CHECK(h_nvnTextureInitialize(&a, &tb) && h_nvnTextureInitialize(&b, &tb), "hand-over: two texture objects over the same storage");
    uint64_t sa = ((tex_t *)&a)->serial, sb = ((tex_t *)&b)->serial;
    mtl_sub_begin();
    id<MTLTexture> ta = tex_mtl((const tex_t *)&a), tb2 = tex_mtl((const tex_t *)&b);
    CHECK(ta && ta == tb2 && [tex_get(sa) isKindOfClass:[NvPkg class]] && tex_get(sa) == tex_get(sb), "hand-over: both resolve to one package taken from the storage");
    mtl_tex_gpu_written((const tex_t *)&a);   // the GPU writes over the storage
    cpu_unc_drop();
    CHECK(tex_get(sa) == (id)ta && tex_get(sb) == (id)ta, "hand-over: both serials hold the package's texture");
    NVNtexture c = {0}; CHECK(h_nvnTextureInitialize(&c, &tb), "hand-over: a new texture object over the same storage");
    id<MTLTexture> tc = tex_mtl((const tex_t *)&c);
    CHECK(tc && tc != ta, "hand-over: the new object gets a texture of its own");
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "hand-over: submission completed");
    settle();
    CHECK(resident(ta), "hand-over: the package's release leaves the texture resident for its serials");
    h_nvnTextureFinalize(&a); settle();
    CHECK(resident(ta), "hand-over: one serial's release leaves it resident for the other");
    tex_put(sa, ta);   // a record of the finalized object replayed: its serial resolves through the ghost table
    h_nvnTextureFinalize(&b); settle();
    CHECK(resident(ta), "hand-over: a finalized serial in the ghost table keeps it resident");
    for (uint64_t i = 0; i < ghost_cap(); i++) tex_put((1ull << 61) + i, [NSObject new]);   // the full table evicts that entry, the least recently used, its submission completed (its ceiling: the profile's, or DM_NVN_GHOST)
    settle();
    pthread_mutex_lock(&g_smu); int left = g_retire_held.n; pthread_mutex_unlock(&g_smu);
    CHECK(!resident(ta) && !left, "hand-over: the last holder's release takes it out of the residency set");
    h_nvnTextureFinalize(&c); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&pool); settle();
    CHECK(!resident(tc), "hand-over: the pool's own texture goes with the pool");
    munmap(mem, len);
}
// The GPU's first write over a texture taken from its storage, met while its memory pool is finalized (cpu_unc_drop): the drop has read the texture's record when the pool's Finalize
// lands on a game thread (nvn_mtl.m g_pool_read_after runs it there), and hands the package's texture over after it. A queued descriptor (a pin) still holds the package, and the
// texture object was finalized before its pool, so no mark stands for the serial: the hand-over keeps nothing, as the drop read the finalize count before the record (pool_fin_since),
// and the texture leaves the residency set once unpinned. Handed over, it stayed in the finalized-texture table, resident, until that table pushed it out
static NVNmemoryPool *g_unc_pool;
static void unc_finalize(const void *pool) { if (g_unc_pool && pool == (const void *)g_unc_pool) { NVNmemoryPool *p = g_unc_pool; g_unc_pool = NULL; h_nvnMemoryPoolFinalize(p); } }
static void handover_during_finalize(void) {
    const size_t len = 262144;
    uint8_t *mem = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (mem == MAP_FAILED) abort();
    memset(mem + 65536, 0x5a, 4096);   // what the CPU wrote before the first use
    pool_t pool = {0}; pool_builder_t pb = {.mem=mem, .size=len, .flags=NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&pool, (const NVNmemoryPoolBuilder *)&pb), "hand-over during the Finalize: pool initialized");
    NVNtextureBuilder tb; NVNtexture a = {0}; h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetWidth(&tb, 4); h_nvnTextureBuilderSetHeight(&tb, 4); h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8);
    h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, 65536);
    CHECK(h_nvnTextureInitialize(&a, &tb), "hand-over during the Finalize: a texture object over the storage");
    uint64_t sa = ((tex_t *)&a)->serial;
    mtl_sub_begin();
    __weak id<MTLTexture> wt;
    @autoreleasepool {
        id<MTLTexture> ta = tex_mtl((const tex_t *)&a); wt = ta;
        CHECK(ta && [tex_get(sa) isKindOfClass:[NvPkg class]], "hand-over during the Finalize: a package taken from the storage");
    }
    mtl_tex_pin(sa);   // a queued descriptor holds the package
    mtl_tex_gpu_written((const tex_t *)&a);   // the GPU writes over the storage
    h_nvnTextureFinalize(&a);   // the texture object finalized before its pool
    g_unc_pool = (NVNmemoryPool *)&pool; g_pool_read_after = unc_finalize;
    cpu_unc_drop();
    g_pool_read_after = NULL;
    CHECK(!g_unc_pool && pool.magic == 0, "hand-over during the Finalize: the pool's Finalize lands as the drop hands the texture over");
    pthread_mutex_lock(&g_smu); int held = nvn_hm_get(&g_ghost, &sa) || nvn_hm_get(&g_by_serial, &sa); pthread_mutex_unlock(&g_smu);
    CHECK(!held, "hand-over during the Finalize: the serial is handed nothing, no entry live or finalized");
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "hand-over during the Finalize: submission completed");
    mtl_tex_unpin(sa); settle();
    CHECK(!resident(wt), "hand-over during the Finalize: unpinned, the package's texture leaves the residency set");
    munmap(mem, len);
}
// A CPU write published through a buffer must be visible to a texture sharing its
// storage. Compare no flush, a direct pool flush, and a buffer-relative flush.
static void flushed_buffer_upload(int flush_kind) {
    const size_t len = 262144, buffer_off = 65536, flush_off = 4096, output_off = 131072;
    uint8_t *mem = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (mem == MAP_FAILED) abort();
    NVNmemoryPool pool = {0}; NVNmemoryPoolBuilder pb = {0};
    h_nvnMemoryPoolBuilderSetDefaults(&pb); h_nvnMemoryPoolBuilderSetStorage(&pb, mem, len);
    h_nvnMemoryPoolBuilderSetFlags(&pb, NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED);
    CHECK(h_nvnMemoryPoolInitialize(&pool, &pb), "flush test pool initialized");
    NVNbufferBuilder bb = {0}; NVNbuffer buffer = {0};
    h_nvnBufferBuilderSetDefaults(&bb); h_nvnBufferBuilderSetStorage(&bb, &pool, buffer_off, 32768);
    CHECK(h_nvnBufferInitialize(&buffer, &bb), "flush test buffer initialized at nonzero pool offset");
    NVNtextureBuilder tb = {0}; NVNtexture tex = {0};
    h_nvnTextureBuilderSetDefaults(&tb); h_nvnTextureBuilderSetWidth(&tb, 4); h_nvnTextureBuilderSetHeight(&tb, 4);
    // Storage images may be GPU-written, so their contents are not inferred from
    // CPU storage at first use. Only an explicit flush publishes this upload.
    h_nvnTextureBuilderSetFlags(&tb, NVN_TEXTURE_FLAGS_IMAGE);
    h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA8); h_nvnTextureBuilderSetStorage(&tb, &pool, buffer_off + flush_off);
    uint8_t pixels[64], zeros[64] = {0}; for (int i=0;i<64;i++) pixels[i]=(uint8_t)(i+32);
    // Fill before registration so a dirty-upload profile cannot infer publication
    // from a later write. TextureWriteTexels would bypass the flush path as well.
    CHECK(nvn_swizzle(&((const tex_builder_t *)&tb)->d, 0, 0, pixels, 16, mem + buffer_off + flush_off) == 0, "CPU pixels swizzled into buffer storage");
    CHECK(h_nvnTextureInitialize(&tex, &tb), "flush test texture initialized without packaged layout");
    const tex_t *t = (const tex_t *)&tex;
    if (flush_kind == 1) h_nvnMemoryPoolFlushMappedRange(&pool, buffer_off + flush_off, t->L.size);
    if (flush_kind == 2) h_nvnBufferFlushMappedRange(&buffer, flush_off, t->L.size);
    NVNcommandBuffer cmd; CHECK(h_nvnCommandBufferInitialize(&cmd, NULL), "flush test command buffer initialized");
    h_nvnCommandBufferAddCommandMemory(&cmd, &pool, 0, buffer_off); h_nvnCommandBufferBeginRecording(&cmd);
    NVNcopyRegion region = {0,0,0,4,4,1};
    h_nvnCommandBufferCopyTextureToBuffer(&cmd, &tex, NULL, &region, (uint64_t)mem + output_off, 0);
    NVNcommandHandle handle = h_nvnCommandBufferEndRecording(&cmd);
    state_reset(); memset(&R,0,sizeof R); mtl_sub_begin();
    uint8_t *records = nvn_rec_linear(handle, NULL); mtl_exec(records); free(records);
    CHECK(mtl_wait(mtl_sub_commit(),5000000000ull), "flushed storage GPU readback completed");
    CHECK(!mtl_last_commit_error(), "flushed storage readback has no GPU error");
    CHECK(!memcmp(mem + output_off, flush_kind ? pixels : zeros, sizeof pixels),
          flush_kind == 2 ? "buffer flush publishes texture pixels to Metal" :
          flush_kind == 1 ? "pool flush publishes texture pixels to Metal" : "unflushed cached storage does not trigger first-use upload");
    h_nvnCommandBufferFinalize(&cmd); h_nvnTextureFinalize(&tex); h_nvnBufferFinalize(&buffer); h_nvnMemoryPoolFinalize(&pool);
    CHECK(!nvn_flushed(mem + buffer_off + flush_off, 1), "pool finalization retires buffer flush ranges");
    defer_drain(); munmap(mem,len);
}
// One storage named by a sampled 3D RGBA16F texture (flags 0, data in its storage at first use: taken from storage, an NvPkg) and by an image object (IMAGE: the shared GPU texture),
// ported from S2Arm 2e9a6ce7. Sampled first: the image write through the shared texture makes the sampled object that texture, out of the CPU-written set (cpu_key_join). Image first:
// the sampled object is not taken from storage the image wrote (gws_owned), and resolves to the shared texture. A 2D texture keeps its own rule (cpu_unc_drop), not checked here
static void image_over_3d(int image_first) {
    const size_t len = 1 << 20, off = 65536;
    uint8_t *mem = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (mem == MAP_FAILED) abort();
    pool_t pool = {0}; pool_builder_t pb = {.mem=mem, .size=len, .flags=NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&pool, (const NVNmemoryPoolBuilder *)&pb), "3D: CPU-cached pool initialized");
    NVNtextureBuilder tb; NVNtexture sampled = {0}, image = {0}; h_nvnTextureBuilderSetDefaults(&tb);
    h_nvnTextureBuilderSetTarget(&tb, NVN_TEXTURE_TARGET_3D); h_nvnTextureBuilderSetSize3D(&tb, 16, 16, 16); h_nvnTextureBuilderSetFormat(&tb, NVN_FORMAT_RGBA16F);
    h_nvnTextureBuilderSetStorage(&tb, (NVNmemoryPool *)&pool, (ptrdiff_t)off);
    memset(mem + off, 0x3c, 16 * 16 * 16 * 8);   // data in the storage before the texture objects are made (the CPU fills before nvnTextureInitialize, no flush)
    CHECK(h_nvnTextureInitialize(&sampled, &tb), "3D: sampled texture initialized");
    h_nvnTextureBuilderSetFlags(&tb, NVN_TEXTURE_FLAGS_IMAGE);
    CHECK(h_nvnTextureInitialize(&image, &tb), "3D: image texture initialized over the same storage");
    const tex_t *ts = (const tex_t *)&sampled, *ti = (const tex_t *)&image;
    mtl_reg_image(3, ti, NULL);
    NvProg *program = [NvProg new]; NvShader *shader = [NvShader new]; program->sh[5] = shader;
    shader->rf.nb = 1; shader->rf.b[0] = (nvn_rbind){.kind=NVN_RB_IMG, .dtt=MTLTextureType3D, .dpf=NVN_DPF_FLOAT, .reg=0, .rw=1};
    S.img[5][0] = 3;
    mtl_sub_begin();
    const char *ord = image_first ? "3D, image first" : "3D, sampled first";
    char m[160];
    if (!image_first) {
        (void)tex_mtl(ts);
        snprintf(m, sizeof m, "%s: the sampled texture is taken from its storage", ord); CHECK([tex_get(ts->serial) isKindOfClass:[NvPkg class]] && tex_cpu_written(ts->serial), m);
    }
    image_prepare(program, 0x20);
    id<MTLTexture> wt = tex_mtl(ti), st = tex_mtl(ts);
    snprintf(m, sizeof m, "%s: the image's texture is the storage's shared texture", ord);
    pthread_mutex_lock(&g_smu); alias_key k = tex_alias_key(ti); int shared = hm_get_id(&g_alias, &k) == wt; pthread_mutex_unlock(&g_smu); CHECK(wt && shared, m);
    snprintf(m, sizeof m, "%s: the sampled object resolves to the texture the image writes", ord); CHECK(st == wt, m);
    snprintf(m, sizeof m, "%s: and is not CPU-written", ord); CHECK(!tex_cpu_written(ts->serial) && ![tex_get(ts->serial) isKindOfClass:[NvPkg class]], m);
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "3D: submission completed");
    h_nvnTextureFinalize(&sampled); h_nvnTextureFinalize(&image); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&pool);
    CHECK(!g_cpu_key_n, "3D: the pool's Finalize leaves no storage key");
    defer_drain(); munmap(mem, len);
}
// defer_drain_wait (upstream NXNative 08b2819f8): a drain on another thread has taken an entry off the queue and is inside its object's dealloc; a plain defer_drain returns while
// that thread still owns it, defer_drain_wait returns only once it is done. CPU only
@interface TestDeferProbe : NSObject { @public dispatch_semaphore_t entered, gate; int *done; } @end
@implementation TestDeferProbe
- (void)dealloc { dispatch_semaphore_signal(entered); dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER); *done = 1; }
@end
static void *defer_drain_worker(void *arg) { (void)arg; defer_drain(); return NULL; }
static void *defer_gate_release(void *arg) { usleep(5000); dispatch_semaphore_signal((__bridge dispatch_semaphore_t)arg); return NULL; }
static void defer_drain_wait_inflight(void) {
    uint64_t f0 = g_fence, d0 = g_done;
    dispatch_semaphore_t entered = dispatch_semaphore_create(0), gate = dispatch_semaphore_create(0);
    int done = 0;
    @autoreleasepool {
        TestDeferProbe *p = [TestDeferProbe new];
        p->entered = entered; p->gate = gate; p->done = &done;
        defer_obj_at(p, 1, g_fence + 1);
    }
    g_fence++; pthread_mutex_lock(&g_mu); g_done = g_fence; pthread_mutex_unlock(&g_mu);
    pthread_t drainer, releaser;
    pthread_create(&drainer, NULL, defer_drain_worker, NULL);
    dispatch_semaphore_wait(entered, DISPATCH_TIME_FOREVER);   // the drainer took p off the queue and is inside its dealloc
    defer_drain();
    CHECK(!done, "a plain defer_drain returns while another thread still owns the popped object");
    pthread_create(&releaser, NULL, defer_gate_release, (__bridge void *)gate);
    defer_drain_wait();
    CHECK(done == 1, "defer_drain_wait blocks until an in-flight defer_drain finishes dealloc");
    pthread_join(releaser, NULL); pthread_join(drainer, NULL);
    g_fence = f0; pthread_mutex_lock(&g_mu); g_done = d0; pthread_mutex_unlock(&g_mu);
}
int main(int argc, const char **argv) { @autoreleasepool {
    enum { N = 6442, BASE = 1000 };
    static tex_t t[N];
    for (int i = 0; i < N; i++) { t[i].serial = BASE + i; t[i].d.width = t[i].d.height = 4; t[i].d.depth = 1; t[i].d.format = 0x25; mtl_tex_init(&t[i]); }
    CHECK(mtl_cpu_tex_count() == 0 && !tex_cpu_written(BASE), "empty at start");
    for (int i = 0; i < N; i++) mtl_tex_cpu_written(&t[i]);
    mtl_tex_cpu_written(&t[7]);   // again: no duplicate
    CHECK(mtl_cpu_tex_count() == N, "every CPU-written texture counted once");
    int in = 0; for (int i = 0; i < N; i++) in += tex_cpu_written(BASE + i);
    CHECK(in == N, "every one found");
    CHECK(!tex_cpu_written(BASE - 1) && !tex_cpu_written(BASE + N) && !tex_cpu_written(0), "serials outside the set are not in it");
    // Misses: a million lookups of serials past the set, as every resolve of a GPU-only texture asks. With the old set's probing this took seconds; with a mixed hash, far less
    uint64_t t0 = bp_now(); int hits = 0;
    for (int i = 0; i < 1000000; i++) hits += tex_cpu_written(BASE + N + 1 + (uint64_t)i);
    double ms = (bp_now() - t0) / 1e6;
    printf("1,000,000 lookups of serials not in a set of %d consecutive ones: %.1f ms\n", N, ms);
    CHECK(hits == 0, "no miss is reported as a hit");
    CHECK(ms < 1000, "a million misses take well under a second");
    mtl_tex_release(&t[100]); mtl_tex_release(&t[101]);
    CHECK(!tex_cpu_written(BASE + 100) && !tex_cpu_written(BASE + 101) && tex_cpu_written(BASE + 102), "a released texture leaves the set, the others stay");
    CHECK(mtl_cpu_tex_count() == N - 2, "the count follows the releases");
    tex_t z = {0}; mtl_tex_cpu_written(&z);
    CHECK(mtl_cpu_tex_count() == N - 2, "a texture with no serial is not recorded");
    for (int i=0;i<N;i++) mtl_tex_release(&t[i]);
    // NVNtexture is plain data: finalizing a copy ends the copy. The texture stays live while the object it was initialized in holds it; if that object no longer does, the copy was the last one
    static tex_t own, cpy, moved;
    own.magic = MAGIC('T', 'E', 'X', 0); own.serial = 900001; own.d = t[0].d; mtl_tex_init(&own); mtl_tex_cpu_written(&own);
    cpy = own; mtl_tex_release(&cpy);
    CHECK(tex_cpu_written(own.serial) == 1, "finalizing a copy leaves the texture live");
    mtl_tex_release(&own);
    CHECK(!nvn_hm_get(&g_tex_live, &own.serial), "finalizing the object itself ends it");
    own.serial = 900002; mtl_tex_init(&own); moved = own; own.magic = 0; mtl_tex_release(&moved);
    CHECK(!nvn_hm_get(&g_tex_live, &moved.serial), "a copy outliving the object it was initialized in ends the texture");
    retired_classification(); descriptor_replacement(); defer_drain_wait_inflight();
    if (argc > 1 && !strcmp(argv[1], "--metal")) { mtl_init(); finalized_upload(0); finalized_upload(1); for (int i=0;i<3;i++) flushed_buffer_upload(i); finalize_during_walk(); poll_asks_again(); poll_beside(); ft_no_double_track(); edge_poll_stops_fault_storm(); fault_dedup_shared_page(); pkg_finalize_unhold(); handover_holders(); handover_during_finalize(); image_over_3d(0); image_over_3d(1); }
    printf("t_cpu_tex: %d checks, %d failed\n", checks, failed); return failed != 0;
} }
