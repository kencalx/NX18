// Repeated passes (nvn_rec.h pr_note, DM_NVN_PASS_REPEAT=1): a render pass recorded byte for byte as one of the previous frame counts as repeated, with its draws; one argument
// changed, or a pass of the same frame, does not; the pass's begin (its descriptor) and labels are not part of the stream. Then the hashing's cost per record, for the default:
// the switch stays off unless it costs under ~0.05 ms a frame. Runs the real encode thread on no encoder (messages to nil). No GPU work.
// The normalized hashes (L1 structure, L2 bindings by identity): frames recorded through the replay's stand-ins (DmRecCB / DmRecEnc / DmRecTable) with argument blocks in a
// frame arena made on the CPU (arena_take_u on an NvArena whose GPU address is made up): the same calls at new arena addresses and with new table and descriptor objects match
// at L1 and L2 and not raw; one texture changed inside a block breaks L2, not L1; one draw count changed breaks both. With the switch off the replay computes nothing and the
// encode thread counts nothing; with it on, the cost per record (encode thread) and per bound block (replay thread).
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, ...) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: " __VA_ARGS__); fputc('\n', stderr); } } while (0)

static void pass(uint64_t pso, uint64_t addr, int draws) {   // a render pass: a pipeline, a table address, a viewport and its draws
    rec_put(RO_RE_BEGIN, 0)->a[0] = 0;
    rec_put(RO_LABEL, 0)->a[0] = 0;
    { rec_t *r = rec_put(RO_R_PSO, 0); r->a[0] = 0; r->a[1] = pso; }   // nobj 0 (no object): the hash reads a[0] only, so pso goes in a word it ignores ...
    { rec_t *r = rec_put(RO_T_ADDR, 0); r->a[0] = 0; r->a[1] = addr; r->a[2] = 3; r->a[3] = addr; }   // ... and the table address in one it reads (a[3]: its identity, as a pool address's)
    { MTLViewport v = {0, 0, 1280, 720, 0, 1}; rec_t *r = rec_put(RO_R_VIEWPORT, 0); memcpy(r->a, &v, sizeof v); }
    for (int i = 0; i < draws; i++) { rec_t *r = rec_put(RO_R_DRAW, 0); r->a[0] = 3; r->a[1] = (uint64_t)i * 3; r->a[2] = 3; }
    rec_put(RO_END, 0);
}
static void frame(uint64_t f) { rec_drain(); atomic_store(&g_cur_frame, f); }

// The real table the stand-in writes to on the encode thread (any object answers: the encode thread calls these on it)
@interface FakeTable : NSObject @end
@implementation FakeTable
- (void)setAddress:(uint64_t)g atIndex:(NSUInteger)i { (void)g; (void)i; }
- (void)setTexture:(MTLResourceID)t atIndex:(NSUInteger)i { (void)t; (void)i; }
- (void)setSamplerState:(MTLResourceID)t atIndex:(NSUInteger)i { (void)t; (void)i; }
@end
// A frame arena on the CPU: its GPU address made up (each frame's at another one), the replay's allocations from it as from any arena
static NvArena *fake_arena(uint64_t gpu) {
    NvArena *a = [NvArena new]; a->len = 4 << 20; a->cpu = calloc(1, a->len); a->gpu = gpu;
    if (!g_sub_arenas) { g_arenas = [NSMutableArray array]; g_sub_arenas = [NSMutableArray array]; }
    [g_sub_arenas removeAllObjects]; [g_arenas removeAllObjects]; [g_sub_arenas addObject:a]; g_cur_arena = a; g_prar_dirty = 1;
    return a;
}
static __strong id g_t_pso, g_t_dss;   // cached pipeline and depth-stencil states: the same objects every frame
static NSMutableArray *g_keep;   // the table stand-ins and their tables, kept for good as the replay's are (rec_table)
static DmRecTable *new_table(void) { DmRecTable *t = [DmRecTable new]; t->real = [FakeTable new]; if (!g_keep) g_keep = [NSMutableArray array]; [g_keep addObject:t]; return t; }
enum { POOL_VB = 0x500000000ull, POOL_IB = 0x500100000ull };   // guest pool addresses (fixed)
// One frame of three passes. skew: allocations made first (every frame's blocks at other offsets and addresses); tex: the texture ID inside the second pass's block; draws: the third pass's draw count
static void sframe(uint64_t f, uint64_t arena_gpu, int skew, uint64_t tex, int draws) {
    frame(f);
    fake_arena(arena_gpu);
    __unsafe_unretained id<MTLBuffer> b;
    for (int i = 0; i < skew; i++) arena_alloc_u(256 * (size_t)(i + 1), &b);
    DmRecTable *vt = new_table(), *ft = new_table();   // new table objects each frame
    DmRecCB *cb = [DmRecCB new];
    for (int p = 0; p < 3; p++) {
        arena_at u = arena_take_u(512, &b); for (int k = 0; k < 64; k++) ((float *)u.cpu)[k] = (float)(f * 7 + (uint64_t)k);   // a uniform shadow: its contents change every frame
        arena_at blk = arena_take_u(256, &b); uint64_t *w = (uint64_t *)blk.cpu;   // an argument block: a texture, a sampler, the shadow, a pool buffer
        w[0] = p == 1 ? tex : 0x1000 + (uint64_t)p; w[1] = 0x77; w[2] = u.gpu; w[3] = POOL_VB + 0x40 * (uint64_t)p;
        arena_at ib = arena_take_u(64, &b); for (int k = 0; k < 16; k++) ((uint32_t *)ib.cpu)[k] = (uint32_t)k;   // converted indices in the arena
        id<MTL4RenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:[MTL4RenderPassDescriptor new]];   // a new descriptor each pass
        [e setArgumentTable:(id)vt atStages:MTLRenderStageVertex]; [e setArgumentTable:(id)ft atStages:MTLRenderStageFragment];
        [e setRenderPipelineState:g_t_pso]; [e setDepthStencilState:g_t_dss];
        [(id)vt setAddress:POOL_VB atIndex:0]; [(id)ft setAddress:blk.gpu atIndex:3];
        int nd = p == 2 ? draws : 5;
        for (int d = 0; d < nd; d++) {
            if (d & 1) [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:16 indexType:MTLIndexTypeUInt32 indexBuffer:ib.gpu indexBufferLength:64 instanceCount:1 baseVertex:0 baseInstance:0];
            else [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:36 indexType:MTLIndexTypeUInt16 indexBuffer:POOL_IB + 0x100 * (uint64_t)d indexBufferLength:72 instanceCount:1 baseVertex:0 baseInstance:0];
        }
        [e endEncoding];
    }
}
typedef struct { uint64_t p, r, r1, r2, d, d1, d2, rns, rns1, rns2; } pr_snap_t;
static pr_snap_t pr_now(void) { rec_drain(); return (pr_snap_t){g_pr_passes, g_pr_rep, g_pr_rep1, g_pr_rep2, g_pr_draws_all, g_pr_draws_rep1, g_pr_draws_rep2, g_pr_rns, g_pr_rns1, g_pr_rns2}; }
static pr_snap_t pr_diff(pr_snap_t a, pr_snap_t b) { return (pr_snap_t){b.p - a.p, b.r - a.r, b.r1 - a.r1, b.r2 - a.r2, b.d - a.d, b.d1 - a.d1, b.d2 - a.d2, b.rns - a.rns, b.rns1 - a.rns1, b.rns2 - a.rns2}; }

int main(void) { @autoreleasepool {
    setenv("DM_NVN_PASS_REPEAT", "1", 1);
    frame(1);
    pass(1, 0x1000, 4); pass(2, 0x2000, 6); pass(3, 0x3000, 2); pass(3, 0x3000, 2);   // the fourth repeats the third within the frame: not counted
    frame(2);
    pass(1, 0x1000, 4);   // as frame 1's first: repeated (4 draws)
    pass(2, 0x2008, 6);   // a table address moved: not repeated
    pass(9, 0x3000, 2);   // only the ignored word differs: repeated (2 draws)
    { rec_put(RO_RE_BEGIN, 0)->a[0] = 0; rec_t *r = rec_put(RO_R_DRAW, 0); r->a[0] = 3; r->a[1] = 0; r->a[2] = 4; rec_put(RO_END, 0); }   // a draw count frame 1 never had
    rec_drain();
    CHECK(g_pr == 1, "DM_NVN_PASS_REPEAT=1 did not turn the count on");
    CHECK(g_pr_passes == 8, "render passes %llu, want 8", (unsigned long long)g_pr_passes);
    CHECK(g_pr_rep == 2, "repeated passes %llu, want 2 (frame 2's first and third)", (unsigned long long)g_pr_rep);
    CHECK(g_pr_draws_all == 14 + 13, "draws %llu, want 27", (unsigned long long)g_pr_draws_all);
    CHECK(g_pr_draws_rep == 6, "draws in repeated passes %llu, want 6", (unsigned long long)g_pr_draws_rep);
    CHECK(g_pr_ns_rep <= g_pr_ns, "time in repeated passes above the total");
    CHECK(g_pr_rep1 == 3 && g_pr_draws_rep1 == 12, "L1: repeated passes %llu (want 3: a moved table address is the same structure), draws %llu (want 12)", (unsigned long long)g_pr_rep1, (unsigned long long)g_pr_draws_rep1);
    CHECK(g_pr_rep2 == 2, "L2: repeated passes %llu, want 2 (the moved pool address is another binding)", (unsigned long long)g_pr_rep2);

    // The normalized hashes through the replay's stand-ins and a frame arena
    g_t_pso = [NSObject new]; g_t_dss = [NSObject new];
    CHECK(g_pr_rp == 1, "the replay's copy of the switch is %d, want 1", g_pr_rp);
    sframe(10, 0x7f1000000000ull, 0, 0x2001, 4);
    pr_snap_t s0 = pr_now();
    sframe(11, 0x7f2000000000ull, 3, 0x2001, 4);   // the same calls: other arena, offsets, tables and descriptors
    pr_snap_t s1 = pr_now(), d1 = pr_diff(s0, s1);
    CHECK(d1.p == 3 && d1.r == 0, "same calls at new addresses: %llu passes, %llu byte-identical (want 3, 0)", (unsigned long long)d1.p, (unsigned long long)d1.r);
    CHECK(d1.r1 == 3 && d1.r2 == 3 && d1.d1 == 14 && d1.d2 == 14, "same calls at new addresses: L1 %llu / L2 %llu passes, draws %llu / %llu (want 3, 3, 14, 14)", (unsigned long long)d1.r1, (unsigned long long)d1.r2, (unsigned long long)d1.d1, (unsigned long long)d1.d2);
    sframe(12, 0x7f1000000000ull, 1, 0x2002, 4);   // the second pass's block holds another texture
    pr_snap_t s2 = pr_now(), d2 = pr_diff(s1, s2);
    CHECK(d2.r1 == 3 && d2.r2 == 2, "a texture changed: L1 %llu, L2 %llu passes (want 3, 2)", (unsigned long long)d2.r1, (unsigned long long)d2.r2);
    sframe(13, 0x7f2000000000ull, 0, 0x2002, 6);   // the third pass draws twice more
    pr_snap_t s3 = pr_now(), d3 = pr_diff(s2, s3);
    CHECK(d3.r1 == 2 && d3.r2 == 2 && d3.d1 == 10, "a draw count changed: L1 %llu, L2 %llu passes, L1 draws %llu (want 2, 2, 10)", (unsigned long long)d3.r1, (unsigned long long)d3.r2, (unsigned long long)d3.d1);
    pr_snap_t all = pr_diff(s0, s3);
    CHECK(all.rns > 0 && all.rns1 <= all.rns && all.rns2 <= all.rns1, "replay thread time in passes %llu ns, L1 %llu, L2 %llu", (unsigned long long)all.rns, (unsigned long long)all.rns1, (unsigned long long)all.rns2);
    printf("t_pass_repeat: stand-ins, frames 11-13: L1 passes %llu / L2 %llu of %llu; replay thread %.1f us in passes, %.1f in L1-identical, %.1f in L2-identical\n",
           (unsigned long long)all.r1, (unsigned long long)all.r2, (unsigned long long)all.p, all.rns / 1e3, all.rns1 / 1e3, all.rns2 / 1e3);
    // The line, once (as every 300 frames)
    g_pr_frames = 298; sframe(14, 0x7f1000000000ull, 0, 0x2002, 6); frame(15); sframe(15, 0x7f2000000000ull, 0, 0x2002, 6); rec_drain();

    // Switch off: the replay computes no identities and notes no arena sizes, the encode thread counts nothing
    g_pr_rp = 0; g_pr = 0;
    pr_snap_t o0 = pr_now();
    sframe(16, 0x7f3000000000ull, 2, 0x2002, 6);
    { DmRecTable *t = new_table(); rec_put(RO_LABEL, 0);   // a record first, so the open block has a next slot to look at
      uint64_t *next = g_rb_cur && g_rb_cur->n < g_rec_blk ? &g_rb_cur->r[g_rb_cur->n].a[3] : NULL; if (next) *next = 0xbeef;
      [(id)t setAddress:0x7f3000000100ull atIndex:1]; CHECK(next && *next == 0xbeef, "switch off: the replay wrote an identity (or no slot to look at)"); }
    pr_snap_t od = pr_diff(o0, pr_now());
    CHECK(od.p == 0 && od.rns == 0, "switch off: %llu passes counted", (unsigned long long)od.p);
    CHECK(g_cur_arena && !g_cur_arena->pr_sz && g_prar_dirty == 1, "switch off: arena sizes noted or the arena copy made");
    g_pr_rp = 1; g_pr = 1;

    // The hashing's cost: pr_note over a frame's worth of records (20,000, Ocarina of Time's order), against the same loop without it
    enum { N = 20000, ROUNDS = 50 };
    static rec_t recs[N];
    for (int i = 0; i < N; i++) {
        rec_t *r = &recs[i]; memset(r, 0, sizeof *r);
        r->op = i % 200 == 0 ? RO_RE_BEGIN : i % 200 == 199 ? RO_END : (uint32_t[]){RO_R_PSO, RO_T_ADDR, RO_R_VIEWPORT, RO_R_DRAW_IDX, RO_R_CULL, RO_T_TEX, RO_R_SCISSOR, RO_R_DRAW}[i & 7];
        for (int k = 0; k < 15; k++) r->a[k] = (uint64_t)i * 31 + (uint64_t)k;
    }
    double best = 1e30;
    for (int round = 0; round < ROUNDS; round++) {
        atomic_store(&g_cur_frame, 1000 + (uint64_t)round);
        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for (int i = 0; i < N; i++) pr_note(&recs[i]);
        double ms = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6; if (ms < best) best = ms;
    }
    printf("t_pass_repeat: hashing %.4f ms for %d records (%.2f ns a record, best of %d; raw, L1 and L2)\n", best, N, best * 1e6 / N, ROUNDS);
    CHECK(best < 1.0, "hashing a frame's records took %.3f ms", best);
    // The replay thread's part: an argument block's identity (256 bytes, a nested arena address) and a pool address's, as each RO_T_ADDR and arena-indexed draw pays with the switch on
    {
        fake_arena(0x7f4000000000ull); __unsafe_unretained id<MTLBuffer> b;
        arena_at u = arena_take_u(512, &b); enum { NB = 4096 }; static uint64_t blks[NB];
        for (int i = 0; i < NB; i++) { arena_at k = arena_take_u(256, &b); uint64_t *w = (uint64_t *)k.cpu; w[0] = 0x1000 + (uint64_t)i; w[1] = 0x77; w[2] = u.gpu; w[3] = POOL_VB; blks[i] = k.gpu; }
        pr_addr_id(blks[0]);   // the arena copy
        double bb = 1e30, bp = 1e30; uint64_t sink = 0;
        for (int round = 0; round < ROUNDS; round++) {
            uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); for (int i = 0; i < NB; i++) sink += pr_addr_id(blks[i]);
            uint64_t t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); for (int i = 0; i < NB; i++) sink += pr_addr_id(POOL_VB + (uint64_t)i * 64);
            uint64_t t2 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            if ((double)(t1 - t0) < bb) bb = (double)(t1 - t0); if ((double)(t2 - t1) < bp) bp = (double)(t2 - t1);
        }
        bb /= NB; bp /= NB;
        // and the two thread CPU clock reads a render pass pays
        uint64_t c0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); for (int i = 0; i < 1000; i++) sink += clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID); double clk = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - c0) / 1000;
        // Ocarina of Time's frame (iPhone, 2026-12-01): 80 render passes, about 1,970 draws; taken as one arena block bound and one indexed draw a draw
        double frame_ms = (1970.0 * (bb + bp) + 160 * clk) / 1e6;
        printf("t_pass_repeat: replay thread: an arena block's identity %.1f ns, a pool address's %.1f ns, a thread clock read %.1f ns; about %.3f ms a frame of 80 passes and 1,970 draws (sink %llu)\n", bb, bp, clk, frame_ms, (unsigned long long)(sink & 1));
        CHECK(bb < 2000, "an arena block's identity took %.0f ns", bb);
    }
    printf("t_pass_repeat: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
