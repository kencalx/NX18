// A runtime branch chooses one of two cube inputs. An unused input may retain
// a 2D descriptor from an earlier pass: production tex_fit must bind a valid
// zero cube without diagnosing the binding itself as a rendering error.
// The same for a 3D input holding a 2D texture or 2D array (Batman: Arkham Knight's
// volume slots): the zero 3D texture. And the reverse, a 3D texture in a 2D array, cube or cube array input
// (a colour-grading lookup table left in a layout shader's slot that a uniform switches off): the zero
// texture of the declared type, since Metal makes no other view of a 3D texture. A 3D texture in a 2D input
// is left as it is: that slot may be a size query's, which reads the real width through it.
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)
static unsigned errors(void) {
    unsigned n = 0; for (unsigned i = 0; i < sizeof g_red_once / sizeof *g_red_once; i++) n += g_red_once[i]; return n;
}
static id<MTLTexture> texture(MTLTextureType type, NSUInteger layers) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = type; d.width = d.height = d.depth = 1; d.arrayLength = layers;
    d.pixelFormat = MTLPixelFormatRGBA8Unorm; d.storageMode = MTLStorageModeShared; d.usage = MTLTextureUsageShaderRead;
    return [g_dev newTextureWithDescriptor:d];
}
static void run_case(id<MTLTexture> descriptor, MTLTextureType want, id<MTLTexture> primary, id<MTLComputePipelineState> pipeline) {
    unsigned before = errors(); uint64_t rid = 0;
    os_unfair_lock_lock(&g_rmu);
    id<MTLTexture> fitted = tex_fit(272, descriptor, want, NVN_DPF_FLOAT, &rid);
    os_unfair_lock_unlock(&g_rmu);
    CHECK(fitted && fitted.textureType == want, "fallback matches the shader's declared type");
    CHECK(rid == fitted.gpuResourceID._impl && rid != 0, "binding uses the fallback's actual resource ID");
    CHECK(errors() == before, "conditional descriptor binding does not report a rendering error");
    if (!fitted) return;
    id<MTLBuffer> output = [g_dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    for (uint32_t select = 0; select < 2; select++) {
        memset(output.contents, 0xcd, 16);
        T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> encoder = t4_compute(cb);
        [encoder setComputePipelineState:t4_keep(cb, pipeline)]; t4_tex(cb, encoder, T4_CS, primary, 0); t4_tex(cb, encoder, T4_CS, fitted, 1);
        t4_bytes(cb, encoder, T4_CS, &select, sizeof select, 0); t4_buf(cb, encoder, T4_CS, output, 0, 1);
        [encoder dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(1,1,1)];
        t4_end(cb, encoder); t4_wait(cb);
        CHECK(cb->status == MTLCommandBufferStatusCompleted, "GPU accepts both statically declared resources");
        const float *value = output.contents;
        CHECK(select ? value[0] == 0 && value[1] == 0 && value[2] == 0 && value[3] == 0 :
                       value[0] == 0 && value[1] == 0 && value[2] == 1 && value[3] == 1,
              select ? "selected fallback reads zero" : "unused incompatible descriptor leaves the real texture's blue output intact");
    }
}
int main(void) { @autoreleasepool {
    mtl_init(); NSError *error = nil;
    NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void cube(texturecube<float> a [[texture(0)]], texturecube<float> b [[texture(1)]], constant uint& select [[buffer(0)]], device float4* out [[buffer(1)]]) { constexpr sampler s(coord::normalized, filter::nearest); if (select) out[0] = b.sample(s,float3(0,0,1),level(0)); else out[0] = a.sample(s,float3(0,0,1),level(0)); }\n"
        "kernel void cubes(texturecube<float> a [[texture(0)]], texturecube_array<float> b [[texture(1)]], constant uint& select [[buffer(0)]], device float4* out [[buffer(1)]]) { constexpr sampler s(coord::normalized, filter::nearest); if (select) out[0] = b.sample(s,float3(0,0,1),0,level(0)); else out[0] = a.sample(s,float3(0,0,1),level(0)); }\n"
        "kernel void layers(texture2d_array<float> a [[texture(0)]], texture2d_array<float> b [[texture(1)]], constant uint& select [[buffer(0)]], device float4* out [[buffer(1)]]) { constexpr sampler s(coord::normalized, filter::nearest); if (select) out[0] = b.sample(s,float2(0.5),0,level(0)); else out[0] = a.sample(s,float2(0.5),0,level(0)); }\n"
        "kernel void volume(texture3d<float> a [[texture(0)]], texture3d<float> b [[texture(1)]], constant uint& select [[buffer(0)]], device float4* out [[buffer(1)]]) { constexpr sampler s(coord::normalized, filter::nearest); if (select) out[0] = b.sample(s,float3(0.5),level(0)); else out[0] = a.sample(s,float3(0.5),level(0)); }\n";
    id<MTLLibrary> library = t4_lib(source, nil, &error);
    if (!library) { fprintf(stderr, "%s\n", error.localizedDescription.UTF8String); return 2; }
    id<MTLTexture> primary = texture(MTLTextureTypeCube, 1);
    const uint8_t blue[] = {0,0,255,255};
    for (NSUInteger face = 0; face < 6; face++) [primary replaceRegion:MTLRegionMake3D(0,0,0,1,1,1) mipmapLevel:0 slice:face withBytes:blue bytesPerRow:4 bytesPerImage:4];
    for (int array = 0; array < 2; array++) {
        id<MTLComputePipelineState> pipeline = t4_cps(t4_fn(library, array ? @"cubes" : @"cube"), &error);
        if (!pipeline) { fprintf(stderr, "%s\n", error.localizedDescription.UTF8String); return 2; }
        const NSUInteger layer_counts[] = {0, 1, 5};
        for (int i = 0; i < 3; i++) {
            NSUInteger layers = layer_counts[i];
            run_case(texture(layers ? MTLTextureType2DArray : MTLTextureType2D, layers ?: 1), array ? MTLTextureTypeCubeArray : MTLTextureTypeCube, primary, pipeline);
        }
    }
    id<MTLTexture> volume = texture(MTLTextureType3D, 1);
    [volume replaceRegion:MTLRegionMake3D(0,0,0,1,1,1) mipmapLevel:0 slice:0 withBytes:blue bytesPerRow:4 bytesPerImage:4];
    id<MTLComputePipelineState> pipeline = t4_cps(t4_fn(library, @"volume"), &error);
    if (!pipeline) { fprintf(stderr, "%s\n", error.localizedDescription.UTF8String); return 2; }
    const NSUInteger layer_counts[] = {0, 1, 5};
    for (int i = 0; i < 3; i++) run_case(texture(layer_counts[i] ? MTLTextureType2DArray : MTLTextureType2D, layer_counts[i] ?: 1), MTLTextureType3D, volume, pipeline);
    // A 3D texture (the shape Ocarina of Time leaves in its layout merge shader's 2D array slot 7) in each array and cube slot type, each against a real texture of that type
    MTLTextureDescriptor *ld = [MTLTextureDescriptor new];
    ld.textureType = MTLTextureType3D; ld.width = ld.height = ld.depth = 4; ld.pixelFormat = MTLPixelFormatRGB10A2Unorm; ld.storageMode = MTLStorageModeShared; ld.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> lut = [g_dev newTextureWithDescriptor:ld];
    CHECK(lut != nil, "a 3D lookup table");
    id<MTLTexture> layered = texture(MTLTextureType2DArray, 2);
    for (NSUInteger l = 0; l < 2; l++) [layered replaceRegion:MTLRegionMake3D(0,0,0,1,1,1) mipmapLevel:0 slice:l withBytes:blue bytesPerRow:4 bytesPerImage:4];
    const struct { NSString *fn; MTLTextureType want; id<MTLTexture> primary; } lc[] = {
        {@"layers", MTLTextureType2DArray, layered}, {@"cube", MTLTextureTypeCube, primary}, {@"cubes", MTLTextureTypeCubeArray, primary} };
    for (int i = 0; lut && i < 3; i++) {
        id<MTLComputePipelineState> lp = t4_cps(t4_fn(library, lc[i].fn), &error);
        if (!lp) { fprintf(stderr, "%s\n", error.localizedDescription.UTF8String); return 2; }
        run_case(lut, lc[i].want, lc[i].primary, lp);
    }
    // In a 2D slot no fallback: the caller binds the 3D texture as is and reports it
    if (lut) { uint64_t rid = 0; os_unfair_lock_lock(&g_rmu); id<MTLTexture> fitted = tex_fit(272, lut, MTLTextureType2D, NVN_DPF_FLOAT, &rid); os_unfair_lock_unlock(&g_rmu);
        CHECK(fitted == nil, "a 3D texture in a 2D slot keeps its size for a size query (no zero texture)"); }
    // The zero texture takes the declared pixel class, and a handle array's view lookup (tex_fit_view) makes no zero texture: the caller binds its own (upstream bde2e1a5c)
    if (lut) { id<MTLTexture> flat = texture(MTLTextureType2D, 1); uint64_t rid = 0;
        os_unfair_lock_lock(&g_rmu);
        id<MTLTexture> uint_array = tex_fit(272, lut, MTLTextureType2DArray, NVN_DPF_UINT, &rid);
        CHECK(uint_array && uint_array.textureType == MTLTextureType2DArray && uint_array.pixelFormat == MTLPixelFormatRGBA32Uint && rid == uint_array.gpuResourceID._impl && rid != 0,
              "a uint 2D array slot gets a uint 2D array zero texture and its resource ID");
        id<MTLTexture> sint_array = tex_fit(272, lut, MTLTextureType2DArray, NVN_DPF_SINT, &rid);
        CHECK(sint_array && sint_array.textureType == MTLTextureType2DArray && sint_array.pixelFormat == MTLPixelFormatRGBA32Sint && rid == sint_array.gpuResourceID._impl && rid != 0,
              "a sint 2D array slot gets a sint 2D array zero texture and its resource ID");
        id<MTLTexture> uint_cube = tex_fit(272, flat, MTLTextureTypeCube, NVN_DPF_UINT, &rid);
        CHECK(uint_cube && uint_cube.textureType == MTLTextureTypeCube && uint_cube.pixelFormat == MTLPixelFormatRGBA32Uint && rid == uint_cube.gpuResourceID._impl && rid != 0,
              "a uint cube slot gets a uint cube zero texture and its resource ID");
        id<MTLTexture> uint_vol = tex_fit(272, flat, MTLTextureType3D, NVN_DPF_UINT, &rid);
        CHECK(uint_vol && uint_vol.textureType == MTLTextureType3D && uint_vol.pixelFormat == MTLPixelFormatRGBA32Uint && rid == uint_vol.gpuResourceID._impl && rid != 0,
              "a uint 3D slot gets a uint 3D zero texture and its resource ID");
        CHECK(!tex_fit_view(272, flat, MTLTextureTypeCube, &rid), "a handle array's view lookup: nil for a 2D texture in a cube element");
        CHECK(!tex_fit_view(272, flat, MTLTextureType3D, &rid), "a handle array's view lookup: nil for a 2D texture in a 3D element");
        CHECK(!tex_fit_view(272, lut, MTLTextureType2DArray, &rid), "a handle array's view lookup: nil for a 3D texture in a 2D array element");
        os_unfair_lock_unlock(&g_rmu); }
    // Its report is a plain line, not a red one (tex_mis_3d_in_2d, S2Arm 1b229450c); expected values by the rule, written out: MTLTextureType 2D = 2, 2D array = 3, cube = 5, 3D = 7, buffer = 9
    CHECK(tex_mis_3d_in_2d(2, 7), "a 3D texture in a 2D slot: a plain line");
    CHECK(tex_mis_3d_in_2d(3, 7), "a 3D texture in a 2D array slot: a plain line");
    CHECK(!tex_mis_3d_in_2d(7, 2), "a 2D texture in a 3D slot stays red");
    CHECK(!tex_mis_3d_in_2d(2, 9), "a buffer texture in a 2D slot stays red");
    CHECK(!tex_mis_3d_in_2d(5, 7), "a 3D texture in a cube slot stays red");
    printf("cube, 3D and layered placeholders: %d checks, %d failed\n", checks, failed); return failed != 0;
} }
