// Wave 38 Track 3 (W38-3): Critical-Pressure Cooldown Heap Drop, Cold Heap Drain,
// and Synthetic DMROMFS2 b-<chain>.img Metallib File-Slab Dispatch Wire.
// Verified under MTL_DEBUG_LAYER=1 with both DM_NVN_ENC_THREAD=0 and 1:
//   1. Critical-pressure cooldown heap drop & cold heap drain:
//      1a. Baseline low headroom (1,300 MB, g_mp_crit_at == 0): dead RT target A is released
//          while its heap hA stays waiting in g_rh for reuse (preserving t_dead_targets).
//      1b. Active critical cooldown (mtl_pressure(2) -> trim -> second mtl_pressure(2) skipped
//          by 5 s cooldown with g_mp_crit_at refreshed): dead RT target B and resolution family
//          F64/F48 released at low headroom (1,250 MB, why == 1) have their heaps freed instead
//          of parked in g_rh (g_tu_pend.dropped == 1), and a cold heap parked in g_rh is drained
//          by tu_due() via rh_trim_keep.
//      1c. Headroom recovery (>= 1,536 MB) and mtl_pressure(0) reset clear g_mp_crit_at and
//          restore normal heap recycling for a new dead RT target C at 1,300 MB headroom.
//   2. lib_from_file + lib_sum over synthetic DMROMFS2 b-test.img (IMG_ENT_ZSTD Raw-block frame):
//      compiles a live compute shader with xcrun metal + metallib, packs it into a temporary
//      DMROMFS2 b-test.img, verifies lib_map (zero-copy file slab !owned && !base_len under
//      MSL_IMAGE_FILE_SLAB), lib_from_file, lib_sum SHA-256 digest, and live Metal 4 compute
//      pipeline execution and GPU output readback.
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"

void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { \
    checks++; \
    if (!(c)) { \
        failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } else { \
        printf("ok: %s\n", (label)); \
    } \
} while (0)

static tex_t target(pool_t *pool, uint64_t serial, int64_t off, NVNformat format, unsigned w) {
    tex_t t = {.magic = MAGIC('T', 'E', 'X', 0), .serial = serial, .pool = pool, .mem = pool->mem + off, .off = off};
    t.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = format, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE, .width = w, .height = w, .depth = 1, .levels = 1, .samples = 1};
    nvn_tex_layout(&t.d, &t.L);
    mtl_tex_init(&t);
    return t;
}

static int shared(id o) {
    pthread_mutex_lock(&g_smu);
    int r = o && g_alias_set && CFSetContainsValue(g_alias_set, (__bridge const void *)o);
    pthread_mutex_unlock(&g_smu);
    return r;
}

static int resident(id o) {
    pthread_mutex_lock(&g_res_mu);
    int r = o && [g_res_objects containsObject:o];
    pthread_mutex_unlock(&g_res_mu);
    return r;
}

static int rh_waits(id h) {
    int w = 0;
    os_unfair_lock_lock(&g_rh_lk);
    for (unsigned i = 0; h && i < g_rh_n && !w; i++) w = g_rh[i].heap == (__bridge void *)h;
    os_unfair_lock_unlock(&g_rh_lk);
    return w;
}

static void at(uint32_t now) { g_tu_now = now; }
static void drawn(id<MTLTexture> t) { tu_wrote(t); }

static uint64_t g_fake_avail;
static uint64_t fake_avail(void) { return g_fake_avail; }
static void headroom(uint64_t mb) { g_fake_avail = mb << 20; g_tu_hr_at = 0; }

static uint64_t g_fake_foot = 2000ull << 20;
static uint64_t fake_foot(void) { return g_fake_foot; }

static uint64_t g_fr;
static void due(uint32_t now, int frames) {
    for (int k = 0; k < frames; k++) {
        atomic_store(&g_cur_frame, ++g_fr);
        tu_frame_note(g_fr, now);
    }
    at(now);
    tu_due();
}

static void submissions(void) {
    for (int k = 0; k <= ALIAS_IDLE; k++) {
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "submission completes");
        mtl_sub_begin();
    }
}

static void settle(void) {
    mtl_sub_commit(); mtl_drain(); mtl_sub_begin();
    mtl_sub_commit(); mtl_drain();
    rec_drain();
    dispatch_sync(g_feedback_q, ^{});
    dispatch_sync(res_commit_q(), ^{});
    if (dispatch_group_wait(defer_kick_group(), dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC))) {
        checks++; failed++;
        fprintf(stderr, "FAIL: defer_kick_group did not finish within 10 s\n");
    }
    while (defer_drain()) {}
    res_commit();
    mtl_sub_begin();
}

// ---------------------------------------------------------------------------
// Synthetic DMROMFS2 + Zstd Raw-block frame helpers for Test 2
// ---------------------------------------------------------------------------
static void put_le24(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
    p[2] = (uint8_t)((v >> 16) & 0xffu);
}

static void put_le32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
    p[2] = (uint8_t)((v >> 16) & 0xffu);
    p[3] = (uint8_t)((v >> 24) & 0xffu);
}

static void put_le64(uint8_t *p, uint64_t v) {
    for (int i = 0; i < 8; i++) p[i] = (uint8_t)((v >> (i * 8)) & 0xffu);
}

static size_t zstd_encode_raw_frame(uint8_t *dst, size_t dst_cap, const uint8_t *src, uint32_t total_len) {
    if (dst_cap < 9u) return 0;
    put_le32(dst, 0xFD2FB528u);   // Zstd frame magic
    dst[4] = 0xA0u;               // Single_Segment=1, FCS_Field_Size=2 (4 bytes)
    put_le32(dst + 5, total_len);
    size_t pos = 9;
    uint32_t off = 0;
    while (off < total_len) {
        uint32_t chunk = (total_len - off) > 131072u ? 131072u : (total_len - off);
        uint32_t last = (off + chunk == total_len) ? 1u : 0u;
        uint32_t bh = last | (0u << 1) | (chunk << 3);
        if (pos + 3u + chunk > dst_cap) return 0;
        put_le24(dst + pos, bh);
        pos += 3u;
        memcpy(dst + pos, src + off, chunk);
        pos += chunk;
        off += chunk;
    }
    return pos;
}

static int write_dmromfs2_single_zstd(const char *img_path, const char *entry_name, const uint8_t *payload, size_t payload_len) {
    if (!img_path || !entry_name || !payload || !payload_len || payload_len > UINT32_MAX) return 0;
    size_t nblocks = (payload_len + 131071u) / 131072u;
    size_t frame_cap = 9u + nblocks * 3u + payload_len;
    uint8_t *frame = (uint8_t *)malloc(frame_cap);
    if (!frame) return 0;
    size_t flen = zstd_encode_raw_frame(frame, frame_cap, payload, (uint32_t)payload_len);
    if (!flen || flen > UINT32_MAX) { free(frame); return 0; }

    size_t nlen = strlen(entry_name);
    uint64_t ioff = 48u + 4u + (uint64_t)flen;
    uint64_t isz = 2u * sizeof(img_ent) + (uint64_t)nlen;
    uint8_t hdr[48];
    memset(hdr, 0, sizeof hdr);
    memcpy(hdr, "DMROMFS2", 8);
    put_le64(hdr + 8, ioff);
    put_le64(hdr + 16, isz);
    put_le64(hdr + 24, 2u);
    put_le64(hdr + 32, 0u);
    put_le64(hdr + 40, 0u);

    uint8_t slen_le[4];
    put_le32(slen_le, (uint32_t)flen);

    img_ent ents[2];
    memset(ents, 0, sizeof ents);
    ents[0].a = 1;
    ents[0].b = 1;
    ents[0].type = 0;
    ents[1].a = 48;
    ents[1].b = (uint64_t)payload_len;
    ents[1].name = 0;
    ents[1].nlen = (uint16_t)nlen;
    ents[1].type = 1;
    ents[1].flags = IMG_ENT_ZSTD;

    FILE *f = fopen(img_path, "wb");
    if (!f) { free(frame); return 0; }
    int ok = (fwrite(hdr, 1, sizeof hdr, f) == sizeof hdr) &&
             (fwrite(slen_le, 1, sizeof slen_le, f) == sizeof slen_le) &&
             (fwrite(frame, 1, flen, f) == flen) &&
             (fwrite(ents, 1, sizeof ents, f) == sizeof ents) &&
             (fwrite(entry_name, 1, nlen, f) == nlen);
    if (fclose(f) != 0) ok = 0;
    free(frame);
    return ok;
}

static void test_crit_pressure_heap_drop(void) {
    printf("=== Test 1: Critical-Pressure Cooldown Heap Drop & Cold Heap Drain ===\n");
    void *mem = NULL;
    if (posix_memalign(&mem, 16384, 64 << 20) != 0 || !mem) {
        CHECK(0, "posix_memalign 64 MB pool");
        return;
    }
    memset(mem, 0, 64 << 20);
    pool_t pool = {
        .magic = MAGIC('P', 'O', 'O', 'L'),
        .flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED | NVN_MEMORY_POOL_FLAGS_COMPRESSIBLE,
        .mem = mem,
        .size = 64 << 20,
    };

    uint64_t f0 = atomic_load(&g_cur_frame);
    g_fr = f0 + 1000;
    g_tu_manual = 1;
    g_tu_idle = 30;
    g_tu_every = 10;
    g_tu_press_mode = 1;
    g_tu_burst_mode = 0;
    g_rh_avail = fake_avail;
    g_tu_foot = fake_foot;
    atomic_store_explicit(&g_mp_crit_at, 0, memory_order_relaxed);
    atomic_store(&g_trim_req, 0);
    atomic_store(&g_trim_press_at, 0);

    static tex_t a, an, b, bn, f64, f48, fo, d, dn, c, cn;
    __weak id<MTLTexture> wA, wB, wF64, wF48, wD, wC;
    __weak id<MTLHeap> hA, hB, hF, hD, hC;

    // 1a. Baseline low headroom (1,300 MB), NO critical warning: heap kept waiting in g_rh for reuse
    headroom(1300);
    due(1000, 6);
    CHECK(g_tu_low == 1, "1a: 1,300 MB enters low-headroom mode");
    CHECK(atomic_load_explicit(&g_mp_crit_at, memory_order_relaxed) == 0, "1a: g_mp_crit_at starts at 0");
    CHECK(tu_crit_cooldown_drop(1300ull << 20) == 0, "1a: tu_crit_cooldown_drop(1300 MB) == 0 without critical warning");

    @autoreleasepool {
        at(1000);
        a = target(&pool, 200001, 0, NVN_FORMAT_RGBA8, 64);
        id<MTLTexture> tA = tex_mtl(&a); drawn(tA);
        wA = tA; hA = tA.heap;
        CHECK(tA && hA && objc_getAssociatedObject(tA, &g_rh_owner_key) != nil, "1a: target A uses NvRecycledHeap");
        at(1001);
        an = target(&pool, 200002, 0, NVN_FORMAT_R32F, 64);
        drawn(tex_mtl(&an));
    }
    CHECK(hA && resident(hA) && !rh_waits(hA), "1a: hA resident and active before release");
    submissions();   // advances past ALIAS_IDLE and consumes TRIM_LOW from spell entry while A is live
    due(1006, 6);    // 600 ms idle > 300 ms pressure wait -> releases A at why == 1
    CHECK(!shared(wA) && !tex_get(a.serial), "1a: target A released at low headroom");
    CHECK(g_tu_pend.n == 1 && (g_tu_pend.why & 1) && !g_tu_pend.dropped, "1a: pending pressure release records dropped == 0");
    settle();
    @autoreleasepool {
        NvRecycledHeap *rhA = wA ? objc_getAssociatedObject(wA, &g_rh_owner_key) : nil;
        int handed_off = (!wA || (rhA && !rhA->heap));
        CHECK(handed_off && hA && rh_waits(hA) == 1 && resident(hA) == 1, "1a: hA kept waiting in g_rh and resident at 1,300 MB without critical warning");
    }

    // Flush 1a's pending release line so 1b starts with clean g_tu_pend
    settle();
    due(1020, 6);
    CHECK(g_tu_pend.n == 0, "1a->1b: pending pressure release line flushed");

    // 1b. Active critical cooldown: first mtl_pressure(2) trims, second mtl_pressure(2) is skipped by 5 s cooldown
    //     while still refreshing g_mp_crit_at; dead RT target B and family F64/F48 at 1,250 MB (why == 1) drop heaps
    CHECK(mtl_pressure(2) == 1, "1b: first mtl_pressure(2) queues critical trim");
    mtl_sub_commit(); mtl_drain(); mtl_sub_begin();   // runs mtl_trim_at(2) and starts 5.0 s g_press_trim_gap_ns cooldown
    uint64_t cat1 = atomic_load_explicit(&g_mp_crit_at, memory_order_relaxed);
    CHECK(cat1 != 0, "1b: first mtl_pressure(2) recorded g_mp_crit_at");
    usleep(1000);
    CHECK(mtl_pressure(2) == 0, "1b: immediate second mtl_pressure(2) skipped by 5.0 s cooldown");
    uint64_t cat2 = atomic_load_explicit(&g_mp_crit_at, memory_order_relaxed);
    CHECK(cat2 > cat1, "1b: skipped second mtl_pressure(2) still refreshed g_mp_crit_at");

    @autoreleasepool {
        at(1030);
        b   = target(&pool, 200011, 1 << 20, NVN_FORMAT_RGBA8, 64);
        bn  = target(&pool, 200012, 1 << 20, NVN_FORMAT_R32F,  64);
        f64 = target(&pool, 200021, 2 << 20, NVN_FORMAT_RGBA8, 64);
        f48 = target(&pool, 200022, 2 << 20, NVN_FORMAT_RGBA8, 48);
        fo  = target(&pool, 200023, 2 << 20, NVN_FORMAT_R32F,  64);
        id<MTLTexture> t64 = tex_mtl(&f64); drawn(t64);
        at(1031);
        id<MTLTexture> t48 = tex_mtl(&f48); drawn(t48);
        id<MTLTexture> tB  = tex_mtl(&b);   drawn(tB);
        at(1032);
        drawn(tex_mtl(&fo));
        drawn(tex_mtl(&bn));
        CHECK(t64 && t48 && t64.heap && t64.heap == t48.heap && objc_getAssociatedObject(t64, &g_image_heap_owner_key) != nil,
              "1b: F64/F48 form a resolution family sharing one heap");
        CHECK(tB && tB.heap && tB.heap != t64.heap && objc_getAssociatedObject(tB, &g_rh_owner_key) != nil,
              "1b: target B has its own NvRecycledHeap");
        wB = tB; hB = tB.heap;
        wF64 = t64; wF48 = t48; hF = t64.heap;
    }
    submissions();
    headroom(1250);
    CHECK(tu_crit_cooldown_drop(1250ull << 20) == 1, "1b: tu_crit_cooldown_drop(1250 MB) == 1 during active critical cooldown");
    due(1038, 6);   // why == 1 (low headroom), NOT why == 2
    CHECK(!shared(wB) && !tex_get(b.serial) && !shared(wF64) && !shared(wF48) && !tex_get(f64.serial) && !tex_get(f48.serial),
          "1b: B and resolution family F64/F48 released by low-headroom pass");
    CHECK(g_tu_pend.n == 3 && (g_tu_pend.why & 1) && !(g_tu_pend.why & 2) && g_tu_pend.dropped == 1,
          "1b: g_tu_pend records low-headroom (why == 1) with dropped == 1");
    settle();
    @autoreleasepool {
        CHECK(!wB && !rh_waits(hB) && !hB, "1b: B and hB freed, NOT waiting in g_rh");
        CHECK(!wF64 && !wF48 && !rh_waits(hF) && !hF, "1b: F64/F48 and family heap hF freed, NOT waiting in g_rh");
    }

    // Also verify tu_due() drains an already-parked cold heap in g_rh during critical cooldown
    @autoreleasepool {
        at(1045);
        d  = target(&pool, 200031, 3 << 20, NVN_FORMAT_RGBA8, 64);
        dn = target(&pool, 200032, 3 << 20, NVN_FORMAT_R32F,  64);
        id<MTLTexture> tD = tex_mtl(&d); drawn(tD);
        wD = tD; hD = tD.heap;
        at(1046);
        drawn(tex_mtl(&dn));
    }
    submissions();
    at(1090); g_tu_last = 1080; tu_pass();   // why == 0 parks hD cold in g_rh
    settle();
    CHECK(!shared(wD) && !tex_get(d.serial) && hD && rh_waits(hD) == 1, "1b-drain: cold heap hD parked in g_rh by why == 0 pass");
    headroom(1250);
    due(1092, 6);   // tu_due() runs rh_trim_keep(32 MB, 16 MB, 250 ms) and evicts cold hD
    settle();
    @autoreleasepool {
        CHECK(!wD && !rh_waits(hD) && !hD, "1b-drain: tu_due() drained cold heap hD during critical cooldown");
    }

    // 1c. Headroom recovery & mtl_pressure(0) reset restore heap recycling
    CHECK(tu_crit_cooldown_drop(1600ull << 20) == 0, "1c: tu_crit_cooldown_drop(1600 MB) == 0 (>= TU_CRIT_DROP_HEADROOM)");
    CHECK(tu_crit_cooldown_drop(TU_CRIT_DROP_HEADROOM) == 0, "1c: exact TU_CRIT_DROP_HEADROOM edge returns 0");
    CHECK(tu_crit_cooldown_drop(TU_CRIT_DROP_HEADROOM - 1) == 1, "1c: TU_CRIT_DROP_HEADROOM - 1 returns 1 during cooldown");
    CHECK(mtl_pressure(0) == 0, "1c: mtl_pressure(0) returns 0");
    CHECK(atomic_load_explicit(&g_mp_crit_at, memory_order_relaxed) == 0, "1c: mtl_pressure(0) clears g_mp_crit_at");
    CHECK(tu_crit_cooldown_drop(1250ull << 20) == 0, "1c: tu_crit_cooldown_drop(1250 MB) == 0 after mtl_pressure(0)");

    settle();
    due(1110, 6);
    CHECK(g_tu_pend.n == 0, "1c: pending pressure line cleared before C");

    @autoreleasepool {
        at(1120);
        c  = target(&pool, 200041, 4 << 20, NVN_FORMAT_RGBA8, 64);
        cn = target(&pool, 200042, 4 << 20, NVN_FORMAT_R32F,  64);
        id<MTLTexture> tC = tex_mtl(&c); drawn(tC);
        wC = tC; hC = tC.heap;
        at(1121);
        drawn(tex_mtl(&cn));
    }
    submissions();
    headroom(1300);
    due(1128, 6);
    CHECK(!shared(wC) && !tex_get(c.serial), "1c: target C released at 1,300 MB headroom");
    CHECK(g_tu_pend.n == 1 && !g_tu_pend.dropped, "1c: target C release records dropped == 0 after reset");
    settle();
    @autoreleasepool {
        NvRecycledHeap *rhC = wC ? objc_getAssociatedObject(wC, &g_rh_owner_key) : nil;
        int handed_off = (!wC || (rhC && !rhC->heap));
        CHECK(handed_off && hC && rh_waits(hC) == 1 && resident(hC) == 1, "1c: hC recycles into g_rh once critical cooldown is cleared");
    }

    // Cleanup Test 1 state
    mtl_tex_release(&a); mtl_tex_release(&an);
    mtl_tex_release(&b); mtl_tex_release(&bn);
    mtl_tex_release(&f64); mtl_tex_release(&f48); mtl_tex_release(&fo);
    mtl_tex_release(&d); mtl_tex_release(&dn);
    mtl_tex_release(&c); mtl_tex_release(&cn);
    { int nt = 0; rh_trim_all(&nt); }
    settle();
    g_rh_avail = NULL;
    g_tu_foot = mem_footprint;
    g_tu_low = 0;
    g_tu_hr_at = 0;
    atomic_store(&g_cur_frame, f0);
    mtl_sub_commit();
    mtl_drain();
    CHECK(!mtl_last_commit_error(), "1: no GPU error");
    free(mem);
}

static void test_mtllib_slab_wire(void) {
    printf("=== Test 2: lib_from_file + lib_sum over Synthetic DMROMFS2 b-test.img ===\n");
    char tmp[] = "/tmp/t_w38_slab.XXXXXX";
    if (!mkdtemp(tmp)) {
        CHECK(0, "2: mkdtemp temporary directory");
        return;
    }
    NSString *dir = @(tmp);
    NSString *metal_path = [dir stringByAppendingPathComponent:@"w38_k.metal"];
    NSString *air_path   = [dir stringByAppendingPathComponent:@"w38_k.air"];
    NSString *lib_disk   = [dir stringByAppendingPathComponent:@"w38_k.metallib"];
    NSString *mc_path    = [dir stringByAppendingPathComponent:@"mc"];
    NSString *img_path   = [dir stringByAppendingPathComponent:@"b-test.img"];

    NSString *msl_src =
        @"#include <metal_stdlib>\n"
        @"using namespace metal;\n"
        @"kernel void w38_add(device const uint *in_buf [[buffer(0)]],\n"
        @"                    device uint *out_buf [[buffer(1)]],\n"
        @"                    uint tid [[thread_position_in_grid]]) {\n"
        @"    out_buf[tid] = in_buf[tid] * 3u + 0x100u + tid;\n"
        @"}\n";

    NSString *saved_msl_dir = g_msl_dir;
    romfs_img *saved_msl_img = atomic_exchange_explicit(&g_msl_img, NULL, memory_order_acq_rel);
    int saved_dir_state = atomic_exchange_explicit(&g_msl_dir_state, 0, memory_order_acq_rel);
    uint64_t saved_dir_check = atomic_exchange_explicit(&g_msl_dir_check_ns, 0, memory_order_acq_rel);
    NSString *img_lib_path = nil;
    NSData *mtllib_data = nil;
    NSError *err = nil;
    uint8_t sha[CC_SHA256_DIGEST_LENGTH];
    uint64_t want_sum = 0;
    char cmd[4096];
    int rc = -1, packed = 0;

    BOOL wrote_src = [msl_src writeToFile:metal_path atomically:YES encoding:NSUTF8StringEncoding error:&err];
    CHECK(wrote_src && !err, "2: wrote synthetic compute shader .metal source");
    if (!wrote_src) goto cleanup;

    snprintf(cmd, sizeof cmd,
             "xcrun -sdk macosx metal -c -fmodules-cache-path='%s' '%s' -o '%s' && "
             "xcrun -sdk macosx metallib '%s' -o '%s'",
             mc_path.fileSystemRepresentation,
             metal_path.fileSystemRepresentation,
             air_path.fileSystemRepresentation,
             air_path.fileSystemRepresentation,
             lib_disk.fileSystemRepresentation);
    rc = system(cmd);
    CHECK(rc == 0, "2: xcrun metal + metallib compiled w38_k.metallib");
    if (rc != 0) goto cleanup;

    mtllib_data = [NSData dataWithContentsOfFile:lib_disk];
    CHECK(mtllib_data && mtllib_data.length > 0, "2: read compiled w38_k.metallib bytes");
    if (!mtllib_data || !mtllib_data.length) goto cleanup;

    CC_SHA256(mtllib_data.bytes, (CC_LONG)mtllib_data.length, sha);
    memcpy(&want_sum, sha, sizeof want_sum);
    if (!want_sum) want_sum = 1;

    packed = write_dmromfs2_single_zstd(img_path.fileSystemRepresentation,
                                        "w38_k_b.metallib",
                                        (const uint8_t *)mtllib_data.bytes,
                                        mtllib_data.length);
    CHECK(packed, "2: packed w38_k_b.metallib (IMG_ENT_ZSTD Raw-block) into DMROMFS2 b-test.img");
    if (!packed) goto cleanup;

    // Point g_msl_dir at non-existent <tmp>/b-test so lib_map resolves through <tmp>/b-test.img
    g_msl_dir = [dir stringByAppendingPathComponent:@"b-test"];
    atomic_store_explicit(&g_msl_dir_state, 0, memory_order_release);
    atomic_store_explicit(&g_msl_dir_check_ns, 0, memory_order_relaxed);
    img_lib_path = [g_msl_dir stringByAppendingPathComponent:@"w38_k_b.metallib"];

    @autoreleasepool {
        // Direct lib_map check (verifies zero-copy file slab under MSL_IMAGE_FILE_SLAB)
        msl_map m = {0};
        err = nil;
        int mapped = lib_map(img_lib_path, &m, &err);
        CHECK(mapped == 1 && !err && m.data && m.size == mtllib_data.length,
              "2: lib_map maps w38_k_b.metallib from synthetic DMROMFS2 b-test.img");
        if (mapped) {
            CHECK(memcmp(m.data, mtllib_data.bytes, m.size) == 0,
                  "2: lib_map decoded bytes match compiled .metallib byte-for-byte");
#ifdef MSL_IMAGE_FILE_SLAB
            CHECK(!m.owned && !m.base_len,
                  "2: MSL_IMAGE_FILE_SLAB active -> lib_map returns zero-copy file slab (!m.owned && !m.base_len)");
#else
            CHECK(m.owned == 1,
                  "2: standalone build -> lib_map returns owned heap decode (m.owned == 1)");
#endif
            msl_map_free(&m);
        }

        // lib_from_file + lib_sum + live Metal 4 compute execution
        err = nil;
        id<MTLLibrary> lib = lib_from_file(img_lib_path, &err);
        CHECK(lib != nil && !err, "2: lib_from_file loaded id<MTLLibrary> from DMROMFS2 b-test.img");

        uint64_t sum1 = lib_sum(lib);
        uint64_t sum2 = lib_sum(lib);
        CHECK(sum1 == want_sum && sum2 == want_sum, "2: lib_sum matches SHA-256 prefix and caches cleanly");

        id<MTLFunction> fn = t4_fn(lib, @"w38_add");
        CHECK(fn != nil, "2: newFunctionWithName(@\"w38_add\") succeeded");

        err = nil;
        id<MTLComputePipelineState> cps = t4_cps(fn, &err);
        CHECK(cps != nil && !err, "2: MTL4Compiler built compute pipeline from DMROMFS2 library");

        if (cps) {
            enum { N = 64 };
            id<MTLBuffer> in_buf  = [g_dev newBufferWithLength:N * sizeof(uint32_t) options:MTLResourceStorageModeShared];
            id<MTLBuffer> out_buf = [g_dev newBufferWithLength:N * sizeof(uint32_t) options:MTLResourceStorageModeShared];
            uint32_t *ip = (uint32_t *)in_buf.contents;
            uint32_t *op = (uint32_t *)out_buf.contents;
            for (uint32_t i = 0; i < N; i++) {
                ip[i] = i * 7u + 13u;
                op[i] = 0xdeadbeefu;
            }
            T4 *cb = t4_begin();
            id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
            t4_keep(cb, cps);
            [ce setComputePipelineState:cps];
            t4_buf(cb, ce, T4_CS, in_buf, 0, 0);
            t4_buf(cb, ce, T4_CS, out_buf, 0, 1);
            [ce dispatchThreadgroups:MTLSizeMake(2, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
            t4_end(cb, ce);
            long st = t4_wait(cb);
            int match = (st == MTLCommandBufferStatusCompleted);
            for (uint32_t i = 0; i < N && match; i++) {
                uint32_t expect = (i * 7u + 13u) * 3u + 0x100u + i;
                if (op[i] != expect) match = 0;
            }
            CHECK(st == MTLCommandBufferStatusCompleted && match,
                  "2: live Metal 4 compute pipeline executed and produced exact GPU output");
        }

        // Drop fn from g_fn4 so lib is released before closing the temporary romfs_img
        if (fn) {
            os_unfair_lock_lock(&g_fn4_lock);
            [g_fn4 removeObjectForKey:fn];
            os_unfair_lock_unlock(&g_fn4_lock);
        }
    }

cleanup:
    if (img_lib_path) {
        os_unfair_lock_lock(&g_lib_sum_lock);
        [g_lib_sums removeObjectForKey:img_lib_path];
        os_unfair_lock_unlock(&g_lib_sum_lock);
    }
    romfs_img *test_img = atomic_exchange_explicit(&g_msl_img, saved_msl_img, memory_order_acq_rel);
    g_msl_dir = saved_msl_dir;
    atomic_store_explicit(&g_msl_dir_state, saved_dir_state, memory_order_release);
    atomic_store_explicit(&g_msl_dir_check_ns, saved_dir_check, memory_order_relaxed);
    if (test_img) romfs_image_close(test_img);
    [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
}

int main(void) { @autoreleasepool {
    unsetenv("DM_NVN_RT_DEAD");
    unsetenv("DM_MEMORY_TRIM");
    mtl_init();
    mtl_sub_begin();

    test_crit_pressure_heap_drop();
    test_mtllib_slab_wire();

    printf("t_w38_rt_pressure_slab: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
