// Format table verification by actual creation: for every NVN format 0x01–0x9C take the mapping and actually create a 2D texture (with component remapping) on the local MTLDevice, counting how many can be created.
// Criterion: every format with a non-zero mapping is created (newTextureWithDescriptor non-nil); also verify that every NVN format with sRGB in its name lands on a Metal _sRGB format.
#import <Metal/Metal.h>
#include <stdio.h>
#include "../nvn_fmt_mtl.h"
int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        enum { DM_MTLGPUFamilyApple11 = 1011 };
        BOOL apple9 = [dev supportsFamily:MTLGPUFamilyApple9];
        BOOL apple10 = [dev supportsFamily:MTLGPUFamilyApple10];
        BOOL apple11 = [dev supportsFamily:(MTLGPUFamily)DM_MTLGPUFamilyApple11];
        BOOL metal4 = [dev supportsFamily:MTLGPUFamilyMetal4];
        printf("device %s (Apple9=%d Apple10=%d Apple11=%d Metal4=%d)\n", dev.name.UTF8String, (int)apple9, (int)apple10, (int)apple11, (int)metal4);
        int mapped = 0, ok = 0, exact = 0, sub = 0, none = 0, bad_srgb = 0;
        static const int srgb[] = {0x37, 0x38, 0x45, 0x46, 0x47, 0x48, 0x4E, 0x9B, 0x9C};
        for (int f = 0x01; f <= 0x9C; f++) {
            uint32_t m; uint8_t s[4]; int k = nvn_fmt_to_mtl(f, &m, s);
            if (!k) { none++; continue; }
            mapped++; k == 1 ? exact++ : sub++;
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:(MTLPixelFormat)m width:120 height:120 mipmapped:NO];
            d.swizzle = MTLTextureSwizzleChannelsMake(s[0], s[1], s[2], s[3]);
            BOOL depth = m >= 250 && m <= 262;
            d.storageMode = depth ? MTLStorageModePrivate : MTLStorageModeShared;
            d.usage = MTLTextureUsageShaderRead | (depth ? MTLTextureUsageRenderTarget : 0);
            if (depth) d.swizzle = MTLTextureSwizzleChannelsDefault;     // remapping is not allowed for depth formats
            id<MTLTexture> t = [dev newTextureWithDescriptor:d];
            if (t) ok++; else printf("cannot create NVN %#x → MTL %u\n", f, m);
        }
        for (unsigned i = 0; i < sizeof srgb / sizeof *srgb; i++) {
            uint32_t m; nvn_fmt_to_mtl(srgb[i], &m, NULL);
            if (!(m == 71 || m == 81 || m == 131 || m == 133 || m == 135 || m == 153)) { printf("sRGB did not land on _sRGB: %#x → %u\n", srgb[i], m); bad_srgb++; }
        }
        for (int f = 0x87; f <= 0x94; f++) { uint32_t m; nvn_fmt_to_mtl(f, &m, NULL); if (m < 186 || m > 200) { printf("ASTC sRGB did not land on _sRGB: %#x → %u\n", f, m); bad_srgb++; } }
        printf("mapped (nonzero): %d (exact %d, substitute %d), no match %d, total %d; actually created %d/%d; sRGB violations %d\n", mapped, exact, sub, none, 0x9C, ok, mapped, bad_srgb);
        // Buffer textures (nvn_fmt_to_mtl_tbuf): the three-component formats 0x19-0x24 and 0x5D-0x62 map, each made as a texture buffer with read usage alone (no shader write:
        // nvn_mtl_pf_rgb3), and an ordinary texture still gets none
        int tb_bad = 0, tb_made = 0;
        BOOL rgb3 = apple10 || apple11;   // the three-component formats need an Apple10/Apple11 GPU (A19 / A20, M5 and later): elsewhere only the mapping is checked
        id<MTLBuffer> buf = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        for (int f = 0x19; f <= 0x62; f++) {
            if (!(f <= 0x24 || f >= 0x5D)) continue;
            uint32_t m = 0, m2 = 0; uint8_t s2[4]; int k = nvn_fmt_to_mtl_tbuf(f, &m, s2);
            if (!k || !m || !nvn_mtl_pf_rgb3(m) || nvn_fmt_to_mtl(f, &m2, NULL) || m2) { printf("buffer texture mapping of %#x: kind %d MTL %u (ordinary %u)\n", f, k, m, m2); tb_bad++; continue; }
            if (!rgb3) continue;
            MTLTextureDescriptor *d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:(MTLPixelFormat)m width:16 resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead];
            id<MTLTexture> t = [buf newTextureWithDescriptor:d offset:0 bytesPerRow:(NSUInteger)((16 * 12 + 255) / 256 * 256)];
            if (t) tb_made++; else { printf("cannot create buffer texture NVN %#x → MTL %u\n", f, m); tb_bad++; }
        }
        { uint32_t m = 0; if (nvn_fmt_to_mtl_tbuf(0x25, &m, NULL) != 1 || m != 70) { printf("a four-component buffer texture maps as before\n"); tb_bad++; } }
        // An RGB32F buffer texture reads its three values and a = 1, as Maxwell's fetch does
        float *v = (float *)buf.contents; for (int i = 0; i < 48; i++) v[i] = (float)i + 0.5f;
        NSError *e = nil;
        id<MTLLibrary> lib = nil; if (rgb3) lib = [dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\nkernel void k(texture_buffer<float> t [[texture(0)]], device float4 *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = t.read(i); }" options:nil error:&e];
        uint32_t m32 = 0; nvn_fmt_to_mtl_tbuf(0x22, &m32, NULL);
        MTLTextureDescriptor *d32 = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:(MTLPixelFormat)m32 width:16 resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead];
        id<MTLTexture> t32 = rgb3 ? [buf newTextureWithDescriptor:d32 offset:0 bytesPerRow:256] : nil;
        id<MTLComputePipelineState> ps = lib ? [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&e] : nil;
        id<MTLBuffer> out = [dev newBufferWithLength:16 * 16 options:MTLResourceStorageModeShared];
        int read_bad = 0;
        if (!rgb3) printf("this GPU is not Apple10/Apple11: the three-component buffer textures are not made here (the host maps them as before on it); the mapping was checked\n");
        else if (!ps || !t32) { printf("RGB32F read check could not run: %s\n", e.localizedDescription.UTF8String ?: "no texture"); read_bad = 1; }
        else {
            id<MTLCommandQueue> q = [dev newCommandQueue]; id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
            [en setComputePipelineState:ps]; [en setTexture:t32 atIndex:0]; [en setBuffer:out offset:0 atIndex:0];
            [en dispatchThreads:MTLSizeMake(16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)]; [en endEncoding]; [cb commit]; [cb waitUntilCompleted];
            const float *o = (const float *)out.contents;
            for (int i = 0; i < 16; i++) if (o[4 * i] != v[3 * i] || o[4 * i + 1] != v[3 * i + 1] || o[4 * i + 2] != v[3 * i + 2] || o[4 * i + 3] != 1.0f) {
                if (read_bad++ < 3) printf("RGB32F element %d read %g %g %g %g, want %g %g %g 1\n", i, o[4 * i], o[4 * i + 1], o[4 * i + 2], o[4 * i + 3], v[3 * i], v[3 * i + 1], v[3 * i + 2]); }
        }
        printf("buffer textures: %d three-component formats made, %d wrong; RGB32F read %s\n", tb_made, tb_bad, !rgb3 ? "not run (no Apple10/Apple11 GPU)" : read_bad ? "WRONG" : "right, a = 1");
        return (ok == mapped && !bad_srgb && !tb_bad && !read_bad) ? 0 : 1;
    }
}
