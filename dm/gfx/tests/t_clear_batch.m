// Consecutive full colour clears in one render pass (nvn_mtl.m clear_tex_batch, DM_NVN_CLEAR_BATCH; upstream NXNative 1a54371cf): three whole clears of 2D colour textures of one
// size are one pass, each texture its own clear colour (float and integer formats); what clear_tex keeps alone stays alone: a partial clear between two (the run stops there), a texture of
// another size, the same texture twice, attachments past 32 bytes a pixel, a format view. Every texture holds its clear colour whatever the path. With DM_NVN_CLEAR_BATCH=0 (the Makefile's
// second run) nothing is batched and every colour is the same
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)

static uint64_t g_next_serial = 99801;
static tex_t *make(int format, unsigned w, unsigned h) {   // a private render-target texture, filled with 17, 34, 51, 68 (of 255, or as integers)
    tex_t *t = calloc(1, sizeof *t); t->magic = MAGIC('T','E','X',0); t->serial = g_next_serial++;
    t->d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = format, .width = w, .height = h, .depth = 1, .levels = 1, .samples = 1};
    MTLTextureDescriptor *d = tex_desc(t, 0); d.usage |= MTLTextureUsageRenderTarget; d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> base = [g_dev newTextureWithDescriptor:d];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = base; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    int ui = format == NVN_FORMAT_RGBA8UI;
    rp.colorAttachments[0].clearColor = ui ? MTLClearColorMake(17, 34, 51, 68) : MTLClearColorMake(17. / 255, 34. / 255, 51. / 255, 68. / 255);
    T4 *cb = t4_begin(); t4_end(cb, t4_pass(cb, rp)); t4_wait(cb);
    res_add(base); mtl_tex_init(t); serial_put(t->serial, base);
    return t;
}
typedef struct { op_hdr h; p_clear_tex c; } clear_op;
static clear_op clear_of(const tex_t *t, int k, int part) {   // clear colour k: 100 + 10 k + channel (of 255, or as integers)
    clear_op o = {.h = {OP_CLEAR_TEX, sizeof(op_hdr) + sizeof(p_clear_tex)}};
    o.c = (p_clear_tex){.tex = t, .is_uint = t->d.format == NVN_FORMAT_RGBA8UI, .mask = 15, .r = {part, 0, 0, (int)t->d.width - part, (int)t->d.height, 1}};
    for (int ch = 0; ch < 4; ch++) { if (o.c.is_uint) o.c.c.u[ch] = 100 + 10 * k + ch; else o.c.c.f[ch] = (100.f + 10 * k + ch) / 255; }
    return o;
}
// Replays the clears, then reads each texture back: every texel within one step of its clear colour (or the old colour where a partial clear left it)
static int run(clear_op *ops, int n, const int *colour, const int *part) {
    uint8_t buf[16 * sizeof(clear_op) + sizeof(op_hdr)]; size_t o = 0;
    for (int i = 0; i < n; i++) { memcpy(buf + o, &ops[i], sizeof ops[i]); o += sizeof ops[i]; }
    op_hdr end = {OP_END, sizeof(op_hdr)}; memcpy(buf + o, &end, sizeof end);
    state_reset(); memset(&R, 0, sizeof R); mtl_sub_begin(); mtl_exec(buf); mtl_sub_commit(); mtl_drain();
    if (mtl_last_commit_error()) { fprintf(stderr, "commit error\n"); return 0; }
    int ok = 1;
    for (int i = 0; i < n; i++) {
        id<MTLTexture> t = tex_get(ops[i].c.tex->serial); NSUInteger bpp = mtl_pf_block_bytes(t.pixelFormat), row = t.width * bpp;
        id<MTLBuffer> out = [g_dev newBufferWithLength:row * t.height options:MTLResourceStorageModeShared];
        T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> en = t4_copy(cb);
        t4_use(cb, t), t4_use(cb, out), [en copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1) toBuffer:out destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * t.height];
        t4_end(cb, en); t4_wait(cb);
        for (NSUInteger y = 0; y < t.height; y++) for (NSUInteger x = 0; x < t.width; x++) for (int ch = 0; ch < 4; ch++) {
            int want = (int)x >= part[i] ? 100 + 10 * colour[i] + ch : 17 * (ch + 1); double got;
            const uint8_t *p = (const uint8_t *)out.contents + y * row + x * bpp;
            if (bpp == 4) got = p[ch];
            else if (bpp == 8) got = (float)((const __fp16 *)p)[ch] * 255;
            else got = ((const float *)p)[ch] * 255;
            if (fabs(got - want) > 1.01) { if (ok) fprintf(stderr, "texture %d texel %lu,%lu channel %d: %g, expected %d\n", i, (unsigned long)x, (unsigned long)y, ch, got, want); ok = 0; }
        }
    }
    return ok;
}

int main(void) { @autoreleasepool {
    mtl_init();
    const char *e = getenv("DM_NVN_CLEAR_BATCH"); int on = !(e && !strcmp(e, "0"));
    const int whole[8] = {0};
    // Three G-buffer-like targets of one size: one pass for all three
    { tex_t *a = make(NVN_FORMAT_RGBA8, 16, 8), *b = make(NVN_FORMAT_RGBA16F, 16, 8), *c = make(NVN_FORMAT_RGBA8UI, 16, 8);
      clear_op ops[3] = {clear_of(a, 0, 0), clear_of(b, 1, 0), clear_of(c, 2, 0)}; const int col[3] = {0, 1, 2};
      uint64_t b0 = g_clr_batches, n0 = g_clr_batched;
      CHECK(run(ops, 3, col, whole), "three full clears: each texture holds its own clear colour (unorm, half float, integer)");
      CHECK(on ? g_clr_batches == b0 + 1 && g_clr_batched == n0 + 3 : g_clr_batches == b0, on ? "three full clears of one size are one pass" : "DM_NVN_CLEAR_BATCH=0: none batched"); }
    // Negative controls: a partial clear in the middle stops the run (one clear before it: no batch); another size; the same texture twice; a format view
    { tex_t *a = make(NVN_FORMAT_RGBA8, 16, 8), *b = make(NVN_FORMAT_RGBA8, 16, 8), *c = make(NVN_FORMAT_RGBA8, 16, 8);
      clear_op ops[3] = {clear_of(a, 3, 0), clear_of(b, 4, 4), clear_of(c, 5, 0)}; const int col[3] = {3, 4, 5}, part[3] = {0, 4, 0};
      uint64_t b0 = g_clr_batches;
      CHECK(run(ops, 3, col, part), "a partial clear between two full ones: every texture right, the partial one only in its region");
      CHECK(g_clr_batches == b0, "a partial clear is no part of a batch, and the clears around it are single"); }
    { tex_t *a = make(NVN_FORMAT_RGBA8, 16, 8), *b = make(NVN_FORMAT_RGBA8, 8, 8);
      clear_op ops[2] = {clear_of(a, 6, 0), clear_of(b, 7, 0)}; const int col[2] = {6, 7};
      uint64_t b0 = g_clr_batches;
      CHECK(run(ops, 2, col, whole), "two sizes: both cleared");
      CHECK(g_clr_batches == b0, "textures of two sizes are not one pass"); }
    { tex_t *a = make(NVN_FORMAT_RGBA8, 16, 8);
      clear_op ops[2] = {clear_of(a, 8, 0), clear_of(a, 9, 0)}; const int col[2] = {9, 9};
      uint64_t b0 = g_clr_batches;
      CHECK(run(ops, 2, col, whole), "the same texture cleared twice: the last colour wins");
      CHECK(g_clr_batches == b0, "the same texture twice is not one pass"); }
    { tex_t *a = make(NVN_FORMAT_RGBA8, 16, 8), *b = make(NVN_FORMAT_RGBA8, 16, 8);
      clear_op ops[2] = {clear_of(a, 10, 0), clear_of(b, 11, 0)}; ops[1].c.has_view = 1; ops[1].c.view = (view_t){.set_levels = 1, .base_level = 0};
      const int col[2] = {10, 11}; uint64_t b0 = g_clr_batches;
      CHECK(run(ops, 2, col, whole), "a clear through a view: both cleared");
      CHECK(g_clr_batches == b0, "a clear through a view stays alone"); }
    // 32 bytes a pixel at most: three RGBA32F (16 bytes each) give a pass of two, then the third alone
    { tex_t *a = make(NVN_FORMAT_RGBA32F, 8, 8), *b = make(NVN_FORMAT_RGBA32F, 8, 8), *c = make(NVN_FORMAT_RGBA32F, 8, 8);
      clear_op ops[3] = {clear_of(a, 12, 0), clear_of(b, 13, 0), clear_of(c, 14, 0)}; const int col[3] = {12, 13, 14};
      uint64_t b0 = g_clr_batches, n0 = g_clr_batched;
      CHECK(run(ops, 3, col, whole), "three RGBA32F clears: each its colour");
      CHECK(on ? g_clr_batches == b0 + 1 && g_clr_batched == n0 + 2 : g_clr_batches == b0, on ? "past 32 bytes a pixel the run stops: two in one pass, the third alone" : "DM_NVN_CLEAR_BATCH=0: none batched"); }
    printf("t_clear_batch (%s): %d checks, %d failed\n", on ? "on" : "DM_NVN_CLEAR_BATCH=0", checks, failed);
    return failed != 0;
} }
