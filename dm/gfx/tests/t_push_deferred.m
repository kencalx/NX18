// NVN2 push constants, immediate and Deferred (nvnCommandBufferPush{Graphics,Compute}Constants[Deferred] → OP_PUSH_CONST / OP_PUSH_CONST_PTR → c[24]) through public NVN
// recording and the real replay. A pixel shader returns the first 16 bytes of the graphics group's c[24] (NVN_RB_PUSH) as its colour, and each draw's pixels are copied out
// after it. Checked: the immediate path as before (the bytes as they were at recording); the Deferred path reads its pointer at submit (nvn_queue.inc nq_push_ptr), so bytes the
// game writes after recording and before submitting reach the draw and bytes it writes after submitting do not, a command buffer submitted twice draws each submit's bytes, and two Deferred pushes in one command buffer give each draw its own; a GPU
// copy into the source earlier in the same command buffer is not seen (NVN2's driver reads the bytes when the queue processes the command buffer, before the GPU runs it);
// compute's group and the blocks past 0 land at block * DMSH_PUSH_SIZE + offset of their group; the same bytes again mark no stage (DM_NVN_PUSH_DEDUP), DM_NVN_PUSH_DEDUP=0 marks
// them; a block, size or range outside the host's, or a null pointer, records nothing and logs one red line for each call. Run on and off the encode thread
// (make GAME=<id> check_t_push_deferred)
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#undef nvn_game_fps
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft
#define P(name) ((NVNT_##name)nvn_lookup(#name))
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failures;
#define CHECK(c, name) do { int check_ok = !!(c); checks++; failures += !check_ok; if (!check_ok) printf("FAIL: %s (line %d)\n", name, __LINE__); } while (0)
static void require(int ok, const char *name) { CHECK(ok, name); if (!ok) exit(2); }
enum { W = 8, H = 8, BYTES = W * H * 4, POOL_BYTES = 1 << 20, COLOR = 0x80000, SRC = 0x90000, OUTPUT = 0xa0000 };
static NVNdevice device; static NVNqueue queue; static NVNmemoryPool pool; static NVNcommandBuffer command;
static NVNtexture color; static NVNprogram prog; static uint8_t *memory; static NVNbufferAddress output;
static const NVNcopyRegion region = {0, 0, 0, W, H, 1};
// The push calls have no prototype in nvn_protos.h (NVN_NOPROTO): the arguments as hle_nvn.c takes them
typedef void (*push_fn)(NVNcommandBuffer *, uint64_t block, uint64_t offset, uint64_t size, const void *data);
static push_fn push_g, push_c, push_g_def, push_c_def;

static void run(NVNcommandHandle handle) {
    NVNsync sync; P(nvnSyncInitialize)(&sync, &device); P(nvnQueueSubmitCommands)(&queue, 1, &handle);
    P(nvnQueueFenceSync)(&queue, &sync, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
    NVNsyncWaitResult r = P(nvnSyncWait)(&sync, 5000000000ull);
    require(r == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || r == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED, "submission completes");
    P(nvnSyncFinalize)(&sync); require(!mtl_last_commit_error(), "no command buffer error");
}
static int pixels(unsigned offset, unsigned r, unsigned g, unsigned b) {
    const uint8_t want[] = {r, g, b, 255};
    for (int i = 0; i < W * H; i++) if (memcmp(memory + OUTPUT + offset + i * 4, want, 4)) {
        const uint8_t *got = memory + OUTPUT + offset + i * 4; printf("  pixel %d at %#x: %u %u %u %u, want %u %u %u 255\n", i, offset, got[0], got[1], got[2], got[3], r, g, b); return 0; }
    return 1;
}
static void rgb(uint8_t *at, uint32_t r, uint32_t g, uint32_t b) { const uint32_t v[4] = {r, g, b, 255}; memcpy(at, v, sizeof v); }   // a uint4 the shader returns / 255
static void rec_begin(void) {
    P(nvnCommandBufferBeginRecording)(&command);
    const NVNtexture *colors[] = {&color}; const float viewport[] = {0, 0, W, H};
    P(nvnCommandBufferSetRenderTargets)(&command, 1, colors, NULL, NULL, NULL);
    P(nvnCommandBufferSetViewports)(&command, 0, 1, viewport); P(nvnCommandBufferSetScissor)(&command, 0, 0, W, H);
    P(nvnCommandBufferBindProgram)(&command, &prog, 3);
}
static void tri(void) { P(nvnCommandBufferDrawArrays)(&command, NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3); }
static void copy_out(unsigned offset) { P(nvnCommandBufferCopyTextureToBuffer)(&command, &color, NULL, &region, output + offset, 0); }
static size_t used(void) { return P(nvnCommandBufferGetCommandMemoryUsed)(&command); }
static uint64_t got_len, *got_f; static int got_w = -1, got_obj;   // what the capture walk named
static int walk_addr(void *ctx, uint64_t *field, uint64_t len, int writable) { (void)ctx; got_f = field; got_len = len; got_w = writable; return 1; }
static int walk_obj(void *ctx, int kind, uint64_t *field, uint8_t *payload, uint32_t size) { (void)ctx; (void)kind; (void)field; (void)payload; (void)size; got_obj++; return 1; }
static int marks(int st, uint64_t h0) { return g_args_hgen[st] != h0 && g_args_why[st] == AW_PUSH; }

int main(void) { @autoreleasepool {
    if (setvbuf(stdout, NULL, _IONBF, 0)) abort();
    _Static_assert(sizeof(p_push_const_ptr) == 16 && offsetof(p_push_const_ptr, size) == offsetof(p_push_const, size), "a deferred push record keeps the immediate one's first fields");
    mtl_init(); NSError *error = nil;
    id<MTLLibrary> library = t4_lib(@"#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex float4 v(uint i [[vertex_id]]) { const float2 p[] = {float2(-1,-1),float2(3,-1),float2(-1,3)}; return float4(p[i],0.5,1); }\n"
        "struct A { constant uint4 *push [[id(0)]]; };\n"
        "fragment float4 f(constant A &a [[buffer(0)]]) { return float4(a.push[0]) / 255.0; }\n", nil, &error);
    if (!library) fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
    require(library != nil, "test shaders compile");
    NvProg *compiled = [NvProg new]; compiled->sh[0] = [NvShader new]; compiled->sh[0]->fn = t4_fn(library, @"v");
    NvShader *fs = [NvShader new]; fs->stage = 1; fs->rf.color_mask = 1; fs->fn = t4_fn(library, @"f"); compiled->sh[1] = fs;
    snprintf(fs->key, sizeof fs->key, "%016llx", 0x7d00000000000001ull);
    fs->arg_len = [fs->fn newArgumentEncoderWithBufferIndex:0].encodedLength;
    fs->rf.nb = 1; fs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_PUSH, .reg = 0, .aid = 0};
    NVNdeviceBuilder db = {0}; P(nvnDeviceBuilderSetDefaults)(&db); require(P(nvnDeviceInitialize)(&device, &db), "device initialized");
    NVNqueueBuilder qb = {0}; P(nvnQueueBuilderSetDefaults)(&qb); P(nvnQueueBuilderSetDevice)(&qb, &device); require(P(nvnQueueInitialize)(&queue, &qb), "queue initialized");
    require(!posix_memalign((void **)&memory, getpagesize(), POOL_BYTES), "pool storage allocated"); memset(memory, 0, POOL_BYTES);
    NVNmemoryPoolBuilder pb = {0}; P(nvnMemoryPoolBuilderSetDefaults)(&pb); P(nvnMemoryPoolBuilderSetDevice)(&pb, &device);
    P(nvnMemoryPoolBuilderSetStorage)(&pb, memory, POOL_BYTES); P(nvnMemoryPoolBuilderSetFlags)(&pb, 0x24); require(P(nvnMemoryPoolInitialize)(&pool, &pb), "pool initialized");
    NVNbufferBuilder bb = {0}; NVNbuffer buffer; P(nvnBufferBuilderSetDefaults)(&bb); P(nvnBufferBuilderSetDevice)(&bb, &device);
    P(nvnBufferBuilderSetStorage)(&bb, &pool, OUTPUT, BYTES * 8); require(P(nvnBufferInitialize)(&buffer, &bb), "readback buffer initialized"); output = P(nvnBufferGetAddress)(&buffer);
    NVNbuffer srcbuf; P(nvnBufferBuilderSetStorage)(&bb, &pool, SRC, 0x1000); require(P(nvnBufferInitialize)(&srcbuf, &bb), "source buffer initialized");
    NVNbufferAddress src_gpu = P(nvnBufferGetAddress)(&srcbuf); uint8_t *src = memory + SRC;
    require(P(nvnCommandBufferInitialize)(&command, &device), "command buffer initialized"); P(nvnCommandBufferAddCommandMemory)(&command, &pool, 0, COLOR);
    { NVNtextureBuilder tb = {0}; P(nvnTextureBuilderSetDefaults)(&tb); P(nvnTextureBuilderSetDevice)(&tb, &device);
      P(nvnTextureBuilderSetTarget)(&tb, NVN_TEXTURE_TARGET_2D); P(nvnTextureBuilderSetSize2D)(&tb, W, H);
      P(nvnTextureBuilderSetFormat)(&tb, NVN_FORMAT_RGBA8); P(nvnTextureBuilderSetStorage)(&tb, &pool, COLOR); require(P(nvnTextureInitialize)(&color, &tb), "texture initialized"); }
    require(P(nvnProgramInitialize)(&prog, &device), "program initialized");
    prog_t *pp = (prog_t *)&prog; pp->serial = nvn_new_serial(); serial_put(pp->serial, compiled);
    push_g = (push_fn)nvn_lookup("nvnCommandBufferPushGraphicsConstants"); push_c = (push_fn)nvn_lookup("nvnCommandBufferPushComputeConstants");
    push_g_def = (push_fn)nvn_lookup("nvnCommandBufferPushGraphicsConstantsDeferred"); push_c_def = (push_fn)nvn_lookup("nvnCommandBufferPushComputeConstantsDeferred");
    require(push_g && push_c && push_g_def && push_c_def, "the four push calls are implemented");
    uint8_t host[16];

    // The immediate path as before: the bytes copied at recording; a later write to the caller's bytes changes nothing
    rec_begin(); rgb(host, 10, 20, 30); push_g(&command, 0, 0, 16, host); rgb(host, 1, 2, 3); tri(); copy_out(0);
    run(P(nvnCommandBufferEndRecording)(&command));
    CHECK(pixels(0, 10, 20, 30), "immediate: the bytes as they were at recording reach the draw");

    // Deferred: the pointer is kept and read at submit. Bytes written after recording and before submit reach the draw; submitted again, the new bytes
    rgb(src, 1, 2, 3);
    rec_begin(); push_g_def(&command, 0, 0, 16, src); tri(); copy_out(0);
    NVNcommandHandle h = P(nvnCommandBufferEndRecording)(&command);
    rgb(src, 40, 50, 60); run(h);
    CHECK(pixels(0, 40, 50, 60), "deferred: the bytes written after recording reach the draw");
    rgb(src, 70, 80, 90); run(h);
    CHECK(pixels(0, 70, 80, 90), "deferred: the same commands submitted again draw the new bytes");

    // Two Deferred pushes in one command buffer, each before its own draw, with an immediate one between: each draw sees its own
    rgb(src, 11, 12, 13); rgb(src + 0x100, 21, 22, 23);
    rec_begin();
    push_g_def(&command, 0, 0, 16, src); tri(); copy_out(0);
    push_g_def(&command, 0, 0, 16, src + 0x100); tri(); copy_out(BYTES);
    rgb(host, 31, 32, 33); push_g(&command, 0, 0, 16, host); tri(); copy_out(2 * BYTES);
    push_g_def(&command, 0, 0, 16, src); tri(); copy_out(3 * BYTES);
    run(P(nvnCommandBufferEndRecording)(&command));
    CHECK(pixels(0, 11, 12, 13) && pixels(BYTES, 21, 22, 23) && pixels(2 * BYTES, 31, 32, 33) && pixels(3 * BYTES, 11, 12, 13), "deferred and immediate pushes in one command buffer: each draw its own bytes");

    // A GPU copy into the source earlier in the same command buffer: NVN2's driver reads the bytes when the queue processes the command buffer, before the GPU runs the copy,
    // so the draw has the bytes the source held at submit; the copy itself lands (the next submission reads it)
    rgb(src, 5, 6, 7); rgb(src + 0x200, 100, 110, 120);
    rec_begin(); P(nvnCommandBufferCopyBufferToBuffer)(&command, src_gpu + 0x200, src_gpu, 16, 0); push_g_def(&command, 0, 0, 16, src); tri(); copy_out(0);
    run(P(nvnCommandBufferEndRecording)(&command));
    { const uint8_t *px = memory + OUTPUT; printf("GPU copy into the source before a deferred push in the same command buffer: the draw got %u %u %u (at submit 5 6 7, copied 100 110 120)\n", px[0], px[1], px[2]); }
    CHECK(pixels(0, 5, 6, 7), "a GPU copy earlier in the same command buffer is not seen: the bytes at submit, as the driver reads them");
    uint32_t after[4]; memcpy(after, src, 16);
    CHECK(after[0] == 100 && after[1] == 110 && after[2] == 120, "the copy itself landed");
    rec_begin(); push_g_def(&command, 0, 0, 16, src); tri(); copy_out(0); run(P(nvnCommandBufferEndRecording)(&command));
    CHECK(pixels(0, 100, 110, 120), "the next submission reads the copied bytes");

    // Read at submit, not at replay: bytes the game writes after it submits and before the replay runs are not drawn (the queue held so the replay comes after the write), with the
    // queue's bulk copy and without; compute's group likewise
    for (int bulk = 1; bulk >= 0; bulk--) {
        int bulk0 = nq_bulk; nq_bulk = bulk;
        rgb(src, 41, 42, 43); memset(src + 0x500, 0, 8);
        rec_begin(); push_g_def(&command, 0, 0, 16, src); push_c_def(&command, 1, 0x40, 8, src + 0x500); tri(); copy_out(0);
        NVNcommandHandle hh = P(nvnCommandBufferEndRecording)(&command);
        const uint32_t cw[2] = {0x11112222, 0x33334444}, cl[2] = {0x55556666, 0x77778888}; memcpy(src + 0x500, cw, 8);
        nvn_queue_test_hold(1); P(nvnQueueSubmitCommands)(&queue, 1, &hh);
        rgb(src, 91, 92, 93); memcpy(src + 0x500, cl, 8);   // the game's next bytes, written after its submit
        nvn_queue_test_hold(0);
        NVNsync sync; P(nvnSyncInitialize)(&sync, &device); P(nvnQueueFenceSync)(&queue, &sync, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
        NVNsyncWaitResult wr = P(nvnSyncWait)(&sync, 5000000000ull); P(nvnSyncFinalize)(&sync);
        require(wr == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || wr == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED, "held submission completes");
        CHECK(pixels(0, 41, 42, 43), bulk ? "deferred: the bytes at submit are drawn, not those written after it (bulk copy)" : "deferred: the bytes at submit are drawn, not those written after it (DM_NVN_NQ_BULK=0)");
        CHECK(!memcmp(S.push[1] + DMSH_PUSH_SIZE + 0x40, cw, 8), "compute: the bytes at submit, not those written after it");
        nq_bulk = bulk0;
    }

    // Blocks past 0 and compute's group: block * DMSH_PUSH_SIZE + offset of the group's c[24], and the other group untouched
    { uint8_t g0[sizeof S.push[0]]; memcpy(g0, S.push[0], sizeof g0);
      const uint32_t c8[2] = {0xc0ffee01, 0xc0ffee02}, g8[2] = {0xbeef0005, 0xbeef0006}; uint8_t *s1 = src + 0x300, *s2 = src + 0x310;
      memset(s1, 0, 8); memset(s2, 0, 8);
      rec_begin(); push_c_def(&command, 1, 0x10, 8, s1); push_g_def(&command, 5, 0x20, 8, s2); NVNcommandHandle hc = P(nvnCommandBufferEndRecording)(&command);
      memcpy(s1, c8, 8); memcpy(s2, g8, 8); run(hc);
      CHECK(!memcmp(S.push[1] + DMSH_PUSH_SIZE + 0x10, c8, 8), "compute, block 1 at 0x10: c[24] + 0x110 of the compute group, read at submit");
      CHECK(!memcmp(S.push[0] + 5 * DMSH_PUSH_SIZE + 0x20, g8, 8), "graphics, block 5 at 0x20: c[24] + 0x520 of the graphics group, read at submit");
      CHECK(!memcmp(S.push[0], g0, 5 * DMSH_PUSH_SIZE), "graphics blocks 0 to 4 untouched");
      // The last bytes of a block: offset + size == DMSH_PUSH_SIZE is taken
      const uint32_t last = 0x5a5a5a5a; memcpy(s1, &last, 4);
      rec_begin(); push_c_def(&command, 0, DMSH_PUSH_SIZE - 4, 4, s1); run(P(nvnCommandBufferEndRecording)(&command));
      CHECK(!memcmp(S.push[1] + DMSH_PUSH_SIZE - 4, &last, 4), "compute, block 0's last word"); }

    // Refused: one red line for each call (the first), nothing recorded, the state as it was
    { uint8_t g0[sizeof S.push], *s = src + 0x400; memset(s, 0xab, 0x200);
      rec_begin(); size_t u0 = used(); int red_g = g_push_ptr_red[0], red_c = g_push_ptr_red[1];
      push_g_def(&command, DMSH_PUSH_BLOCKS, 0, 16, s);   // graphics: past block 7
      push_c_def(&command, DMSH_PUSH_BLOCKS, 0, 16, s);   // compute: past block 7
      push_g_def(&command, 0, 0, 2, s);                   // fewer than 4 bytes
      push_g_def(&command, 0, 0, DMSH_PUSH_SIZE + 4, s);  // more than a block
      push_c_def(&command, 0, 0xf0, 0x20, s);             // past the block's end
      push_g_def(&command, 0, ~0ull - 3, 8, s);           // an offset that wraps
      push_c_def(&command, 0, 0, 16, NULL);               // no pointer
      CHECK(used() == u0, "refused deferred pushes record nothing");
      CHECK(g_push_ptr_red[0] - red_g == 4 && g_push_ptr_red[1] - red_c == 3, "every refusal is counted under its call");
      CHECK(g_push_ptr_red[0] >= 1 && g_push_ptr_red[1] >= 1, "a red line for each call");
      memcpy(g0, S.push, sizeof g0); run(P(nvnCommandBufferEndRecording)(&command));
      CHECK(!memcmp(g0, S.push, sizeof g0), "refused deferred pushes change no push constant");
      CHECK(g_push_ptr_seen[0] >= 1 && g_push_ptr_seen[1] >= 1, "the first accepted call of each is logged"); }
    // A record that fails the range at replay (one from another build's capture) changes nothing
    { uint8_t g0[sizeof S.push]; memcpy(g0, S.push, sizeof g0); uint8_t bytes[0x200]; memset(bytes, 0xcd, sizeof bytes);
      p_push_const_ptr r = {.compute = 0, .offset = (uint16_t)(DMSH_PUSH_BLOCKS * DMSH_PUSH_SIZE - 4), .size = 8, .src = (uint64_t)(uintptr_t)bytes};
      state_op(OP_PUSH_CONST_PTR, &r); r.offset = 0; r.size = 2; state_op(OP_PUSH_CONST_PTR, &r); r.size = 8; r.src = 0; state_op(OP_PUSH_CONST_PTR, &r);
      CHECK(!memcmp(g0, S.push, sizeof g0), "the replay refuses a record past c[24], of fewer than 4 bytes or without a pointer"); }

    // DM_NVN_PUSH_DEDUP: the same bytes again from a pointer mark no stage; other bytes mark the group's stages only; =0 marks them always
    { uint8_t *s = src + 0x600; memcpy(s, S.push[0], 16);
      p_push_const_ptr r = {.compute = 0, .offset = 0, .size = 16, .src = (uint64_t)(uintptr_t)s};
      uint64_t h0 = g_args_hgen[0], h4 = g_args_hgen[4], h5 = g_args_hgen[5];
      state_op(OP_PUSH_CONST_PTR, &r);
      CHECK(g_args_hgen[0] == h0 && g_args_hgen[4] == h4, "the same bytes from a pointer: no stage marked");
      s[0] ^= 1; state_op(OP_PUSH_CONST_PTR, &r);
      CHECK(marks(0, h0) && marks(4, h4) && g_args_hgen[5] == h5, "other bytes: the graphics stages marked, compute not");
      CHECK(S.push[0][0] == s[0], "the new bytes taken");
      r.compute = 1; memcpy(s, S.push[1], 16); h5 = g_args_hgen[5]; h0 = g_args_hgen[0];
      state_op(OP_PUSH_CONST_PTR, &r); CHECK(g_args_hgen[5] == h5, "compute, the same bytes: not marked");
      s[1] ^= 1; state_op(OP_PUSH_CONST_PTR, &r); CHECK(marks(5, h5) && g_args_hgen[0] == h0, "compute, other bytes: the compute stage marked, the graphics stages not");
      g_push_dedup = 0; h5 = g_args_hgen[5]; state_op(OP_PUSH_CONST_PTR, &r); CHECK(marks(5, h5), "DM_NVN_PUSH_DEDUP=0: the same bytes mark the stage");
      _Alignas(8) uint8_t buf[sizeof(p_push_const) + 16]; p_push_const *ip = (p_push_const *)buf; ip->compute = 1; ip->offset = 0; ip->size = 16; memcpy(ip->data, S.push[1], 16);
      h5 = g_args_hgen[5]; state_op(OP_PUSH_CONST, ip); CHECK(marks(5, h5), "DM_NVN_PUSH_DEDUP=0: the immediate path likewise");
      g_push_dedup = 1; h5 = g_args_hgen[5]; state_op(OP_PUSH_CONST, ip); CHECK(g_args_hgen[5] == h5, "dedup on: the immediate path's same bytes mark nothing, as before"); }

    // The capture walk names the pointer as a read range of size bytes
    { p_push_const_ptr r = {.compute = 1, .offset = 0x110, .size = 12, .src = 0x1234560}; cap_ops ops = {walk_addr, walk_obj};
      CHECK(cap_rec_fields(OP_PUSH_CONST_PTR, (uint8_t *)&r, 8 + sizeof r, &ops, NULL) && got_f == &r.src && got_len == 12 && got_w == 0 && !got_obj, "capture: the source pointer as a 12-byte read range");
      CHECK(!nq_plain_op(OP_PUSH_CONST_PTR), "the queue reads the bytes at submit (NQ_BULK: not plain)"); }

    printf("push constants: %d checks, %d failed\n", checks, failures);
    return failures != 0;
} }
