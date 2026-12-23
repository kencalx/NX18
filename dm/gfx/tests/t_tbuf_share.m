// Buffer textures share one view by storage (nvn_mtl.m tex_mtl_, tex_buffer, tbuf_usage; upstream NXNative 0929dd69e, MIT): texture objects made again over the same range of a
// pool with the same description, as Unreal does every frame (FINAL FANTASY RESONANCE added and removed about 79,000 views every 300 frames on an iPhone), resolve to one view,
// which the residency set holds once; it is made with every usage it can take, so an image object and a plain one share it; another range or format makes its own; an RGBA8 one
// (BGRA8 storage takes read only) is made too. make GAME=<id> t_tbuf_share
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } else printf("PASS: %s\n", label); } while (0)
enum { POOL = 1 << 20, W = 256 };
static tex_t buffer_texture(pool_t *pool, uint64_t off, uint64_t serial, uint32_t format, uint32_t flags) {
    tex_t t = {.magic = MAGIC('T','E','X',0), .serial = serial, .pool = pool, .mem = pool->mem + off, .off = (int64_t)off};
    t.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_BUFFER, .format = format, .flags = flags, .width = W, .height = 1, .depth = 1, .levels = 1, .samples = 1};
    nvn_tex_layout(&t.d, &t.L); mtl_tex_init(&t);
    return t;
}
static unsigned in_set(void) { res_mu_lock(); unsigned n = (unsigned)g_res_objects.count; res_mu_unlock(); return n; }
int main(void) { @autoreleasepool {
    setvbuf(stdout, NULL, _IONBF, 0);
    mtl_init(); mtl_sub_begin();
    uint8_t *mem; if (posix_memalign((void **)&mem, (size_t)getpagesize(), POOL)) abort();
    memset(mem, 0, POOL); mtl_pool_add(mem, POOL);
    pool_t pool = {.magic = MAGIC('P','O','O','L'), .mem = mem, .size = POOL, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    tex_t a = buffer_texture(&pool, 0x1000, 997001, NVN_FORMAT_R32UI, 0);
    id<MTLTexture> va = tex_mtl(&a);
    CHECK(va && va.textureType == MTLTextureTypeTextureBuffer, "a buffer texture resolves to a texture-buffer view");
    // tbuf_usage asks for the atomic usage too for R32 integer formats; Metal does not keep it on a texture-buffer view (usage 0x13 on an M4 Max), as upstream's view had it
    CHECK(va && (va.usage & MTLTextureUsageShaderWrite) && (va.usage & MTLTextureUsagePixelFormatView), "made with write and format-view usage, whatever its IMAGE flag");
    unsigned n0 = in_set();
    // Unreal's way: a new object over the same range every frame
    int same = 1;
    for (int i = 0; i < 64; i++) { tex_t b = buffer_texture(&pool, 0x1000, 997100 + (uint64_t)i, NVN_FORMAT_R32UI, i & 1 ? NVN_TEXTURE_FLAGS_IMAGE : 0); same &= tex_mtl(&b) == va; mtl_tex_release(&b); }
    CHECK(same, "64 objects made again over the same range, image ones among them, resolve to the same view");
    CHECK(in_set() == n0, "and add nothing to the residency set");
    tex_t c = buffer_texture(&pool, 0x2000, 997200, NVN_FORMAT_R32UI, 0), f = buffer_texture(&pool, 0x1000, 997201, NVN_FORMAT_R32F, 0);
    id<MTLTexture> vc = tex_mtl(&c), vf = tex_mtl(&f);
    CHECK(vc && vc != va && vf && vf != va && vf.pixelFormat == MTLPixelFormatR32Float, "another range or another format makes its own view");
    tex_t g = buffer_texture(&pool, 0x4000, 997202, NVN_FORMAT_BGRA8, 0);
    id<MTLTexture> vg = tex_mtl(&g);
    CHECK(!vg || !(vg.usage & MTLTextureUsageShaderWrite), "a BGRA8 view takes read usage only (Metal makes no writable BGRA8Unorm texture buffer)");

    // Regression 1: zero-copy buffer-texture views own 0 dedicated VRAM bytes and are skipped by shared_idle_locked_ex
    // (must not report backing pool size as freed MB or consume the trim eviction budget).
    CHECK(rh_tex_bytes(va, 0) == 0, "rh_tex_bytes returns 0 for a zero-copy buffer texture view");
    mtl_tex_release(&a);
    {
        uint64_t si_bytes = 999;
        smu_lock();
        uint32_t evicted = shared_idle_locked_ex(2, 0, 1024, 1, g_fence + 1, NULL, &si_bytes);
        smu_unlock();
        CHECK(evicted == 0 && si_bytes == 0, "shared_idle_locked_ex skips zero-copy buffer texture views and reports 0 bytes");
    }

    // Regression 2: pool_buffer_view shares one NvTbufFloatView per base across descriptor retire/drop cycles
    // and retires it from g_res_objects cleanly when the base texture is dropped.
    {
        tex_t pbt = buffer_texture(&pool, 0x6000, 997300, NVN_FORMAT_R32UI, 0);
        mtl_reg_tex(10, &pbt, NULL);
        id<MTLTexture> vbase = tex_mtl(&pbt);
        unsigned before_pbv = in_set();
        uint64_t rid1 = 0, rid2 = 0;
        rmu_lock();
        id<MTLTexture> fv1 = pool_buffer_view(10, vbase, NVN_DPF_FLOAT, &rid1);
        treg_drop_views(&g_treg[10]);
        id<MTLTexture> fv2 = pool_buffer_view(10, vbase, NVN_DPF_FLOAT, &rid2);
        treg_drop_views(&g_treg[10]);
        rmu_unlock();
        CHECK(fv1 && fv1 == fv2 && rid1 == rid2 && fv1.pixelFormat == MTLPixelFormatR32Float,
              "pool_buffer_view shares one resident float reinterpret view across descriptor drops");
        CHECK(in_set() == before_pbv + 1, "pool_buffer_view adds the float view to g_res_objects exactly once");
        // Clear local strong refs before testing alias_put / pool finalize teardown.
        fv1 = nil; fv2 = nil; vbase = nil;
        mtl_tex_release(&pbt);
    }

    // Regression 3: alias_put overwriting an existing key retires the displaced view (and its NvTbufFloatView) from g_res_objects.
    {
        tex_t rep = buffer_texture(&pool, 0x8000, 997400, NVN_FORMAT_R32UI, 0);
        id<MTLTexture> v1 = tex_mtl(&rep);
        mtl_reg_tex(11, &rep, NULL);
        uint64_t r1 = 0;
        rmu_lock();
        (void)pool_buffer_view(11, v1, NVN_DPF_FLOAT, &r1);
        treg_drop_views(&g_treg[11]);
        rmu_unlock();
        mtl_tex_release(&rep);
        unsigned n_before_rep = in_set();
        // Overwrite the same alias_key with a fresh buffer texture view (as sparse_buf_tex_refresh does on run remap).
        id<MTLTexture> v2 = tex_buffer(&rep);
        res_add(v2);
        alias_key ak = tex_alias_key(&rep);
        smu_lock();
        alias_put(&ak, v2);
        smu_unlock();
        v1 = nil; v2 = nil;
        mtl_sub_commit();
        mtl_finish();
        defer_drain_wait();
        mtl_sub_begin();
        // Both v1 and its attached NvTbufFloatView left g_res_objects; only v2 remains (+1 - 2 = -1).
        CHECK(in_set() == n_before_rep - 1, "alias_put overwrite retires displaced buffer texture and its NvTbufFloatView from g_res_objects");
    }

    printf("t_tbuf_share: %d checks, %d failed\n", checks, failed); return failed != 0;
} }
