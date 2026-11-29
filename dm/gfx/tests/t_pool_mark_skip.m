// Frames without pool read marks (nvn_mtl.m pm_tick, pm_pso, fn_off's FN_OFF_POOL_MARK; upstream c0fdbda57 part 1), on the GPU:
//   - fn_off / pso_build by mask: a pixel shader that declares the border corrections' and the marks' constants draws with each one live unless the mask names it (its colour says which ran,
//     its store says whether the mark ran); one that declares only the border constant is the same with or without FN_OFF_POOL_MARK; one that declares only the marks' constant has no
//     border variant (negative controls);
//   - pm_tick: the first frames keep the marks, then frames without them; a flip asks the draw for its pipeline again (g_pso_dirty); a streamed read (pm_warm) keeps them PM_WARM_FRAMES
//     frames; low headroom keeps them; a probe after PM_PROBE_NS; a second submission of a frame decides nothing new; no bitmap yet keeps them;
//   - pm_pso: neither pipeline made: nil, the key keeps the marks; the twin made: the twin, and the variant kicked to the background only within PM_KICKS a submission and while fewer than
//     PM_INFLIGHT wait to be built (none left waiting once it is); the variant
//     taken once built (into g_pso, the key without the marks, and its draw leaves the bitmap alone); a variant whose build failed leaves the twin for good, with no new kick.
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"

void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int g_checks, g_failed;
#define EXPECT_EQ(name, want, got) do { \
    long long w_ = (long long)(want), g_ = (long long)(got); g_checks++; \
    if (w_ != g_) { printf("%s: expected %lld, got %lld FAIL\n", name, w_, g_); g_failed++; } \
} while (0)
#define EXPECT_TRUE(name, condition) EXPECT_EQ(name, 1, !!(condition))

static NSString *const SRC = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "constant bool dm_border_off [[function_constant(216)]];\nconstant bool dm_border_live = !is_function_constant_defined(dm_border_off) || !dm_border_off;\n"
    "constant bool dm_pool_mark_off [[function_constant(218)]];\nconstant bool dm_pool_mark_live = !is_function_constant_defined(dm_pool_mark_off) || !dm_pool_mark_off;\n"
    "struct V { float4 p [[position]]; };\n"
    "vertex V vs(uint id [[vertex_id]]) { V o; float2 q = float2((id << 1) & 2, id & 2); o.p = float4(q * 2 - 1, 0.5, 1); return o; }\n"
    "fragment float4 fm(device uint *seen [[buffer(1)]]) { if (dm_pool_mark_live) seen[0] = 1; return float4(dm_border_live ? 1 : 0, dm_pool_mark_live ? 1 : 0, 0, 1); }\n"
    "fragment float4 fb(device uint *seen [[buffer(1)]]) { seen[0] = 2; return float4(dm_border_live ? 1 : 0, 1, 0, 1); }\n"
    "fragment float4 fo(device uint *seen [[buffer(1)]]) { if (dm_pool_mark_live) seen[0] = 1; return float4(1, dm_pool_mark_live ? 1 : 0, 0, 1); }\n";

static id<MTLTexture> g_rt; static id<MTLBuffer> g_seen;
// One full-screen triangle with ps into the 1x1 target: (red, green) of the pixel in bits 0-7 and 8-15, and the bitmap word in bits 16 and up
static uint32_t draw_one(id<MTLRenderPipelineState> ps) {
    if (!ps) return 0xffffffffu;
    *(uint32_t *)g_seen.contents = 0;
    T4 *cb = t4_begin();
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = g_rt; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTL4RenderCommandEncoder> en = t4_pass(cb, rp);
    [en setRenderPipelineState:t4_keep(cb, ps)]; t4_buf(cb, en, T4_FS, g_seen, 0, 1);
    [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    t4_end(cb, en);
    if (t4_wait(cb) != MTLCommandBufferStatusCompleted) return 0xfffffffeu;
    uint8_t px[4]; [g_rt getBytes:px bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
    return (uint32_t)px[0] | (uint32_t)px[1] << 8 | *(uint32_t *)g_seen.contents << 16;
}
static NvShader *shader(id<MTLLibrary> lib, NSString *name, int stage, const char *key) {
    NSError *e = nil; NvShader *s = [NvShader new]; snprintf(s->key, sizeof s->key, "%s", key); s->stage = stage;
    id<MTLFunction> f = [lib newFunctionWithName:name];
    s->fn = f.functionConstantsDictionary.count ? fn_spec(lib, name, [MTLFunctionConstantValues new], &e) : fn4_note(f, lib, name, nil);   // as shader_load notes them
    s->pmark = f.functionConstantsDictionary[@"dm_pool_mark_off"] != nil;
    return s;
}
static pso_key key_of(NvShader *vs, NvShader *fs) {
    state_reset(); uint32_t cf[8] = {MTLPixelFormatRGBA8Unorm};
    pso_key k; pso_key_fill(&k, vs, fs, cf, 0, 0, 1, 0); return k;
}

static void test_fn_off_masks(NvShader *vs, NvShader *fm, NvShader *fb, NvShader *fo) {
    struct { NvShader *fs; int off; uint32_t want; const char *what; } c[] = {
        {fm, 0, 255 | 255 << 8 | 1 << 16, "both constants, mask 0: corrections and marks live"},
        {fm, FN_OFF_BORDER, 0 | 255 << 8 | 1 << 16, "both constants, border off: the marks live"},
        {fm, FN_OFF_BORDER | FN_OFF_POOL_MARK, 0, "both constants, both off: no colour from either, the bitmap untouched"},
        {fm, FN_OFF_POOL_MARK, 255, "both constants, marks off alone: corrections live, the bitmap untouched"},
        {fb, FN_OFF_BORDER, 0 | 255 << 8 | 2 << 16, "border constant only, border off"},
        {fb, FN_OFF_BORDER | FN_OFF_POOL_MARK, 0 | 255 << 8 | 2 << 16, "border constant only: FN_OFF_POOL_MARK changes nothing (negative control)"},
        {fo, FN_OFF_BORDER, 255 | 255 << 8 | 1 << 16, "marks' constant only, border off: no border variant, the marks live (negative control)"},
        {fo, FN_OFF_BORDER | FN_OFF_POOL_MARK, 255, "marks' constant only, both off: the marks compiled out"},
    };
    for (size_t i = 0; i < sizeof c / sizeof c[0]; i++) {
        pso_key k = key_of(vs, c[i].fs); NSError *e = nil;
        id<MTLRenderPipelineState> ps = pso_build(pso_desc(&k, vs, c[i].fs, nil, 0), c[i].off, &e);
        if (!ps) printf("%s: %s\n", c[i].what, e.localizedDescription.UTF8String);
        EXPECT_EQ(c[i].what, c[i].want, draw_one(ps));
    }
    EXPECT_TRUE("fn_off: no variant of a function without the mask's constants", fn_off(fo->fn, FN_OFF_BORDER) == nil);
    EXPECT_TRUE("fn_off: one variant per mask", fn_off(fm->fn, FN_OFF_BORDER) != fn_off(fm->fn, FN_OFF_BORDER | FN_OFF_POOL_MARK));
    EXPECT_TRUE("fn_off: cached by descriptor and mask", fn_off(fm->fn, FN_OFF_BORDER | FN_OFF_POOL_MARK) == fn_off(fm->fn, FN_OFF_BORDER | FN_OFF_POOL_MARK));
    pso_key k = key_of(vs, fm); EXPECT_EQ("pso_off: the border bit alone", FN_OFF_BORDER, pso_off(&k));
    k.pool_mark_off = 1; EXPECT_EQ("pso_off: and the marks' bit", FN_OFF_BORDER | FN_OFF_POOL_MARK, pso_off(&k));
    k.border = 1; EXPECT_EQ("pso_off: the marks' bit alone", FN_OFF_POOL_MARK, pso_off(&k));
}

static void frame(uint64_t f) { atomic_store(&g_cur_frame, f); g_sub_serial++; pm_tick(); }
static void test_pm_tick(void) {
    g_pm_off = 0; g_pm_on_until = PM_START_FRAMES; g_pm_frame = ~0ull; g_pm_on_ns = 0; g_tu_low = 0;
    __strong id<MTLBuffer> keep = g_seen_buf; g_seen_buf = nil;
    frame(10); EXPECT_EQ("pm_tick: no bitmap yet, the marks kept", 0, g_pm_off);
    g_seen_buf = keep; if (!g_seen_buf) pool_seen_gpu();
    g_pm_frame = ~0ull; g_pm_on_until = 12; g_pm_on_ns = 0;
    for (uint64_t f = 11; f <= 12; f++) { frame(f); EXPECT_EQ("pm_tick: the first frames keep the marks", 0, g_pm_off); }
    g_pso_dirty = 0;
    frame(13); EXPECT_EQ("pm_tick: then a frame without them", 1, g_pm_off);
    EXPECT_EQ("pm_tick: the flip asks the draw for its pipeline again", 1, g_pso_dirty);
    g_pso_dirty = 0; frame(14); EXPECT_EQ("pm_tick: and the next", 1, g_pm_off); EXPECT_EQ("pm_tick: no flip, no new ask", 0, g_pso_dirty);
    uint64_t n_on = g_pm_on_n, n_off = g_pm_off_n;
    g_sub_serial++; pm_tick(); EXPECT_EQ("pm_tick: a second submission of the frame counts nothing", n_on + n_off, g_pm_on_n + g_pm_off_n);
    pm_warm(PM_WARM_FRAMES);   // frame 14 read a texture not made yet
    for (uint64_t f = 15; f <= 14 + PM_WARM_FRAMES; f++) { frame(f); EXPECT_EQ("pm_tick: frames after a streamed read keep the marks", 0, g_pm_off); }
    frame(15 + PM_WARM_FRAMES); EXPECT_EQ("pm_tick: then without them again", 1, g_pm_off);
    g_tu_low = 1; frame(16 + PM_WARM_FRAMES); EXPECT_EQ("pm_tick: low headroom keeps them", 0, g_pm_off);
    g_tu_low = 0; frame(17 + PM_WARM_FRAMES); EXPECT_EQ("pm_tick: and after it, a frame without them", 1, g_pm_off);
    usleep((useconds_t)(PM_PROBE_NS / 1000 + 20000));
    frame(18 + PM_WARM_FRAMES); EXPECT_EQ("pm_tick: a probe after PM_PROBE_NS keeps them", 0, g_pm_off);
    frame(19 + PM_WARM_FRAMES); EXPECT_EQ("pm_tick: and the frame after the probe is without", 1, g_pm_off);
}

static void test_pm_pso(NvShader *vs, NvShader *fm) {
    pso_key k = key_of(vs, fm), k1 = k; k1.pool_mark_off = 1; uint32_t hint = 0;
    g_pm_kicks = 0; g_pm_kick_sub = (uint32_t)g_sub_serial;
    pso_key t = k;
    EXPECT_TRUE("pm_pso: neither made: nil", pm_pso(&t, vs, fm, &hint) == nil);
    EXPECT_EQ("pm_pso: neither made: the key keeps the marks", 0, t.pool_mark_off);
    EXPECT_TRUE("pm_pso: neither made: nothing kicked", pso_pend_find(&k1) < 0);
    NSError *e = nil; id<MTLRenderPipelineState> twin = pso_build(pso_desc(&k, vs, fm, nil, 0), pso_off(&k), &e);
    EXPECT_TRUE("pm_pso: the twin builds", twin != nil);
    hm_put_id(&g_pso, &k, twin);
    g_pm_kicks = PM_KICKS; t = k;
    EXPECT_TRUE("pm_pso: the twin while the variant is not made", pm_pso(&t, vs, fm, &hint) == twin);
    EXPECT_TRUE("pm_pso: no kick past PM_KICKS a submission (negative control)", pso_pend_find(&k1) < 0);
    EXPECT_EQ("pm_pso: the twin's key keeps the marks", 0, t.pool_mark_off);
    g_pm_kicks = 0; atomic_store(&g_pm_inflight, PM_INFLIGHT); t = k;
    EXPECT_TRUE("pm_pso: the twin while PM_INFLIGHT variants wait", pm_pso(&t, vs, fm, &hint) == twin);
    EXPECT_TRUE("pm_pso: no kick past PM_INFLIGHT not built yet (negative control)", pso_pend_find(&k1) < 0);
    atomic_store(&g_pm_inflight, 0); g_pm_kicks = 0; t = k;
    EXPECT_TRUE("pm_pso: the twin again", pm_pso(&t, vs, fm, &hint) == twin);
    EXPECT_TRUE("pm_pso: the variant kicked", pso_pend_find(&k1) >= 0);
    EXPECT_EQ("pm_pso: one kick counted", 1, g_pm_kicks);
    __unsafe_unretained id<MTLRenderPipelineState> got = nil;
    for (int i = 0; i < 2000 && (!got || got == twin); i++) { t = k; got = pm_pso(&t, vs, fm, &hint); if (got == twin) usleep(5000); }
    EXPECT_TRUE("pm_pso: the variant taken once built", got && got != twin);
    EXPECT_EQ("pm_pso: its key without the marks", 1, t.pool_mark_off);
    EXPECT_TRUE("pm_pso: kept in g_pso", hm_get_id(&g_pso, &k1) == got);
    for (int i = 0; i < 400 && atomic_load(&g_pm_inflight); i++) usleep(5000);
    EXPECT_EQ("pm_pso: none waiting once built", 0, atomic_load(&g_pm_inflight));
    EXPECT_EQ("pm_pso: the variant draws without marks (border off: red 0, green 0, the bitmap untouched)", 0, draw_one(got));
    EXPECT_EQ("pm_pso: the twin draws with them", 255 << 8 | 1 << 16, draw_one(twin));
    t = k; EXPECT_TRUE("pm_pso: from g_pso after that", pm_pso(&t, vs, fm, &hint) == got);
    // a variant whose build failed: its slot done with no pipeline
    pso_key f0 = k; f0.samples = 4; pso_key f1 = f0; f1.pool_mark_off = 1;   // another key, for the failure alone
    hm_put_id(&g_pso, &f0, twin);
    pthread_mutex_lock(&g_pp_mu); uint32_t gen = 0; int slot = pso_pend_slot(&f1, 2, &gen); if (slot >= 0) { g_pp[slot].done = 1; g_pp[slot].ps = nil; } pthread_mutex_unlock(&g_pp_mu);
    EXPECT_TRUE("pm_pso: a failed slot", slot >= 0);
    t = f0; EXPECT_TRUE("pm_pso: a failed variant leaves the twin", pm_pso(&t, vs, fm, &hint) == twin);
    EXPECT_TRUE("pm_pso: noted as failed", hm_get_id(&g_pso_fail, &f1) != nil);
    g_pm_kicks = 0; t = f0; EXPECT_TRUE("pm_pso: the twin for good", pm_pso(&t, vs, fm, &hint) == twin);
    EXPECT_TRUE("pm_pso: and no new kick", pso_pend_find(&f1) < 0);
}

int main(void) { @autoreleasepool {
    setvbuf(stdout, NULL, _IONBF, 0);
    setenv("DM_PSO_ARCHIVE", "off", 1); setenv("DM_PSO_MANIFEST", "off", 1); unsetenv("DM_PSO_BUNDLE"); unsetenv("DM_NVN_POOL_MARK_SKIP");
    mtl_init(); pso4_init();
    NSError *e = nil; id<MTLLibrary> lib = [g_dev newLibraryWithSource:SRC options:nil error:&e];
    if (!lib) { printf("t_pool_mark_skip: the library did not compile: %s\n", e.localizedDescription.UTF8String); return 1; }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModeShared;
    g_rt = [g_dev newTextureWithDescriptor:td]; g_seen = [g_dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    NvShader *vs = shader(lib, @"vs", 0, "vs-pm"), *fm = shader(lib, @"fm", 1, "fm-pm"), *fb = shader(lib, @"fb", 1, "fb-pm"), *fo = shader(lib, @"fo", 1, "fo-pm");
    EXPECT_EQ("pmark: a pixel shader with the marks' constant", 1, fm->pmark);
    EXPECT_EQ("pmark: none without it", 0, fb->pmark + vs->pmark);
    test_fn_off_masks(vs, fm, fb, fo);
    test_pm_tick();
    test_pm_pso(vs, fm);
    printf("t_pool_mark_skip: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0;
} }
