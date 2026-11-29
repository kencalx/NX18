// #702: real pass setup, pipeline lookup and literal GPU plane readback, without game files.
// Upstream NXNative 92dea66c4 (#3462): a colour format Metal cannot render to (a depth, stencil, compressed or unknown format) never reaches a pipeline build (both compiler
// paths), a depth texture on a colour slot with no colour shadow is left unattached (the pass opens, its slot records no format) while one through a colour view of its pixel size
// draws through the shadow, the prediction's slot format agrees, and the prewarm list's R rows with such a colour format are dropped (the valid row kept).
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#include "../nvn/nvn_pso_ds.h"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)

static void keys(void) {
    // Expected tuples are literal API formats, independent of the normalizer.
    const uint32_t cases[][4] = {
        {0, 0, 0, 0}, {250, 0, 250, 0}, {252, 0, 252, 0}, {0, 253, 0, 253}, {0, 261, 0, 261},
        {260, 260, 260, 260}, {0, 260, 260, 260}, {260, 0, 260, 260},
        {250, 260, 250, 260}, {260, 253, 260, 253}, {70, 0, 70, 0}, {0, 0xffffffffu, 0, 0xffffffffu},
    };
    for (unsigned i = 0; i < sizeof cases / sizeof *cases; i++) {
        pso_key raw = {.dfmt = cases[i][0], .sfmt = cases[i][1]}, k = raw;
        pso_key_norm(&k, 0);
        CHECK(k.dfmt == cases[i][2] && k.sfmt == cases[i][3], "live key resolves only a missing combined plane");
        pso_skey sk, parsed; char hex[sizeof sk * 2 + 1];
        pso_skey_from(&raw, nil, nil, 0, NULL, &sk); pso_skey_hex(&sk, hex);
        int rc = pso_skey_parse(hex, &parsed);
        CHECK(!rc, "historical prewarm row parses"); if (rc) continue;
        CHECK(parsed.k.dfmt == cases[i][2] && parsed.k.sfmt == cases[i][3], "prewarm and live formats agree");
        CHECK(pso_ds_valid(k.dfmt, k.sfmt) == (i < 8), "conflicting and non-renderable formats remain invalid");
        pso_key again = k; pso_key_norm(&again, 0);
        CHECK(again.dfmt == k.dfmt && again.sfmt == k.sfmt, "format normalization is idempotent");
    }
    CHECK(PSO_D16 == MTLPixelFormatDepth16Unorm && PSO_D32 == MTLPixelFormatDepth32Float && PSO_S8 == MTLPixelFormatStencil8
          && PSO_D32S8 == MTLPixelFormatDepth32Float_Stencil8 && PSO_X32S8 == MTLPixelFormatX32_Stencil8, "serialized constants match the Metal SDK");
}

static tex_t texture(int format) {
    static uint64_t serial = 980000;
    serial++;
    tex_t t = {.magic = MAGIC('T','E','X',0), .serial = serial, .off = (int64_t)serial << 20};
    t.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = format, .width = 8, .height = 8, .depth = 1, .levels = 1, .samples = 1};
    return t;
}
static void seed(const tex_t *t) {
    id<MTLTexture> base = tex_mtl(t);
    CHECK(base != nil, "NVN target allocates"); if (!base) exit(1);
    T4 *cb = t4_begin();   // finish the production zero-fill before poisoning the planes
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor new];
    if (t->d.format != NVN_FORMAT_STENCIL8) {
        p.depthAttachment.texture = base; p.depthAttachment.loadAction = MTLLoadActionClear;
        p.depthAttachment.storeAction = MTLStoreActionStore; p.depthAttachment.clearDepth = .75;
    }
    if (t->d.format == NVN_FORMAT_STENCIL8 || t->d.format == NVN_FORMAT_DEPTH24_STENCIL8 || t->d.format == NVN_FORMAT_DEPTH32F_STENCIL8) {
        p.stencilAttachment.texture = base; p.stencilAttachment.loadAction = MTLLoadActionClear;
        p.stencilAttachment.storeAction = MTLStoreActionStore; p.stencilAttachment.clearStencil = 0xa5;
    }
    t4_end(cb, t4_pass(cb, p)); t4_wait(cb);
    CHECK(cb->status == MTLCommandBufferStatusCompleted, "initial plane values reach the GPU");
}
static NSData *read_plane(const tex_t *t, unsigned bpp, MTLBlitOption option) {
    id<MTLTexture> source = tex_mtl(t);
    CHECK(source != nil, "attachment exists for readback"); if (!source) exit(1);
    id<MTLBuffer> b = [g_dev newBufferWithLength:2048 options:MTLResourceStorageModeShared];
    CHECK(b != nil, "readback buffer allocates"); if (!b) exit(1);
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb);
    t4_use(cb, source), t4_use(cb, b), [e copyFromTexture:source sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(8,8,1)
        toBuffer:b destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:2048 options:option];
    t4_end(cb, e); t4_wait(cb);
    CHECK(cb->status == MTLCommandBufferStatusCompleted, "literal plane readback completes");
    NSMutableData *result = [NSMutableData dataWithLength:64 * bpp];
    for (unsigned y = 0; y < 8; y++) memcpy((uint8_t *)result.mutableBytes + y * 8 * bpp, (uint8_t *)b.contents + y * 256, 8 * bpp);
    return result;
}
static NvProg *program(id<MTLLibrary> lib) {
    NvProg *p = [NvProg new];
    p->sh[0] = [NvShader new]; p->sh[1] = [NvShader new];
    strcpy(p->sh[0]->key, "ds-vs"); strcpy(p->sh[1]->key, "ds-fs"); p->sh[1]->stage = 1;
    p->sh[0]->fn = fn4_note(t4_fn(lib, @"v"), lib, @"v", nil);
    p->sh[1]->fn = fn4_note(t4_fn(lib, @"f"), lib, @"f", nil);
    p->sh[1]->rf.color_known = 1; p->sh[1]->rf.color_mask = 1;
    return p;
}

static void draws(NvProg *p) {
    uint32_t cache_before = g_pso.n;
    const struct { int format, dw, sw, color; uint32_t df, sf; } cases[] = {
        {0, 0, 0, 1, 0, 0},
        {NVN_FORMAT_DEPTH16, 1, 0, 1, 250, 0}, {NVN_FORMAT_DEPTH32F, 1, 0, 1, 252, 0},
        {NVN_FORMAT_STENCIL8, 0, 1, 1, 0, 253},
        {NVN_FORMAT_DEPTH24_STENCIL8, 1, 1, 1, 260, 260}, {NVN_FORMAT_DEPTH32F_STENCIL8, 1, 1, 1, 260, 260},
        {NVN_FORMAT_DEPTH32F, 1, 0, 1, 252, 0}, {0, 0, 0, 1, 0, 0}, {0, 0, 0, 0, 0, 0},
    };
    id<MTLRenderPipelineState> seen[sizeof cases / sizeof *cases]; memset(seen, 0, sizeof seen);
    tex_t color = texture(NVN_FORMAT_RGBA8);
    for (unsigned i = 0; i < sizeof cases / sizeof *cases; i++) {
        tex_t ds = texture(cases[i].format); if (cases[i].format) seed(&ds);
        state_reset(); memset(&R, 0, sizeof R);
        S.ds = (ds_st){.dt = cases[i].dw, .dw = cases[i].dw, .df = NVN_DEPTH_FUNC_ALWAYS, .st = cases[i].sw,
            .sf_f = NVN_STENCIL_FUNC_ALWAYS, .sf_b = NVN_STENCIL_FUNC_ALWAYS,
            .fail_f = NVN_STENCIL_OP_KEEP, .zfail_f = NVN_STENCIL_OP_KEEP, .zpass_f = NVN_STENCIL_OP_REPLACE,
            .fail_b = NVN_STENCIL_OP_KEEP, .zfail_b = NVN_STENCIL_OP_KEEP, .zpass_b = NVN_STENCIL_OP_REPLACE};
        S.st_vmask[0] = S.st_vmask[1] = S.st_wmask[0] = S.st_wmask[1] = 255;
        R.has_rt = R.has_sc = 1; R.sc = (p_scissor){0,0,8,8}; R.rt.n = cases[i].color;
        if (cases[i].color) { R.rt.color[0] = &color; R.clear_c[0] = 1; R.cc[0] = MTLClearColorMake(0,0,1,1); }
        if (cases[i].format) R.rt.depth = &ds;
        mtl_sub_begin(); id<MTL4RenderCommandEncoder> e = rp_begin_ex(0);
        CHECK(e != nil, "production pass opens");
        CHECK(g_pass.dfmt == cases[i].df && g_pass.sfmt == cases[i].sf, "physical formats match literal expected pipeline formats");
        uint64_t before = g_pb_built + g_pb_spec;
        id<MTLRenderPipelineState> ps = pso_get_(p); seen[i] = ps;
        CHECK(ps != nil, "production pipeline lookup succeeds");
        for (unsigned j = 0; j < i; j++) if (cases[i].color == cases[j].color && cases[i].df == cases[j].df && cases[i].sf == cases[j].sf) {
            CHECK(ps == seen[j], "returning to an effective format pair reuses its pipeline");
            CHECK(g_pb_built + g_pb_spec == before, "format transition cache hit compiles nothing");
        }
        // NOLINTBEGIN(clang-analyzer-osx.cocoa.RetainCount): dss_get retains the state in g_dss through hm_put_id's CFBridgingRetain
        if (e && ps) {
            id<MTLDepthStencilState> ds_state = dss_get(g_pass.hd, g_pass.hs);
            enc_r_pso(e, ps);
            enc_r_dss(e, ds_state);
            enc_r_stencil_ref(e, 0x5a, 0x5a);
            enc_r_viewport(e, (MTLViewport){0,0,8,8,0,1}); enc_r_scissor(e, (MTLScissorRect){0,0,8,8});
            enc_r_cull(e, MTLCullModeNone); enc_r_draw(e, MTLPrimitiveTypeTriangle, 0, 3);
        }
        // NOLINTEND(clang-analyzer-osx.cocoa.RetainCount)
        mtl_sub_commit(); mtl_drain(); CHECK(!mtl_last_commit_error(), "production draw completes without Metal errors");
        if (cases[i].color) {
            NSData *bytes = read_plane(&color, 4, MTLBlitOptionNone); const uint8_t *v = bytes.bytes; int good = 1;
            for (unsigned n = 0; n < 64; n++) good &= v[4*n] == 255 && v[4*n+1] == 0 && v[4*n+2] == 0 && v[4*n+3] == 255;
            CHECK(good, "draw writes literal red pixels through the resolved pipeline");
        }
        int combined = cases[i].format == NVN_FORMAT_DEPTH24_STENCIL8 || cases[i].format == NVN_FORMAT_DEPTH32F_STENCIL8;
        if (cases[i].format && cases[i].format != NVN_FORMAT_STENCIL8) {
            unsigned bpp = cases[i].format == NVN_FORMAT_DEPTH16 ? 2 : 4;
            NSData *bytes = read_plane(&ds, bpp, combined ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone); int good = 1;
            for (unsigned n = 0; n < 64; n++) {
                if (bpp == 2) good &= abs((int)((const uint16_t *)bytes.bytes)[n] - (cases[i].dw ? 16384 : 49151)) <= 1;
                else good &= ((const float *)bytes.bytes)[n] == (cases[i].dw ? .25f : .75f);
            }
            CHECK(good, "depth writes are correct");
        }
        if (combined || cases[i].format == NVN_FORMAT_STENCIL8) {
            NSData *bytes = read_plane(&ds, 1, combined ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionNone); int good = 1;
            for (unsigned n = 0; n < 64; n++) good &= ((const uint8_t *)bytes.bytes)[n] == (cases[i].sw ? 0x5a : 0xa5);
            CHECK(good, "stencil writes are correct");
        }
        if (cases[i].format) mtl_tex_release(&ds);
    }
    CHECK(g_pso.n == cache_before + 6, "five format pairs and the colour-free pass have distinct cache entries");
    mtl_tex_release(&color);
}

// Each face tests its own stencil reference (SetStencilRef takes a face; docs/reference/rendering.md, "Front and back stencil reference values"). The plane holds 0xa5 and
// both faces test EQUAL with KEEP: the triangle passes only where its face's own value is 0xa5. The vertex shader's triangle winds counter-clockwise, so with a clockwise front
// it is a back face and with a counter-clockwise front a front face. Under DM_NVN_ENC_THREAD=1 the call goes through the recorder's RO_R_SREF, which must carry both values.
static void two_sided_ref(NvProg *p) {
    const struct { MTLWinding front; uint32_t ref_f, ref_b; int pass; } cases[] = {
        {MTLWindingClockwise, 0x00, 0xa5, 1},          // back face, its own value matches (the front value alone failed here)
        {MTLWindingClockwise, 0xa5, 0x00, 0},          // back face, only the front value matches
        {MTLWindingCounterClockwise, 0xa5, 0x00, 1},   // front face, its own value matches
        {MTLWindingCounterClockwise, 0x00, 0xa5, 0},   // front face, only the back value matches
    };
    tex_t color = texture(NVN_FORMAT_RGBA8);
    for (unsigned i = 0; i < sizeof cases / sizeof *cases; i++) {
        tex_t ds = texture(NVN_FORMAT_DEPTH24_STENCIL8); seed(&ds);
        state_reset(); memset(&R, 0, sizeof R);
        S.ds = (ds_st){.dt = 0, .dw = 0, .df = NVN_DEPTH_FUNC_ALWAYS, .st = 1, .sf_f = NVN_STENCIL_FUNC_EQUAL, .sf_b = NVN_STENCIL_FUNC_EQUAL,
            .fail_f = NVN_STENCIL_OP_KEEP, .zfail_f = NVN_STENCIL_OP_KEEP, .zpass_f = NVN_STENCIL_OP_KEEP,
            .fail_b = NVN_STENCIL_OP_KEEP, .zfail_b = NVN_STENCIL_OP_KEEP, .zpass_b = NVN_STENCIL_OP_KEEP};
        S.st_vmask[0] = S.st_vmask[1] = S.st_wmask[0] = S.st_wmask[1] = 255;
        R.has_rt = R.has_sc = 1; R.sc = (p_scissor){0,0,8,8}; R.rt.n = 1;
        R.rt.color[0] = &color; R.clear_c[0] = 1; R.cc[0] = MTLClearColorMake(0,0,1,1); R.rt.depth = &ds;
        mtl_sub_begin(); id<MTL4RenderCommandEncoder> e = rp_begin_ex(0);
        CHECK(e != nil, "two-sided stencil pass opens");
        id<MTLRenderPipelineState> ps = pso_get_(p);
        CHECK(ps != nil, "two-sided stencil pipeline lookup succeeds");
        // NOLINTBEGIN(clang-analyzer-osx.cocoa.RetainCount): dss_get retains the state in g_dss through hm_put_id's CFBridgingRetain
        if (e && ps) {
            enc_r_pso(e, ps); enc_r_dss(e, dss_get(g_pass.hd, g_pass.hs)); enc_r_stencil_ref(e, cases[i].ref_f, cases[i].ref_b);
            enc_r_viewport(e, (MTLViewport){0,0,8,8,0,1}); enc_r_scissor(e, (MTLScissorRect){0,0,8,8});
            enc_r_cull(e, MTLCullModeNone); enc_r_winding(e, cases[i].front); enc_r_draw(e, MTLPrimitiveTypeTriangle, 0, 3);
        }
        // NOLINTEND(clang-analyzer-osx.cocoa.RetainCount)
        mtl_sub_commit(); mtl_drain(); CHECK(!mtl_last_commit_error(), "two-sided stencil draw completes without Metal errors");
        NSData *bytes = read_plane(&color, 4, MTLBlitOptionNone); const uint8_t *v = bytes.bytes; int good = 1;
        for (unsigned n = 0; n < 64; n++) good &= cases[i].pass ? v[4*n] == 255 && v[4*n+2] == 0 : v[4*n] == 0 && v[4*n+2] == 255;
        CHECK(good, cases[i].pass ? "a face passes against its own stencil reference value" : "a face does not pass against the other face's reference value");
        mtl_tex_release(&ds);
    }
    mtl_tex_release(&color);
}

// The same through the replay: OP_STENCIL sets one face's value (S.st_ref), and draw_ sends both and resends when either changes (g_ed.sref, g_ed.sref_b). Four back-face draws
// in one encoder, two rows each, on a plane of 0xa5 with EQUAL/KEEP: (front 0, back 0xa5) passes; the back value alone set to 0 fails (the cache must notice a back-only change);
// the front value set to 0xa5 still fails (a back face does not test it); the back value alone set to 0xa5 again passes.
static void two_sided_ref_replay(NvProg *p) {
    static prog_t program = {.serial = 980900}; serial_put(program.serial, p);
    tex_t color = texture(NVN_FORMAT_RGBA8), ds = texture(NVN_FORMAT_DEPTH24_STENCIL8); seed(&ds);
    uint8_t *commands; if (posix_memalign((void **)&commands, getpagesize(), 65536)) abort(); memset(commands, 0, 65536); mtl_pool_add(commands, 65536);
    size_t used = 0;
    #define EMIT(OP, X) do { size_t z = (8 + sizeof(X) + 7) & ~7ull; op_hdr h = {OP, (uint32_t)z}; memcpy(commands + used, &h, 8); memcpy(commands + used + 8, &(X), sizeof(X)); used += z; } while (0)
    p_set_rt rt = {.n = 1, .depth = &ds}; rt.color[0] = &color; EMIT(OP_SET_RT, rt);
    p_clear_color cl = {.index = 0, .mask = 15, .rgba = {0, 0, 1, 1}}; EMIT(OP_CLEAR_COLOR, cl);
    p_bind_program bp = {&program, 3}; EMIT(OP_BIND_PROGRAM, bp);
    const struct { int face; uint32_t ref; int pass; } steps[] = {{2, 0xa5, 1}, {2, 0x00, 0}, {1, 0xa5, 0}, {2, 0xa5, 1}};
    p_stencil front0 = {.face = 1, .ref = 0, .which = 2}; EMIT(OP_STENCIL, front0);
    for (int k = 0; k < 4; k++) {
        p_stencil st = {.face = steps[k].face, .ref = (int32_t)steps[k].ref, .which = 2}; EMIT(OP_STENCIL, st);
        p_scissor sc = {0, 2 * k, 8, 2}; EMIT(OP_SCISSOR, sc);
        p_draw dr = {.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .count = 3, .instances = 1}; EMIT(OP_DRAW, dr);
    }
    op_hdr end = {OP_END, 8}; memcpy(commands + used, &end, 8);
    #undef EMIT
    state_reset(); memset(&R, 0, sizeof R);
    S.ds = (ds_st){.dt = 0, .dw = 0, .df = NVN_DEPTH_FUNC_ALWAYS, .st = 1, .sf_f = NVN_STENCIL_FUNC_EQUAL, .sf_b = NVN_STENCIL_FUNC_EQUAL,
        .fail_f = NVN_STENCIL_OP_KEEP, .zfail_f = NVN_STENCIL_OP_KEEP, .zpass_f = NVN_STENCIL_OP_KEEP,
        .fail_b = NVN_STENCIL_OP_KEEP, .zfail_b = NVN_STENCIL_OP_KEEP, .zpass_b = NVN_STENCIL_OP_KEEP};
    S.st_vmask[0] = S.st_vmask[1] = S.st_wmask[0] = S.st_wmask[1] = 255;
    S.poly.cull = NVN_FACE_NONE; S.poly.front = g_queue_origin_ll ? NVN_FRONT_FACE_CCW : NVN_FRONT_FACE_CW;   // a clockwise front: the vertex shader's counter-clockwise triangle is a back face
    mtl_sub_begin(); mtl_exec(commands);
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "replayed two-sided stencil draws complete");
    CHECK(!mtl_last_commit_error(), "replayed two-sided stencil draws have no Metal errors");
    NSData *bytes = read_plane(&color, 4, MTLBlitOptionNone); const uint8_t *v = bytes.bytes;
    for (int k = 0; k < 4; k++) {
        int good = 1;
        for (unsigned n = 16 * k; n < 16 * (k + 1); n++) good &= steps[k].pass ? v[4*n] == 255 && v[4*n+2] == 0 : v[4*n] == 0 && v[4*n+2] == 255;
        if (!good) fprintf(stderr, "replayed two-sided stencil step %d: pixel (%u,%u) %u,%u,%u\n", k, 0u, 2u * k, v[64*k], v[64*k+1], v[64*k+2]);
        CHECK(good, steps[k].pass ? "a replayed back face passes against its own reference value" : "a replayed back face does not pass against a stale or front reference value");
    }
    mtl_pool_del(commands); mtl_drain(); free(commands);
    mtl_tex_release(&ds); mtl_tex_release(&color);
}

static void invalid_descriptors(NvProg *p) {
    const uint32_t cases[][2] = {{0,260}, {260,0}, {250,260}, {260,253}, {70,0}, {0,70}, {0xffffffffu,0}};
    for (unsigned i = 0; i < sizeof cases / sizeof *cases; i++) for (int compile = 0; compile <= 1; compile++) {
        pso_key k = {.dfmt = cases[i][0], .sfmt = cases[i][1], .samples = 1}; k.cfmt[0] = 70;
        NSError *error = nil;
        CHECK(!pso_build_ex(pso_desc(&k, p->sh[0], p->sh[1], nil, 0), 0, &error, compile), "invalid descriptor is rejected before either Metal compiler path");
        CHECK(error.code == 1 && [error.domain isEqual:@"nxnative.NVN.Pipeline"], "invalid descriptor reports an explicit input error");
    }
    // A colour format Metal cannot render to, on slot 0 and on slot 3: rejected before either compiler path, with an explicit error naming the slot
    const uint32_t bad_color[] = {PSO_D32, PSO_D16, PSO_S8, PSO_D32S8, PSO_X32S8, 130, 204, 1, 0xffffffffu};
    const int slots[] = {0, 3};
    for (unsigned s = 0; s < sizeof slots / sizeof *slots; s++)
        for (unsigned i = 0; i < sizeof bad_color / sizeof *bad_color; i++)
            for (int compile = 0; compile <= 1; compile++) {
                pso_key k = {.samples = 1}; k.cfmt[0] = 70; k.cfmt[slots[s]] = bad_color[i];
                NSError *error = nil;
                CHECK(!pso_build_ex(pso_desc(&k, p->sh[0], p->sh[1], nil, 0), 0, &error, compile), "a colour format Metal cannot render to is rejected before either compiler path");
                NSString *slot = [NSString stringWithFormat:@"colour attachment %d", slots[s]];
                CHECK(error.code == 1 && [error.domain isEqual:@"nxnative.NVN.Pipeline"] && [error.localizedDescription containsString:slot], "and reports an explicit input error naming the slot");
                CHECK(!pso_base_made(&k, p->sh[0], p->sh[1]), "its base is never taken as made");
            }
    pso_key ok = {.samples = 1}; ok.cfmt[0] = 70; ok.cfmt[1] = MTLPixelFormatR32Float; NSError *error = nil;
    CHECK(pso_build_ex(pso_desc(&ok, p->sh[0], p->sh[1], nil, 0), 0, &error, 1) != nil, "a pipeline with two colour formats a pass attaches still builds (negative control)");
}

// A depth texture on a colour slot (upstream 92dea66c4): with no view of a colour format it is not attached, and the pass opens with its other slot; through an R32F view it
// draws through the R32F shadow; through a view of its own depth format it is not attached either. The prediction's slot format agrees. warm_parse drops the R row with
// Depth32Float on colour slot 0 and keeps the R32F one
static void depth_as_color(NvProg *p) {
    tex_t d32 = texture(NVN_FORMAT_DEPTH32F), color = texture(NVN_FORMAT_RGBA8);
    id<MTLTexture> md = tex_mtl(&d32);
    CHECK(md != nil && md.pixelFormat == MTLPixelFormatDepth32Float, "a Depth32Float texture is made"); if (!md) return;
    view_t r32v = {.set_format = 1, .format = NVN_FORMAT_R32F}, d32v = {.set_format = 1, .format = NVN_FORMAT_DEPTH32F};
    CHECK(rt_color_fmt(md, NULL, 0) == MTLPixelFormatInvalid, "prediction: no colour format for a depth texture on a colour slot with no view");
    CHECK(rt_color_fmt(md, &d32v, 1) == MTLPixelFormatInvalid, "prediction: nor through a view of its depth format");
    CHECK(rt_color_fmt(md, &r32v, 1) == MTLPixelFormatR32Float, "prediction: R32Float through an R32F view (its shadow)");
    CHECK(rt_color_fmt(tex_mtl(&color), NULL, 0) == MTLPixelFormatRGBA8Unorm, "prediction: a colour texture's own format (negative control)");
    const struct { int has_v; view_t v; uint32_t want; const char *what; } cases[] = {
        {0, {0}, 0, "no view: slot 0 not attached, the pass opens with slot 1"},
        {1, {.set_format = 1, .format = NVN_FORMAT_DEPTH32F}, 0, "a view of its depth format: slot 0 not attached"},
        {1, {.set_format = 1, .format = NVN_FORMAT_R32F}, MTLPixelFormatR32Float, "an R32F view: slot 0 drawn through the R32Float shadow"},
    };
    for (unsigned i = 0; i < sizeof cases / sizeof *cases; i++) {
        state_reset(); memset(&R, 0, sizeof R);
        R.has_rt = R.has_sc = 1; R.sc = (p_scissor){0, 0, 8, 8}; R.rt.n = 2;
        R.rt.color[0] = &d32; R.rt.has_cview[0] = cases[i].has_v; R.rt.cview[0] = cases[i].v; R.rt.color[1] = &color;
        mtl_sub_begin(); id<MTL4RenderCommandEncoder> e = rp_begin_ex(0);
        CHECK(e != nil && g_pass.cfmt[0] == cases[i].want && g_pass.cfmt[1] == MTLPixelFormatRGBA8Unorm, cases[i].what);
        mtl_sub_commit(); mtl_drain();
        CHECK(!mtl_last_commit_error(), "and the submission completes with no error");
    }
    // warm_parse: the R row with Depth32Float on colour slot 0 is dropped, the R32F row kept
    char tmp[] = "/tmp/t_pso_ds_warm.XXXXXX"; int fd = mkstemp(tmp);
    CHECK(fd >= 0, "a temporary prewarm list is made");
    if (fd >= 0) {
        pso_key bad = {.samples = 1}, good = {.samples = 1}; bad.cfmt[0] = PSO_D32; good.cfmt[0] = MTLPixelFormatR32Float;
        pso_skey sbad, sgood; char hbad[sizeof sbad * 2 + 1], hgood[sizeof sgood * 2 + 1];
        pso_skey_from(&bad, p->sh[0], p->sh[1], 0, NULL, &sbad); pso_skey_hex(&sbad, hbad);
        pso_skey_from(&good, p->sh[0], p->sh[1], 0, NULL, &sgood); pso_skey_hex(&sgood, hgood);
        dprintf(fd, "R\t%s\nR\t%s\n", hbad, hgood); close(fd);
        NSMutableDictionary<NSString *, NSString *> *saved = g_shmap;
        g_shmap = [@{@"ds-vs": @"vertex", @"ds-fs": @"pixel"} mutableCopy];
        long lines = 0; NSArray<WarmTask *> *tasks = warm_parse(@[@(tmp)], &lines);
        g_shmap = saved; unlink(tmp);
        int one = tasks.count == 1 && tasks[0]->rs.count == 1;
        pso_skey got; if (one) [tasks[0]->rs[0] getBytes:&got length:sizeof got];
        CHECK(one && got.k.cfmt[0] == MTLPixelFormatR32Float, "warm_parse drops the Depth32Float colour row and keeps the R32Float one");
    }
    mtl_tex_release(&d32); mtl_tex_release(&color);
}

static void prediction(id<MTLLibrary> lib) {
    NvProg *p = program(lib); static prog_t pg = {.serial = 980100}; serial_put(pg.serial, p);
    state_reset(); S.prog = &pg; memset(&g_pass, 0, sizeof g_pass); g_pass.cfmt[0] = 70; g_pass.dfmt = g_pass.sfmt = 260; g_pass.samples = 1;
    uint8_t commands[1024] = {0}; p_draw draw = {.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .count = 3};
    unsigned size = (unsigned)((8 + sizeof draw + 7) & ~7u); op_hdr h = {OP_DRAW, size}, end = {OP_END, 8};
    memcpy(commands, &h, 8); memcpy(commands + 8, &draw, sizeof draw); memcpy(commands + size, &end, 8);
    g_exec_next = commands; uint64_t before = g_pp_kicked;
    pso_predict_rest_(); g_exec_next = NULL;
    CHECK(g_pp_kicked - before == 2, "prediction compiles only the paired and attachment-free variants");
    pso_key pending[PSO_PEND_MAX]; int n = 0;
    pthread_mutex_lock(&g_pp_mu);
    for (int i = 0; i < PSO_PEND_MAX; i++) if (g_pp[i].used) pending[n++] = g_pp[i].k;
    pthread_mutex_unlock(&g_pp_mu);
    CHECK(n == 2, "single-plane alternatives deduplicate before background compilation");
    for (int i = 0; i < n; i++) {
        CHECK((!pending[i].dfmt && !pending[i].sfmt) || (pending[i].dfmt == 260 && pending[i].sfmt == 260), "every speculative key has a legal effective format pair");
        CHECK(pso_pend_take(&pending[i]) != nil, "predicted pipeline compiles and can be claimed");
    }
}

// The draw's pipeline is cached and its base made: the attachment-free variant shares that base (a Metal 4 base does not depend on the depth and stencil formats), so the
// prediction hands nothing to the background for it, asks no archive, makes no pipeline, and leaves it out of its next candidates; its draw then takes it without compiling
static void prediction_made_base(id<MTLLibrary> lib) {
    NvProg *p = program(lib); static prog_t pg = {.serial = 980101}; serial_put(pg.serial, p);
    state_reset(); S.prog = &pg; memset(&g_pass, 0, sizeof g_pass); g_pass.cfmt[0] = 70; g_pass.dfmt = g_pass.sfmt = 260; g_pass.samples = 1;
    pso_key k, alt; pso_key_fill(&k, p->sh[0], p->sh[1], g_pass.cfmt, 260, 260, 1, 0); pso_key_fill(&alt, p->sh[0], p->sh[1], g_pass.cfmt, 0, 0, 1, 0);
    NSError *error = nil; id<MTLRenderPipelineState> ps = pso_build(pso_desc(&k, p->sh[0], p->sh[1], nil, 0), !k.border, &error);
    CHECK(ps != nil, "the drawn pipeline builds"); if (!ps) return;
    hm_put_id(&g_pso, &k, ps);
    CHECK(pso_base_made(&alt, p->sh[0], p->sh[1]), "the attachment-free variant's base is the drawn pipeline's");
    uint8_t commands[1024] = {0}; p_draw draw = {.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .count = 3};
    unsigned size = (unsigned)((8 + sizeof draw + 7) & ~7u); op_hdr h = {OP_DRAW, size}, end = {OP_END, 8};
    memcpy(commands, &h, 8); memcpy(commands + 8, &draw, sizeof draw); memcpy(commands + size, &end, 8);
    for (int round = 0; round < 2; round++) {
        uint64_t kicked = g_pp_kicked, asks = g_arch_asks, specs = g_pb_spec; uint32_t easy = g_pp_easy.n;
        state_reset(); S.prog = &pg; g_exec_next = commands; pso_predict_rest_(); g_exec_next = NULL;
        CHECK(g_pp_kicked == kicked, "a predicted key whose base is made is not handed to the background");
        CHECK(g_arch_asks == asks && g_pb_spec == specs, "and the prediction makes no pipeline for it");
        CHECK(hm_get_id(&g_pp_easy, &alt) != nil && g_pp_easy.n == easy + !round, "it is remembered once, and left out of the next prediction's candidates");
    }
    uint64_t built = g_pb_built;
    CHECK(pso_build_ex(pso_desc(&alt, p->sh[0], p->sh[1], nil, 0), !alt.border, &error, 0) != nil && g_pb_built == built, "its draw takes the pipeline without compiling");
}

// A key that already drew with a stand-in asked for its own build then (pso_pend_demand): the prediction leaves it out of its candidates instead of asking whether its base
// is made (a descriptor on the submit thread) in every submission until that build lands (issue #2438). Its attachment-free variant, with no stand-in, is still handed over
static void prediction_standin(id<MTLLibrary> lib, id<MTLLibrary> other) {
    NvProg *p = program(lib); static prog_t pg = {.serial = 980102}; serial_put(pg.serial, p);
    state_reset(); S.prog = &pg; memset(&g_pass, 0, sizeof g_pass); g_pass.cfmt[0] = 70; g_pass.dfmt = g_pass.sfmt = 260; g_pass.samples = 1;
    pso_key k, alt; pso_key_fill(&k, p->sh[0], p->sh[1], g_pass.cfmt, 260, 260, 1, 0); pso_key_fill(&alt, p->sh[0], p->sh[1], g_pass.cfmt, 0, 0, 1, 0);
    NvProg *q = program(other); pso_key ko; pso_key_fill(&ko, q->sh[0], q->sh[1], g_pass.cfmt, 260, 260, 1, 0);
    NSError *error = nil; id<MTLRenderPipelineState> stand = pso_build(pso_desc(&ko, q->sh[0], q->sh[1], nil, 0), !ko.border, &error);   // any pipeline: only its presence counts
    CHECK(stand != nil, "a stand-in pipeline builds"); if (!stand) return;
    hm_put_id(&g_pso_hy, &k, stand);
    uint8_t commands[1024] = {0}; p_draw draw = {.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .count = 3};
    unsigned size = (unsigned)((8 + sizeof draw + 7) & ~7u); op_hdr h = {OP_DRAW, size}, end = {OP_END, 8};
    memcpy(commands, &h, 8); memcpy(commands + 8, &draw, sizeof draw); memcpy(commands + size, &end, 8);
    uint64_t kicked = g_pp_kicked, admitted = g_pp_admit;
    g_exec_next = commands; pso_predict_rest_(); g_exec_next = NULL;
    CHECK(g_pp_kicked - kicked == 1 && g_pp_admit - admitted == 1, "the key with a stand-in is no candidate; its attachment-free variant is handed over");
    pthread_mutex_lock(&g_pp_mu); int has_k = pso_pend_find(&k) >= 0, has_alt = pso_pend_find(&alt) >= 0; pthread_mutex_unlock(&g_pp_mu);
    CHECK(!has_k && has_alt, "the build handed over is the attachment-free variant's");
    CHECK(pso_pend_take(&alt) != nil, "and can be claimed");
}

int main(int argc, char **argv) { @autoreleasepool {
    keys();
    if (argc == 2 && !strcmp(argv[1], "--keys-only")) { printf("depth/stencil keys: %d checks, %d failed\n", checks, failed); return failed != 0; }
    setenv("DM_PSO_ARCHIVE", "off", 1); setenv("DM_PSO_MANIFEST", "off", 1); setenv("DM_PSO_USER", "/dev/null", 1);
    setenv("DM_PSO_PREBUILD", "0", 1); setenv("DM_PSO_HYBRID", "0", 1); setenv("DM_NVN_PREDICT", "0", 1);
    mtl_init(); NSError *error = nil;
    id<MTLLibrary> lib = t4_lib(@"#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex float4 v(uint n[[vertex_id]]) { float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)}; return float4(p[n],.25,1); }\n"
        "fragment float4 f() { return float4(1,0,0,1); }\n", nil, &error);
    CHECK(lib != nil, "synthetic shaders compile"); if (!lib) { fprintf(stderr, "%s\n", error.localizedDescription.UTF8String); return 1; }
    id<MTLLibrary> fresh = t4_lib(@"#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex float4 v(uint n[[vertex_id]]) { float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)}; return float4(p[n],.5,1); }\n"
        "fragment float4 f() { return float4(0,1,0,1); }\n", nil, &error);   // no base made from it: its predicted keys need a compile
    CHECK(fresh != nil, "second synthetic library compiles"); if (!fresh) { fprintf(stderr, "%s\n", error.localizedDescription.UTF8String); return 1; }
    id<MTLLibrary> cold = t4_lib(@"#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex float4 v(uint n[[vertex_id]]) { float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)}; return float4(p[n],.75,1); }\n"
        "fragment float4 f() { return float4(0,0,1,1); }\n", nil, &error);   // no base made from it either, for the stand-in case
    CHECK(cold != nil, "third synthetic library compiles"); if (!cold) { fprintf(stderr, "%s\n", error.localizedDescription.UTF8String); return 1; }
    NvProg *p = program(lib); draws(p); two_sided_ref(p); two_sided_ref_replay(p); invalid_descriptors(p); depth_as_color(p); prediction(fresh); prediction_made_base(lib); prediction_standin(cold, lib);
    CHECK(g_comp4 != nil && g_pb_spec > 0, "pipelines are built through the Metal 4 compiler");
    printf("depth/stencil pipelines: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
