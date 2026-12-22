// The raw pool table (gmem_map) and storage the CPU cannot reach: a block-linear texture there keeps its content in a Metal texture of its own, so its address
// (nvnTextureGetTextureAddress) and a virtual pool's mapping over a physical pool put nothing into the table, and nothing wires that pool for the table's sake. A buffer, the pool's own
// address (before or after the mapping), a linear or buffer texture's address, and a texture address in CPU-visible storage still put the pool in. Pools of 256 MB or more wire in chunks
// (BIG_MIN) so a small binding in a 305 MB GPU-only physical pool does not wire all of it (docs/reference/memory.md).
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
#define CHECK(label, c) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } } while (0)
static int pool_resident(uint64_t a) { pthread_mutex_lock(&g_mu); int i = pool_find(a, 1), r = i >= 0 && (g_pools[i].res || g_pools[i].gbuf_res); pthread_mutex_unlock(&g_mu); return r; }
static int in_table(uint64_t b) {
    id<MTLBuffer> t = gmem_map_at(1); const uint8_t *e = (const uint8_t *)t.contents;   // the current table: NX 18 keeps the one built earlier in a submission (DM_NVN_GMEM_KEEP), and this test opens none
    for (int k = 1; k < DMSH_GMEM_MAP_ENTRIES; k++) { uint64_t r[2]; memcpy(r, e + (size_t)k * DMSH_GMEM_MAP_ENTRY, sizeof r); if (r[0] <= b && b < r[1]) return 1; }
    return 0;
}
enum { LEN = 4u << 20, PHYS = 0x18c, VIRT_GPU = 0x2a1, CPU_POOL = 0x24, CPU_NONE = 0xa1 };
static uint8_t *pages(size_t sz) { uint8_t *m = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0); if (m == MAP_FAILED) abort(); return m; }
static void pool_init_sz(pool_t *p, uint8_t *mem, size_t sz, uint32_t flags) { pool_builder_t pb = {.mem = mem, .size = sz, .flags = flags}; if (!h_nvnMemoryPoolInitialize((NVNmemoryPool *)p, (const NVNmemoryPoolBuilder *)&pb)) abort(); }
static void pool_init(pool_t *p, uint8_t *mem, uint32_t flags) { pool_init_sz(p, mem, LEN, flags); }
static void map_whole(pool_t *v, pool_t *phys) { map_req m = {.phys = (NVNmemoryPool *)phys, .size = LEN}; if (!h_nvnMemoryPoolMapVirtual((NVNmemoryPool *)v, 1, (const NVNmappingRequest *)&m)) abort(); }
static uint64_t tex_addr_target(pool_t *pool, int64_t off, int target, uint32_t tflags) {
    tex_t t; memset(&t, 0, sizeof t); t.magic = MAGIC('T', 'E', 'X', 0); t.pool = pool; t.off = off; t.mem = pool->mem + off;
    t.d.target = target; t.d.width = t.d.height = 256; t.d.flags = tflags; t.L.size = 256 * 256 * 4;
    return (uint64_t)h_nvnTextureGetTextureAddress((const NVNtexture *)&t);
}
static uint64_t tex_addr(pool_t *pool, int64_t off, uint32_t tflags) { return tex_addr_target(pool, off, NVN_TEXTURE_TARGET_2D, tflags); }
int main(void) { @autoreleasepool {
    mtl_init();
    {   // render targets in a GPU-only virtual pool over a physical pool, as Ocarina of Time keeps them
        uint8_t *m = pages(LEN); pool_t phys, virt; pool_init(&phys, m, PHYS); pool_init(&virt, NULL, VIRT_GPU); map_whole(&virt, &phys);
        CHECK("the virtual pool aliases the physical pool's pages", virt.mem == m);
        uint64_t a = tex_addr(&virt, 65536, 0);
        CHECK("the texture address is pool address + offset", a == (uint64_t)(uintptr_t)m + 65536);
        CHECK("neither the mapping nor a block-linear target's address puts the physical pool in the raw pool table", !in_table((uint64_t)(uintptr_t)m + 65536));
        CHECK("so nothing makes it resident", !pool_resident((uint64_t)(uintptr_t)m));
        tex_addr(&virt, 131072, NVN_TEXTURE_FLAGS_LINEAR);
        CHECK("a linear texture's address does: its bytes are its content", in_table((uint64_t)(uintptr_t)m + 131072) && pool_resident((uint64_t)(uintptr_t)m));
        h_nvnMemoryPoolFinalize((NVNmemoryPool *)&virt); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&phys);
    }
    {   // a buffer texture in a GPU-only virtual pool reads guest buffer bytes, so its address admits the pool
        uint8_t *m = pages(LEN); pool_t phys, virt; pool_init(&phys, m, PHYS); pool_init(&virt, NULL, VIRT_GPU); map_whole(&virt, &phys);
        tex_addr_target(&virt, 65536, NVN_TEXTURE_TARGET_BUFFER, 0);
        CHECK("a buffer texture's address puts the physical pool in the raw pool table", in_table((uint64_t)(uintptr_t)m + 65536) && pool_resident((uint64_t)(uintptr_t)m));
        h_nvnMemoryPoolFinalize((NVNmemoryPool *)&virt); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&phys);
    }
    {   // a buffer in the GPU-only virtual pool: Initialize alone (and Map) leaves it out; GetAddress puts it in
        uint8_t *m = pages(LEN); pool_t phys, virt; pool_init(&phys, m, PHYS); pool_init(&virt, NULL, VIRT_GPU); map_whole(&virt, &phys);
        CHECK("mapped alone, the pool stays out", !in_table((uint64_t)(uintptr_t)m + 4096));
        buf_builder_t bb = {.pool = &virt, .off = 8192, .size = 4096}; NVNbuffer buf;
        CHECK("a buffer initializes in it", h_nvnBufferInitialize(&buf, (const NVNbufferBuilder *)&bb));
        CHECK("BufferInitialize alone does not put the pool in the table", !in_table((uint64_t)(uintptr_t)m + 8192) && !pool_resident((uint64_t)(uintptr_t)m));
        NVNbufferAddress ba = h_nvnBufferGetAddress(&buf);
        CHECK("BufferGetAddress returns pool + offset and puts the pool in the table", ba == (NVNbufferAddress)(m + 8192) && in_table((uint64_t)(uintptr_t)m + 8192) && pool_resident((uint64_t)(uintptr_t)m));
        h_nvnBufferFinalize(&buf); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&virt); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&phys);
    }
    {   // GPU_NO_ACCESS pool: never admitted to the raw pool table even when GetBufferAddress / BufferGetAddress is called
        uint8_t *m = pages(LEN); pool_t cpu_only; pool_init(&cpu_only, m, NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_NO_ACCESS);
        NVNbufferAddress pa = h_nvnMemoryPoolGetBufferAddress((const NVNmemoryPool *)&cpu_only);
        buf_builder_t bb = {.pool = &cpu_only, .off = 4096, .size = 4096}; NVNbuffer buf;
        CHECK("GPU_NO_ACCESS buffer initializes", h_nvnBufferInitialize(&buf, (const NVNbufferBuilder *)&bb));
        NVNbufferAddress ba = h_nvnBufferGetAddress(&buf);
        CHECK("GPU_NO_ACCESS pool stays out of the raw pool table", pa == (NVNbufferAddress)m && ba == (NVNbufferAddress)(m + 4096) && !in_table((uint64_t)(uintptr_t)m + 4096) && !pool_resident((uint64_t)(uintptr_t)m));
        h_nvnBufferFinalize(&buf); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&cpu_only);
        munmap(m, LEN);
    }
    {   // the virtual pool's own address asked before its first mapping: vpool_taken locks it to sparse mode (vmode 2) so map_whole remaps the physical pages into the reserved range
        // instead of dropping it, keeping the handed-out address valid and in the raw pool table
        uint8_t *m = pages(LEN); pool_t phys, virt; pool_init(&phys, m, PHYS); pool_init(&virt, NULL, VIRT_GPU);
        uint64_t va = h_nvnMemoryPoolGetBufferAddress((const NVNmemoryPool *)&virt);
        map_whole(&virt, &phys);
        void *mb = NULL; uint64_t mo = 0;
        CHECK("an address given out before the mapping keeps the reserved range valid and in the raw pool table",
              va && virt.vmode == 2 && virt.mem == (uint8_t *)(uintptr_t)va && virt.asked && mtl_addr(va + 4096, 4096, &mb, &mo) && in_table(va + 4096));
        h_nvnMemoryPoolFinalize((NVNmemoryPool *)&virt); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&phys);
    }
    {   // a buffer address or texture initialized before a full-size MapVirtual also keeps the reserved range valid (e.g. FF7 Rebirth 0x10000 virtual pools)
        uint8_t *m = pages(LEN); pool_t phys, virt; pool_init(&phys, m, PHYS); pool_init(&virt, NULL, VIRT_GPU);
        buf_builder_t bb = {.pool = &virt, .off = 8192, .size = 4096}; NVNbuffer buf;
        CHECK("a buffer initializes in an unmapped virtual pool", h_nvnBufferInitialize(&buf, (const NVNbufferBuilder *)&bb));
        NVNbufferAddress ba = h_nvnBufferGetAddress(&buf);
        map_whole(&virt, &phys);
        void *mb = NULL; uint64_t mo = 0;
        CHECK("BufferGetAddress before full-size MapVirtual stays valid after mapping",
              ba && virt.vmode == 2 && ba == (NVNbufferAddress)(virt.mem + 8192) && mtl_addr(ba, 4096, &mb, &mo) && in_table(ba));
        h_nvnBufferFinalize(&buf); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&virt); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&phys);
    }
    {   // a buffer texture initialized in a virtual pool before full-size MapVirtual keeps its cached tex->mem valid
        uint8_t *m = pages(LEN); pool_t phys, virt; pool_init(&phys, m, PHYS); pool_init(&virt, NULL, VIRT_GPU);
        tex_builder_t tb; memset(&tb, 0, sizeof tb); tb.pool = &virt; tb.off = 4096; tb.d.target = NVN_TEXTURE_TARGET_BUFFER; tb.d.width = 256; tb.d.height = 1; tb.d.depth = 1; tb.d.format = NVN_FORMAT_RGBA32F;
        NVNtexture tex;
        CHECK("a buffer texture initializes in an unmapped virtual pool", h_nvnTextureInitialize(&tex, (const NVNtextureBuilder *)&tb));
        map_whole(&virt, &phys);
        const tex_t *tx = (const tex_t *)&tex; void *mb = NULL; uint64_t mo = 0;
        CHECK("TextureInitialize before full-size MapVirtual keeps tex->mem mapped",
              virt.vmode == 2 && tx->mem == virt.mem + 4096 && mtl_addr((uint64_t)(uintptr_t)tx->mem, 256 * 16, &mb, &mo));
        h_nvnTextureFinalize(&tex); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&virt); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&phys);
    }
    {   // plain pools
        uint8_t *a = pages(LEN), *b = pages(LEN); pool_t cpu, none; pool_init(&cpu, a, CPU_POOL); pool_init(&none, b, CPU_NONE);
        tex_addr(&cpu, 4096, 0);
        CHECK("a texture address in CPU-visible storage puts its pool in, as before", in_table((uint64_t)(uintptr_t)a + 4096));
        tex_addr(&none, 4096, 0);
        CHECK("a block-linear texture's address in a CPU_NO_ACCESS pool does not", !in_table((uint64_t)(uintptr_t)b + 4096) && !pool_resident((uint64_t)(uintptr_t)b));
        h_nvnMemoryPoolGetBufferAddress((const NVNmemoryPool *)&none);
        CHECK("the pool's own address does", in_table((uint64_t)(uintptr_t)b + 4096));
        h_nvnMemoryPoolFinalize((NVNmemoryPool *)&cpu); h_nvnMemoryPoolFinalize((NVNmemoryPool *)&none);
    }
    {   // 305 MB GPU-only physical pool (as Ocarina of Time's render-target pool): >= BIG_MIN (256 MB), so a 200 KB lookup wires only its chunk, not the whole pool
        const size_t sz = 305u << 20;
        uint8_t *m = pages(sz); pool_t phys; pool_init_sz(&phys, m, sz, PHYS);
        uint64_t base = (uint64_t)(uintptr_t)m;
        CHECK("a 305 MB pool is tracked in chunks (BIG_MIN <= 256 MB)", big_of(base) >= 0);
        void *mb = NULL; uint64_t mo = 0;
        CHECK("a 200 KB lookup resolves in one chunk", mtl_addr(base + (64u << 20), 200u << 10, &mb, &mo));
        CHECK("that chunk is smaller than the whole 305 MB pool", mb && ((__bridge id<MTLBuffer>)mb).length <= 2u * BIG_S);
        h_nvnMemoryPoolFinalize((NVNmemoryPool *)&phys);
        // Plain 305 MB GPU-accessible pool: a 64 KB BufferGetAddress wires only its 16 MiB chunk in gmem_map, not big_full (all 305 MB)
        pool_t big; pool_init_sz(&big, m, sz, CPU_POOL);
        buf_builder_t bb = {.pool = &big, .off = (ptrdiff_t)(128u << 20), .size = 64u << 10}; NVNbuffer buf;
        CHECK("a buffer in a 305 MB pool initializes", h_nvnBufferInitialize(&buf, (const NVNbufferBuilder *)&bb));
        CHECK("BufferGetAddress inside a 305 MB pool enters the raw table without wiring the whole pool", h_nvnBufferGetAddress(&buf) == (NVNbufferAddress)(base + (128u << 20)) && in_table(base + (128u << 20)) && !in_table(base + (200u << 20)));
        pthread_mutex_lock(&g_mu); int bi = big_of(base); int is_full = bi >= 0 && g_big[bi].full != 0; pthread_mutex_unlock(&g_mu);
        CHECK("big_full was not triggered by a sub-range BufferGetAddress", !is_full);
        if (gmem_span_on()) {
            pthread_mutex_lock(&g_mu);
            int bpi = pool_held(base + (128u << 20), 64u << 10);
            int bspan_ok = bpi >= 0 && !g_pools[bpi].res && g_pools[bpi].gbuf_res && g_pools[bpi].gbuf && g_pools[bpi].gbuf.length <= (64u << 10) + (uint64_t)getpagesize();
            pthread_mutex_unlock(&g_mu);
            CHECK("305 MB g_big sub-range BufferGetAddress trims chunk to gbuf instead of 32 MB", bspan_ok);
        }
        char cls[1200]; pool_res_classes(cls, sizeof cls);
        CHECK("U0 census reports addr/cpu_noacc/size breakdown", strstr(cls, "addr ") != NULL && strstr(cls, "cpu_noacc ") != NULL);
        h_nvnBufferFinalize(&buf);
        h_nvnMemoryPoolFinalize((NVNmemoryPool *)&big);
        munmap(m, sz);
    }
    {   // DM_NVN_GMEM_SPAN: mixed 8 MB (< BIG_MIN) asset pool with BufferGetAddress only on [0, 256 KB) wires a sub-range buffer instead of 8 MB, expands on new BufferGetAddress, and promotes to full buffer on direct mtl_addr
        const size_t sz = 8u << 20;
        uint8_t *m = pages(sz); pool_t mix; pool_init_sz(&mix, m, sz, CPU_POOL);
        uint64_t base = (uint64_t)(uintptr_t)m;
        CHECK("mtl_addr_known finds non-resident pool and caches in kn_memo", mtl_addr_known(base + 4096, 64) && mtl_addr_known(base + 8192, 64));
        buf_builder_t bb1 = {.pool = &mix, .off = 0, .size = 256u << 10}; NVNbuffer b1;
        CHECK("first buffer initializes in 8 MB mixed pool", h_nvnBufferInitialize(&b1, (const NVNbufferBuilder *)&bb1));
        CHECK("BufferGetAddress enters [0, 256 KB) in raw table (trimmed when DM_NVN_GMEM_SPAN=1)", h_nvnBufferGetAddress(&b1) == (NVNbufferAddress)base && in_table(base + 4096) && (gmem_span_on() ? !in_table(base + (4u << 20)) : in_table(base + (4u << 20))));
        pthread_mutex_lock(&g_mu);
        int pi = pool_find(base, 1);
        int span_ok = pi >= 0 && !g_pools[pi].res && g_pools[pi].gbuf_res && g_pools[pi].gbuf && g_pools[pi].gbuf.length <= (256u << 10) + (uint64_t)getpagesize();
        pthread_mutex_unlock(&g_mu);
        if (gmem_span_on()) {
            CHECK("U0 sub-range pool wires trimmed gbuf instead of whole 8 MB", span_ok);
            char cls[1200]; pool_res_classes(cls, sizeof cls);
            CHECK("U0 census reports span-trimmed count and saved MB", strstr(cls, "span-trimmed ") != NULL);
        }
        buf_builder_t bb2 = {.pool = &mix, .off = 256u << 10, .size = 768u << 10}; NVNbuffer b2;
        CHECK("second buffer initializes at [256 KB, 1 MB)", h_nvnBufferInitialize(&b2, (const NVNbufferBuilder *)&bb2));
        CHECK("expanding BufferGetAddress reaches [256 KB, 1 MB) in raw table", h_nvnBufferGetAddress(&b2) == (NVNbufferAddress)(base + (256u << 10)) && in_table(base + (512u << 10)) && (gmem_span_on() ? !in_table(base + (4u << 20)) : in_table(base + (4u << 20))));
        if (gmem_span_on()) {
            pthread_mutex_lock(&g_mu);
            int pi2 = pool_find(base, 1);
            int exp_ok = pi2 >= 0 && !g_pools[pi2].res && g_pools[pi2].gbuf_res && g_pools[pi2].gbuf && g_pools[pi2].gbuf.length <= (1u << 20) + (uint64_t)getpagesize();
            pthread_mutex_unlock(&g_mu);
            CHECK("expanded U0 sub-range stays trimmed well below 8 MB", exp_ok);
        }
        void *mb = NULL; uint64_t mo = 0;
        CHECK("direct mtl_addr promotes pool to full buffer", mtl_addr(base + (4u << 20), 64, &mb, &mo) && mb && ((__bridge id<MTLBuffer>)mb).length == sz);
        CHECK("mtl_addr_known hits lock-free pc_get after promotion", mtl_addr_known(base + (4u << 20), 64));
        pthread_mutex_lock(&g_mu);
        int pi3 = pool_find(base, 1);
        int prom_ok = pi3 >= 0 && g_pools[pi3].res && !g_pools[pi3].gbuf_res && !g_pools[pi3].gbuf;
        pthread_mutex_unlock(&g_mu);
        CHECK("promoted pool retired gbuf and set full res", prom_ok);
        CHECK("raw table now covers full promoted pool", in_table(base + (4u << 20)));
        h_nvnBufferFinalize(&b1); h_nvnBufferFinalize(&b2);
        h_nvnMemoryPoolFinalize((NVNmemoryPool *)&mix);
        mtl_pool_del(m);
        CHECK("mtl_addr_known returns 0 after pool deletion", !mtl_addr_known(base + 4096, 64));
        munmap(m, sz);
    }
    printf("t_gpu_only_addr: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
