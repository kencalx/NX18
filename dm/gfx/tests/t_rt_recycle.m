// Recycled texture memory (nvn_mtl.m rh_texture, rh_place, GitHub issues #1831, #1823): a shared texture in a GPU-only pool is made in a placement heap of its own, an eighth larger
// (at most RH_SLACK more) than the texture; once its texture is freed the heap stays resident, and the smallest waiting heap that fits, up to half as large again, takes the next texture, cleared as a new
// allocation is: one a step of Metal's sizes larger included, COMPRESSIBLE or not. Same-pass feedback snapshots draw from the same heaps. Heaps that wait too long leave the
// residency set when a submission begins. CPU-visible pools, block-compressed textures and DM_NVN_RT_RECYCLE=0 keep allocations of their own. The waiting heaps stay under the cap after a
// submission begins: 256 MB on the Mac, on iOS 256 MB down to 32 MB as the headroom to the memory limit falls from 3 GB to 1 GB (a stand-in headroom here), DM_NVN_RT_RECYCLE_CAP=<MB> fixed.
// A pool finalized before its texture object takes the texture and its memory with it. The memory census (mem_census, DM_CTL restop) reads textures held by each kind of holder and
// writes all its lines.
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } } while (0)

static tex_t target(pool_t *pool, uint64_t serial, uint64_t off, unsigned w, unsigned h) {
    tex_t t = {.magic = MAGIC('T','E','X',0), .serial = serial, .pool = pool, .mem = pool->mem + off, .off = (int64_t)off};
    t.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA16F, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE, .width = w, .height = h, .depth = 1, .levels = 1, .samples = 1};
    nvn_tex_layout(&t.d, &t.L); return t;
}
// The census with stderr, where its lines go, captured: → how many lines it wrote, and in *named / *queued its counts of textures a table names and of textures the deferred-release
// queue alone holds
static char g_census_formats[256];   // the last census's formats line
static int census_run(const char *why, unsigned long long *named, unsigned long long *queued) {
    FILE *tmp = tmpfile(); if (!tmp) return -1;
    fflush(stderr); int saved = dup(2); if (saved < 0) { fclose(tmp); return -1; }
    dup2(fileno(tmp), 2); mem_census(why); fflush(stderr); dup2(saved, 2); close(saved);
    char line[8192], tag[128]; snprintf(tag, sizeof tag, "] %s census: ", why); int n = 0; *named = *queued = ~0ull;
    if (fseek(tmp, 0, SEEK_SET)) { fclose(tmp); return -1; }
    while (fgets(line, sizeof line, tmp)) {
        const char *at = strstr(line, tag); if (!at) continue; n++;
        const char *v = strstr(at, "live descriptors' views "), *q = strstr(at, "only in the deferred-release queue ");
        if (v) *named = strtoull(v + strlen("live descriptors' views "), NULL, 10);
        if (q) *queued = strtoull(q + strlen("only in the deferred-release queue "), NULL, 10);
        const char *fm = strstr(at, "by Metal format: "); if (fm) snprintf(g_census_formats, sizeof g_census_formats, "%s", fm + strlen("by Metal format: "));
    }
    fclose(tmp); return n;
}
static int is_ghost(uint64_t k) { pthread_mutex_lock(&g_smu); int r = nvn_hm_get(&g_ghost, &k) != NULL; pthread_mutex_unlock(&g_smu); return r; }
static int resident(id o) { pthread_mutex_lock(&g_res_mu); int r = [g_res_objects containsObject:o]; pthread_mutex_unlock(&g_res_mu); return r; }
static unsigned waiting(void) { os_unfair_lock_lock(&g_rh_lk); unsigned n = g_rh_n; os_unfair_lock_unlock(&g_rh_lk); return n; }
static void settle(void) {   // the released textures' fences pass and the deferred releases run (as in t_image_alias)
    mtl_sub_commit(); mtl_drain(); mtl_sub_begin(); mtl_sub_commit(); mtl_drain();
    dispatch_sync(g_feedback_q, ^{}); defer_drain(); mtl_sub_begin();
}
static void fill(id<MTLTexture> t, uint8_t v) {
    NSUInteger row = t.width * 8, bytes = row * t.height;
    id<MTLBuffer> b = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared]; memset(b.contents, v, bytes); res_add(b);
    enc_b_copy_buffer_texture(blit(), b, 0, row, bytes, MTLSizeMake(t.width, t.height, 1), t, 0, 0, MTLOriginMake(0, 0, 0));
    mtl_sub_commit(); mtl_drain(); CHECK(!mtl_last_commit_error(), "the fill completes without GPU error"); res_remove(b); mtl_sub_begin();
}
static int all_zero(id<MTLTexture> t) {
    NSUInteger row = t.width * 8, bytes = row * t.height;
    id<MTLBuffer> b = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared]; res_add(b);
    enc_b_copy_texture_buffer(blit(), t, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(t.width, t.height, 1), b, 0, row, bytes);
    mtl_sub_commit(); mtl_drain(); CHECK(!mtl_last_commit_error(), "the read completes without GPU error"); res_remove(b); mtl_sub_begin();
    const uint8_t *p = b.contents; for (NSUInteger i = 0; i < bytes; i++) if (p[i]) return 0;
    return 1;
}

static uint64_t g_fake_avail;
static uint64_t fake_avail(void) { return g_fake_avail; }
// The cap the waiting heaps keep to after a submission begins. Eight 1080p RGBA16F targets (about 16 MB each) are freed together: with a stand-in headroom of 512 MB (iOS near its limit)
// at most 32 MB of them wait; with 8 GB (an iPhone in the usual case) and on the Mac, all of them, under 256 MB; DM_NVN_RT_RECYCLE_CAP fixes the cap whatever the headroom
static void cap_cases(pool_t *pool) {
    const char *e = getenv("DM_NVN_RT_RECYCLE_CAP"); int64_t fixed = e && *e ? (int64_t)atoll(e) << 20 : -1;
    CHECK(rh_cap_for(8ull << 30) == 256u << 20 && rh_cap_for(1792ull << 20) == 256u << 20 && rh_cap_for(0) == 256u << 20, "1.75 GB of headroom or more (or 0): 256 MB");
    CHECK(rh_cap_for(1791ull << 20) == 128u << 20 && rh_cap_for(1024ull << 20) == 128u << 20 && rh_cap_for(768ull << 20) == 64u << 20, "1.0-1.75 GB -> 128 MB, 768 MB -> 64 MB");
    CHECK(rh_cap_for(767ull << 20) == 0 && rh_cap_for(512ull << 20) == 0 && rh_cap_for(200ull << 20) == 0, "under 768 MB -> 0");
    int lt0 = g_tu_low_trim; g_tu_low_trim = 0;   // the cap alone: 512 MB of headroom would begin a low spell, whose trim (DM_NVN_LOW_TRIM) lets every heap waiting go
    for (int round = 0; round < 3; round++) {
        uint64_t avail = round == 0 ? 0 : round == 1 ? 512ull << 20 : 8ull << 30;   // 0: no headroom source (the Mac)
        g_rh_avail = round ? fake_avail : NULL; g_fake_avail = avail; g_rh_cap_at = 0;
        uint64_t want = fixed >= 0 ? (uint64_t)fixed : round == 1 ? 0 : 256u << 20;
        tex_t t[8]; uint64_t total = 0; __strong id<MTLTexture> keep[8];
        for (int i = 0; i < 8; i++) { t[i] = target(pool, 96000 + 16 * (uint64_t)round + (uint64_t)i, (uint64_t)i << 21, 1920, 1080); mtl_tex_init(&t[i]); keep[i] = tex_mtl(&t[i]); total += keep[i].heap.size; }
        CHECK(keep[7] && keep[7].heap, "eight targets in heaps of their own");
        for (int i = 0; i < 8; i++) { keep[i] = nil; mtl_tex_release(&t[i]); }
        mtl_alias_drop_pool(pool); settle();   // settle ends with a submission beginning: rh_trim
        os_unfair_lock_lock(&g_rh_lk); uint64_t wb = g_rh_bytes; unsigned wn = g_rh_n; os_unfair_lock_unlock(&g_rh_lk);
        char m[160]; snprintf(m, sizeof m, "headroom %llu MB: waiting %llu MB within the cap of %llu MB after a submission begins", (unsigned long long)(avail >> 20), (unsigned long long)(wb >> 20), (unsigned long long)(want >> 20));
        CHECK(wb <= want && atomic_load(&g_rh_cap_now) == want, m);
        if (want >= total) CHECK(wn == 8 && wb == total, "all eight wait when they fit under the cap");
        else CHECK(wb + total / 8 > want, "the cap is filled, not emptied: only the oldest past it go");
        printf("cap round %d (headroom %llu MB): %u heaps wait, %llu MB of %llu MB freed together, cap %llu MB\n", round, (unsigned long long)(avail >> 20), wn, (unsigned long long)(wb >> 20), (unsigned long long)(total >> 20), (unsigned long long)(atomic_load(&g_rh_cap_now) >> 20));
        os_unfair_lock_lock(&g_rh_lk); for (unsigned i = 0; i < g_rh_n; i++) g_rh[i].t -= RH_IDLE_NS; os_unfair_lock_unlock(&g_rh_lk);
        mtl_sub_commit(); mtl_drain(); mtl_sub_begin();   // the next round starts with none waiting
        CHECK(waiting() == 0, "the idle heaps go before the next round");
    }
    g_tu_low_trim = lt0;
    // With no heap waiting the cap still follows the headroom: the memory line's cap reads the headroom of now, not of the last time a heap waited. Round 2 left 256 MB (8 GB of headroom)
    g_rh_avail = fake_avail; g_fake_avail = 512ull << 20; g_rh_cap_at = 0;
    mtl_sub_commit(); mtl_drain(); mtl_sub_begin();   // rh_trim with none waiting
    CHECK(waiting() == 0 && atomic_load(&g_rh_cap_now) == (fixed >= 0 ? (uint64_t)fixed : 0), "none waiting: the headroom falling to 512 MB lowers the memory line's cap to 0 at the next submission's start");
    printf("cap with none waiting (headroom 512 MB): %llu MB\n", (unsigned long long)(atomic_load(&g_rh_cap_now) >> 20));
    g_rh_avail = NULL;
}

int main(void) { @autoreleasepool {
    setenv("DM_NVN_LOSSY", "0", 1);   // tests lossless RGBA16F heap sizing (1/8 slack) and reusing a COMPRESSIBLE target's heap for a non-COMPRESSIBLE one of the same lossless size step
    mtl_init(); void *mem = NULL; posix_memalign(&mem, 16384, 64 << 20); memset(mem, 0, 64 << 20);
    pool_t pool = {.magic = MAGIC('P','O','O','L'), .flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED | NVN_MEMORY_POOL_FLAGS_COMPRESSIBLE, .mem = mem, .size = 64 << 20};
    mtl_sub_begin();
    {   // the census with no texture of its own in the residency set: its formats line says so (it printed the unwritten buffer)
        unsigned long long named, queued; int n = census_run("t_rt_recycle", &named, &queued);
        CHECK(n >= 4 && !strcmp(g_census_formats, "none\n"), "a census with no texture: every line, and the formats line says none");
        if (strcmp(g_census_formats, "none\n")) fprintf(stderr, "  formats: %s\n", g_census_formats);
    }
    if (!sw_on(rh_mode())) {   // DM_NVN_RT_RECYCLE=0
        tex_t a = target(&pool, 95001, 0, 640, 360); mtl_tex_init(&a);
        CHECK(tex_mtl(&a) && !tex_mtl(&a).heap && g_rh_made == 0, "with the switch off a target is its own allocation");
        mtl_tex_release(&a); mtl_alias_drop_pool(&pool); settle();
        printf("t_rt_recycle (off): %d checks, %d failed\n", checks, failed); return failed != 0;
    }
    __weak id<MTLHeap> first_heap;
    {
        tex_t a = target(&pool, 95001, 0, 640, 360); mtl_tex_init(&a);
        id<MTLTexture> ta = tex_mtl(&a);
        CHECK(ta && ta.heap && ta.width == 640 && ta.height == 360, "a GPU-only pool's target is placed in a heap of its own, at its own size");
        CHECK(resident(ta.heap) && resident(ta), "its heap is in the residency set, and the texture itself beside it (sampling through its views needs it: upstream bbacc45c4)");
        CHECK(g_rh_made == 1 && g_rh_reused == 0, "a new heap is counted as made");
        MTLSizeAndAlign need = [g_dev heapTextureSizeAndAlignWithDescriptor:tex_desc(&a, 0)];
        CHECK(ta.heap.size >= need.size + need.size / 8, "the heap is made an eighth larger than its first target");
        fill(ta, 0x5a);
        first_heap = ta.heap;
        ta = nil; mtl_tex_release(&a); mtl_alias_drop_pool(&pool);   // the pool goes: the sharing table lets its texture go (deferred)
        settle();
    }
    CHECK(first_heap && waiting() == 1, "once its texture is freed the heap waits");
    CHECK(first_heap && resident(first_heap), "and stays resident while it waits");
    {
        tex_t b = target(&pool, 95002, 8 << 20, 632, 356); mtl_tex_init(&b);   // another place, a slightly smaller size
        id<MTLTexture> tb = tex_mtl(&b);
        CHECK(tb && tb.heap == first_heap && g_rh_reused == 1 && waiting() == 0, "the next target that fits is placed in the waiting heap");
        CHECK(tb.width == 632 && tb.height == 356, "at its own size");
        CHECK(all_zero(tb), "and is cleared as a new allocation is: nothing of the old target's pixels is read");
        tex_t c = target(&pool, 95003, 16 << 20, 1280, 720); mtl_tex_init(&c);
        id<MTLTexture> tc = tex_mtl(&c);
        CHECK(tc && tc.heap && tc.heap != tb.heap && g_rh_made == 2, "a target the waiting heaps cannot hold gets a new heap");
        tb = nil; tc = nil; mtl_tex_release(&b); mtl_tex_release(&c); mtl_alias_drop_pool(&pool);
        settle();
    }
    CHECK(waiting() == 2, "both heaps wait");
    {   // a heap more than an eighth larger than the target is not taken
        tex_t d = target(&pool, 95004, 0, 160, 90); mtl_tex_init(&d);
        id<MTLTexture> td = tex_mtl(&d);
        CHECK(td && td.heap && g_rh_made == 3 && waiting() == 2, "a much smaller target leaves the waiting heaps alone");
        td = nil; mtl_tex_release(&d); mtl_alias_drop_pool(&pool); settle();
    }
    {   // outside: a CPU-visible pool; inside: a texture without COMPRESSIBLE
        pool_t cpu = pool; cpu.flags = NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED | NVN_MEMORY_POOL_FLAGS_COMPRESSIBLE;
        tex_t e = target(&cpu, 95005, 0, 640, 360); mtl_tex_init(&e);
        CHECK(tex_mtl(&e) && !tex_mtl(&e).heap, "a CPU-visible pool's texture keeps its own allocation");
        tex_t f = target(&pool, 95006, 24 << 20, 644, 360); f.d.flags = 0; mtl_tex_init(&f);   // one step of Metal's sizes above the first target (1,982,464 -> 2,179,072 bytes on an M6)
        CHECK(tex_mtl(&f) && tex_mtl(&f).heap == first_heap, "a texture without COMPRESSIBLE, a size step larger than the heap's first target, takes the waiting heap");
        tex_t g = target(&pool, 95008, 32 << 20, 512, 512); g.d.flags = 0; g.d.format = NVN_FORMAT_RGBA_DXT1; nvn_tex_layout(&g.d, &g.L); mtl_tex_init(&g);
        CHECK(tex_mtl(&g) && !tex_mtl(&g).heap, "a block-compressed texture (an asset, never rendered to) keeps its own allocation");
        mtl_tex_release(&e); mtl_tex_release(&f); mtl_tex_release(&g); mtl_alias_drop_pool(&cpu); mtl_alias_drop_pool(&pool); settle();
    }
    unsigned before = waiting();
    CHECK(before == 3, "three heaps wait");
    os_unfair_lock_lock(&g_rh_lk); for (unsigned i = 0; i < g_rh_n; i++) g_rh[i].t -= RH_IDLE_NS; os_unfair_lock_unlock(&g_rh_lk);
    mtl_sub_commit(); mtl_drain(); mtl_sub_begin();   // rh_trim
    CHECK(waiting() == 0 && g_rh_trimmed == before && g_rh_bytes == 0, "heaps that waited too long are freed when a submission begins");
    CHECK(!first_heap || !resident(first_heap), "and leave the residency set");
    cap_cases(&pool);
    {   // a same-pass feedback snapshot is placed in recycled memory, and its heap waits once the snapshot goes
        int fresh = 0; uint64_t made = g_rh_made; fb_cache_t *e = fb_snap(95007, 0, 0, MTLPixelFormatRGBA16Float, 640, 360, 1, &fresh);
        CHECK(e && fresh && e->snap.heap && g_rh_made == made + 1 && resident(e->snap.heap), "a snapshot is placed in a recycled heap, resident");
        if (e) { defer_obj_release(e->snap); e->snap = nil; e->ser = 0; }
        settle();
        CHECK(waiting() == 1, "its heap waits once the snapshot is freed");
    }
    {   // a pool finalized before its texture object (Ocarina of Time's shadow target: the pool at the load into the field, the object only after the target is made again at the
        // load back; upstream NXNative 13c35e90a): the texture leaves with the pool, as its memory does on NVN, and its heap waits for the next target; the object's own finalize
        // later finds nothing to free. 8 MB, so the heap waits under DM_NVN_RT_RECYCLE_CAP=16 as well
        unsigned w0 = waiting(); __weak id<MTLTexture> wt; __weak id<MTLHeap> wh;
        tex_t s = target(&pool, 95010, 0, 1024, 1024); mtl_tex_init(&s);
        @autoreleasepool { id<MTLTexture> ts = tex_mtl(&s); wt = ts; wh = ts.heap; CHECK(ts && ts.heap, "the target is placed in a heap of its own"); }
        pool.magic = 0; mtl_alias_drop_pool(&pool);   // nvnMemoryPoolFinalize: the magic goes, then the replay forgets the pool
        settle();
        CHECK(!tex_get(s.serial) && wh && waiting() == w0 + 1, "the finalized pool's target leaves the live table and its heap waits in the recycled list");
        @autoreleasepool { CHECK(tex_mtl(&s) == nil, "a look at the texture after its pool is gone makes nothing"); }
        pool.magic = MAGIC('P','O','O','L');
        mtl_tex_release(&s); settle();
        CHECK(waiting() == w0 + 1, "the object's later finalize frees nothing more");
        // Exact-descriptor reuse: takes the parked resident texture directly with zero residency adds/removes and clears its old pixels
        { uint64_t tr0 = atomic_load(&g_rh_tex_reused), add0 = atomic_load(&g_res_add_seq);
          tex_t s2 = target(&pool, 95011, 0, 1024, 1024); mtl_tex_init(&s2);
          id<MTLTexture> t2 = tex_mtl(&s2);
          CHECK(t2 && t2 == wt && t2.heap == wh && atomic_load(&g_rh_tex_reused) == tr0 + 1, "exact descriptor reuses the parked resident texture directly");
          CHECK(atomic_load(&g_res_add_seq) == add0, "reusing the parked resident texture adds nothing to the residency queue");
          CHECK(all_zero(t2), "and clears it as a fresh allocation");
          t2 = nil; mtl_tex_release(&s2); mtl_alias_drop_pool(&pool); settle();
          int nt = 0; rh_trim_all(&nt); settle();
          CHECK(!wt && !wh, "trimming the recycled list frees both the parked texture and its heap"); }
    }
    {   // the census (mem_census, DM_CTL restop) reads the textures a live entry, a finalized serial's entry and the deferred-release queue alone hold, each retained while it reads it
        // (its tables hold bare pointers, and a texture freed meanwhile crashed a census run during a load, upstream NXNative 8b830abb1), and writes every line. Textures that are no
        // render target: a recycled heap's placed textures are left out of these lines
        pool_t cpu = {.magic = MAGIC('P','O','O','L'), .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED, .mem = (uint8_t *)mem + (32 << 20), .size = 16 << 20},
               other = cpu; other.mem = (uint8_t *)mem + (48 << 20);
        tex_t l = target(&cpu, 95030, 0, 256, 256), f = target(&cpu, 95031, 1 << 20, 256, 256), d = target(&other, 95032, 0, 256, 256);
        mtl_tex_init(&l); mtl_tex_init(&f); mtl_tex_init(&d);
        CHECK(tex_mtl(&l) && !tex_mtl(&l).heap && tex_mtl(&f) && tex_mtl(&d), "three textures made, each its own allocation");
        mtl_tex_release(&f); CHECK(tex_mtl(&f) != nil && is_ghost(f.serial), "a finalized texture resolved again: its entry is a ghost one");
        mtl_tex_release(&d); mtl_alias_drop_pool(&other);   // only the deferred-release queue holds it until its submission completes
        unsigned long long named, queued; int n = census_run("t_rt_recycle", &named, &queued);
        CHECK(n >= 4 && named >= 2 && queued >= 1, "the census writes its lines, with the textures named by a live and a ghost entry, and the one only the queue holds");
        if (!(n >= 4 && named >= 2 && queued >= 1)) fprintf(stderr, "  census: %d lines, named %llu, queued %llu\n", n, named, queued);
        mtl_tex_release(&l); mtl_alias_drop_pool(&cpu); settle();
        n = census_run("t_rt_recycle", &named, &queued);
        CHECK(n >= 4 && queued == 0, "once their submissions complete, nothing is left for the queue");
    }
    {   // a large target (upstream NXNative 943a61115): an eighth more would be 6 MB nothing uses
        tex_t big = target(&pool, 95020, 0, 3072, 2048); mtl_tex_init(&big);
        id<MTLTexture> tbig = tex_mtl(&big); MTLTextureDescriptor *bd = tex_desc(&big, 0); bd.compressionType = tbig.compressionType;   // as made: lossy where DM_NVN_LOSSY made it so (half the size)
        MTLSizeAndAlign nb = [g_dev heapTextureSizeAndAlignWithDescriptor:bd];
        CHECK(tbig && tbig.heap && tbig.heap.size >= nb.size && tbig.heap.size <= nb.size + RH_SLACK + 65536, "a large target's new heap is at most RH_SLACK larger than it");
        tbig = nil; mtl_tex_release(&big); mtl_alias_drop_pool(&pool); settle();
    }
    {   // Sole-owner NvImageHeap resident parking (Wave 17): when the last live member of a resolution family retires through defer_drain,
        // its placed texture is converted to a parked NvRecycledHeap entry in g_rh so the next matching image_texture() reuses it resident
        // with zero residency adds/removes; while a sibling is still live, the first retiring member does not steal the family heap.
        int nt = 0; rh_trim_all(&nt); settle();
        tex_t f1 = target(&pool, 95040, 4 << 20, 512, 512), f2 = target(&pool, 95041, 4 << 20, 384, 384);
        mtl_tex_init(&f1); mtl_tex_init(&f2);   // two sizes at one offset -> resolution family
        __weak id<MTLTexture> wf1, wf2; __weak id<MTLHeap> wfh;
        {
            id<MTLTexture> t1 = tex_mtl(&f1), t2 = tex_mtl(&f2);
            wf1 = t1; wf2 = t2; wfh = t1.heap;
            CHECK(t1 && t2 && t1.heap && t1.heap == t2.heap && objc_getAssociatedObject(t1, &g_image_heap_owner_key) == objc_getAssociatedObject(t2, &g_image_heap_owner_key),
                  "two sizes at one offset share one NvImageHeap");
            fill(t1, 0x3c);
            t1 = nil; t2 = nil;
        }
        // Release f2 first while f1 is still live: f2 must NOT park or steal the heap while f1 holds NvImageHeap
        uint64_t hn0 = atomic_load(&g_image_heap_n);
        mtl_tex_release(&f2);
        {   // evict f2 alone from g_alias so defer_drain actually runs on f2 while f1 remains live
            pthread_mutex_lock(&g_smu);
            alias_key k2 = tex_alias_key(&f2);
            alias_del(&k2);
            pthread_mutex_unlock(&g_smu);
        }
        settle();
        CHECK(wf1 && !wf2 && wfh && waiting() == 0 && atomic_load(&g_image_heap_n) == hn0,
              "retiring one family member while its sibling is live keeps the family heap alive and parks nothing");
        // Now release the last member f1: sole-owner NvImageHeap parks (heap, wf1) resident in g_rh
        mtl_tex_release(&f1); mtl_alias_drop_pool(&pool); settle();
        CHECK(wf1 && wfh && waiting() == 1 && resident(wf1) && atomic_load(&g_image_heap_n) == hn0 - 1,
              "retiring the sole remaining family member parks its texture resident in g_rh and releases NvImageHeap");
        // Next matching resolution family reuses wf1 directly with zero residency adds
        uint64_t tr0 = atomic_load(&g_rh_tex_reused), add0 = atomic_load(&g_res_add_seq);
        tex_t f3 = target(&pool, 95042, 12 << 20, 512, 512), f4 = target(&pool, 95043, 12 << 20, 384, 384);
        mtl_tex_init(&f3); mtl_tex_init(&f4);
        {
            id<MTLTexture> t3 = tex_mtl(&f3);
            CHECK(t3 && t3 == wf1 && t3.heap == wfh && objc_getAssociatedObject(t3, &g_image_heap_owner_key) != nil && objc_getAssociatedObject(t3, &g_rh_owner_key) == nil,
                  "next matching resolution family reuses the parked resident texture directly");
            CHECK(atomic_load(&g_rh_tex_reused) == tr0 + 1 && atomic_load(&g_res_add_seq) == add0,
                  "resident family reuse increments g_rh_tex_reused and adds nothing to the residency queue");
            CHECK(all_zero(t3), "reused resident family texture is cleared before use");
            t3 = nil;
        }
        mtl_tex_release(&f3); mtl_tex_release(&f4); mtl_alias_drop_pool(&pool); settle();
        rh_trim_all(&nt); settle();
        CHECK(!wf1 && !wfh, "trimming g_rh frees the parked family texture and heap");
    }
    {   // Multi-descriptor resident placed-texture slots (Wave 18, RH_TEX_SLOTS = 4): alternating descriptors share one heap
        // with zero residency adds on repeat hits, a 5th descriptor evicts the LRU slot 0, and rh_trim_all frees all slots.
        int nt = 0; rh_trim_all(&nt); settle();
        const unsigned ws[5] = {512, 504, 496, 488, 480};
        __weak id<MTLTexture> wt[5]; __weak id<MTLHeap> wh;
        // 1. Create and park D0, then D1 on the same heap
        tex_t d0 = target(&pool, 95050, 0, ws[0], 512); mtl_tex_init(&d0);
        @autoreleasepool { id<MTLTexture> t = tex_mtl(&d0); wt[0] = t; wh = t.heap; CHECK(t && t.heap, "multi-slot: D0 gets a recycled heap"); }
        mtl_tex_release(&d0); mtl_alias_drop_pool(&pool); settle();
        tex_t d1 = target(&pool, 95051, 4 << 20, ws[1], 512); mtl_tex_init(&d1);
        @autoreleasepool { id<MTLTexture> t = tex_mtl(&d1); wt[1] = t; CHECK(t && t.heap == wh && wt[0], "multi-slot: D1 reuses D0's heap while stashing D0 resident"); }
        mtl_tex_release(&d1); mtl_alias_drop_pool(&pool); settle();
        CHECK(waiting() == 1 && wt[0] && wt[1] && resident(wt[0]) && resident(wt[1]), "multi-slot: both D0 and D1 stay parked resident on one waiting heap");
        // 2. Alternate back to D0 and then D1: both hit resident with zero residency adds
        uint64_t tr0 = atomic_load(&g_rh_tex_reused), add0 = atomic_load(&g_res_add_seq);
        tex_t d0b = target(&pool, 95052, 8 << 20, ws[0], 512); mtl_tex_init(&d0b);
        @autoreleasepool { id<MTLTexture> t = tex_mtl(&d0b); CHECK(t && t == wt[0] && t.heap == wh, "multi-slot: alternating back to D0 reuses resident wt[0]"); }
        CHECK(atomic_load(&g_rh_tex_reused) == tr0 + 1 && atomic_load(&g_res_add_seq) == add0, "multi-slot: D0 hit adds nothing to the residency queue");
        mtl_tex_release(&d0b); mtl_alias_drop_pool(&pool); settle();
        tex_t d1b = target(&pool, 95053, 12 << 20, ws[1], 512); mtl_tex_init(&d1b);
        @autoreleasepool { id<MTLTexture> t = tex_mtl(&d1b); CHECK(t && t == wt[1] && t.heap == wh, "multi-slot: alternating back to D1 reuses resident wt[1]"); }
        CHECK(atomic_load(&g_rh_tex_reused) == tr0 + 2 && atomic_load(&g_res_add_seq) == add0, "multi-slot: D1 hit adds nothing to the residency queue");
        mtl_tex_release(&d1b); mtl_alias_drop_pool(&pool); settle();
        // Order on heap is now [D0 (LRU), D1 (MRU)]. Add D2 and D3 to fill all 4 slots.
        tex_t d2 = target(&pool, 95054, 16 << 20, ws[2], 512); mtl_tex_init(&d2);
        @autoreleasepool { id<MTLTexture> t = tex_mtl(&d2); wt[2] = t; CHECK(t && t.heap == wh, "multi-slot: D2 reuses the same heap"); }
        mtl_tex_release(&d2); mtl_alias_drop_pool(&pool); settle();
        tex_t d3 = target(&pool, 95055, 20 << 20, ws[3], 512); mtl_tex_init(&d3);
        @autoreleasepool { id<MTLTexture> t = tex_mtl(&d3); wt[3] = t; CHECK(t && t.heap == wh, "multi-slot: D3 reuses the same heap"); }
        mtl_tex_release(&d3); mtl_alias_drop_pool(&pool); settle();
        CHECK(waiting() == 1 && wt[0] && wt[1] && wt[2] && wt[3], "multi-slot: all 4 descriptors stay parked resident on one heap");
        // 3. 5th descriptor D4 evicts LRU slot 0 (D0) while keeping D1, D2, D3, D4
        tex_t d4 = target(&pool, 95056, 24 << 20, ws[4], 512); mtl_tex_init(&d4);
        @autoreleasepool { id<MTLTexture> t = tex_mtl(&d4); wt[4] = t; CHECK(t && t.heap == wh, "multi-slot: 5th descriptor D4 reuses the same heap"); }
        mtl_tex_release(&d4); mtl_alias_drop_pool(&pool); settle();
        CHECK(waiting() == 1 && !wt[0] && wt[1] && wt[2] && wt[3] && wt[4], "multi-slot: 5th descriptor evicts LRU slot 0 (D0) and keeps D1..D4 resident");
        // 4. rh_trim_all frees all 4 resident slots and the heap cleanly
        rh_trim_all(&nt); settle();
        CHECK(waiting() == 0 && !wt[1] && !wt[2] && !wt[3] && !wt[4] && !wh, "multi-slot: rh_trim_all frees all 4 parked textures and the heap");
    }
    mtl_sub_commit(); mtl_drain(); free(mem);
    printf("t_rt_recycle: %d checks, %d failed\n", checks, failed); return failed != 0;
} }
