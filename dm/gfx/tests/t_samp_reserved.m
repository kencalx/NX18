// A sampler pool's entries 0 and 1 are registered at its initialization as the game's own NVN driver writes them (hle_nvn.c samp_pool_reserved; ported from the S2Arm project's
// 3b477729): linear filters, LOD 0..1000, wrap CLAMP_TO_EDGE, anisotropy 1 and 2. The expected values are written from S2Arm's reading of the driver, not taken from the code.
// Two pools in use at once each get them at their own base; the game's own later registration of ID 0 overrides the reserved one; a pool of one entry gets one; a pool past the
// 16 the host numbers apart, which shares the first one's numbering, does not overwrite the first one's entries; and the replay builds a Metal sampler for ID 0 (samp_by_id) and binds it where it used to read
// ID 0 as no sampler (samp_fast, pool_entry).
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#undef nvn_game_fps
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft
uint64_t g_t0_ns;
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } } while (0)
static int reserved(int sid, float aniso) {   // the driver's entry: NVN enums LINEAR 1, CLAMP_TO_EDGE 7, compare mode 0 (off) / LESS 2
    if (sid < 0 || sid >= g_nsreg || !g_sreg_ok[sid]) return 0;
    const samp_par *p = &g_sreg[sid];
    return p->minf == 1 && p->magf == 1 && p->ws == 7 && p->wt == 7 && p->wr == 7 && p->lod_min == 0.f && p->lod_max == 1000.f && p->lod_bias == 0.f
        && p->aniso == aniso && p->cmp_mode == 0 && p->cmp_func == 2 && p->reduction == 0;
}
int main(void) { @autoreleasepool {
    mtl_init();
    NVNsamplerPool sa, sb, sc; memset(&sa, 0, sizeof sa); memset(&sb, 0, sizeof sb); memset(&sc, 0, sizeof sc);
    CHECK(h_nvnSamplerPoolInitialize(&sa, NULL, 0, 272) && h_nvnSamplerPoolInitialize(&sb, NULL, 0x10000, 300), "two sampler pools initialized");
    int ba = nvn_dpool_base(&sa, 0), bb = nvn_dpool_base(&sb, 0);
    CHECK(ba != bb, "two pools in use are numbered apart");
    CHECK(reserved(ba, 1.f) && reserved(ba + 1, 2.f), "pool A: entries 0 and 1 are the driver's");
    CHECK(reserved(bb, 1.f) && reserved(bb + 1, 2.f), "pool B: entries 0 and 1 are the driver's, at its own base");
    CHECK(!g_sreg_ok[ba + 2], "entry 2 is not registered");
    rmu_lock(); id<MTLSamplerState> s0 = samp_by_id(ba); os_unfair_lock_unlock(&g_rmu);
    CHECK(s0 != nil, "the replay has a Metal sampler for ID 0");
    // ID 0 used to stand for no sampler wherever a handle was read (the dummy, nearest filtering): now the registered one, in the direct binding (samp_fast) and the pool tables
    rmu_lock(); void *f0 = samp_fast(ba); int gone = 0, left = 0, left_req = 0, trans = 0, dead = 0;
    uint64_t pe0 = pool_entry(1, 0, ba, ~0ull, &gone, &left, &left_req, &trans, &dead); uint64_t rid0 = g_srid[ba]; os_unfair_lock_unlock(&g_rmu);
    CHECK(f0 == (__bridge void *)s0 && f0 != (__bridge void *)dummy_samp(), "a binding of ID 0 takes the registered sampler, not the dummy");
    CHECK(pe0 && pe0 == rid0 && pe0 != dummy_samp_rid(), "a pool table's entry 0 is the registered sampler");
    rmu_lock(); int unreg = samp_reg(ba + 5); os_unfair_lock_unlock(&g_rmu);
    CHECK(!unreg, "an ID nothing registered is still none");
    NVNsamplerBuilder bld; memset(&bld, 0, sizeof bld); h_nvnSamplerBuilderSetDefaults(&bld);
    h_nvnSamplerBuilderSetMinMagFilter(&bld, NVN_MIN_FILTER_NEAREST, NVN_MAG_FILTER_NEAREST);
    h_nvnSamplerPoolRegisterSamplerBuilder(&sa, 0, &bld);
    CHECK(g_sreg[ba].minf == NVN_MIN_FILTER_NEAREST && g_sreg[ba].ws == NVN_WRAP_MODE_REPEAT, "the game's own registration of ID 0 overrides the reserved one");
    CHECK(reserved(ba + 1, 2.f) && reserved(bb, 1.f), "and leaves the others");
    CHECK(h_nvnSamplerPoolInitialize(&sc, NULL, 0x20000, 1), "a one-entry pool initialized");
    int bc = nvn_dpool_base(&sc, 0);
    CHECK(reserved(bc, 1.f) && (bc + 1 >= g_nsreg || !g_sreg_ok[bc + 1]), "a one-entry pool gets entry 0 only");
    // More than 16 live pools of each kind get ranges of their own, and a finalized pool's range is cleared and taken again (upstream 8f33ecac5: Wargroove passes 16 pools
    // in its first campaign scene; before, the 17th and later shared the first pool's numbering)
    {
        NVNtexturePool tp[20]; NVNsamplerPool mp[20]; memset(tp, 0, sizeof tp); memset(mp, 0, sizeof mp);
        int tb[20], mb[20], apart = 1;
        for (int i = 0; i < 20; i++) {
            CHECK(h_nvnTexturePoolInitialize(&tp[i], NULL, 0, 264) && h_nvnSamplerPoolInitialize(&mp[i], NULL, 0, 264), "twenty pools of each kind initialize");
            tb[i] = nvn_dpool_base(&tp[i], 1); mb[i] = nvn_dpool_base(&mp[i], 0);
            if (i && (tb[i] < tb[i - 1] + 264 || mb[i] < mb[i - 1] + 264)) apart = 0;
        }
        CHECK(apart && mb[0] > bc, "live ranges are disjoint, past the 16th pool too");
        CHECK(g_sreg[ba].minf == NVN_MIN_FILTER_NEAREST, "a later pool does not overwrite the first pool's ID 0");
        tex_t tx; memset(&tx, 0, sizeof tx); tx.magic = MAGIC('T', 'E', 'X', 0); tx.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 4, .height = 4, .depth = 1, .levels = 1, .samples = 1};
        h_nvnTexturePoolRegisterTexture(&tp[17], 263, (const NVNtexture *)&tx, NULL);
        h_nvnSamplerPoolRegisterSamplerBuilder(&mp[17], 263, &bld);
        CHECK(g_treg[tb[17] + 263].ok && g_sreg_ok[mb[17] + 263] && reserved(mb[17], 1.f), "each pool receives its own registrations");
        h_nvnTexturePoolFinalize(&tp[17]); h_nvnSamplerPoolFinalize(&mp[17]);
        CHECK(!g_treg[tb[17] + 263].ok && !g_sreg_ok[mb[17] + 263] && !g_sreg_ok[mb[17]], "a finalized pool's registrations are retired");
        CHECK(nvn_dpool_base(&tp[17], 1) == 0 && nvn_dpool_base(&mp[17], 0) == 0, "a finalized pool has no range");
        NVNtexturePool tn; NVNsamplerPool mn; memset(&tn, 0, sizeof tn); memset(&mn, 0, sizeof mn);
        CHECK(h_nvnTexturePoolInitialize(&tn, NULL, 0, 200) && h_nvnSamplerPoolInitialize(&mn, NULL, 0, 200), "a later pool initializes");
        CHECK(nvn_dpool_base(&tn, 1) == tb[17] && nvn_dpool_base(&mn, 0) == mb[17], "the freed ranges are taken again");
        CHECK(!g_treg[tb[17] + 263].ok && !g_sreg_ok[mb[17] + 263] && reserved(mb[17], 1.f), "a reused range starts empty, but for the driver's two samplers");
        // the same pool object initialized again with no Finalize keeps its range (NX 18 keys a range by the object's address)
        CHECK(h_nvnSamplerPoolInitialize(&mp[3], NULL, 0, 264) && nvn_dpool_base(&mp[3], 0) == mb[3], "a pool initialized again in place keeps its range");
        for (int i = 0; i < 20; i++) { h_nvnTexturePoolFinalize(&tp[i]); h_nvnSamplerPoolFinalize(&mp[i]); }
        h_nvnTexturePoolFinalize(&tn); h_nvnSamplerPoolFinalize(&mn);
    }
    // Several full-size (2^20) texture pools each get a dynamic part range, relocate on high IDs while carrying read marks and bound bases, keep 0xfffff out of non-zero ranges,
    // and recycle cleanly when finalized (upstream b4ab33eb1c, Ys X: Nordics).
    {
        NVNtexturePool fp[3]; memset(fp, 0, sizeof fp);
        int base[3];
        for (int i = 0; i < 3; i++) {
            CHECK(h_nvnTexturePoolInitialize(&fp[i], NULL, 0, 1 << 20), "full-size pool initializes");
            base[i] = nvn_dpool_base(&fp[i], 1);
            CHECK(dpool_is_part((const dpool_t *)&fp[i]), "full-size pool uses a part range");
        }
        CHECK(base[0] != base[1] && base[1] != base[2] && base[0] != base[2], "three full-size pools have distinct bases");
        tex_t tx[4]; memset(tx, 0, sizeof tx);
        for (int i = 0; i < 4; i++) {
            tx[i].magic = MAGIC('T', 'E', 'X', 0);
            tx[i].serial = 0x7000 + i;
            tx[i].d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 4, .height = 4, .depth = 1, .levels = 1, .samples = 1};
        }
        h_nvnTexturePoolRegisterTexture(&fp[0], 3, (const NVNtexture *)&tx[0], NULL);
        h_nvnTexturePoolRegisterTexture(&fp[0], 7, (const NVNtexture *)&tx[1], NULL);
        h_nvnTexturePoolRegisterTexture(&fp[1], 3, (const NVNtexture *)&tx[2], NULL);
        h_nvnTexturePoolRegisterTexture(&fp[2], 3, (const NVNtexture *)&tx[3], NULL);
        rmu_lock();
        g_treg[base[0] + 7].gone = 1;
        g_seen_done[(base[0] + 3) >> 5] |= 1u << ((base[0] + 3) & 31);
        g_seen_done[(base[0] + 11) >> 5] |= 1u << ((base[0] + 11) & 31);
        os_unfair_lock_unlock(&g_rmu);
        // Bind pool 0 on S and seed a low-20-bit host ID in S.tex/S.img and an inactive queue state.
        S.tex_base = base[0];
        S.tex[0][0] = (uint64_t)(base[0] + 3);
        S.img[0][0] = (uint64_t)(base[0] + 3);
        queue_state q2; memset(&q2, 0, sizeof q2);
        q2.next = g_queue_states; g_queue_states = &q2;
        q2.s.tex_base = base[0];
        q2.s.tex[0][0] = (uint64_t)(base[0] + 3);
        q2.s.img[0][0] = (uint64_t)(base[0] + 3);
        // Registering id = 5000 exceeds DPOOL_PART (4096) and relocates pool 0 past the other two.
        h_nvnTexturePoolRegisterTexture(&fp[0], 5000, (const NVNtexture *)&tx[3], NULL);
        int moved = nvn_dpool_base(&fp[0], 1);
        CHECK(moved != base[0] && moved < (1 << 16), "pool 0 relocates when id 5000 outgrows its part range");
        CHECK(S.tex_base == moved && (int)(S.tex[0][0] & 0xfffffu) == moved + 3 && (int)(S.img[0][0] & 0xfffffu) == moved + 3, "active queue tex_base and slots are rebased");
        CHECK(q2.s.tex_base == moved && (int)(q2.s.tex[0][0] & 0xfffffu) == moved + 3 && (int)(q2.s.img[0][0] & 0xfffffu) == moved + 3, "inactive queue tex_base and slots are rebased");
        g_queue_states = q2.next;
        rmu_lock();
        CHECK(!g_treg[base[0] + 3].ok && !g_treg[base[0] + 7].ok, "old range entries are cleared on move");
        CHECK(!(g_seen_done[(base[0] + 11) >> 5] & (1u << ((base[0] + 11) & 31))), "unregistered old-range read mark is cleared");
        CHECK(g_seen_done[(moved + 3) >> 5] & (1u << ((moved + 3) & 31)), "live read mark moves with the pool");
        CHECK(g_treg[moved + 3].ok && g_treg[moved + 3].t.serial == tx[0].serial && g_treg[moved + 5000].ok && g_treg[moved + 5000].t.serial == tx[3].serial, "moved registrations stay intact");
        CHECK(!g_treg[moved + 7].ok, "treg_gone entry is not carried over");
        os_unfair_lock_unlock(&g_rmu);
        // 0xfffff is dropped without moving or bloating a non-zero-base pool; finalize the others and confirm 0xffffe succeeds at base 0.
        int b1_before = nvn_dpool_base(&fp[1], 1);
        h_nvnTexturePoolRegisterTexture(&fp[1], 0xfffff, (const NVNtexture *)&tx[0], NULL);
        CHECK(b1_before > 0 && nvn_dpool_base(&fp[1], 1) == b1_before && g_treg[b1_before + 3].ok, "0xfffff is dropped without moving or bloating pool 1");
        h_nvnTexturePoolFinalize(&fp[0]); h_nvnTexturePoolFinalize(&fp[2]);
        h_nvnTexturePoolRegisterTexture(&fp[1], 0xffffe, (const NVNtexture *)&tx[1], NULL);
        CHECK(nvn_dpool_base(&fp[1], 1) == 0 && g_treg[0xffffe].ok, "0xffffe succeeds when part pool relocates to base 0");
        // Finalizing the last full-size pool frees the table back to base 0.
        h_nvnTexturePoolFinalize(&fp[1]);
        NVNtexturePool after; memset(&after, 0, sizeof after);
        CHECK(h_nvnTexturePoolInitialize(&after, NULL, 0, 256) && nvn_dpool_base(&after, 1) == 0, "after finalizing all full-size pools the table returns to base 0");
        h_nvnTexturePoolFinalize(&after);
        // Re-initializing a part pool in place with a small size retires its part slot cleanly.
        NVNtexturePool re; memset(&re, 0, sizeof re);
        CHECK(h_nvnTexturePoolInitialize(&re, NULL, 0, 1 << 20) && dpool_is_part((const dpool_t *)&re), "part pool initialized for in-place re-init");
        CHECK(h_nvnTexturePoolInitialize(&re, NULL, 0, 256) && !dpool_is_part((const dpool_t *)&re), "in-place re-init with small size drops part range");
        h_nvnTexturePoolFinalize(&re);
    }
    printf("t_samp_reserved: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
