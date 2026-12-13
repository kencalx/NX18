// Texture-to-buffer copies of DEPTH24_STENCIL8 textures through the live replay (copy_t2b → copy_d24s8_to_buffer): the host's Depth32Float_Stencil8 planes packed into NVN's
// (UNORM24 << 8) | S8 texels, rounding ties to even, with row and image padding and the bytes around the region kept; a later GPU read sees them (ported from upstream NXNative
// 42fe51ed3, check_t_nvn_d24s8_copy; upstream's pending render-target mirror case is left out: this host has no deferred mirror table)
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

enum { W = 128, H = 104, RW = 120, RH = 100, CAP = 131072 };

static int upload(id<MTLTexture> mt, unsigned layer, unsigned level, const float *depth, const uint8_t *stencil) {
    id<MTLBuffer> zd = [g_dev newBufferWithBytes:depth length:W * H * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> sb = [g_dev newBufferWithBytes:stencil length:W * H options:MTLResourceStorageModeShared];
    if (!zd || !sb) return 0;
    res_add(zd); res_add(sb);
    MTLSize ext = MTLSizeMake(W, H, 1); MTLOrigin o = MTLOriginMake(0, 0, 0);
    mtl_sub_begin();
    enc_b_copy_buffer_texture_opt(blit(), zd, 0, W * 4, 0, ext, mt, layer, level, o, MTLBlitOptionDepthFromDepthStencil);
    enc_b_copy_buffer_texture_opt(blit(), sb, 0, W, 0, ext, mt, layer, level, o, MTLBlitOptionStencilFromDepthStencil);
    int ok = mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error();
    res_remove(zd); res_remove(sb);
    return ok;
}

static int check_case(const char *name, unsigned row, unsigned image, unsigned offset, unsigned slices, int stencil_view) {
    unsigned level = slices == 2, layer = slices == 2;
    tex_t texture = {.magic = MAGIC('T', 'E', 'X', 0), .serial = 99501 + offset + slices + 10 * stencil_view,
                     .d = {.target = slices == 2 ? NVN_TEXTURE_TARGET_2D_ARRAY : NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_DEPTH24_STENCIL8,
                           .width = W << level, .height = H << level, .depth = slices == 2 ? 3 : 1, .levels = level + 1, .samples = 1}};
    nvn_tex_layout(&texture.d, &texture.L);
    mtl_tex_init(&texture);
    mtl_sub_begin(); id<MTLTexture> source = tex_mtl(&texture); mtl_wait(mtl_sub_commit(), 5000000000ull);
    if (!source || source.pixelFormat != MTLPixelFormatDepth32Float_Stencil8) { printf("%s: FAIL, no Depth32Float_Stencil8 host texture\n", name); return 1; }
    const float depths[] = {0, nextafterf(0x1p-25f, 0), 0x1p-25f, nextafterf(0x1p-25f, 1), 0.25f, nextafterf(0.5f, 0), 0.5f, nextafterf(0.5f, 1), 0.75f, nextafterf(1, 0), 1, 0x1.234568p-4f};
    static float z[W * H]; static uint8_t s[W * H], expected[CAP];
    memset(expected, 0xa5, sizeof expected);
    for (unsigned slice = 0; slice < slices; slice++) {
        for (unsigned y = 0; y < H; y++) for (unsigned x = 0; x < W; x++) {   // row 2 isolates depth, row 3 stencil; the rest mix both
            unsigned cell = y * W + x;
            z[cell] = y == 2 ? 0.75f : depths[(x + y + slice) % (sizeof depths / sizeof *depths)];
            s[cell] = y == 3 ? 0xe5 : (uint8_t)(x + 113 * y + 79 * slice);
        }
        if (!upload(source, layer + slice, level, z, s)) { printf("%s: FAIL, upload\n", name); return 1; }
        for (unsigned y = 0; y < RH; y++) for (unsigned x = 0; x < RW; x++) {
            unsigned cell = (y + 2) * W + x + 3;
            uint32_t value = (uint32_t)nearbyint((double)z[cell] * 16777215.0) << 8 | s[cell];
            memcpy(expected + offset + slice * image + y * row + x * 4, &value, 4);
        }
    }
    uint8_t *dst = mmap(NULL, CAP, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), *witness = mmap(NULL, CAP, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (dst == MAP_FAILED || witness == MAP_FAILED) return 1;
    memset(dst, 0xa5, CAP); memset(witness, 0x5a, CAP);
    mtl_pool_add(dst, CAP); mtl_pool_add(witness, CAP);
    struct { union { p_copy_b2t cp; uint8_t bytes[COPY_STRIDES_OFF]; }; p_copy_strides stride; } record = {
        .cp = {.src = (uint64_t)(dst + offset), .tex = &texture, .has_view = 1,
               .view = {.set_format = 1, .format = NVN_FORMAT_DEPTH24_STENCIL8, .set_dsmode = stencil_view, .dsmode = stencil_view ? NVN_TEXTURE_DEPTH_STENCIL_MODE_STENCIL : NVN_TEXTURE_DEPTH_STENCIL_MODE_DEPTH,
                        .set_levels = 1, .base_level = level, .set_layers = 1, .min_layer = layer},
               .r = {.xoffset = 3, .yoffset = 2, .width = RW, .height = RH, .depth = (int)slices}},
        .stride = {.row = row, .image = image}};
    mtl_sub_begin();
    copy_t2b(&record.cp, (uint32_t)(8 + sizeof record));
    mtl_sub_copy((uint64_t)dst, (uint64_t)witness, CAP);   // a later GPU read in the same submission sees the packed words
    int finished = mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error();
    int failures = 0, visibility = 0;
    for (unsigned i = 0; i < CAP; i++) { failures += dst[i] != expected[i]; visibility += witness[i] != dst[i]; }
    uint32_t want, got; memcpy(&want, expected + offset, 4); memcpy(&got, dst + offset, 4);
    printf("%s: %s, wrong bytes=%d, later GPU read mismatches=%d, first expected=%08x actual=%08x\n", name, finished && !failures && !visibility ? "PASS" : "FAIL", failures, visibility, want, got);
    mtl_tex_release(&texture);
    mtl_pool_del(witness); mtl_pool_del(dst); mtl_drain();
    munmap(witness, CAP); munmap(dst, CAP);
    return !finished || failures || visibility;
}

int main(void) { @autoreleasepool {
    mtl_init();
    int failed = check_case("tight 480-byte rows", 480, 48000, 0, 1, 0);
    failed |= check_case("tight 480-byte rows, stencil sampling view", 480, 48000, 0, 1, 1);
    failed |= check_case("unaligned offset and row padding", 487, 48709, 3, 1, 0);
    failed |= check_case("mip 1, array slices 1-2, image padding", 492, 49319, 16, 2, 0);
    printf("deferred encoding requested=%d worker started=%d\n", rec_on(), g_rb_started);
    return !!(failed || (rec_on() != g_rb_started));
} }
