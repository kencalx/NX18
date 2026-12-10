// The memory trim (nvn_mtl.m mtl_trim_at, hle_nvn.c dm_gfx_trim, dm_gfx_pressure, dm_gfx_suspend): with what sits idle and large made first (two render-target heaps waiting for reuse,
// upload slot blocks above 4 MB with their overflow, three same-pass feedback snapshots of three sizes), dm_gfx_trim between submissions with the GPU drained releases every one of
// them: they leave the residency set, GPU allocated falls by at least their bytes, the line counts them, and the present thread is asked to release effects that are off. Memory
// pressure (mtl_pressure) only asks: the trim runs at the next submission's start; DM_MEMORY_TRIM=0 logs it and asks nothing. Going to the background (dm_gfx_suspend(1)) trims
// after its drain; DM_BG_TRIM=0 does not. Idle snapshots (fix 13): FB_SNAP_IDLE submissions after their last use the snapshots go; DM_NVN_FB_SNAP_IDLE=0 keeps them. A snapshot that
// comes back after that release (13 Sentinels' 64 MB one, about every 10 s) is kept from then on, up to FB_SNAP_KEEP_MB in all; the full trim still releases it, going to the background
// keeps the shapes it remembers and memory pressure forgets them; a new shape takes any other free entry before a kept one; DM_NVN_FB_SNAP_KEEP=0 lets it go again when idle, as before.
// A low-headroom spell's start (a stand-in headroom of 1,900 MB; DM_NVN_LOW_TRIM) trims the same at that submission's start, once in 30 s; DM_NVN_LOW_TRIM=0 or DM_MEMORY_TRIM=0 do not
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } else printf("PASS: %s\n", label); } while (0)
enum { MB = 1 << 20 };
static int resident(id o) { pthread_mutex_lock(&g_res_mu); int r = [g_res_objects containsObject:o]; pthread_mutex_unlock(&g_res_mu); return r; }
static unsigned waiting(void) { os_unfair_lock_lock(&g_rh_lk); unsigned n = g_rh_n; os_unfair_lock_unlock(&g_rh_lk); return n; }
static unsigned long queued(void) { pthread_mutex_lock(&g_deferred_mu); unsigned long n = g_deferred.count; pthread_mutex_unlock(&g_deferred_mu); return n; }
static void settle(void) {   // the deferred releases whose fence has passed run (here, or in the drain defer_kick started on a utility queue), and the residency set lets go of them at its commit
    for (int i = 0; i < 400 && queued(); i++) { @autoreleasepool { defer_drain(); res_commit(); } usleep(5000); }
    for (int i = 0; i < 10; i++) { usleep(10000); @autoreleasepool { defer_drain(); res_commit(); } }   // a kick's drain takes its entries off the queue before it removes them from the set
}
static uint64_t g_fake_avail; static uint64_t fake_avail(void) { return g_fake_avail; }   // a stand-in for os_proc_available_memory (the low-headroom trim, DM_NVN_LOW_TRIM)
static int snaps(void) { int n = 0; for (int i = 0; i < 8; i++) n += g_fbc[i].snap != nil; return n; }
static int rh_parked(id o) { NvRecycledHeap *rh = o ? objc_getAssociatedObject(o, &g_rh_owner_key) : nil; return rh && !rh->heap; }
static size_t big_slots(void) { size_t b = 0; for (unsigned i = 0; i < 3; i++) { if (g_up_slot_blk[i].length > UP_SLOT_BLOCK) b += g_up_slot_blk[i].length; b += g_up_slot_over[i].length; } return b; }
// What a game leaves idle: n_heaps 32 MB heaps waiting for reuse (an NvRecycledHeap gives its heap to the list when it goes, as rh_texture's owner does when the target's texture is
// freed), a submission of upload batches that grows the slots' blocks to 24 MB and more with an overflow block, and snapshots of three attachment sizes. held: the objects, weak
static uint64_t make_idle(__weak id held[], int *nheld) {
    uint64_t bytes = 0; *nheld = 0;
    @autoreleasepool {
        for (int i = 0; i < 2; i++) {
            MTLHeapDescriptor *hd = [MTLHeapDescriptor new]; hd.type = MTLHeapTypePlacement; hd.size = 32 * MB; hd.storageMode = MTLStorageModePrivate;
            id<MTLHeap> h = [g_dev newHeapWithDescriptor:hd]; res_add(h); bytes += h.size; held[(*nheld)++] = h;
            NvRecycledHeap *o = [NvRecycledHeap new]; o->heap = h; o = nil;   // waits now (dealloc)
        }
        id<MTLBuffer> src = [g_dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        if (!src) { fprintf(stderr, "FAIL: no 4 KB shared buffer for the upload batches\n"); exit(1); }
        res_add(src);
        mtl_sub_begin();
        for (int b = 0; b < 3; b++) {   // one batch per slot: 2 x 24 MB, past the 32 MB block, so each slot has a block above 4 MB and an overflow block
            up_begin();
            for (int k = 0; k < 2; k++) { size_t off; id<MTLBuffer> blk = up_alloc(24 * MB, &off); enc_b_copy_buffer(g_up_ce, src, 0, blk, off, 256); }
            up_flush();
        }
        int fresh = 0; const NSUInteger side[3] = {1024, 512, 256};
        for (int i = 0; i < 3; i++) { fb_cache_t *e = fb_snap(91000 + (uint64_t)i, 0, 0, MTLPixelFormatRGBA16Float, side[i], side[i], 1, &fresh); if (e) { id<MTLHeap> h = e->snap.heap; bytes += h ? h.size : e->snap.allocatedSize; held[(*nheld)++] = h ?: (id)e->snap; } }   // a snapshot in recycled memory: its heap (rh_place)
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "the submission with the upload batches completes");
        mtl_drain();
        for (unsigned i = 0; i < 3; i++) { if (g_up_slot_blk[i].length > UP_SLOT_BLOCK) held[(*nheld)++] = g_up_slot_blk[i]; if (g_up_slot_over[i]) held[(*nheld)++] = g_up_slot_over[i]; }
        bytes += big_slots();
        res_remove(src);
    }
    settle();
    return bytes;
}
static void idle_subs(int n) { for (int i = 0; i < n; i++) { @autoreleasepool { mtl_sub_begin(); mtl_wait(mtl_sub_commit(), 5000000000ull); } } }   // empty submissions: no snapshot taken
static int held_resident(__weak id held[], int n) { int r = 0; @autoreleasepool { for (int i = 0; i < n; i++) { id o = held[i]; r += o && resident(o); } } return r; }
static int held_alive(__weak id held[], int n) { int r = 0; @autoreleasepool { for (int i = 0; i < n; i++) { id o = held[i]; r += o != nil; } } return r; }
int main(void) { @autoreleasepool {
    mtl_init();
    int trim_on = !getenv("DM_MEMORY_TRIM") || atoi(getenv("DM_MEMORY_TRIM")), bg_on = !getenv("DM_BG_TRIM") || atoi(getenv("DM_BG_TRIM")), fb_idle = fb_snap_idle_on();
    __weak id held[16]; int nheld = 0;
    // 1. dm_gfx_trim at once
    uint64_t want = make_idle(held, &nheld);
    CHECK(waiting() == 2 && snaps() == 3 && big_slots() >= 3 * 24 * MB, "idle state made: 2 heaps waiting, 3 snapshots, 3 slots above 4 MB");
    CHECK(held_resident(held, nheld) == nheld, "all of it resident");
    uint64_t gpu0 = g_dev.currentAllocatedSize, n0 = atomic_load(&g_trim_n);
    atomic_store(&g_fx_trim_req, 0);
    uint64_t got = dm_gfx_trim(4);
    settle();
    uint64_t gpu1 = g_dev.currentAllocatedSize;
    printf("dm_gfx_trim: %llu MB released of %llu MB made idle; GPU allocated %llu -> %llu MB; %d of %d objects still resident, %d alive\n", (unsigned long long)(got / MB), (unsigned long long)(want / MB),
           (unsigned long long)(gpu0 / MB), (unsigned long long)(gpu1 / MB), held_resident(held, nheld), nheld, held_alive(held, nheld));
    CHECK(got >= want, "dm_gfx_trim: returns at least the bytes made idle");
    CHECK(waiting() == 0, "dm_gfx_trim: no render-target heap waits");
    CHECK(big_slots() == 0, "dm_gfx_trim: no slot block above 4 MB, no overflow block");
    CHECK(snaps() == 0, "dm_gfx_trim: no feedback snapshot kept");
    CHECK(held_resident(held, nheld) == 0, "dm_gfx_trim: every one left the residency set");
    CHECK(held_alive(held, nheld) == 0, "dm_gfx_trim: and was freed");
    CHECK((int64_t)gpu0 - (int64_t)gpu1 >= (int64_t)want - 4 * MB, "dm_gfx_trim: GPU allocated fell by the bytes made idle");
    CHECK(atomic_load(&g_trim_n) == n0 + 1, "dm_gfx_trim: counted for the memory line");
    CHECK(atomic_load(&g_fx_trim_req) == 1, "dm_gfx_trim: the present thread is asked to release effects that are off");
    // 2. Memory pressure asks; the next submission's start trims
    nheld = 0; want = make_idle(held, &nheld);
    n0 = atomic_load(&g_trim_n);
    int asked = mtl_pressure(1);
    CHECK(asked == trim_on && atomic_load(&g_trim_req) == trim_on, trim_on ? "pressure: a trim is asked" : "pressure with DM_MEMORY_TRIM=0: only logged");
    CHECK(waiting() == 2 && atomic_load(&g_trim_n) == n0, "pressure: nothing released before a submission starts");
    mtl_sub_begin(); CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "the next submission completes"); mtl_drain(); settle();
    CHECK(atomic_load(&g_trim_req) == 0, "pressure: the request is taken");
    CHECK(atomic_load(&g_trim_n) == n0 + (uint64_t)trim_on, trim_on ? "pressure: the submission's start trimmed" : "DM_MEMORY_TRIM=0: no trim");
    CHECK(waiting() == (trim_on ? 0u : 2u) && held_resident(held, nheld) == (trim_on ? 0 : nheld), trim_on ? "pressure: heaps, blocks and snapshots left the residency set" : "DM_MEMORY_TRIM=0: all kept");
    if (!trim_on) { dm_gfx_trim(4); settle(); }
    // 2b. The headroom to the memory limit going under 1,792 MB (a low spell's start, DM_NVN_LOW_TRIM) asks the same trim at once, without iOS's warning, less the render targets
    // drawn over (the spell's own passes take those); a second spell within 30 s asks none
    {
        int low_on = trim_on && (!getenv("DM_NVN_LOW_TRIM") || atoi(getenv("DM_NVN_LOW_TRIM")));
        nheld = 0; want = make_idle(held, &nheld); n0 = atomic_load(&g_trim_n);
        atomic_store(&g_trim_press_at, 0); g_rh_avail = fake_avail; g_fake_avail = 1700ull * MB; g_tu_hr_at = 0;
        mtl_sub_begin();   // tu_tick reads the headroom, the spell begins and asks; the same submission's start runs the trim
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "the next submission completes"); mtl_drain(); settle();
        CHECK(g_tu_low && atomic_load(&g_trim_n) == n0 + (uint64_t)low_on && !atomic_load(&g_trim_req), low_on ? "low headroom: the submission's start trimmed" : "DM_NVN_LOW_TRIM=0 or DM_MEMORY_TRIM=0: no trim");
        CHECK(!low_on || g_trim_last_lv == TRIM_LOW, "at the low-headroom level");
        CHECK(waiting() == (low_on ? 0u : 2u) && big_slots() == (low_on ? 0 : big_slots()) && held_resident(held, nheld) == (low_on ? 0 : nheld),
              low_on ? "low headroom: heaps, staging blocks and snapshots left the residency set, as at a warning" : "no low trim: all kept");
        if (!low_on) { dm_gfx_trim(4); settle(); }
        g_fake_avail = 2700ull * MB; g_tu_hr_at = 0; mtl_sub_begin(); mtl_wait(mtl_sub_commit(), 5000000000ull);
        CHECK(!g_tu_low, "the headroom recovers: the spell ends");
        nheld = 0; want = make_idle(held, &nheld); n0 = atomic_load(&g_trim_n);
        g_fake_avail = 1700ull * MB; g_tu_hr_at = 0; mtl_sub_begin(); mtl_wait(mtl_sub_commit(), 5000000000ull); mtl_drain(); settle();
        CHECK(g_tu_low && atomic_load(&g_trim_n) == n0 && waiting() == 2, "a second spell within 30 s of that trim: none, the heaps still wait");
        g_fake_avail = 2700ull * MB; g_tu_hr_at = 0; mtl_sub_begin(); mtl_wait(mtl_sub_commit(), 5000000000ull);
        g_rh_avail = NULL; g_tu_low = 0; g_tu_hr_at = 0;
        dm_gfx_trim(4); settle();
    }
    // 3. Going to the background
    nheld = 0; want = make_idle(held, &nheld); n0 = atomic_load(&g_trim_n);
    dm_gfx_suspend(1); settle();
    CHECK(atomic_load(&g_trim_n) == n0 + (uint64_t)bg_on, bg_on ? "background: dm_gfx_suspend trims after its drain" : "DM_BG_TRIM=0: going to the background trims nothing");
    CHECK(held_resident(held, nheld) == (bg_on ? 0 : nheld), bg_on ? "background: all of it left the residency set" : "DM_BG_TRIM=0: all kept");
    dm_gfx_suspend(0);
    dm_gfx_trim(4); settle();
    // 4. Idle snapshots (fix 13) at a submission's start, FB_SNAP_IDLE submissions after their last use
    @autoreleasepool {
        mtl_sub_begin(); int fresh = 0; __weak id s0 = nil;
        fb_cache_t *e = fb_snap(92000, 0, 0, MTLPixelFormatRGBA16Float, 640, 360, 1, &fresh); s0 = e ? e->snap : nil;
        fb_snap(92001, 0, 0, MTLPixelFormatRGBA16Float, 320, 180, 1, &fresh); fb_snap(92002, 0, 0, MTLPixelFormatRGBA16Float, 160, 90, 1, &fresh);
        mtl_wait(mtl_sub_commit(), 5000000000ull);
        uint64_t f0 = atomic_load(&g_fbc_freed);
        for (int i = 0; i < FB_SNAP_IDLE - 1; i++) { @autoreleasepool { mtl_sub_begin(); mtl_wait(mtl_sub_commit(), 5000000000ull); } }
        CHECK(snaps() == 3, "idle snapshots: kept before FB_SNAP_IDLE submissions");
        for (int i = 0; i < 2; i++) { @autoreleasepool { mtl_sub_begin(); mtl_wait(mtl_sub_commit(), 5000000000ull); } }
        mtl_drain(); settle();
        printf("idle snapshots %s: %d kept after %d idle submissions, %llu released\n", fb_idle ? "on" : "off (DM_NVN_FB_SNAP_IDLE=0)", snaps(), FB_SNAP_IDLE + 1, (unsigned long long)(atomic_load(&g_fbc_freed) - f0));
        CHECK(snaps() == (fb_idle ? 0 : 3), fb_idle ? "idle snapshots: all three go" : "DM_NVN_FB_SNAP_IDLE=0: all three kept");
        CHECK(atomic_load(&g_fbc_freed) - f0 == (fb_idle ? 3u : 0u), "idle snapshots: counted");
        id s = s0; CHECK(fb_idle ? (!s || rh_parked(s)) : s && resident(((id<MTLTexture>)s).heap ?: s), fb_idle ? "idle snapshots: released (freed or parked in recycled list)" : "DM_NVN_FB_SNAP_IDLE=0: still resident");
        s = nil;
    }
    // 5. A snapshot that comes back after the idle release stays (fb_keep_try): section 4 let 640x360 go, so the snapshot made again for it is kept through FB_SNAP_IDLE + 1 idle
    // submissions, where one of a shape never let go is released. Going to the background releases it but keeps the shape (the next one is kept at once); memory pressure forgets it.
    // Three 48 MB snapshots that came back: the 128 MB cap keeps two. A new shape takes an emptied entry, not the kept one. DM_NVN_FB_SNAP_KEEP=0: none is kept, as before
    if (!fb_idle) printf("snapshots that come back: not run (DM_NVN_FB_SNAP_IDLE=0 releases none)\n");
    else @autoreleasepool {
        uint64_t cap = fb_keep_cap(), m0 = atomic_load(&g_fbc_kept); int keep_on = cap != 0, fresh = 0; __weak id k0 = nil, o0 = nil;
        mtl_sub_begin();
        fb_cache_t *e = fb_snap(92000, 0, 0, MTLPixelFormatRGBA16Float, 640, 360, 1, &fresh); k0 = e ? e->snap : nil;
        CHECK(e && fresh && e->keep == keep_on, keep_on ? "came back: the 640x360 snapshot made again is kept" : "DM_NVN_FB_SNAP_KEEP=0: made again, not kept");
        e = fb_snap(92003, 0, 0, MTLPixelFormatRGBA16Float, 200, 100, 1, &fresh); o0 = e ? e->snap : nil;
        CHECK(e && !e->keep, "came back: a shape never let go is not kept");
        mtl_wait(mtl_sub_commit(), 5000000000ull);
        idle_subs(FB_SNAP_IDLE + 1); mtl_drain(); settle();
        { id k = k0, o = o0;
          printf("snapshots that come back %s: %d kept after %d idle submissions (%llu MB kept so)\n", keep_on ? "kept" : "released (DM_NVN_FB_SNAP_KEEP=0)", snaps(), FB_SNAP_IDLE + 1, (unsigned long long)(atomic_load(&g_fbc_keep_bytes) / MB));
          CHECK(keep_on ? k && resident(((id<MTLTexture>)k).heap ?: k) : (!k || rh_parked(k)), keep_on ? "came back: still resident after FB_SNAP_IDLE + 1 idle submissions" : "DM_NVN_FB_SNAP_KEEP=0: released when idle, as before");
          CHECK(!o || rh_parked(o), "came back: the shape never let go was released when idle"); }
        CHECK(snaps() == keep_on && atomic_load(&g_fbc_keep_n) == (uint64_t)keep_on && atomic_load(&g_fbc_kept) - m0 == (uint64_t)keep_on, "came back: counted for the memory line");
        dm_gfx_trim(3); settle();
        { id k = k0, o = o0; CHECK(snaps() == 0 && !k && !o, "background trim: the kept and parked snapshots are freed too"); }
        mtl_sub_begin(); e = fb_snap(92000, 0, 0, MTLPixelFormatRGBA16Float, 640, 360, 1, &fresh);
        CHECK(e && e->keep == keep_on, keep_on ? "after the background trim: made again and kept at once" : "DM_NVN_FB_SNAP_KEEP=0: after the background trim, not kept");
        mtl_wait(mtl_sub_commit(), 5000000000ull); mtl_drain();
        // W21: soft footprint-cap trim (TRIM_FOOT) preserves kept snapshots while headroom is healthy; pressure trim (level 1) still frees them
        if (keep_on) {
            mtl_trim_at(TRIM_FOOT, g_fence + 1); settle();
            CHECK(snaps() == 1 && atomic_load(&g_fbc_keep_n) == 1, "footprint-cap trim: kept snapshot is preserved when headroom is healthy");
        }
        mtl_trim(1); settle();
        CHECK(snaps() == 0, "pressure trim: the kept snapshot is released");
        mtl_sub_begin(); e = fb_snap(92000, 0, 0, MTLPixelFormatRGBA16Float, 640, 360, 1, &fresh);
        CHECK(e && !e->keep, "after memory pressure: made again, not kept until it comes back again");
        mtl_wait(mtl_sub_commit(), 5000000000ull); mtl_drain(); dm_gfx_trim(4); settle();
        mtl_sub_begin();
        for (int i = 0; i < 3; i++) fb_snap(93000 + (uint64_t)i, 0, 0, MTLPixelFormatRGBA8Unorm, 4096, 3072, 1, &fresh);
        mtl_wait(mtl_sub_commit(), 5000000000ull);
        idle_subs(FB_SNAP_IDLE + 1); mtl_drain(); settle();
        CHECK(snaps() == 0, "cap: three 4096x3072 snapshots released when idle");
        mtl_sub_begin(); int nk = 0, want = 0; uint64_t kept_b = 0;
        for (int i = 0; i < 3; i++) { e = fb_snap(93000 + (uint64_t)i, 0, 0, MTLPixelFormatRGBA8Unorm, 4096, 3072, 1, &fresh); if (!e) continue;
            uint64_t z = rh_tex_bytes(e->snap, 0); if (cap && kept_b + z <= cap) { want++; kept_b += z; } nk += e->keep; }
        mtl_wait(mtl_sub_commit(), 5000000000ull); mtl_drain();
        printf("cap %llu MB: %d of 3 4096x3072 snapshots that came back kept (%d expected)\n", (unsigned long long)(cap / MB), nk, want);
        CHECK(nk == want && (cap != (uint64_t)FB_SNAP_KEEP_MB * MB || want == 2), keep_on ? "cap: kept up to the cap (two of three at 128 MB)" : "DM_NVN_FB_SNAP_KEEP=0: none kept");
        dm_gfx_trim(4); settle();
        CHECK(snaps() == 0, "cap: the full trim releases every kept snapshot");
        // The kept entry is given to a new shape only when no other entry is free (fb_snap's rank). Every one of the 8 entries is taken in one submission, the 4096x3072 one first,
        // so its use is the oldest (as a snapshot used every 10 s or more has); the 7 others are released when idle, which leaves 7 empty entries used later than it. A new shape
        // then takes an empty one: before, an empty entry and another shape's texture ranked alike and the oldest use went first, so the kept 48 MB texture was released and made
        // again at its next use. DM_NVN_FB_SNAP_KEEP=0: it is released when idle with the others, as before
        __weak id kk = nil;
        mtl_sub_begin();
        e = fb_snap(94000, 0, 0, MTLPixelFormatRGBA8Unorm, 4096, 3072, 1, &fresh); kk = e ? e->snap : nil;
        CHECK(e && e->keep == keep_on, keep_on ? "free entries first: the 4096x3072 snapshot that came back is kept" : "DM_NVN_FB_SNAP_KEEP=0: the 4096x3072 snapshot is not kept");
        for (int i = 1; i < 8; i++) fb_snap(94000 + (uint64_t)i, 0, 0, MTLPixelFormatRGBA16Float, 64 + 16 * (NSUInteger)i, 32, 1, &fresh);
        CHECK(snaps() == 8, "free entries first: all 8 entries hold a texture");
        mtl_wait(mtl_sub_commit(), 5000000000ull);
        idle_subs(FB_SNAP_IDLE + 1); mtl_drain(); settle();
        CHECK(snaps() == keep_on, "free entries first: the 7 other shapes released when idle");
        mtl_sub_begin();
        e = fb_snap(94010, 0, 0, MTLPixelFormatRGBA16Float, 300, 200, 1, &fresh);
        CHECK(e && fresh && e->snap.width == 300, "free entries first: the new shape gets a texture");
        mtl_wait(mtl_sub_commit(), 5000000000ull); mtl_drain(); settle();
        { id k = kk; int same = 0; for (int i = 0; i < 8; i++) same += k && g_fbc[i].snap == k && g_fbc[i].keep;
          printf("free entries first: %d entries hold a texture, the kept 4096x3072 one %s\n", snaps(), k ? "still there" : "released");
          CHECK(keep_on ? same == 1 && resident(((id<MTLTexture>)k).heap ?: k) && snaps() == 2 : (!k || rh_parked(k)) && snaps() == 1,
                keep_on ? "free entries first: the kept texture is the same object, still kept and resident" : "DM_NVN_FB_SNAP_KEEP=0: only the new shape's texture is left"); }
        dm_gfx_trim(4); settle();
        CHECK(snaps() == 0, "free entries first: the full trim releases every snapshot");
    }
    printf("t_mem_trim: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
