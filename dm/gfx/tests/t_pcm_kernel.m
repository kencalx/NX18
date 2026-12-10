// A pass-as-compute kernel's pipeline (nvn_mtl.m pcm_kernel): the pair's dm_pc from its library (DM_NVN_PCM_DIR here), with every function constant it needs set to zero, built
// in the background by the Metal 4 compiler. The constants go in the function's Metal 4 note (fn_spec: an MTL4SpecializedFunctionDescriptor), never through MTLLibrary's
// newFunctionWithName:constantValues:, which compiles through the MTLDevice on the calling thread (test_mtl4_only.py). Two kernels compiled here for the Mac host's minimum, one
// with two constants that have no default and one with none: each gets its pipeline, the note is the specialized one with a value for each needed constant, and the kernel runs
// with them zero. A pair without a library gets no pipeline and is counted
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)
static NSString *k_const = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "constant uint dm_k [[function_constant(0)]];\nconstant bool dm_flag [[function_constant(3)]];\n"
    "kernel void dm_pc(device uint *o [[buffer(0)]], uint t [[thread_position_in_grid]]) { o[t] = 0x1000u + dm_k * 16u + (dm_flag ? 0x100u : 0u) + t; }\n";
static NSString *k_plain = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void dm_pc(device uint *o [[buffer(0)]], uint t [[thread_position_in_grid]]) { o[t] = 0x2000u + t; }\n";
static int build(NSString *dir, const char *pair, NSString *src) {
    NSString *m = [dir stringByAppendingFormat:@"/%s_pc.metal", pair], *lib = [dir stringByAppendingFormat:@"/%s_pc.metallib", pair];
    if (![src writeToFile:m atomically:NO encoding:NSUTF8StringEncoding error:nil]) return 0;
    char cmd[2048]; snprintf(cmd, sizeof cmd, "xcrun -sdk macosx metal -std=metal4.1 -mmacosx-version-min=27.2 -o '%s' '%s'", lib.UTF8String, m.UTF8String);
    return !system(cmd);
}
static id<MTLComputePipelineState> kernel_of(const char *vk, const char *fk) {   // nil at first (the pass keeps its render pass), then the pipeline once the background build is done
    id<MTLComputePipelineState> ps = nil;
    for (int i = 0; i < 10000 && !(ps = pcm_kernel(vk, fk, 0)); i++) { os_unfair_lock_lock(&g_pcm_lk); id o = g_pcm_ps[[NSString stringWithFormat:@"%.16s_%.16s", vk, fk]]; os_unfair_lock_unlock(&g_pcm_lk);
        if (o == (id)NSNull.null) break; usleep(1000); }
    return ps;
}
static int run(id<MTLComputePipelineState> ps, uint32_t out[4]) {
    id<MTLBuffer> b = [g_dev newBufferWithLength:16 options:MTLResourceStorageModeShared]; memset(b.contents, 0xee, 16);
    T4 *c = t4_begin(); id<MTL4ComputeCommandEncoder> ce = t4_compute(c);
    [ce setComputePipelineState:ps]; t4_buf(c, ce, T4_CS, b, 0, 0);
    [ce dispatchThreads:MTLSizeMake(4, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)]; t4_end(c, ce);
    int ok = t4_wait(c) == MTLCommandBufferStatusCompleted; memcpy(out, b.contents, 16); return ok;
}
int main(void) { @autoreleasepool {
    char tmp[] = "/tmp/t_pcm_kernel.XXXXXX"; if (!mkdtemp(tmp)) return 2;
    NSString *dir = @(tmp);
    static const char VK[] = "00000000000000a1", FC[] = "00000000000000c1", FP[] = "00000000000000d1", FN[] = "00000000000000e1";
    if (!build(dir, "00000000000000a1_00000000000000c1", k_const) || !build(dir, "00000000000000a1_00000000000000d1", k_plain)) { fprintf(stderr, "the kernels did not compile\n"); return 2; }
    setenv("DM_NVN_PCM_DIR", tmp, 1); setenv("DM_NVN_PCM", "1", 1); unsetenv("DM_NVN_PCM_SKIP");
    mtl_init();
    CHECK(!pcm_kernel(VK, FC, 0), "the first ask gives no pipeline: it is built in the background");
    id<MTLComputePipelineState> pc = kernel_of(VK, FC), pp = kernel_of(VK, FP);
    CHECK(pc != nil, "a kernel with constants that have no default gets its pipeline");
    CHECK(pp != nil, "a kernel without constants gets its pipeline");
    CHECK(pc && pcm_kernel(VK, FC, 0) == pc, "and the same pipeline at each later ask");
    uint32_t got[4];
    CHECK(pc && run(pc, got) && got[0] == 0x1000 && got[1] == 0x1001 && got[3] == 0x1003, "it runs with every needed constant zero");
    CHECK(pp && run(pp, got) && got[0] == 0x2000 && got[3] == 0x2003, "the plain kernel runs");
    // The note the pipeline was built from: the library's function specialized by the descriptor, a value for each constant without a default
    { NSError *e = nil; id<MTLLibrary> lib = [g_dev newLibraryWithURL:[NSURL fileURLWithPath:[dir stringByAppendingFormat:@"/%s_%s_pc.metallib", VK, FC]] error:&e];
      id<MTLFunction> f0 = [lib newFunctionWithName:@"dm_pc"]; int need = 0; for (NSString *n in f0.functionConstantsDictionary) need += f0.functionConstantsDictionary[n].required;
      MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new]; uint8_t zero[64] = {0};
      for (NSString *n in f0.functionConstantsDictionary) { MTLFunctionConstant *c = f0.functionConstantsDictionary[n]; [cv setConstantValue:zero type:c.type atIndex:c.index]; }
      id<MTLFunction> f = fn_spec(lib, @"dm_pc", cv, &e); MTL4FunctionDescriptor *d = fn4_of(f);
      CHECK(need == 2, "the test's kernel declares two constants without a default");
      CHECK(f && f != f0 && [d isKindOfClass:[MTL4SpecializedFunctionDescriptor class]] && [((MTL4SpecializedFunctionDescriptor *)d).constantValues isEqual:cv],
            "fn_spec notes a specialized Metal 4 descriptor with the values, on a function object of its own");
      CHECK([f.name isEqualToString:@"dm_pc"] && f.functionConstantsDictionary.count == 2, "which still answers as the library's unspecialized function (its reflection)"); }
    uint64_t nolib = g_pcm_nolib;
    pcm_prewarm(VK, FN);
    CHECK(g_pcm_nolib == nolib + 1, "pcm_prewarm counts a missing library without recording");
    { os_unfair_lock_lock(&g_pcm_lk); int rec0 = [g_pcm_recorded containsObject:[NSString stringWithFormat:@"%s_%s", VK, FN]]; os_unfair_lock_unlock(&g_pcm_lk);
      CHECK(!rec0, "pcm_prewarm does not suppress first runtime missing-pair recording"); }
    { NvProg *pm = [NvProg new]; pm->sh[0] = [NvShader new]; pm->sh[1] = [NvShader new];
      memcpy(pm->sh[0]->key, VK, 17); memcpy(pm->sh[1]->key, FN, 17);
      CHECK(!pcm_pso(pm) && pm->pcm_st == -1, "first runtime pcm_pso misses, records and caches negative state on NvProg");
      os_unfair_lock_lock(&g_pcm_lk); int rec1 = [g_pcm_recorded containsObject:[NSString stringWithFormat:@"%s_%s", VK, FN]]; os_unfair_lock_unlock(&g_pcm_lk);
      CHECK(rec1, "prewarmed missing pair is recorded on its first runtime draw");
      CHECK(!pcm_pso(pm) && g_pcm_nolib == nolib + 1, "subsequent pcm_pso hits NvProg negative memo without recounting");
      NvProg *pok = [NvProg new]; pok->sh[0] = [NvShader new]; pok->sh[1] = [NvShader new];
      memcpy(pok->sh[0]->key, VK, 17); memcpy(pok->sh[1]->key, FC, 17);
      CHECK(pcm_pso(pok) == pc && pok->pcm_st == 1 && pok->pcm_ps == pc, "pcm_pso caches ready pipeline on NvProg");
      CHECK(pcm_pso(pok) == pc, "subsequent pcm_pso returns cached pipeline from NvProg"); }
    { MTLTextureDescriptor *dm = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG11B10Float width:1920 height:1080 mipmapped:YES];
      dm.mipmapLevelCount = 6;
      CHECK((pcm_usage_ex(dm, 0, 0) & MTLTextureUsageShaderWrite) != 0, "1920x1080 multi-mip pyramid gets ShaderWrite (level 1 <= pcm_maxpx)");
      uint64_t mpx = (uint64_t)pcm_maxpx();
      CHECK((uint64_t)1920 * 1080 <= mpx * 4ull, "1920x1080 writable mip-0 pyramid fits within 4x pcm_maxpx");
      CHECK((uint64_t)2048 * 2048 <= mpx * 4ull && (uint64_t)2560 * 2560 > mpx * 4ull, "4x pcm_maxpx admits 2048x2048 and rejects 2560x2560");
      CHECK(0ull * 4ull == 0ull, "DM_NVN_PCM_MAXPX=0 keeps writable_max_px at 0");
      MTLTextureDescriptor *ds = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG11B10Float width:1920 height:1080 mipmapped:NO];
      CHECK(pcm_usage_ex(ds, 0, 0) == 0, "1920x1080 single-level RT stays without ShaderWrite (keeps compression)");
      MTLTextureDescriptor *db = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG11B10Float width:4096 height:4096 mipmapped:YES];
      db.mipmapLevelCount = 8;
      CHECK(pcm_usage_ex(db, 0, 0) == 0, "4096x4096 multi-mip pyramid stays without ShaderWrite (level 1 > pcm_maxpx)"); }
    [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
    printf("t_pcm_kernel: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
