// DM_NVN_LOSSY: lossy GPU compression for selected colour render targets (nvn_mtl.m lossy_why, lossy_pick, lossy_note, lossy_mode; NX18-X2.0 a20-audit-2026-11-29.md item 2).
// The rule first, as a pure function over descriptors: the one shape that qualifies (a large single-level 2D RGBA16F or sRGB 8-bit render target, private, never shader-writable,
// atomic or format-viewable, COMPRESSIBLE, in a CPU_NO_ACCESS pool) and every reason a texture stays lossless, one change at a time from it; linear 8-bit and RGB10A2 only with
// DM_NVN_LOSSY=2. Then the switch: unset or empty is on, 0 off, 2 the wider list, anything else off with a red line, read again after a second (a preset change in game). Then the
// host's own path (tex_mtl) on this GPU: a qualifying target is made lossy (half the memory of the lossless one), the same target with the switch off, a linear RGBA8 one, a small one,
// an IMAGE one and one in a CPU-visible pool are made lossless, and a lossy target that needs a different-format view is made again losslessly with its content (tex_upgrade_pfv).
// A GPU without lossy compression (Apple GPU family 7: M1) makes every target lossless. Run with MTL_DEBUG_LAYER=1: Metal's descriptor validation aborts on a lossy descriptor it refuses
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } else printf("ok: %s\n", label); } while (0)

static const uint32_t CNA = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED | NVN_MEMORY_POOL_FLAGS_COMPRESSIBLE;
static MTLTextureDescriptor *good(void) {   // the shape that qualifies
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:1920 height:1080 mipmapped:NO];
    d.storageMode = MTLStorageModePrivate; d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return d;
}
static int why(MTLTextureDescriptor *d) { return lossy_why(d, NVN_TEXTURE_FLAGS_COMPRESSIBLE, 1, CNA, 1, 1); }
static void set_mode(const char *v) { if (v) setenv("DM_NVN_LOSSY", v, 1); else unsetenv("DM_NVN_LOSSY"); atomic_store(&g_lossy_read_ns, 0); atomic_store(&g_lossy_mode, -1); }
static void make_in(tex_t *t, pool_t *pool, uint64_t serial, int format, unsigned w, unsigned h, uint32_t flags) {
    memset(t, 0, sizeof *t); t->magic = MAGIC('T', 'E', 'X', 0); t->serial = serial; t->pool = pool; t->off = (int64_t)(serial & 0xff) << 24;
    t->d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = format, .width = w, .height = h, .depth = 1, .levels = 1, .samples = 1, .flags = flags};
    mtl_tex_init(t);
}
static id<MTLTexture> made(tex_t *t) {   // through the host's own path, as a game's render target
    state_reset(); memset(&R, 0, sizeof R); mtl_sub_begin();
    id<MTLTexture> mt = tex_mtl(t);
    mtl_sub_commit(); mtl_drain();
    return mt;
}
static uint16_t f2h(float f) { __fp16 h = (__fp16)f; uint16_t u; memcpy(&u, &h, 2); return u; }

int main(void) { @autoreleasepool {
    setenv("DM_NVN_PCM", "0", 1);   // pass-as-compute off: its shader-writable usage would make the mid-size targets below lossless (that case is covered by the rule's usage checks)
    mtl_init();

    // The rule (lossy_why): the shape that qualifies, then each reason, one change at a time
    CHECK(why(good()) == LOSSY_YES, "a 1920x1080 RGBA16F render target, private, COMPRESSIBLE, in a CPU_NO_ACCESS pool: lossy");
    { MTLTextureDescriptor *d = good(); d.pixelFormat = MTLPixelFormatRGBA8Unorm_sRGB; CHECK(why(d) == LOSSY_YES, "sRGB RGBA8: lossy"); }
    { MTLTextureDescriptor *d = good(); d.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB; CHECK(why(d) == LOSSY_YES, "sRGB BGRA8: lossy"); }
    { MTLTextureDescriptor *d = good(); d.pixelFormat = MTLPixelFormatRGB10A2Unorm; CHECK(why(d) == LOSSY_FORMAT, "RGB10A2Unorm (normal/ID RT): lossless under DM_NVN_LOSSY=1"); }
    CHECK(lossy_why(good(), NVN_TEXTURE_FLAGS_COMPRESSIBLE, 1, CNA, 0, 1) == LOSSY_OFF, "DM_NVN_LOSSY=0: off");
    CHECK(lossy_why(good(), NVN_TEXTURE_FLAGS_COMPRESSIBLE, 1, CNA, 1, 0) == LOSSY_GPU, "a GPU without lossy compression: lossless");
    const MTLPixelFormat data[] = {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm, MTLPixelFormatRG11B10Float, MTLPixelFormatRGB9E5Float, MTLPixelFormatRGBA8Uint,
                                   MTLPixelFormatRGBA16Uint, MTLPixelFormatR32Uint, MTLPixelFormatRG32Uint, MTLPixelFormatR32Float, MTLPixelFormatRG16Float, MTLPixelFormatR16Float, MTLPixelFormatR8Unorm,
                                   MTLPixelFormatRGBA32Float, MTLPixelFormatRGBA16Unorm, MTLPixelFormatRGBA8Snorm, MTLPixelFormatBC1_RGBA};
    int fmt_ok = 1;
    for (size_t i = 0; i < sizeof data / sizeof *data; i++) { MTLTextureDescriptor *d = good(); d.pixelFormat = data[i]; fmt_ok &= why(d) == LOSSY_FORMAT; }
    CHECK(fmt_ok, "linear 8-bit, packed floats (RG11B10F and RGB9E5, which Metal refuses lossy), integer, one- and two-channel, 32-bit float, 16-bit unorm, snorm and BC formats: lossless");
    int deep_ok = 1;
    const MTLPixelFormat L1[] = {MTLPixelFormatDepth16Unorm, MTLPixelFormatDepth32Float, MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatStencil8};
    for (size_t i = 0; i < sizeof L1 / sizeof *L1; i++) {
        MTLTextureDescriptor *d = good(); d.pixelFormat = L1[i]; deep_ok &= why(d) == LOSSY_DEPTH; }
    CHECK(deep_ok, "depth and stencil: lossless");
    int wide_ok = 1;
    const MTLPixelFormat L2[] = {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGB10A2Unorm};
    for (size_t i = 0; i < sizeof L2 / sizeof *L2; i++) {
        MTLTextureDescriptor *d = good(); d.pixelFormat = L2[i]; wide_ok &= lossy_why(d, NVN_TEXTURE_FLAGS_COMPRESSIBLE, 1, CNA, 2, 1) == LOSSY_YES; }
    { MTLTextureDescriptor *d = good(); d.pixelFormat = MTLPixelFormatRG11B10Float; wide_ok &= lossy_why(d, NVN_TEXTURE_FLAGS_COMPRESSIBLE, 1, CNA, 2, 1) == LOSSY_FORMAT; }
    { MTLTextureDescriptor *d = good(); d.pixelFormat = MTLPixelFormatRGBA8Uint; wide_ok &= lossy_why(d, NVN_TEXTURE_FLAGS_COMPRESSIBLE, 1, CNA, 2, 1) == LOSSY_FORMAT; }
    CHECK(wide_ok, "DM_NVN_LOSSY=2: linear RGBA8, BGRA8 and RGB10A2 too, still no packed float or integer format");
    { MTLTextureDescriptor *d = good(); d.usage |= MTLTextureUsageShaderWrite; CHECK(why(d) == LOSSY_USAGE, "shader-writable: lossless"); }
    { MTLTextureDescriptor *d = good(); d.usage |= MTLTextureUsagePixelFormatView; CHECK(why(d) == LOSSY_USAGE, "format-view usage: lossless"); }
    { MTLTextureDescriptor *d = good(); d.usage |= MTLTextureUsageShaderWrite | MTLTextureUsageShaderAtomic; CHECK(why(d) == LOSSY_USAGE, "atomic usage: lossless"); }
    { MTLTextureDescriptor *d = good(); d.usage = MTLTextureUsageShaderRead; CHECK(why(d) == LOSSY_USAGE, "not a render target (sampled only): lossless"); }
    { MTLTextureDescriptor *d = good(); d.storageMode = MTLStorageModeShared; CHECK(why(d) == LOSSY_STORAGE, "shared storage: lossless"); }
    { MTLTextureDescriptor *d = good(); d.allowGPUOptimizedContents = NO; CHECK(why(d) == LOSSY_STORAGE, "GPU-optimised contents off: lossless"); }
    { MTLTextureDescriptor *d = good(); d.mipmapLevelCount = 2; CHECK(why(d) == LOSSY_SHAPE, "a mip chain (a reduction to one exposure value): lossless"); }
    { MTLTextureDescriptor *d = good(); d.textureType = MTLTextureType2DArray; d.arrayLength = 2; CHECK(why(d) == LOSSY_SHAPE, "an array: lossless"); }
    { MTLTextureDescriptor *d = good(); d.textureType = MTLTextureType2DMultisample; d.sampleCount = 4; CHECK(why(d) == LOSSY_SHAPE, "multisample: lossless"); }
    { MTLTextureDescriptor *d = good(); d.textureType = MTLTextureType3D; d.depth = 4; CHECK(why(d) == LOSSY_SHAPE, "3D: lossless"); }
    { MTLTextureDescriptor *d = good(); d.width = d.height = 255; CHECK(why(d) == LOSSY_SMALL, "255x255: lossless"); }
    { MTLTextureDescriptor *d = good(); d.width = d.height = 256; CHECK(why(d) == LOSSY_YES, "256x256: lossy"); }
    { MTLTextureDescriptor *d = good(); d.width = 4096; d.height = 32; CHECK(why(d) == LOSSY_SMALL, "4096x32 (a strip, a look-up target): lossless"); }
    { MTLTextureDescriptor *d = good(); d.width = 64; d.height = 64; d.usage |= MTLTextureUsageShaderWrite; CHECK(why(d) == LOSSY_SMALL, "64x64 with pcm ShaderWrite counts as small, not usage"); }
    int fl_ok = 1;
    const uint32_t L3[] = {NVN_TEXTURE_FLAGS_IMAGE, NVN_TEXTURE_FLAGS_DISPLAY, NVN_TEXTURE_FLAGS_VIDEO_DECODE, NVN_TEXTURE_FLAGS_LINEAR, NVN_TEXTURE_FLAGS_LINEAR_RENDER_TARGET, NVN_TEXTURE_FLAGS_SPARSE};
    for (size_t i = 0; i < sizeof L3 / sizeof *L3; i++)
        fl_ok &= lossy_why(good(), NVN_TEXTURE_FLAGS_COMPRESSIBLE | L3[i], 1, CNA, 1, 1) == LOSSY_FLAGS;
    CHECK(fl_ok, "an IMAGE (storage image), DISPLAY, VIDEO_DECODE, LINEAR, LINEAR_RENDER_TARGET or SPARSE texture: lossless");
    CHECK(lossy_why(good(), 0, 1, CNA, 1, 1) == LOSSY_NOCOMP, "without NVN's COMPRESSIBLE flag: lossless");
    CHECK(lossy_why(good(), NVN_TEXTURE_FLAGS_COMPRESSIBLE, 0, 0, 1, 1) == LOSSY_CPU, "no memory pool: lossless");
    CHECK(lossy_why(good(), NVN_TEXTURE_FLAGS_COMPRESSIBLE, 1, NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED, 1, 1) == LOSSY_CPU, "a pool the guest's CPU can read: lossless");

    // The switch (lossy_parse, lossy_mode): unset and empty on, 0 off, 2 wider, anything else off; read again after a second
    CHECK(lossy_parse(NULL) == 1 && lossy_parse("") == 1 && lossy_parse("1") == 1 && lossy_parse("0") == 0 && lossy_parse("2") == 2, "unset or empty (a preset clearing it): on; 0 off; 1 on; 2 wider");
    CHECK(lossy_parse("3") < 0 && lossy_parse("on") < 0 && lossy_parse("01") < 0, "anything else: not taken");
    set_mode(NULL); CHECK(lossy_mode() == 1, "unset: on (Battery Saver and Balanced)");
    set_mode(""); CHECK(lossy_mode() == 1, "empty (the launcher's clear for another preset): on");
    set_mode("0"); CHECK(lossy_mode() == 0, "DM_NVN_LOSSY=0 (Quality): off");
    set_mode("junk"); CHECK(lossy_mode() == 0, "a bad value: off, with a red line");
    set_mode("1"); CHECK(lossy_mode() == 1, "DM_NVN_LOSSY=1: on");
    setenv("DM_NVN_LOSSY", "0", 1); CHECK(lossy_mode() == 1, "a change within the second: not read yet");
    atomic_store(&g_lossy_read_ns, 0); CHECK(lossy_mode() == 0, "a second later: the in-game menu's preset change taken");

    // The host's own path on this GPU
    pool_t lp = {.magic = MAGIC('P', 'O', 'O', 'L'), .flags = CNA};
    pool_t vis = {.magic = MAGIC('P', 'O', 'O', 'L'), .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    const uint32_t C = NVN_TEXTURE_FLAGS_COMPRESSIBLE;
    if (!lossy_gpu()) printf("note: %s has no lossy compression (Apple GPU family 8): the device cases check that every target stays lossless\n", g_dev.name.UTF8String);
    set_mode(NULL);
    uint64_t yes0 = atomic_load(&g_lossy_n[LOSSY_YES]);
    tex_t a; make_in(&a, &lp, 99801, NVN_FORMAT_RGBA16F, 1920, 1080, C); id<MTLTexture> ta = made(&a);
    tex_t ref; make_in(&ref, &lp, 99802, NVN_FORMAT_RGBA16F, 1920, 1080, C); set_mode("0"); id<MTLTexture> tr = made(&ref); set_mode(NULL);
    if (lossy_gpu()) {
        CHECK(ta && ta.compressionType == MTLTextureCompressionTypeLossy && atomic_load(&g_lossy_n[LOSSY_YES]) == yes0 + 1, "tex_mtl: a 1920x1080 RGBA16F COMPRESSIBLE target of a CPU_NO_ACCESS pool is made lossy and counted");
        CHECK(tr && tr.compressionType == MTLTextureCompressionTypeLossless, "the same target with DM_NVN_LOSSY=0: lossless");
        CHECK(ta.allocatedSize * 10 <= tr.allocatedSize * 6, "the lossy one takes at most 60 % of the lossless one's memory");
        printf("note: 1920x1080 RGBA16F lossy %llu KB, lossless %llu KB\n", (unsigned long long)(ta.allocatedSize >> 10), (unsigned long long)(tr.allocatedSize >> 10));
    } else CHECK(ta && tr && ta.compressionType == MTLTextureCompressionTypeLossless && tr.compressionType == MTLTextureCompressionTypeLossless, "no lossy compression on this GPU: lossless");
    tex_t s8; make_in(&s8, &lp, 99803, NVN_FORMAT_RGBA8_SRGB, 1280, 720, C); id<MTLTexture> ts8 = made(&s8);
    CHECK(ts8 && ts8.compressionType == (lossy_gpu() ? MTLTextureCompressionTypeLossy : MTLTextureCompressionTypeLossless), "an sRGB RGBA8 target: lossy where the GPU has it");
    tex_t r10; make_in(&r10, &lp, 99813, NVN_FORMAT_RGB10A2, 1280, 720, C); id<MTLTexture> tr10 = made(&r10);
    CHECK(tr10 && tr10.compressionType == MTLTextureCompressionTypeLossless, "an RGB10A2 target (where games keep normals/IDs): lossless under DM_NVN_LOSSY=1");
    tex_t l8; make_in(&l8, &lp, 99804, NVN_FORMAT_RGBA8, 1280, 720, C); id<MTLTexture> tl8 = made(&l8);
    CHECK(tl8 && tl8.compressionType == MTLTextureCompressionTypeLossless, "a linear RGBA8 target (where games keep data): lossless");
    tex_t sm; make_in(&sm, &lp, 99805, NVN_FORMAT_RGBA16F, 64, 64, C); id<MTLTexture> tsm = made(&sm);
    CHECK(tsm && tsm.compressionType == MTLTextureCompressionTypeLossless, "a 64x64 RGBA16F target: lossless");
    tex_t im; make_in(&im, &lp, 99806, NVN_FORMAT_RGBA16F, 1920, 1080, C | NVN_TEXTURE_FLAGS_IMAGE); id<MTLTexture> tim = made(&im);
    if (lossy_gpu()) {
        CHECK(tim && tim.compressionType == MTLTextureCompressionTypeLossy && !(tim.usage & MTLTextureUsageShaderWrite), "an IMAGE target (DM_NVN_LOSSY_IMG=1): lossy until first image write");
        // Verify Metal accepts a read-only image bind (access::read) on a lossy texture under MTL_DEBUG_LAYER=1
        NSError *rerr = nil;
        id<MTLLibrary> rlib = t4_lib(@"#include <metal_stdlib>\nusing namespace metal;\nkernel void rd(texture2d<float, access::read> t [[texture(0)]], device float4 *out [[buffer(0)]]) { *out = t.read(uint2(0, 0)); }\n", nil, &rerr);
        id<MTLComputePipelineState> rps = rlib ? t4_cps(t4_fn(rlib, @"rd"), &rerr) : nil;
        id<MTLBuffer> rout = [g_dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
        T4 *rcb = t4_begin(); id<MTL4ComputeCommandEncoder> rce = t4_compute(rcb);
        [rce setComputePipelineState:t4_keep(rcb, rps)]; t4_tex(rcb, rce, T4_CS, tim, 0); t4_buf(rcb, rce, T4_CS, rout, 0, 0);
        [rce dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)]; t4_end(rcb, rce); t4_wait(rcb);
        CHECK(rcb->status == MTLCommandBufferStatusCompleted, "read-only image shader (access::read) reads a lossy texture cleanly");
        // Simulate first image write (image_prepare_): lossy_img_note + tex_upgrade makes it lossless + ShaderWrite, and sticky learning keeps recreations lossless
        lossy_img_note(&im);
        state_reset(); memset(&R, 0, sizeof R); mtl_sub_begin();
        id<MTLTexture> tim_up = tex_upgrade(&im, tim, img_usage(&im, tim.pixelFormat), tim.pixelFormat);
        mtl_sub_commit(); mtl_drain();
        CHECK(tim_up && tim_up != tim && tim_up.compressionType == MTLTextureCompressionTypeLossless && (tim_up.usage & MTLTextureUsageShaderWrite), "first image write upgrades lossy IMAGE target to lossless + ShaderWrite");
        tex_t im2; make_in(&im2, &lp, 99814, NVN_FORMAT_RGBA16F, 1920, 1080, C | NVN_TEXTURE_FLAGS_IMAGE); im2.off = im.off; mtl_tex_init(&im2);
        // Drop old alias so im2 creates fresh storage at the same (pool, off, format)
        mtl_tex_release(&im); mtl_drain();
        id<MTLTexture> tim2 = made(&im2);
        CHECK(tim2 && tim2.compressionType == MTLTextureCompressionTypeLossless && (tim2.usage & MTLTextureUsageShaderWrite), "sticky lossy_img_seen: recreated target at same (pool, off, format) starts lossless + ShaderWrite");
        lossy_img_forget_pool(&lp);
    } else CHECK(tim && tim.compressionType == MTLTextureCompressionTypeLossless && (tim.usage & MTLTextureUsageShaderWrite), "an IMAGE target without lossy GPU: lossless + ShaderWrite");
    // DM_NVN_LOSSY_IMG=0 opt-out keeps NVN_TEXTURE_FLAGS_IMAGE lossless + ShaderWrite from creation
    atomic_store(&g_lossy_img_defer, 0);
    tex_t im0; make_in(&im0, &lp, 99815, NVN_FORMAT_RGBA16F, 1920, 1080, C | NVN_TEXTURE_FLAGS_IMAGE); id<MTLTexture> tim0 = made(&im0);
    CHECK(tim0 && tim0.compressionType == MTLTextureCompressionTypeLossless && (tim0.usage & MTLTextureUsageShaderWrite), "DM_NVN_LOSSY_IMG=0: IMAGE target stays lossless + ShaderWrite");
    atomic_store(&g_lossy_img_defer, 1);
    tex_t cv; make_in(&cv, &vis, 99807, NVN_FORMAT_RGBA16F, 1920, 1080, C); id<MTLTexture> tcv = made(&cv);
    CHECK(tcv && tcv.compressionType == MTLTextureCompressionTypeLossless, "a target in a CPU-visible pool: lossless");
    tex_t nc; make_in(&nc, &lp, 99808, NVN_FORMAT_RGBA16F, 1920, 1080, 0); id<MTLTexture> tnc = made(&nc);
    CHECK(tnc && tnc.compressionType == MTLTextureCompressionTypeLossless, "a target without COMPRESSIBLE: lossless");
    tex_t w2; make_in(&w2, &lp, 99809, NVN_FORMAT_RGBA8, 1280, 720, C); set_mode("2"); id<MTLTexture> tw2 = made(&w2); set_mode(NULL);
    CHECK(tw2 && tw2.compressionType == (lossy_gpu() ? MTLTextureCompressionTypeLossy : MTLTextureCompressionTypeLossless), "DM_NVN_LOSSY=2: a linear RGBA8 target lossy where the GPU has it");

    // A lossy target that needs a different-format view: made again losslessly (tex_upgrade), with its content (a clear, which lossy blocks keep exactly)
    if (lossy_gpu() && ta) {
        T4 *cb = t4_begin();
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new]; rp.colorAttachments[0].texture = ta; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore; rp.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.5, 0.75, 1);
        t4_end(cb, t4_pass(cb, rp)); t4_wait(cb);
        state_reset(); memset(&R, 0, sizeof R); mtl_sub_begin();
        id<MTLTexture> up = tex_upgrade_pfv(&a, ta, MTLPixelFormatRG32Uint);
        mtl_sub_commit(); mtl_drain();
        CHECK(up && up != ta && up.compressionType == MTLTextureCompressionTypeLossless && (up.usage & MTLTextureUsagePixelFormatView), "the format-view upgrade of a lossy target: a lossless texture with the usage");
        CHECK(made(&a) == up, "the serial resolves to the upgraded one");
        id<MTLBuffer> b = [g_dev newBufferWithLength:8 options:MTLResourceStorageModeShared];
        cb = t4_begin(); id<MTL4ComputeCommandEncoder> be = t4_copy(cb); t4_use(cb, up); t4_use(cb, b);
        [be copyFromTexture:up sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(700, 500, 0) sourceSize:MTLSizeMake(1, 1, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:8 destinationBytesPerImage:8];
        t4_end(cb, be); t4_wait(cb);
        const uint16_t *h = b.contents;
        CHECK(h[0] == f2h(0.25f) && h[1] == f2h(0.5f) && h[2] == f2h(0.75f) && h[3] == f2h(1), "its content came over exactly");
        // The DLSS path (dlss_eval) asks for usage the lossy target already has, only to drop the compression: the remake is lossless with the same usage
        tex_t d2; make_in(&d2, &lp, 99811, NVN_FORMAT_RGBA16F, 1920, 1080, C); id<MTLTexture> td2 = made(&d2);
        if (td2 && td2.compressionType == MTLTextureCompressionTypeLossy) {
            MTLTextureUsage have = td2.usage & (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
            state_reset(); memset(&R, 0, sizeof R); mtl_sub_begin();
            id<MTLTexture> u2 = tex_upgrade(&d2, td2, have, td2.pixelFormat);
            mtl_sub_commit(); mtl_drain();
            CHECK(u2 && u2 != td2 && u2.compressionType == MTLTextureCompressionTypeLossless && (u2.usage & have) == have && !(u2.usage & MTLTextureUsagePixelFormatView), "made lossless for MetalFX: a lossless texture, no usage added");
        } else CHECK(0, "a second qualifying target is lossy");
    }
    uint64_t seen = atomic_load(&g_lossy_seen); lossy_counts_line(seen);
    CHECK(seen >= 9 && atomic_load(&g_lossy_n[LOSSY_SMALL]) >= 1 && atomic_load(&g_lossy_n[LOSSY_FLAGS]) >= 1 && atomic_load(&g_lossy_n[LOSSY_FORMAT]) >= 1 && atomic_load(&g_lossy_n[LOSSY_CPU]) >= 1 && atomic_load(&g_lossy_n[LOSSY_NOCOMP]) >= 1, "the counts by reason (DM_NVN_LOSSY_IMG=0 IMAGE target counts as NVN flags)");

    // A GPU without it (an M1 Mac): every target lossless
    atomic_store(&g_lossy_gpu, 0);
    tex_t m1; make_in(&m1, &lp, 99810, NVN_FORMAT_RGBA16F, 1920, 1080, C); id<MTLTexture> tm1 = made(&m1);
    CHECK(tm1 && tm1.compressionType == MTLTextureCompressionTypeLossless && atomic_load(&g_lossy_n[LOSSY_GPU]) >= 1, "a GPU without lossy compression: the qualifying target lossless, counted as GPU");

    // Wave 4A: DRS resolution family (image_texture) lossy compression + mid-run preset toggle consistency
    atomic_store(&g_lossy_gpu, -1);
    if (lossy_gpu()) {
        set_mode("1");
        uint8_t dummy_mem[64] = {0};
        pool_t fp = {.magic = MAGIC('P', 'O', 'O', 'L'), .flags = CNA, .mem = dummy_mem, .size = 64ull << 20};
        tex_t f1600 = {0}, f1280 = {0}, f960 = {0}, ref1600;
        f1600.magic = f1280.magic = f960.magic = MAGIC('T', 'E', 'X', 0);
        f1600.serial = 99820; f1280.serial = 99821; f960.serial = 99822;
        f1600.pool = f1280.pool = f960.pool = &fp; f1600.off = f1280.off = f960.off = 0;
        f1600.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA16F, .width = 1600, .height = 900, .depth = 1, .levels = 1, .samples = 1, .flags = C};
        f1280.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA16F, .width = 1280, .height = 720, .depth = 1, .levels = 1, .samples = 1, .flags = C};
        f960.d  = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA16F, .width = 960,  .height = 540, .depth = 1, .levels = 1, .samples = 1, .flags = C};
        mtl_tex_init(&f1600); mtl_tex_init(&f1280); mtl_tex_init(&f960);
        id<MTLTexture> tf1600 = made(&f1600), tf1280 = made(&f1280);
        CHECK(tf1600 && tf1280 && tf1600.heap && tf1600.heap == tf1280.heap, "DRS family: 1600x900 and 1280x720 share one placement heap");
        CHECK(tf1600 && tf1600.compressionType == MTLTextureCompressionTypeLossy && tf1280 && tf1280.compressionType == MTLTextureCompressionTypeLossy, "DRS family: both members are lossy");
        // Compare against a lossless standalone 1600x900 RGBA16F target
        set_mode("0");
        make_in(&ref1600, &lp, 99823, NVN_FORMAT_RGBA16F, 1600, 900, C); id<MTLTexture> tref1600 = made(&ref1600);
        CHECK(tf1600 && tref1600 && tf1600.heap.size * 10 <= tref1600.allocatedSize * 6 + (4u << 20), "DRS lossy family heap uses <= 60% of lossless memory (+slack)");
        // Mid-run DM_NVN_LOSSY=0 toggle: a new member joining the existing lossy family inherits owner->lossy cleanly
        id<MTLTexture> tf960 = made(&f960);
        CHECK(tf960 && tf960.heap == tf1600.heap && tf960.compressionType == MTLTextureCompressionTypeLossy, "DRS family: new member after DM_NVN_LOSSY=0 inherits existing heap's lossy state");
        set_mode("1");
        // DRS resolution family with NVN_TEXTURE_FLAGS_IMAGE (Nintendo nn::gfx default): shares one 50% lossy heap until image_prepare_ writes it
        tex_t fi1440 = {0}, fi960 = {0};
        fi1440.magic = fi960.magic = MAGIC('T', 'E', 'X', 0);
        fi1440.serial = 99824; fi960.serial = 99825;
        fi1440.pool = fi960.pool = &fp; fi1440.off = fi960.off = 16ull << 20;
        fi1440.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA16F, .width = 1440, .height = 810, .depth = 1, .levels = 1, .samples = 1, .flags = C | NVN_TEXTURE_FLAGS_IMAGE};
        fi960.d  = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA16F, .width = 960,  .height = 540, .depth = 1, .levels = 1, .samples = 1, .flags = C | NVN_TEXTURE_FLAGS_IMAGE};
        mtl_tex_init(&fi1440); mtl_tex_init(&fi960);
        id<MTLTexture> tfi1440 = made(&fi1440), tfi960 = made(&fi960);
        CHECK(tfi1440 && tfi960 && tfi1440.heap && tfi1440.heap == tfi960.heap && tfi1440.compressionType == MTLTextureCompressionTypeLossy && tfi960.compressionType == MTLTextureCompressionTypeLossy, "DRS IMAGE family: 1440x810 and 960x540 share one 50% lossy placement heap");
        // Mid-res DRS / half-res RTs (>= LOSSY_MIN_PX = 65536 px) prefer lossy compression over pcm ShaderWrite, and large lossless RTs (RG11B10F / RGBA8) with IMAGE defer ShaderWrite to keep lossless compression
        tex_t mid_f16; make_in(&mid_f16, &lp, 99826, NVN_FORMAT_RGBA16F, 640, 360, C | NVN_TEXTURE_FLAGS_IMAGE);
        MTLTextureDescriptor *md = tex_desc(&mid_f16, 0);
        CHECK(md && lossy_prefers_over_pcm_px(&mid_f16, md, 640ull * 360ull), "640x360 RGBA16F IMAGE RT prefers 50% lossy compression over pcm ShaderWrite");
        tex_t mid256_f16; make_in(&mid256_f16, &lp, 99827, NVN_FORMAT_RGBA16F, 256, 256, C);
        MTLTextureDescriptor *sd256 = tex_desc(&mid256_f16, 0);
        CHECK(sd256 && lossy_prefers_over_pcm_px(&mid256_f16, sd256, 256ull * 256ull), "256x256 RGBA16F RT meets lossy_pcm_min_px (65536) and prefers 50% lossy compression");
        tex_t small_f16; make_in(&small_f16, &lp, 99829, NVN_FORMAT_RGBA16F, 128, 128, C);
        MTLTextureDescriptor *sd = tex_desc(&small_f16, 0);
        CHECK(sd && !lossy_prefers_over_pcm_px(&small_f16, sd, 128ull * 128ull), "128x128 RGBA16F RT stays below lossy_pcm_min_px so small pass-as-compute passes keep ShaderWrite");
        tex_t hdr_im; make_in(&hdr_im, &lp, 99828, NVN_FORMAT_R11G11B10F, 1280, 720, C | NVN_TEXTURE_FLAGS_IMAGE);
        id<MTLTexture> thdr = made(&hdr_im);
        CHECK(thdr && thdr.compressionType == MTLTextureCompressionTypeLossless && !(thdr.usage & MTLTextureUsageShaderWrite), "1280x720 RG11B10F IMAGE RT defers ShaderWrite to keep lossless GPU compression");
        set_mode(NULL);
    }

    printf("t_lossy: %d checks, %d failed\n", checks, failed);
    return failed != 0;
}}
