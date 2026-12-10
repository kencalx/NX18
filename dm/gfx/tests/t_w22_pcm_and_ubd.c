// Standalone cross-platform C11 verification suite for Wave 22 Tracks 1 & 2:
//   W22-1: pass-as-compute 4x pcm_maxpx writable ceiling, DM_NVN_PCM_MAXPX=0 guard,
//          g_pcm_at buffer/depth slot memoization, and dispatch_enc_nobind / g_blit_ct=2 state machine.
//   W22-2: ubd_conflict active VS stream mask, task/mesh vmask=0, vbuf_draw_bytes tail narrowing,
//          8/16/32-bit ibuf byte span, (ubd_ver, pool_gen, gmem_pgen)-memoized ubd_gmem_hits,
//          and open-pass vs between-pass lazy-land counter split.
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

// -------- W22-1 Model (mirrors nvn_mtl.m pcm_run / dispatch_enc_r_ex) --------

static uint64_t mip_extent_u64(uint64_t dim, unsigned lv) {
    uint64_t v = dim >> lv;
    return v ? v : 1ull;
}

// Mirrors nvn_mtl.m:28681 after root and t have already passed MTLTextureUsageShaderWrite checks.
static int pcm_writable_size_ok(uint64_t w, uint64_t h, unsigned alv, uint64_t max_px,
                                int has_fam, int fam_compressed) {
    uint64_t attach_px = mip_extent_u64(w, alv) * mip_extent_u64(h, alv);
    uint64_t writable_max_px = max_px * 4ull;
    if (attach_px > writable_max_px) {
        if (!has_fam || fam_compressed || !max_px) return 0; // PCM_NO(4)
    }
    return 1;
}

typedef struct {
    int vbuf_cache;
    int blit_ct; // 0 = none, 1 = g_ct, 2 = g_pcm_at
    uint64_t pcm_buf[31];
    uint32_t pcm_bvalid;
    uint64_t pcm_zrid;
    int pcm_zvalid;
    // Call counters
    uint64_t set_table_ct;
    uint64_t set_table_pcm;
    uint64_t set_buf_calls;
    uint64_t set_ztex_calls;
} pcm_enc_state;

static void pcm_enc_new_encoder(pcm_enc_state *s) {
    s->blit_ct = 0; // blit_open resets g_blit_ct = 0 on new encoder
}

static void pcm_enc_dispatch_r_ex(pcm_enc_state *s, int bind_ct) {
    if (bind_ct && s->blit_ct != 1) {
        s->set_table_ct++;
        s->blit_ct = 1;
    }
}

static void pcm_enc_set_buf(pcm_enc_state *s, unsigned idx, uint64_t addr) {
    if (!s->vbuf_cache || !((s->pcm_bvalid >> idx) & 1u) || s->pcm_buf[idx] != addr) {
        s->set_buf_calls++;
        s->pcm_buf[idx] = addr;
        s->pcm_bvalid |= 1u << idx;
    }
}

static void pcm_enc_run(pcm_enc_state *s, uint32_t vt_valid, const uint64_t vt_addr[31],
                        uint64_t ft_abi_addr, int ft28_valid, uint64_t ft28_addr,
                        uint64_t support_gpu, uint64_t rb_addr, uint64_t zrid) {
    pcm_enc_dispatch_r_ex(s, 0); // dispatch_enc_nobind()
    if (s->blit_ct != 2) {
        s->set_table_pcm++;
        s->blit_ct = 2;
    }
    for (unsigned i = 0; i < 31; i++) {
        if (i != 12 && i != 13 && i != 28 && ((vt_valid >> i) & 1u)) {
            pcm_enc_set_buf(s, i, vt_addr[i]);
        }
    }
    pcm_enc_set_buf(s, 13, ft_abi_addr);
    pcm_enc_set_buf(s, 28, ft28_valid ? ft28_addr : support_gpu);
    pcm_enc_set_buf(s, 12, rb_addr);
    if (!s->vbuf_cache || !s->pcm_zvalid || s->pcm_zrid != zrid) {
        s->set_ztex_calls++;
        s->pcm_zrid = zrid;
        s->pcm_zvalid = 1;
    }
}

static void test_w22_1_pcm(void) {
    const uint64_t def_maxpx = 1024ull * 1024ull;
    // Already-ShaderWrite multi-mip pyramids at mip 0 (1440x810..2048x2048) pass 4x ceiling
    assert(pcm_writable_size_ok(1440, 810, 0, def_maxpx, 0, 0) == 1);
    assert(pcm_writable_size_ok(1920, 1080, 0, def_maxpx, 0, 0) == 1);
    assert(pcm_writable_size_ok(2048, 1152, 0, def_maxpx, 0, 0) == 1);
    assert(pcm_writable_size_ok(2048, 2048, 0, def_maxpx, 0, 0) == 1);
    // Above 4x ceiling (2560x2560 = 6.55M > 4.19M): rejected unless uncompressed family
    assert(pcm_writable_size_ok(2560, 2560, 0, def_maxpx, 0, 0) == 0);
    assert(pcm_writable_size_ok(2560, 2560, 0, def_maxpx, 1, 1) == 0);
    assert(pcm_writable_size_ok(2560, 2560, 0, def_maxpx, 1, 0) == 1);
    // Sub-mip 1 of 4096x4096 is 2048x2048 -> passes 4x ceiling
    assert(pcm_writable_size_ok(4096, 4096, 1, def_maxpx, 0, 0) == 1);
    // DM_NVN_PCM_MAXPX=0 disables all targets, including uncompressed families
    assert(pcm_writable_size_ok(128, 128, 0, 0, 0, 0) == 0);
    assert(pcm_writable_size_ok(128, 128, 0, 0, 1, 0) == 0);

    // Argument table state machine and slot memoization
    pcm_enc_state s;
    memset(&s, 0, sizeof s);
    s.vbuf_cache = 1;
    uint64_t vt[31];
    memset(vt, 0, sizeof vt);
    vt[0] = 0x10000;
    vt[1] = 0x20000;
    vt[5] = 0x50000;
    uint32_t vt_mask = (1u << 0) | (1u << 1) | (1u << 5);

    // Pass 1 in fresh encoder: binds g_pcm_at once (no g_ct bind), writes 3 vt + 13 + 28 + 12 = 6 bufs, 1 ztex
    pcm_enc_run(&s, vt_mask, vt, 0x13000, 0, 0, 0x28000, 0x12000, 0x999);
    assert(s.set_table_ct == 0 && s.set_table_pcm == 1 && s.blit_ct == 2);
    assert(s.set_buf_calls == 6 && s.set_ztex_calls == 1);

    // Consecutive Pass 2 in same encoder with only rb_addr (slot 12) changed:
    // skips setArgumentTable, skips 5 unchanged buffers and ztex, updates only slot 12
    pcm_enc_run(&s, vt_mask, vt, 0x13000, 0, 0, 0x28000, 0x12100, 0x999);
    assert(s.set_table_ct == 0 && s.set_table_pcm == 1 && s.blit_ct == 2);
    assert(s.set_buf_calls == 7 && s.set_ztex_calls == 1);

    // Game compute dispatch switches table to g_ct (g_blit_ct: 2 -> 1)
    pcm_enc_dispatch_r_ex(&s, 1);
    assert(s.set_table_ct == 1 && s.blit_ct == 1);
    // Second consecutive game dispatch skips g_ct bind
    pcm_enc_dispatch_r_ex(&s, 1);
    assert(s.set_table_ct == 1 && s.blit_ct == 1);

    // Pass 3 re-binds g_pcm_at (g_blit_ct: 1 -> 2), changes ztex and rb_addr only
    pcm_enc_run(&s, vt_mask, vt, 0x13000, 0, 0, 0x28000, 0x12200, 0xAAA);
    assert(s.set_table_pcm == 2 && s.blit_ct == 2);
    assert(s.set_buf_calls == 8 && s.set_ztex_calls == 2);

    // New compute encoder resets blit_ct = 0 but g_pcm_at itself keeps memoized slot bindings
    pcm_enc_new_encoder(&s);
    pcm_enc_run(&s, vt_mask, vt, 0x13000, 0, 0, 0x28000, 0x12200, 0xAAA);
    assert(s.set_table_pcm == 3 && s.set_buf_calls == 8 && s.set_ztex_calls == 2);

    // DM_NVN_VBUF_CACHE=0 forces unconditional slot writes
    s.vbuf_cache = 0;
    pcm_enc_run(&s, vt_mask, vt, 0x13000, 0, 0, 0x28000, 0x12200, 0xAAA);
    assert(s.set_table_pcm == 3 && s.set_buf_calls == 14 && s.set_ztex_calls == 3);

    puts("PASS: W22-1 PCM 4x writable ceiling, DM_NVN_PCM_MAXPX=0 guard, and g_pcm_at memoization");
}

// -------- W22-2 Model (mirrors nvn_mtl.m ubd_gmem_hits / ubd_conflict / stats) --------

typedef struct { uint64_t lo, hi; } range64;

typedef struct {
    range64 ubd[16];
    int nubd;
    uint64_t ubd_ver;
    range64 addr[16];
    int naddr;
    uint64_t pool_gen;
    uint64_t gmem_pgen;
    // Memo state for ubd_gmem_hits
    uint64_t m_uver, m_pgen, m_ggen;
    int m_ans;
    uint64_t gmem_scan_calls;
    // Vertex streams
    uint64_t vbuf_addr[16];
    uint64_t vbuf_size[16];
    uint32_t stream_divisor[16];
    uint64_t draw_need[16];
    int saw_di_for_noninstanced;
    // Stats
    uint64_t ubd_conflicts;
    uint64_t ubd_lazy_lands;
} ubd_ctx;

static int ubd_hits_m(const ubd_ctx *c, uint64_t lo, uint64_t hi) {
    if (hi <= lo) return 0;
    for (int i = 0; i < c->nubd; i++) {
        if (lo < c->ubd[i].hi && c->ubd[i].lo < hi) return 1;
    }
    return 0;
}

static int addr_meets_m(const ubd_ctx *c, uint64_t lo, uint64_t hi) {
    for (int i = 0; i < c->naddr; i++) {
        if (lo < c->addr[i].hi && c->addr[i].lo < hi) return 1;
    }
    return 0;
}

static int ubd_gmem_hits_m(ubd_ctx *c) {
    if (!c->nubd) return 0;
    if (c->m_uver == c->ubd_ver && c->m_pgen == c->pool_gen && c->m_ggen == c->gmem_pgen) {
        return c->m_ans;
    }
    c->gmem_scan_calls++;
    int hit = 0;
    for (int i = 0; i < c->nubd; i++) {
        if (c->ubd[i].hi > c->ubd[i].lo && addr_meets_m(c, c->ubd[i].lo, c->ubd[i].hi)) {
            hit = 1;
            break;
        }
    }
    c->m_uver = c->ubd_ver;
    c->m_pgen = c->pool_gen;
    c->m_ggen = c->gmem_pgen;
    c->m_ans = hit;
    return hit;
}

typedef struct {
    uint64_t ibuf;
    uint32_t count;
    int itype; // 0=u8, 1=u16, 2=u32
} draw_idx_m;

static int ubd_conflict_m(ubd_ctx *c, int has_pr, int has_vs, unsigned vs_mask,
                          int has_ms, int mtk_on, const draw_idx_m *di, int has_gmem_bind) {
    unsigned vmask = (has_pr && has_vs) ? vs_mask : (mtk_on || (has_pr && has_ms)) ? 0u : 0xffffu;
    for (int s_ = 0; s_ < 16; s_++) {
        if (!((vmask >> s_) & 1u)) continue;
        uint64_t va = c->vbuf_addr[s_], vsz = c->vbuf_size[s_];
        if (!va || !vsz || !ubd_hits_m(c, va, va + vsz)) continue;
        if (has_pr && has_vs) {
            const draw_idx_m *di_arg = c->stream_divisor[s_] ? di : NULL;
            if (!c->stream_divisor[s_] && di_arg != NULL) c->saw_di_for_noninstanced = 1;
            uint64_t need = c->draw_need[s_];
            if (need && need < vsz && !ubd_hits_m(c, va, va + need)) continue;
        }
        return 1;
    }
    if (di && di->ibuf) {
        uint64_t isz = di->itype == 0 ? 1ull : di->itype == 1 ? 2ull : 4ull;
        if (ubd_hits_m(c, di->ibuf, di->ibuf + (uint64_t)di->count * isz)) return 1;
    }
    if (has_gmem_bind && ubd_gmem_hits_m(c)) return 1;
    return 0;
}

static void ubd_note_land(ubd_ctx *c, int enc_open) {
    if (enc_open) c->ubd_conflicts++;
    else c->ubd_lazy_lands++;
}

static void test_w22_2_ubd(void) {
    ubd_ctx c;
    memset(&c, 0, sizeof c);
    c.ubd_ver = 1;
    c.pool_gen = 1;
    c.gmem_pgen = 1;

    // 1. Stale unread vertex stream vs active stream
    c.ubd[0] = (range64){0x7000100000ull, 0x7000100100ull};
    c.nubd = 1;
    c.vbuf_addr[0] = 0x7000000000ull; c.vbuf_size[0] = 0x1000;
    c.vbuf_addr[3] = 0x7000100000ull; c.vbuf_size[3] = 0x4000; // stale unread slot 3 overlaps deferred uniform
    assert(ubd_conflict_m(&c, 1, 1, 1u << 0, 0, 0, NULL, 0) == 0);
    assert(ubd_conflict_m(&c, 1, 1, (1u << 0) | (1u << 3), 0, 0, NULL, 0) == 1);
    // Mesh / task lean raster (mtk_on=1, has_vs=0, has_ms=0) gets vmask=0 -> no stale vbuf hit
    assert(ubd_conflict_m(&c, 1, 0, 0, 0, 1, NULL, 0) == 0);
    // Direct mesh shader (has_vs=0, has_ms=1) gets vmask=0
    assert(ubd_conflict_m(&c, 1, 0, 0, 1, 0, NULL, 0) == 0);
    // Unit-test fallback (!has_pr) checks all 16 streams
    assert(ubd_conflict_m(&c, 0, 0, 0, 0, 0, NULL, 0) == 1);

    // 2. Oversized vbuf tail narrowed by vbuf_draw_bytes
    c.vbuf_addr[0] = 0x7000000000ull;
    c.vbuf_size[0] = 0x400000; // whole-pool 4 MB remainder covers deferred update at +1 MB
    c.draw_need[0] = 0x1000;   // draw only reads first 4 KB
    c.stream_divisor[0] = 0;
    draw_idx_m di = {0x7000500000ull, 64, 1};
    assert(ubd_conflict_m(&c, 1, 1, 1u << 0, 0, 0, &di, 0) == 0);
    assert(c.saw_di_for_noninstanced == 0);
    // True overlap inside drawn [0, 4 KB) still conflicts
    c.ubd[0] = (range64){0x7000000800ull, 0x7000000900ull};
    c.ubd_ver++;
    assert(ubd_conflict_m(&c, 1, 1, 1u << 0, 0, 0, &di, 0) == 1);

    // 3. 8-bit and 16-bit ibuf byte spans do not false-hit adjacent uniform data
    c.vbuf_addr[0] = 0; c.vbuf_size[0] = 0;
    c.ubd[0] = (range64){0x7000500080ull, 0x70005000C0ull}; // +128 B past ibuf start
    c.ubd_ver++;
    draw_idx_m di8  = {0x7000500000ull, 64, 0}; // 64 B -> [0, 64): no hit
    draw_idx_m di16 = {0x7000500000ull, 64, 1}; // 128 B -> [0, 128): no hit
    draw_idx_m di32 = {0x7000500000ull, 64, 2}; // 256 B -> [0, 256): hit!
    assert(ubd_conflict_m(&c, 1, 1, 0u, 0, 0, &di8, 0) == 0);
    assert(ubd_conflict_m(&c, 1, 1, 0u, 0, 0, &di16, 0) == 0);
    assert(ubd_conflict_m(&c, 1, 1, 0u, 0, 0, &di32, 0) == 1);

    // 4. ubd_gmem_hits memoization keyed by (ubd_ver, pool_gen, gmem_pgen)
    c.addr[0] = (range64){0x7001000000ull, 0x7001100000ull}; // raw-addressed pool elsewhere
    c.naddr = 1;
    assert(ubd_conflict_m(&c, 1, 1, 0u, 0, 0, NULL, 1) == 0);
    assert(c.gmem_scan_calls == 1);
    assert(ubd_conflict_m(&c, 1, 1, 0u, 0, 0, NULL, 1) == 0);
    assert(c.gmem_scan_calls == 1); // memo hit!
    // Add raw-addressed range overlapping deferred update -> bump gmem_pgen
    c.addr[1] = (range64){0x7000500000ull, 0x7000501000ull};
    c.naddr = 2;
    c.gmem_pgen++;
    assert(ubd_conflict_m(&c, 1, 1, 0u, 0, 0, NULL, 1) == 1);
    assert(c.gmem_scan_calls == 2);
    assert(ubd_conflict_m(&c, 1, 1, 0u, 0, 0, NULL, 1) == 1);
    assert(c.gmem_scan_calls == 2); // memo hit!
    // Flush deferred updates -> returns 0 immediately without scanning
    c.nubd = 0;
    c.ubd_ver++;
    assert(ubd_gmem_hits_m(&c) == 0 && c.gmem_scan_calls == 2);

    // 5. Open-pass vs between-pass lazy-land counter separation
    ubd_note_land(&c, 0);
    ubd_note_land(&c, 0);
    ubd_note_land(&c, 1);
    assert(c.ubd_conflicts == 1 && c.ubd_lazy_lands == 2);

    puts("PASS: W22-2 ubd_conflict stream/range/ibuf filtering, ubd_gmem_hits memo, and lazy-land split");
}

int main(void) {
    test_w22_1_pcm();
    test_w22_2_ubd();
    puts("ALL PASS: t_w22_pcm_and_ubd");
    return 0;
}
