// A texture-pool shader's early-test entry point (dmsh_reflect.py pool_early_variant, the reflection's entry_early; nvn_mtl.m pso_desc, DM_NVN_POOL_EARLY; upstream NXNative 1a54371cf):
// a pipeline with a depth or stencil target takes it in place of main0, and builds; one without, with alpha to coverage, a logic operation, the alpha test, a merged pass or a
// specialized fragment keeps main0; a shader without one keeps main0. With DM_NVN_POOL_EARLY=0 (the Makefile's second run) every pipeline keeps main0
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"

void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)

int main(void) { @autoreleasepool {
    mtl_init(); NSError *error = nil;
    const char *e = getenv("DM_NVN_POOL_EARLY"); int on = !(e && !strcmp(e, "0"));
    NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3.0 : -1.0, i == 2 ? 3.0 : -1.0, 0.5, 1); }\n"
        "struct main0_out { float4 c [[color(0)]]; };\n"
        "static __attribute__((always_inline)) main0_out dm_body_main0() { return {float4(.125, .25, .5, 1)}; }\n"
        "fragment main0_out main0() { main0_out out = dm_body_main0(); return out; }\n"
        "[[early_fragment_tests]] fragment main0_out main0_early() { main0_out out = dm_body_main0(); return out; }\n";
    id<MTLLibrary> lib = t4_lib(src, nil, &error);
    CHECK(lib != nil, "the shaders compile"); if (!lib) return 1;
    NvShader *vs = [NvShader new], *fs = [NvShader new], *plain = [NvShader new];
    vs->fn = fn4_note(t4_fn(lib, @"v"), lib, @"v", nil);
    fs->fn = fn4_note(t4_fn(lib, @"main0"), lib, @"main0", nil); fs->early_fn = fn4_note(t4_fn(lib, @"main0_early"), lib, @"main0_early", nil);
    plain->fn = fs->fn; fs->rf.color_known = plain->rf.color_known = 1; fs->rf.color_mask = plain->rf.color_mask = 1;
    snprintf(fs->key, sizeof fs->key, "0123456789abcdef_b"); snprintf(plain->key, sizeof plain->key, "fedcba9876543210_b");
    pso_key k = {0}; k.samples = 1; k.chmask = 15; k.cfmt[0] = MTLPixelFormatRGBA16Float; k.dfmt = MTLPixelFormatDepth32Float;
    MTLRenderPipelineDescriptor *d = pso_desc(&k, vs, fs, nil, 0);
    CHECK(d.fragmentFunction == (on ? fs->early_fn : fs->fn), on ? "a depth target: the early-test entry point" : "DM_NVN_POOL_EARLY=0: main0");
    d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    CHECK(pso_build(d, 0, &error) != nil, "and the pipeline builds");
    pso_key ks = k; ks.dfmt = 0; ks.sfmt = MTLPixelFormatStencil8;
    CHECK(pso_desc(&ks, vs, fs, nil, 0).fragmentFunction == (on ? fs->early_fn : fs->fn), "a stencil target alone: likewise");
    pso_key kn = k; kn.dfmt = 0;
    CHECK(pso_desc(&kn, vs, fs, nil, 0).fragmentFunction == fs->fn, "no depth or stencil target: main0 (nothing to reject early)");
    pso_key ka = k; ka.a2c = 1;
    CHECK(pso_desc(&ka, vs, fs, nil, 0).fragmentFunction == fs->fn, "alpha to coverage: main0");
    pso_key kl = k; kl.logic = 1;
    CHECK(pso_desc(&kl, vs, fs, nil, 0).fragmentFunction != fs->early_fn, "a logic operation: never the early-test entry point");
    pso_key kt = k; kt.atest = 1;
    CHECK(pso_desc(&kt, vs, fs, nil, 0).fragmentFunction != fs->early_fn, "the alpha test: never the early-test entry point");
    CHECK(pso_desc(&k, vs, fs, nil, 1).fragmentFunction == fs->fn, "a merged pass: main0");
    id<MTLFunction> spec = t4_fn(lib, @"main0");
    CHECK(pso_desc(&k, vs, fs, spec, 0).fragmentFunction == spec, "a specialized fragment: that one");
    CHECK(pso_desc(&k, vs, plain, nil, 0).fragmentFunction == plain->fn, "a shader without the entry point: main0");
    fs->early_read_only = 1;
    CHECK(pso_desc(&k, vs, fs, nil, 0).fragmentFunction == fs->fn, "early_read_only shader with k.early_read_only=0: main0");
    pso_key kro = k; kro.early_read_only = 1;
    CHECK(pso_desc(&kro, vs, fs, nil, 0).fragmentFunction == (on ? fs->early_fn : fs->fn), on ? "early_read_only shader with k.early_read_only=1: main0_early" : "DM_NVN_POOL_EARLY=0: main0 even with k.early_read_only=1");
    printf("t_pool_early (%s): %d checks, %d failed\n", on ? "on" : "DM_NVN_POOL_EARLY=0", checks, failed);
    return failed != 0;
} }
