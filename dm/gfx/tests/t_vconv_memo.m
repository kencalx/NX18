// The draw's vertex conversion check asked again only when the formats its vertex shader's inputs read change (nvn_mtl.m vconv_any / vconv_bind_memo, DM_NVN_VCONV_MEMO). Parts:
// 1. The per-pipeline answer agrees with the pipeline: for every vertex format the replay maps (and the integer-read-as-float ones) into a float, uint and int input, with and
//    without the shadow inputs, for an ordinary and a rasterizer-discard pipeline, and with the attribute past S.nattr, vconv_any says "converted" exactly when pso_desc gives the
//    input a conversion slot (VCONV_SLOT0 ...).
// 2. Through the production replay (mtl_exec), eight draws into one RGBA32UI pixel each: conversions (Half4 into a uint input, RGBA16UI into an int input) and none (RGBA32F into a
//    float input, RGBA32UI into a uint input, RGBA16I into an int input), with the pipeline kept between draws (a new vertex buffer only), a program change and an attribute format
//    change after a skipped draw, on a shader asked before with a conversion (the uint one) and on one whose first draw was skipped (the int one). Each pixel holds the words the old path's CPU conversion (vconv_fill) or Metal's fetch gives, bit for bit, with the switch on and with DM_NVN_VCONV_MEMO=0 (the
//    Makefile runs both): the draws without conversions are the ones counted as skipped (none at =0). Negative control: the conversion pipeline drawn with its slot holding the
//    previous draw's conversion, which a wrong skip would leave there, gives other words.
// 1b. The memo's answer against vconv_any asked afresh, over a sequence of states on one shader (float, uint and int inputs, with and without shadow inputs): attribute formats,
//    S.nattr and tf (rasterizer discard) changed one at a time or kept, every draw skipping vconv_bind exactly when vconv_any finds no converted input (never at =0).
// 3. The cost: vconv_bind's check on a vertex shader with 8 inputs and no conversion against the memo's answer, per draw; and the replay's time for 4,096 such draws.
// make GAME=<id> check_t_vconv_memo
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, ...) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL line %d: ", __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

enum { W = 8, V_TRI = 0, V_DATA = 1024, DATA_STEP = 64, NBENCH = 4096 };
static tex_t C0;
static prog_t p_u = {.serial = 99851}, p_f = {.serial = 99852}, p_i = {.serial = 99853}, p_b = {.serial = 99854};
static uint8_t ops[1 << 20] __attribute__((aligned(8))); static size_t nops;
static uint8_t *mem;   // guest memory: positions and attribute data
static void *op(uint32_t code, size_t size) { size_t sz = (sizeof(op_hdr) + size + 7) & ~(size_t)7; op_hdr h = {code, (uint32_t)sz}; memcpy(ops + nops, &h, sizeof h); void *a = ops + nops + sizeof h; memset(a, 0, sz - sizeof h); nops += sz; return a; }
static void t_state(int kind, const void *v, size_t n) { p_bind_state *b = op(OP_BIND_STATE, sizeof(p_bind_state)); b->kind = kind; memcpy(b->bytes, v, n); }
static void t_attrs(int fmt1) {   // attribute 0: the position (RGBA32F, stream 0); attribute 1: fmt1 from stream 1; both stride 16
    struct { int32_t first, n; va_st attr[2]; } a = {0, 2, {{.fmt = NVN_FORMAT_RGBA32F, .stream = 0}, {.fmt = (uint32_t)fmt1, .stream = 1}}}; memcpy(op(OP_BIND_VATTR, sizeof a), &a, sizeof a);
    struct { int32_t first, n; vs_st stream[2]; } s = {0, 2, {{.stride = 16}, {.stride = 16}}}; memcpy(op(OP_BIND_VSTREAM, sizeof s), &s, sizeof s);
    *(p_bind_vbuf1 *)op(OP_BIND_VBUF1, sizeof(p_bind_vbuf1)) = (p_bind_vbuf1){.index = 0, .size = 48, .addr = (uint64_t)(uintptr_t)(mem + V_TRI)}; }
static void t_data(int k) { *(p_bind_vbuf1 *)op(OP_BIND_VBUF1, sizeof(p_bind_vbuf1)) = (p_bind_vbuf1){.index = 1, .size = 48, .addr = (uint64_t)(uintptr_t)(mem + V_DATA + k * DATA_STEP)}; }
static void t_program(const prog_t *p) { *(p_bind_program *)op(OP_BIND_PROGRAM, sizeof(p_bind_program)) = (p_bind_program){p, 3}; }
static void t_draw_at(int x) { *(p_scissor *)op(OP_SCISSOR, sizeof(p_scissor)) = (p_scissor){x, 0, 1, 1}; *(p_draw *)op(OP_DRAW, sizeof(p_draw)) = (p_draw){.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .count = 3, .instances = 1}; }
static void t_begin(void) {
    static uint64_t f; mtl_set_frame(++f); state_reset(); memset(&R, 0, sizeof R); mtl_sub_begin();
    p_set_rt r = {.n = 1}; r.color[0] = &C0; *(p_set_rt *)op(OP_SET_RT, sizeof r) = r;
    p_viewports *v = op(OP_VIEWPORTS, sizeof(p_viewports)); v->n = 1; v->v[0][2] = W; v->v[0][3] = 1;
    ds_st ds = {.df = NVN_DEPTH_FUNC_ALWAYS}; t_state(5, &ds, sizeof ds);
}
static void t_read(uint32_t px[W][4]) {
    op(OP_END, 0); mtl_exec(ops); nops = 0; rp_end();
    id<MTLBuffer> b = [g_dev newBufferWithLength:W * 16 options:MTLResourceStorageModeShared]; res_add(b);
    [blit() copyFromTexture:tex_mtl(&C0) sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, 1, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:W * 16 destinationBytesPerImage:W * 16];
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "the submission completes"); mtl_drain();
    CHECK(!mtl_last_commit_error(), "no GPU error");
    memcpy(px, b.contents, W * 16);
}
// The draws of part 2: program, attribute 1's format, a new attribute format binding (else only the vertex buffer changes), converted on the CPU
static const struct { prog_t *p; int fmt, rebind, conv; const char *what; } D[W] = {
    {&p_u, NVN_FORMAT_RGBA16F, 1, 1, "Half4 into a uint input"},
    {&p_u, NVN_FORMAT_RGBA16F, 0, 1, "Half4 into a uint input, the pipeline kept"},
    {&p_f, NVN_FORMAT_RGBA32F, 1, 0, "RGBA32F into a float input"},
    {&p_f, NVN_FORMAT_RGBA32F, 0, 0, "RGBA32F into a float input, the pipeline kept"},
    {&p_u, NVN_FORMAT_RGBA32UI, 1, 0, "RGBA32UI into a uint input"},
    {&p_u, NVN_FORMAT_RGBA16F, 1, 1, "Half4 into a uint input after a skipped draw"},
    {&p_i, NVN_FORMAT_RGBA16I, 1, 0, "RGBA16I into an int input"},
    {&p_i, NVN_FORMAT_RGBA16UI, 1, 1, "RGBA16UI into an int input after the shader's first draw, skipped"},
};
// The words input 1 receives for draw k's data: the old path's CPU conversion for a converted draw, else Metal's fetch (the raw words; 16-bit unsigned widened with zeros, signed with the sign)
static void want_words(int k, uint32_t w[4]) {
    const uint8_t *p = mem + V_DATA + k * DATA_STEP;
    if (D[k].conv) { float o[4]; vconv_fill(D[k].fmt, (uint64_t)(uintptr_t)p, 16, 1, o); memcpy(w, o, 16); return; }
    if (D[k].fmt == NVN_FORMAT_RGBA16UI) { for (int c = 0; c < 4; c++) { uint16_t h; memcpy(&h, p + 2 * c, 2); w[c] = h; } return; }
    if (D[k].fmt == NVN_FORMAT_RGBA16I) { for (int c = 0; c < 4; c++) { int16_t h; memcpy(&h, p + 2 * c, 2); w[c] = (uint32_t)(int32_t)h; } return; }   // 16-bit signed widened with the sign
    memcpy(w, p, 16);
}

// Part 1: vconv_any against pso_desc's conversion slots, ct the input's type, shadow 1 the shadow-input entry point, discard a rasterizer-discard pipeline, nattr S.nattr
static void agree(NvShader *vs, int f, int ct, int shadow, int discard, int nattr) {
    vs->rf.nv = 2; vs->rf.has_vin = 0; vs->vfn_state = 0;
    for (int v = 0; v < 2; v++) { vs->rf.v[v].loc = (uint8_t)v; vs->rf.v[v].nvn = (uint8_t)v; vs->rf.v[v].ct = NVN_CT_FLOAT; memset(vs->rf.v[v].sh, 0xff, sizeof vs->rf.v[v].sh); }
    vs->rf.v[1].ct = (uint8_t)ct;
    if (shadow && ct != NVN_CT_FLOAT) { vs->rf.has_vin = 1; vs->vfn = vs->fn; vs->vfn_state = 1; vs->rf.v[1].sh[NVN_CT_FLOAT] = 16; vs->rf.v[1].sh[ct == NVN_CT_UINT ? NVN_CT_INT : NVN_CT_UINT] = 17; }
    pso_key k; memset(&k, 0, sizeof k); k.attr[0].fmt = NVN_FORMAT_RGBA32F; k.stream[0].stride = 16; k.stream[1].stride = 16;
    if (nattr > 1) { k.attr[1].fmt = (uint32_t)f; k.attr[1].stream = 1; k.attr[1].offset = 4; }
    if (discard) k.fsfn = DISCARD_MARK;
    state_reset(); S.nattr = nattr; S.attr[0].fmt = NVN_FORMAT_RGBA32F; S.attr[1].fmt = (uint32_t)f; S.attr[1].stream = 1; S.attr[1].offset = 4; S.stream[0].stride = 16; S.stream[1].stride = 16;
    if (nattr < 2) S.attr[1] = (va_st){0};
    MTLRenderPipelineDescriptor *d = pso_desc(&k, vs, nil, nil, 0); int slots = 0;
    for (int a = 0; a < 31; a++) { NSUInteger b = d.vertexDescriptor.attributes[a].bufferIndex; if (d.vertexDescriptor.attributes[a].format != MTLVertexFormatInvalid && b >= VCONV_SLOT0 && b < VCONV_SLOT0 + VCONV_MAX) slots++; }
    int any = vconv_any(vs, discard);
    CHECK(any == (slots > 0), "format %#x into %s%s%s%s: vconv_any %d, the pipeline has %d conversion slots", f, ct == NVN_CT_FLOAT ? "float" : ct == NVN_CT_UINT ? "uint" : "int",
          shadow ? " (shadow inputs)" : "", discard ? " (rasterizer discard)" : "", nattr < 2 ? " (past S.nattr)" : "", any, slots);
}

int main(void) { @autoreleasepool {
    mtl_init();
    int memo = vc_memo_on();
    C0 = (tex_t){.magic = MAGIC('T','E','X',0), .serial = 99857}; C0.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA32UI, .width = W, .height = 1, .depth = 1, .levels = 1, .samples = 1};
    { MTLTextureDescriptor *d = tex_desc(&C0, 0); d.usage |= MTLTextureUsageRenderTarget; id<MTLTexture> mt = [g_dev newTextureWithDescriptor:d]; CHECK(mt != nil, "target allocates"); if (!mt) return 1;
      res_add(mt); mtl_tex_init(&C0); serial_put(C0.serial, mt); }   // NOLINT(clang-analyzer-osx.cocoa.RetainCount): g_by_serial owns it
    void *m = NULL; CHECK(!posix_memalign(&m, (size_t)getpagesize(), 65536), "guest memory allocated"); if (!m) return 1;
    mem = m; memset(mem, 0, 65536); mtl_pool_add(mem, 65536);
    const float tri[3][4] = {{-1, -1, .5f, 1}, {3, -1, .5f, 1}, {-1, 3, .5f, 1}}; memcpy(mem + V_TRI, tri, sizeof tri);
    for (int k = 0; k <= W; k++) {   // three identical vertices per draw; values that differ from draw to draw, with the sign bit set in the 16-bit ones
        uint8_t e[16];
        if (k < W && D[k].fmt == NVN_FORMAT_RGBA16F) { const uint16_t h[4] = {(uint16_t)(0x3c00 + 0x111 * k), (uint16_t)(0xc000 + 7 * k), (uint16_t)(0x0001 + k), (uint16_t)(0x7bff - k)}; memcpy(e, h, 8); memset(e + 8, 0xAB, 8); }
        else if (k < W && D[k].fmt == NVN_FORMAT_RGBA16UI) { const uint16_t h[4] = {(uint16_t)(0x8001 + k), (uint16_t)(0xffff - k), (uint16_t)(0x1234 + k), (uint16_t)(0x7fff + k)}; memcpy(e, h, 8); memset(e + 8, 0xCD, 8); }
        else for (int i = 0; i < 16; i++) e[i] = (uint8_t)(k * 37 + i * 11 + 1);
        for (int v = 0; v < 3; v++) memcpy(mem + V_DATA + k * DATA_STEP + v * 16, e, 16);
    }
    NSError *error = nil;
    id<MTLLibrary> lib = t4_lib(@"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct O { float4 p [[position]]; uint4 a [[flat]]; };\n"
        "struct IU { float4 p [[attribute(0)]]; uint4 a [[attribute(1)]]; }; vertex O vu(IU i [[stage_in]]) { O o; o.p = i.p; o.a = i.a; return o; }\n"
        "struct IF { float4 p [[attribute(0)]]; float4 a [[attribute(1)]]; }; vertex O vf(IF i [[stage_in]]) { O o; o.p = i.p; o.a = as_type<uint4>(i.a); return o; }\n"
        "struct II { float4 p [[attribute(0)]]; int4 a [[attribute(1)]]; }; vertex O vi(II i [[stage_in]]) { O o; o.p = i.p; o.a = as_type<uint4>(i.a); return o; }\n"
        "struct I8 { float4 p [[attribute(0)]]; float4 a1 [[attribute(1)]]; float4 a2 [[attribute(2)]]; float4 a3 [[attribute(3)]]; float4 a4 [[attribute(4)]]; float4 a5 [[attribute(5)]]; float4 a6 [[attribute(6)]]; float4 a7 [[attribute(7)]]; };\n"
        "vertex O v8(I8 i [[stage_in]]) { O o; o.p = i.p; o.a = as_type<uint4>(i.a1 + i.a2 + i.a3 + i.a4 + i.a5 + i.a6 + i.a7); return o; }\n"
        "fragment uint4 frag(O i [[stage_in]]) { return i.a; }\n", nil, &error);
    CHECK(lib != nil, "the test shaders compile"); if (!lib) { fprintf(stderr, "%s\n", error.localizedDescription.UTF8String); return 1; }

    // Part 1
    { NvShader *vs = [NvShader new]; vs->fn = t4_fn(lib, @"vu"); vs->stage = 0; snprintf(vs->key, sizeof vs->key, "vconv_memo_b");
      int n = 0;
      for (int f = 1; f <= 0x9A; f++) {
          int ib, is; if (vfmt(f) == MTLVertexFormatInvalid && !vconv_i2f(f, &ib, &is)) continue;
          n++;
          for (int ct = NVN_CT_FLOAT; ct <= NVN_CT_INT; ct++) for (int sh = 0; sh < 2; sh++) for (int dc = 0; dc < 2; dc++) agree(vs, f, ct, sh, dc, 2);
          agree(vs, f, NVN_CT_UINT, 0, 0, 1);
      }
      CHECK(n > 60, "%d vertex formats checked", n); }

    // Part 1b: the memo over a sequence of states (vconv_bind_memo with no encoder and no vertex buffers: a draw that asks vconv_bind binds nothing)
    { int fl[256], nf = 0;
      for (int f = 1; f <= 0x9A; f++) { int ib, is; if (vfmt(f) != MTLVertexFormatInvalid || vconv_i2f(f, &ib, &is)) fl[nf++] = f; }
      p_draw dw = {.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .count = 3, .instances = 1}; uint32_t rng = 12345; int nskip = 0, nbind = 0, nre = 0;
      #define RND(n) ((int)((rng = rng * 1664525u + 1013904223u) >> 8) % (n))
      for (int sh = 0; sh < 2; sh++) {
          NvShader *vs = [NvShader new]; vs->fn = t4_fn(lib, @"vu"); vs->stage = 0; snprintf(vs->key, sizeof vs->key, "vconv_memo_s%d_b", sh);
          static const int ct4[4] = {NVN_CT_FLOAT, NVN_CT_UINT, NVN_CT_INT, NVN_CT_FLOAT}; vs->rf.nv = 4; vs->rf.has_vin = sh;
          for (int v = 0; v < 4; v++) { vs->rf.v[v].loc = (uint8_t)v; vs->rf.v[v].nvn = (uint8_t)v; vs->rf.v[v].ct = (uint8_t)ct4[v]; memset(vs->rf.v[v].sh, 0xff, sizeof vs->rf.v[v].sh); }
          if (sh) { vs->vfn = vs->fn; vs->vfn_state = 1; vs->rf.v[1].sh[NVN_CT_FLOAT] = 16; vs->rf.v[1].sh[NVN_CT_INT] = 17; vs->rf.v[2].sh[NVN_CT_FLOAT] = 18; vs->rf.v[2].sh[NVN_CT_UINT] = 19; }
          state_reset(); S.nattr = 4; for (int v = 0; v < 4; v++) S.attr[v] = (va_st){.fmt = NVN_FORMAT_RGBA32F}; S.stream[0].stride = 16;
          int tf = 0;
          for (int i = 0; i < 4000; i++) {
              int what = RND(8);   // 0-3: a format, 4: S.nattr, 5: tf, 6-7: the same state again
              if (what < 4) S.attr[what].fmt = (uint32_t)fl[RND(nf)]; else if (what == 4) S.nattr = 1 + RND(4); else if (what == 5) tf = !tf;
              uint64_t s0 = g_vc_skip; int want = memo && !vconv_any(vs, tf);
              vconv_bind_memo(nil, vs, tf, &dw, NULL);
              int got = (int)(g_vc_skip - s0); nskip += got; nbind += !got; nre += what >= 6;
              CHECK(got == want, "shader %d step %d (formats %#x %#x %#x %#x, nattr %d, tf %d): the draw %s vconv_bind, vconv_any says %d", sh, i, S.attr[0].fmt, S.attr[1].fmt, S.attr[2].fmt, S.attr[3].fmt, S.nattr, tf, got ? "skipped" : "ran", vconv_any(vs, tf));
          }
      }
      #undef RND
      CHECK(memo ? nskip > 500 && nbind > 500 : !nskip, "the sequence skipped %d draws and ran vconv_bind at %d (%d repeats)", nskip, nbind, nre); }

    // Part 2
    NvShader *sv[3]; static NSString *const fnn[3] = {@"vu", @"vf", @"vi"}; static const int cts[3] = {NVN_CT_UINT, NVN_CT_FLOAT, NVN_CT_INT}; prog_t *pp[3] = {&p_u, &p_f, &p_i};
    for (int i = 0; i < 3; i++) {
        NvShader *s = sv[i] = [NvShader new]; s->fn = t4_fn(lib, fnn[i]); s->stage = 0; snprintf(s->key, sizeof s->key, "vconv_memo_%d_b", i);
        s->rf.nv = 2; s->rf.pos_attr = -1;
        for (int v = 0; v < 2; v++) { s->rf.v[v].loc = (uint8_t)v; s->rf.v[v].nvn = (uint8_t)v; s->rf.v[v].ct = NVN_CT_FLOAT; memset(s->rf.v[v].sh, 0xff, sizeof s->rf.v[v].sh); }
        s->rf.v[1].ct = (uint8_t)cts[i];
        NvProg *p = [NvProg new]; p->sh[0] = s; p->sh[1] = [NvShader new]; p->sh[1]->fn = t4_fn(lib, @"frag"); p->sh[1]->stage = 1;
        p->sh[1]->rf.color_known = 1; p->sh[1]->rf.color_mask = 1; p->sh[1]->rf.fcols_known = 1; p->sh[1]->rf.ucols = 1; serial_put(pp[i]->serial, p);
    }
    uint64_t skip0 = g_vc_skip; uint32_t px[W][4];
    t_begin();
    for (int k = 0; k < W; k++) { if (D[k].rebind || !k) { t_program(D[k].p); t_attrs(D[k].fmt); } t_data(k); t_draw_at(k); }
    t_read(px);
    int nskip = 0; for (int k = 0; k < W; k++) nskip += !D[k].conv;
    CHECK(g_vc_skip - skip0 == (uint64_t)(memo ? nskip : 0), "%llu draws skipped the conversion check, expected %d", (unsigned long long)(g_vc_skip - skip0), memo ? nskip : 0);
    for (int k = 0; k < W; k++) { uint32_t w[4]; want_words(k, w);
        CHECK(!memcmp(px[k], w, 16), "draw %d (%s): got %08x %08x %08x %08x, want %08x %08x %08x %08x", k, D[k].what, px[k][0], px[k][1], px[k][2], px[k][3], w[0], w[1], w[2], w[3]); }
    // Negative control: draw 1's pipeline (a conversion) with draw 0's conversion left in its slot, as a draw that skipped vconv_bind wrongly would read it
    { uint32_t w0[4], w1[4]; want_words(0, w0); want_words(1, w1);
      CHECK(memcmp(w0, w1, 16), "negative control: draws 0 and 1 convert different data");
      t_begin(); t_program(&p_u); t_attrs(NVN_FORMAT_RGBA16F); t_data(0); t_draw_at(0);
      state_op(OP_BIND_VBUF1, &(p_bind_vbuf1){.index = 1, .size = 48, .addr = (uint64_t)(uintptr_t)(mem + V_DATA + DATA_STEP)});
      uint32_t px2[W][4]; op(OP_END, 0); mtl_exec(ops); nops = 0;
      // the same encoder, pipeline and slots, a draw with no vconv_bind: what a wrong skip draws
      id<MTL4RenderCommandEncoder> en = (id<MTL4RenderCommandEncoder>)g_enc; CHECK(en != nil, "the pass is open");
      if (en) { enc_r_scissor(en, (MTLScissorRect){1, 0, 1, 1}); bind_vbufs(en, &sv[0]->rf, &(p_draw){.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .count = 3, .instances = 1}, NULL);
                encode_args((id<MTL4CommandEncoder>)(id)en, sv[0], 0, 1); enc_r_draw(en, MTLPrimitiveTypeTriangle, 0, 3); }
      nops = 0; op(OP_END, 0); t_read(px2);
      CHECK(!memcmp(px2[0], w0, 16), "negative control: draw 0 converted");
      CHECK(memcmp(px2[1], w1, 16) && !memcmp(px2[1], w0, 16), "negative control: a draw without its conversion reads the previous one's (got %08x, the right words %08x, the stale %08x)", px2[1][0], w1[0], w0[0]); }

    // Part 3: the check's cost per draw, then the replay's
    { NvShader *s = [NvShader new]; s->fn = t4_fn(lib, @"v8"); s->stage = 0; snprintf(s->key, sizeof s->key, "vconv_memo_8_b"); s->rf.nv = 8; s->rf.pos_attr = -1;
      static const int f8[8] = {NVN_FORMAT_RGBA32F, NVN_FORMAT_RGBA16F, NVN_FORMAT_RGBA8, NVN_FORMAT_RGBA32F, NVN_FORMAT_RGBA16F, NVN_FORMAT_RGBA8, NVN_FORMAT_RGBA32F, NVN_FORMAT_RGBA16F};
      for (int v = 0; v < 8; v++) { s->rf.v[v].loc = (uint8_t)v; s->rf.v[v].nvn = (uint8_t)v; s->rf.v[v].ct = NVN_CT_FLOAT; memset(s->rf.v[v].sh, 0xff, sizeof s->rf.v[v].sh); }
      state_reset(); S.nattr = 8; for (int v = 0; v < 8; v++) { S.attr[v].fmt = (uint32_t)f8[v]; S.attr[v].stream = 0; S.attr[v].offset = 0; } S.stream[0].stride = 16;
      CHECK(!vconv_any(s, 0), "the 8-input shader has no conversion");
      p_draw dw = {.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .count = 3, .instances = 1}; enum { N = 2000000 };
      double best_old = 1e30, best_new = 1e30;
      for (int rep = 0; rep < 5; rep++) {
          uint64_t t0 = bp_now(); for (int i = 0; i < N; i++) { vconv_bind(nil, s, 0, &dw, NULL); __asm__ volatile("" ::: "memory"); }
          uint64_t t1 = bp_now(); for (int i = 0; i < N; i++) { vconv_bind_memo(nil, s, 0, &dw, NULL); __asm__ volatile("" ::: "memory"); }   // asked at the first, the shader's memo after
          uint64_t t2 = bp_now();
          if ((double)(t1 - t0) / N < best_old) best_old = (double)(t1 - t0) / N; if ((double)(t2 - t1) / N < best_new) best_new = (double)(t2 - t1) / N;
      }
      printf("check per draw, 8 inputs, no conversion: vconv_bind %.1f ns, the memo's skip %.1f ns%s\n", best_old, best_new, memo ? "" : " (DM_NVN_VCONV_MEMO=0: both are vconv_bind)");
      NvProg *p = [NvProg new]; p->sh[0] = s; p->sh[1] = [NvShader new]; p->sh[1]->fn = t4_fn(lib, @"frag"); p->sh[1]->stage = 1; p->sh[1]->rf.color_known = 1; p->sh[1]->rf.color_mask = 1; p->sh[1]->rf.fcols_known = 1; p->sh[1]->rf.ucols = 1; serial_put(p_b.serial, p);
      double best = 1e30;
      for (int rep = 0; rep < 5; rep++) {
          t_begin(); t_program(&p_b);
          { struct { int32_t first, n; va_st attr[8]; } a = {0, 8, {{0}}}; for (int v = 0; v < 8; v++) a.attr[v] = (va_st){.fmt = (uint32_t)f8[v], .stream = 0}; memcpy(op(OP_BIND_VATTR, sizeof a), &a, sizeof a);
            struct { int32_t first, n; vs_st stream[1]; } st = {0, 1, {{.stride = 16}}}; memcpy(op(OP_BIND_VSTREAM, sizeof st), &st, sizeof st);
            *(p_bind_vbuf1 *)op(OP_BIND_VBUF1, sizeof(p_bind_vbuf1)) = (p_bind_vbuf1){.index = 0, .size = 48, .addr = (uint64_t)(uintptr_t)(mem + V_TRI)}; }
          for (int i = 0; i < NBENCH; i++) t_draw_at(i % W);
          op(OP_END, 0); uint64_t t0 = bp_now(); mtl_exec(ops); uint64_t t1 = bp_now(); nops = 0; rp_end();
          CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "the timed submission completes"); mtl_drain();
          if ((double)(t1 - t0) < best) best = (double)(t1 - t0);
      }
      printf("replay of %d draws, 8 inputs, no conversion (%s): best of 5 %.3f ms, %.0f ns a draw\n", NBENCH, memo ? "memo" : "DM_NVN_VCONV_MEMO=0", best / 1e6, best / NBENCH); }

    mtl_pool_del(mem); mtl_drain(); free(mem);
    printf("t_vconv_memo (%s): %d checks, %d failed\n", memo ? "memo on" : "DM_NVN_VCONV_MEMO=0", checks, failed);
    return failed != 0;
} }
