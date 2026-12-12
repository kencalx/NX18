// Wave 41 Track 1: Draw-Loop Vbuf Generation Fast-Skip + Batched Texture/Sampler
// Rec Records + dm-encode Geometric Held-Commit Diet.
// Build & run (macOS 26+/27+, MTL_DEBUG_LAYER=1):
//   clang -O2 -g -Wall -Wextra -fobjc-arc -o t_w41_draw_vbuf_rec_diet t_w41_draw_vbuf_rec_diet.m -framework Metal -framework Foundation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <mach/mach_time.h>
#include <objc/runtime.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks = 0, g_fails = 0;
#define CHECK(cond, ...) do { \
    g_checks++; \
    if (!(cond)) { \
        g_fails++; \
        fprintf(stderr, "FAIL (line %d): ", __LINE__); \
        fprintf(stderr, __VA_ARGS__); \
        fputc('\n', stderr); \
    } \
} while (0)

static double mach_ns_scale(void) {
    mach_timebase_info_data_t tb = {0, 0};
    mach_timebase_info(&tb);
    return tb.denom ? (double)tb.numer / (double)tb.denom : 1.0;
}

// =============================================================================
// Part 1: Mirror of nvn_rec.h RO_T_TEX_BATCH / RO_T_SAMP_BATCH + pr_note + IMP
// =============================================================================
enum {
    RO_T_ADDR = 1,
    RO_T_ADDR_BATCH,
    RO_T_TEX,
    RO_T_TEX_BATCH,
    RO_T_SAMP,
    RO_T_SAMP_BATCH,
    RO_FLUSH,
};

typedef struct {
    uint32_t op, nobj;
    uint64_t a[15];
} rec_t;

enum { REC_ALIGN = 128, REC_BLK_CAP = 1024 };

typedef struct rec_blk {
    struct rec_blk *next;
    int n;
    _Alignas(REC_ALIGN) rec_t r[REC_BLK_CAP];
} rec_blk;

_Static_assert(sizeof(rec_t) == REC_ALIGN, "rec_t must be 128 bytes");
_Static_assert(offsetof(rec_blk, r) % REC_ALIGN == 0, "rec_blk.r must start on 128-byte line");
_Static_assert(RO_T_SAMP_BATCH < RO_FLUSH, "RO_FLUSH remains last enum entry");

static rec_blk *g_rb_cur = NULL;
static int g_pr = 0, g_pr_rp = 0;

static inline rec_t *rec_put(uint32_t op, uint32_t nobj) {
    if (!g_rb_cur || g_rb_cur->n >= REC_BLK_CAP) abort();
    rec_t *r = &g_rb_cur->r[g_rb_cur->n++];
    r->op = op;
    r->nobj = nobj;
    return r;
}

@interface MockRecTable : NSObject {
@public
    id real;
}
@end
@implementation MockRecTable
@end

static inline void rec_table_op(uint32_t op, id t, uint64_t v, NSUInteger i) {
    uint64_t tp = (uint64_t)(uintptr_t)(__bridge void *)((MockRecTable *)t)->real;
    if (op == RO_T_ADDR && i < 32 && __builtin_expect(g_pr_rp <= 0 && g_pr <= 0, 1) && g_rb_cur && g_rb_cur->n > 0) {
        rec_t *prev = &g_rb_cur->r[g_rb_cur->n - 1];
        if (prev->op == RO_T_ADDR && prev->a[0] == tp && prev->a[2] < 32) {
            uint64_t v0 = prev->a[1], i0 = prev->a[2];
            prev->op = RO_T_ADDR_BATCH;
            prev->a[1] = 2ull | (i0 << 4) | ((uint64_t)i << 9);
            prev->a[2] = v0; prev->a[3] = v;
            return;
        }
        if (prev->op == RO_T_ADDR_BATCH && prev->a[0] == tp) {
            unsigned cnt = (unsigned)(prev->a[1] & 0xf);
            if (cnt < 12) {
                prev->a[1] = (prev->a[1] & ~0xfull) | (uint64_t)(cnt + 1) | ((uint64_t)i << (4 + 5 * cnt));
                prev->a[2 + cnt] = v;
                return;
            }
        }
    } else if ((op == RO_T_TEX || op == RO_T_SAMP) && i < 128 && __builtin_expect(g_pr_rp <= 0 && g_pr <= 0, 1) && g_rb_cur && g_rb_cur->n > 0) {
        uint32_t bop = (op == RO_T_TEX) ? RO_T_TEX_BATCH : RO_T_SAMP_BATCH;
        rec_t *prev = &g_rb_cur->r[g_rb_cur->n - 1];
        if (prev->op == op && prev->a[0] == tp && prev->a[2] < 128) {
            uint64_t v0 = prev->a[1], i0 = prev->a[2];
            prev->op = bop;
            prev->a[1] = 2ull | (i0 << 4) | ((uint64_t)i << 11);
            prev->a[2] = v0; prev->a[3] = v;
            return;
        }
        if (prev->op == bop && prev->a[0] == tp) {
            unsigned cnt = (unsigned)(prev->a[1] & 0xf);
            if (cnt < 8) {
                prev->a[1] = (prev->a[1] & ~0xfull) | (uint64_t)(cnt + 1) | ((uint64_t)i << (4 + 7 * cnt));
                prev->a[2 + cnt] = v;
                return;
            }
        }
    }
    rec_t *r = rec_put(op, 0); r->a[0] = tp; r->a[1] = v; r->a[2] = i;
}

typedef struct {
    uint32_t kind;
    uint64_t val;
    NSUInteger idx;
} mock_call_t;

@interface MockArgTable : NSObject {
@public
    mock_call_t log[256];
    int nlog;
    int track_log;
    uint64_t checksum;
}
- (void)setAddress:(uint64_t)gpu atIndex:(NSUInteger)i;
- (void)setTexture:(MTLResourceID)t atIndex:(NSUInteger)i;
- (void)setSamplerState:(MTLResourceID)t atIndex:(NSUInteger)i;
@end

@implementation MockArgTable
- (void)setAddress:(uint64_t)gpu atIndex:(NSUInteger)i {
    checksum ^= (gpu + (uint64_t)i * 31ull);
    if (track_log && nlog < 256) log[nlog++] = (mock_call_t){RO_T_ADDR, gpu, i};
}
- (void)setTexture:(MTLResourceID)t atIndex:(NSUInteger)i {
    checksum ^= (t._impl + (uint64_t)i * 131ull);
    if (track_log && nlog < 256) log[nlog++] = (mock_call_t){RO_T_TEX, t._impl, i};
}
- (void)setSamplerState:(MTLResourceID)t atIndex:(NSUInteger)i {
    checksum ^= (t._impl + (uint64_t)i * 257ull);
    if (track_log && nlog < 256) log[nlog++] = (mock_call_t){RO_T_SAMP, t._impl, i};
}
@end

static struct {
    Class cls;
    int ok;
    SEL s_addr, s_tex, s_samp;
    void (*addr)(id, SEL, uint64_t, NSUInteger);
    void (*tex)(id, SEL, MTLResourceID, NSUInteger);
    void (*samp)(id, SEL, MTLResourceID, NSUInteger);
} g_rx_at_imp;

static inline void rx_at_imp_ensure(id t) {
    if (!t) return;
    Class c = object_getClass(t);
    if (__builtin_expect(c == g_rx_at_imp.cls, 1)) return;
    g_rx_at_imp.cls = c;
    g_rx_at_imp.s_addr = @selector(setAddress:atIndex:);
    g_rx_at_imp.s_tex = @selector(setTexture:atIndex:);
    g_rx_at_imp.s_samp = @selector(setSamplerState:atIndex:);
    g_rx_at_imp.addr = (__typeof__(g_rx_at_imp.addr))class_getMethodImplementation(c, g_rx_at_imp.s_addr);
    g_rx_at_imp.tex = (__typeof__(g_rx_at_imp.tex))class_getMethodImplementation(c, g_rx_at_imp.s_tex);
    g_rx_at_imp.samp = (__typeof__(g_rx_at_imp.samp))class_getMethodImplementation(c, g_rx_at_imp.s_samp);
    g_rx_at_imp.ok = g_rx_at_imp.addr && g_rx_at_imp.tex && g_rx_at_imp.samp;
}

static inline id rec_id(uint64_t p) { return (__bridge id)(void *)(uintptr_t)p; }

static void rec_exec_table(const rec_t *r) {
    const uint64_t *a = r->a;
    switch (r->op) {
    case RO_T_ADDR: {
        id t = rec_id(a[0]);
        if (__builtin_expect(t != nil, 1)) {
            rx_at_imp_ensure(t);
            if (__builtin_expect(g_rx_at_imp.ok, 1)) g_rx_at_imp.addr(t, g_rx_at_imp.s_addr, a[1], a[2]);
            else [(id<MTL4ArgumentTable>)t setAddress:a[1] atIndex:a[2]];
        }
        break;
    }
    case RO_T_ADDR_BATCH: {
        id t = rec_id(a[0]); uint64_t hdr = a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
        if (__builtin_expect(t != nil, 1)) {
            rx_at_imp_ensure(t);
            if (__builtin_expect(g_rx_at_imp.ok, 1)) {
                for (unsigned k = 0; k < cnt; k++) g_rx_at_imp.addr(t, g_rx_at_imp.s_addr, a[2 + k], (NSUInteger)((hdr >> (4 + 5 * k)) & 0x1f));
            } else {
                for (unsigned k = 0; k < cnt; k++) [(id<MTL4ArgumentTable>)t setAddress:a[2 + k] atIndex:(NSUInteger)((hdr >> (4 + 5 * k)) & 0x1f)];
            }
        }
        break;
    }
    case RO_T_TEX: {
        id t = rec_id(a[0]);
        if (__builtin_expect(t != nil, 1)) {
            rx_at_imp_ensure(t);
            if (__builtin_expect(g_rx_at_imp.ok, 1)) g_rx_at_imp.tex(t, g_rx_at_imp.s_tex, (MTLResourceID){a[1]}, a[2]);
            else [(id<MTL4ArgumentTable>)t setTexture:(MTLResourceID){a[1]} atIndex:a[2]];
        }
        break;
    }
    case RO_T_TEX_BATCH: {
        id t = rec_id(a[0]); uint64_t hdr = a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
        if (__builtin_expect(t != nil, 1)) {
            rx_at_imp_ensure(t);
            if (__builtin_expect(g_rx_at_imp.ok, 1)) {
                for (unsigned k = 0; k < cnt; k++) g_rx_at_imp.tex(t, g_rx_at_imp.s_tex, (MTLResourceID){a[2 + k]}, (NSUInteger)((hdr >> (4 + 7 * k)) & 0x7f));
            } else {
                for (unsigned k = 0; k < cnt; k++) [(id<MTL4ArgumentTable>)t setTexture:(MTLResourceID){a[2 + k]} atIndex:(NSUInteger)((hdr >> (4 + 7 * k)) & 0x7f)];
            }
        }
        break;
    }
    case RO_T_SAMP: {
        id t = rec_id(a[0]);
        if (__builtin_expect(t != nil, 1)) {
            rx_at_imp_ensure(t);
            if (__builtin_expect(g_rx_at_imp.ok, 1)) g_rx_at_imp.samp(t, g_rx_at_imp.s_samp, (MTLResourceID){a[1]}, a[2]);
            else [(id<MTL4ArgumentTable>)t setSamplerState:(MTLResourceID){a[1]} atIndex:a[2]];
        }
        break;
    }
    case RO_T_SAMP_BATCH: {
        id t = rec_id(a[0]); uint64_t hdr = a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
        if (__builtin_expect(t != nil, 1)) {
            rx_at_imp_ensure(t);
            if (__builtin_expect(g_rx_at_imp.ok, 1)) {
                for (unsigned k = 0; k < cnt; k++) g_rx_at_imp.samp(t, g_rx_at_imp.s_samp, (MTLResourceID){a[2 + k]}, (NSUInteger)((hdr >> (4 + 7 * k)) & 0x7f));
            } else {
                for (unsigned k = 0; k < cnt; k++) [(id<MTL4ArgumentTable>)t setSamplerState:(MTLResourceID){a[2 + k]} atIndex:(NSUInteger)((hdr >> (4 + 7 * k)) & 0x7f)];
            }
        }
        break;
    }
    default: abort();
    }
}

enum { PR_TSLOTS = 32 };
typedef struct {
    uint64_t t;
    uint32_t mb, mx, ms;
    uint64_t b[PR_TSLOTS], x[PR_TSLOTS], s[PR_TSLOTS];
} pr_tab;

static void pr_note_table(pr_tab *p, const rec_t *r) {
    uint32_t op = r->op;
    if (op == RO_T_ADDR_BATCH) {
        uint64_t hdr = r->a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
        for (unsigned k = 0; k < cnt; k++) {
            uint64_t idx = (hdr >> (4 + 5 * k)) & 0x1f;
            if (idx < PR_TSLOTS) { p->b[idx] = 0; p->mb |= 1u << idx; }
        }
    } else if (op == RO_T_TEX_BATCH || op == RO_T_SAMP_BATCH) {
        uint64_t hdr = r->a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
        for (unsigned k = 0; k < cnt; k++) {
            uint64_t idx = (hdr >> (4 + 7 * k)) & 0x7f;
            if (idx < PR_TSLOTS) {
                if (op == RO_T_TEX_BATCH) { p->x[idx] = r->a[2 + k]; p->mx |= 1u << idx; }
                else { p->s[idx] = r->a[2 + k]; p->ms |= 1u << idx; }
            }
        }
    } else if (op == RO_T_ADDR || op == RO_T_TEX || op == RO_T_SAMP) {
        uint64_t i = r->a[2];
        if (i < PR_TSLOTS) {
            uint32_t bit = 1u << i;
            if (op == RO_T_ADDR) { p->b[i] = r->a[3]; p->mb |= bit; }
            else if (op == RO_T_TEX) { p->x[i] = r->a[1]; p->mx |= bit; }
            else { p->s[i] = r->a[1]; p->ms |= bit; }
        }
    }
}

// =============================================================================
// Part 2: Mirror of nvn_mtl.m O(1) Generation Fast-Skips
// =============================================================================
#define VB_SLOT(st) ((st) < 14 ? 16 + (st) : (st))
enum { MAXV = 32 };

typedef struct { uint8_t fmt; uint8_t stream; uint16_t offset; } mock_va_st;
typedef struct { uint32_t stride; uint32_t divisor; } mock_vs_st;
typedef struct { uint64_t address; uint64_t size; } mock_vbuf_range;
typedef struct { int nv; struct { int nvn; } v[MAXV]; } mock_refl;

typedef struct {
    mock_va_st attr[32];
    int nattr;
    mock_vs_st stream[16];
    int nstream;
    mock_vbuf_range vbuf[16];
} mock_state_t;

static mock_state_t S;
static uint64_t g_vlayout_gen = 1;
static uint64_t g_vbuf_state_gen = 1;
static int g_vbuf_cache = 1;
static uint64_t g_vt_addr[31];
static uint32_t g_vt_valid = 0;
static struct {
    const mock_refl *rf;
    uint64_t vlayout_gen, vbuf_gen, pgen, dgen;
    uint32_t vt_slots;
    unsigned nstreams;
} g_vb_fast;

static _Atomic uint64_t g_pool_gen = 1;
static _Atomic uint64_t g_pool_drop_gen = 0;
static _Atomic uint64_t g_addr_rem_gen = 0;
static uint16_t g_vbuf_need_mask = 0;
static unsigned g_vbuf_prefix_mask = 0;
static uint64_t g_vbuf_resolve = 0, g_vbuf_reuse = 0, g_vbuf_set = 0, g_vbuf_skip = 0;
static uint64_t g_vb_fast_hits = 0, g_vs_streams_scans = 0;
static uint64_t g_vcm_fmt_scans = 0, g_vcm_fast_hits = 0, g_vc_skip = 0, g_vc_runs = 0;

static inline void pso_vert_dirty(void) { g_vlayout_gen++; }

static inline void state_op_vbuf(int first, int n, const mock_vbuf_range *r) {
    if (memcmp(&S.vbuf[first], r, sizeof *r * (size_t)n)) {
        memcpy(&S.vbuf[first], r, sizeof *r * (size_t)n);
        g_vbuf_state_gen++;
    }
}

static inline void enc_r_vbuf(NSUInteger i, uint64_t gpu) {
    uint32_t bit = 1u << i;
    if (g_vbuf_cache && (g_vt_valid & bit) && g_vt_addr[i] == gpu) { g_vbuf_skip++; return; }
    g_vt_addr[i] = gpu;
    g_vt_valid |= bit;
    if (g_vb_fast.vt_slots & bit) g_vb_fast.rf = NULL;
    g_vbuf_set++;
}

static inline uint64_t vbuf_misalign_now(void) {
    uint64_t mis = 0;
    for (int s = 0; s < 16; s++) mis |= (S.vbuf[s].address & 3) & -(uint64_t)(S.vbuf[s].size != 0);
    return mis;
}

static unsigned vs_streams(const mock_refl *rf) {
    if (!rf) return 0;
    static struct { const mock_refl *rf; uint64_t gen; unsigned mask; } vs_c[4];
    unsigned idx = ((uintptr_t)rf >> 6) & 3u;
    if (__builtin_expect(vs_c[idx].rf == rf && vs_c[idx].gen == g_vlayout_gen, 1)) return vs_c[idx].mask;
    g_vs_streams_scans++;
    unsigned m = 0;
    for (int v = 0; v < rf->nv; v++) {
        int a = rf->v[v].nvn;
        if (a < 32 && a < S.nattr && S.attr[a].fmt && S.attr[a].stream < 16) m |= 1u << S.attr[a].stream;
    }
    vs_c[idx].rf = rf; vs_c[idx].gen = g_vlayout_gen; vs_c[idx].mask = m;
    return m;
}

static unsigned vs_streams_legacy(const mock_refl *rf) {
    unsigned m = 0;
    for (int v = 0; rf && v < rf->nv; v++) {
        int a = rf->v[v].nvn;
        if (a < 32 && a < S.nattr && S.attr[a].fmt && S.attr[a].stream < 16) m |= 1u << S.attr[a].stream;
    }
    return m;
}

typedef struct {
    mock_refl rf;
    uint8_t vcm_fmt[MAXV];
    uint8_t vcm_n, vcm_tf, vcm_state;
    uint64_t vcm_gen;
    uint64_t pad[2];
} mock_shader_t;
_Static_assert(sizeof(mock_shader_t) == 192, "odd multiple of 64 so 4 consecutive elements map to all 4 vs_c slots");

static int mock_vconv_any(const mock_shader_t *vs, int tf) {
    (void)tf;
    for (int v = 0; v < vs->rf.nv; v++) {
        int a = vs->rf.v[v].nvn;
        if (a < S.nattr && a < 32 && S.attr[a].fmt == 0xFE) return 1;
    }
    return 0;
}

static void vconv_bind_memo(mock_shader_t *vs, int tf) {
    if (__builtin_expect(vs->vcm_state && vs->vcm_tf == (uint8_t)tf && vs->vcm_gen == g_vlayout_gen, 1)) {
        g_vcm_fast_hits++;
        if (vs->vcm_state == 2) { g_vc_runs++; return; }
        g_vc_skip++;
        return;
    }
    g_vcm_fmt_scans++;
    const mock_refl *rf = &vs->rf;
    int n = rf->nv;
    int same = vs->vcm_state && vs->vcm_tf == (uint8_t)tf && vs->vcm_n == n;
    #define VCM_FMT(v) (rf->v[v].nvn < S.nattr && rf->v[v].nvn < 32 ? (uint8_t)S.attr[rf->v[v].nvn].fmt : 0)
    for (int v = 0; v < n && same; v++) same = VCM_FMT(v) == vs->vcm_fmt[v];
    if (!same) {
        for (int v = 0; v < n; v++) vs->vcm_fmt[v] = VCM_FMT(v);
        vs->vcm_n = (uint8_t)n;
        vs->vcm_tf = (uint8_t)tf;
        vs->vcm_state = (uint8_t)(1 + mock_vconv_any(vs, tf));
    }
    vs->vcm_gen = g_vlayout_gen;
    #undef VCM_FMT
    if (vs->vcm_state == 2) { g_vc_runs++; return; }
    g_vc_skip++;
}

static void vconv_bind_memo_legacy(mock_shader_t *vs, int tf) {
    const mock_refl *rf = &vs->rf;
    int n = rf->nv;
    int same = vs->vcm_state && vs->vcm_tf == (uint8_t)tf && vs->vcm_n == n;
    #define VCM_FMT(v) (rf->v[v].nvn < S.nattr && rf->v[v].nvn < 32 ? (uint8_t)S.attr[rf->v[v].nvn].fmt : 0)
    for (int v = 0; v < n && same; v++) same = VCM_FMT(v) == vs->vcm_fmt[v];
    if (!same) {
        for (int v = 0; v < n; v++) vs->vcm_fmt[v] = VCM_FMT(v);
        vs->vcm_n = (uint8_t)n;
        vs->vcm_tf = (uint8_t)tf;
        vs->vcm_state = (uint8_t)(1 + mock_vconv_any(vs, tf));
    }
    #undef VCM_FMT
    if (vs->vcm_state == 2) { g_vc_runs++; return; }
    g_vc_skip++;
}

static const uint64_t MOCK_POOL_DELTA = 0x100000000ull;
static const uint64_t MOCK_ZERO_GPU = 0x900000000ull;

static int bind_vbufs_impl(const mock_refl *rf, int use_fast) {
    typedef struct { uint64_t lo, hi, end, delta, gen; } vb_c_ent;
    static vb_c_ent cache[16][4];
    uint64_t pgen = atomic_load_explicit(&g_pool_gen, memory_order_acquire);
    uint64_t dgen = (atomic_load_explicit(&g_pool_drop_gen, memory_order_acquire) + 1) ^ (atomic_load_explicit(&g_addr_rem_gen, memory_order_acquire) << 32);
    if (!dgen) dgen = 1;
    if (use_fast && __builtin_expect(rf != NULL && g_vbuf_cache && g_vb_fast.rf == rf && g_vb_fast.vlayout_gen == g_vlayout_gen && g_vb_fast.vbuf_gen == g_vbuf_state_gen && g_vb_fast.pgen == pgen && g_vb_fast.dgen == dgen && !g_vbuf_need_mask && !vbuf_misalign_now() && (g_vt_valid & g_vb_fast.vt_slots) == g_vb_fast.vt_slots, 1)) {
        g_vbuf_prefix_mask = 0;
        g_vbuf_reuse += g_vb_fast.nstreams;
        g_vbuf_skip += g_vb_fast.nstreams + 1;
        g_vb_fast_hits++;
        return -1;
    }
    unsigned used = use_fast ? vs_streams(rf) : vs_streams_legacy(rf);
    int bad = -1;
    int unaligned_used = 0; uint32_t bound_slots = 1u << 30; unsigned bound_n = 0;
    unsigned want = rf ? used : 0xffffu;
    g_vbuf_prefix_mask = 0;
    for (unsigned m = want; m; m &= m - 1) {
        int s = __builtin_ctz(m);
        uint64_t addr = S.vbuf[s].address, gpu;
        if (!addr) continue;
        if (((addr & 3) && S.vbuf[s].size) || ((g_vbuf_need_mask >> s) & 1)) {
            unaligned_used = 1;
            enc_r_vbuf(VB_SLOT(s), addr + MOCK_POOL_DELTA + 0x40);
            continue;
        }
        uint64_t size = S.vbuf[s].size ? S.vbuf[s].size : 1;
        vb_c_ent *cs = cache[s];
        int hit = -1;
        if (g_vbuf_cache) {
            for (int w = 0; w < 4; w++) {
                vb_c_ent *cw = &cs[w];
                if (cw->gen == dgen && addr >= cw->lo && addr < cw->hi && addr <= cw->end && size <= cw->end - addr) {
                    hit = w;
                    break;
                }
            }
        }
        if (hit >= 0) {
            if (hit > 0) { vb_c_ent tmp = cs[hit]; for (int w = hit; w > 0; w--) cs[w] = cs[w - 1]; cs[0] = tmp; }
            gpu = addr + cs[0].delta;
            g_vbuf_reuse++;
        } else {
            g_vbuf_resolve++;
            gpu = addr + MOCK_POOL_DELTA;
            cs[3] = cs[2]; cs[2] = cs[1]; cs[1] = cs[0];
            cs[0] = (vb_c_ent){addr & ~0xffffull, (addr & ~0xffffull) + 0x10000ull, (addr & ~0xffffull) + 0x10000ull, MOCK_POOL_DELTA, dgen};
        }
        enc_r_vbuf(VB_SLOT(s), gpu);
        bound_slots |= 1u << VB_SLOT(s);
        bound_n++;
    }
    enc_r_vbuf(30, MOCK_ZERO_GPU);
    if (use_fast) {
        if (rf != NULL && g_vbuf_cache && bad < 0 && !g_vbuf_prefix_mask && !g_vbuf_need_mask && !unaligned_used) {
            g_vb_fast.rf = rf; g_vb_fast.vlayout_gen = g_vlayout_gen; g_vb_fast.vbuf_gen = g_vbuf_state_gen;
            g_vb_fast.pgen = pgen; g_vb_fast.dgen = dgen; g_vb_fast.vt_slots = bound_slots; g_vb_fast.nstreams = bound_n;
        } else {
            g_vb_fast.rf = NULL;
        }
    }
    return bad;
}

// =============================================================================
// Test Suites
// =============================================================================
static void test_batched_tex_samp_records(void) {
    rec_blk *blk = NULL;
    CHECK(posix_memalign((void **)&blk, REC_ALIGN, sizeof *blk) == 0 && blk != NULL, "aligned rec_blk alloc");
    if (!blk) return;
    g_rb_cur = blk;
    g_pr = 0; g_pr_rp = 0;

    MockArgTable *real1 = [MockArgTable new];
    MockArgTable *real2 = [MockArgTable new];
    real1->track_log = 1;
    real2->track_log = 1;
    MockRecTable *tab1 = [MockRecTable new]; tab1->real = real1;
    MockRecTable *tab2 = [MockRecTable new]; tab2->real = real2;

    // 1. Test 1..8 consecutive texture & sampler binds pack into 1 rec_t; 9th spills, 10th promotes 2nd batch
    for (int kind = 0; kind < 2; kind++) {
        uint32_t op = kind == 0 ? RO_T_TEX : RO_T_SAMP;
        uint32_t bop = kind == 0 ? RO_T_TEX_BATCH : RO_T_SAMP_BATCH;
        const NSUInteger idxs[10] = {0, 1, 31, 32, 63, 64, 126, 127, 5, 19};
        const uint64_t vals[10] = {
            0x1111000000000001ull, 0x2222000000000002ull, 0x3333000000000003ull, 0x4444000000000004ull,
            0x5555000000000005ull, 0x6666000000000006ull, 0x7777000000000007ull, 0x8888000000000008ull,
            0x9999000000000009ull, 0xAAAA00000000000Aull
        };

        blk->n = 0;
        real1->nlog = 0;
        rec_table_op(op, tab1, vals[0], idxs[0]);
        CHECK(blk->n == 1 && blk->r[0].op == op, "1 bind stays unbatched (kind=%d)", kind);

        for (int k = 1; k < 8; k++) {
            rec_table_op(op, tab1, vals[k], idxs[k]);
            CHECK(blk->n == 1 && blk->r[0].op == bop && (blk->r[0].a[1] & 0xf) == (uint64_t)(k + 1),
                  "bind %d packs into 1 batch record (kind=%d)", k + 1, kind);
        }
        rec_table_op(op, tab1, vals[8], idxs[8]);
        CHECK(blk->n == 2 && blk->r[1].op == op, "9th bind spills to 2nd record (kind=%d)", kind);
        rec_table_op(op, tab1, vals[9], idxs[9]);
        CHECK(blk->n == 2 && blk->r[1].op == bop && (blk->r[1].a[1] & 0xf) == 2,
              "10th bind promotes 2nd record to batch cnt=2 (kind=%d)", kind);

        // Execute and verify exact round-trip for every slot and 64-bit resource ID
        for (int i = 0; i < blk->n; i++) rec_exec_table(&blk->r[i]);
        CHECK(real1->nlog == 10, "exec replayed 10 calls (got %d, kind=%d)", real1->nlog, kind);
        for (int k = 0; k < 10 && k < real1->nlog; k++) {
            CHECK(real1->log[k].kind == op && real1->log[k].val == vals[k] && real1->log[k].idx == idxs[k],
                  "call %d round-trip mismatch: got (%u,%#llx,%lu) want (%u,%#llx,%lu)",
                  k, real1->log[k].kind, (unsigned long long)real1->log[k].val, (unsigned long)real1->log[k].idx,
                  op, (unsigned long long)vals[k], (unsigned long)idxs[k]);
        }

        // Verify pr_note on both batch records (slots < 32 recorded, slots >= 32 ignored safely)
        pr_tab pt;
        memset(&pt, 0, sizeof pt);
        for (int i = 0; i < blk->n; i++) pr_note_table(&pt, &blk->r[i]);
        uint32_t expected_mask = (1u << 0) | (1u << 1) | (1u << 31) | (1u << 5) | (1u << 19);
        if (kind == 0) {
            CHECK(pt.mx == expected_mask && pt.ms == 0, "pr_note TEX batch mask %#x == %#x", pt.mx, expected_mask);
            CHECK(pt.x[0] == vals[0] && pt.x[1] == vals[1] && pt.x[31] == vals[2] && pt.x[5] == vals[8] && pt.x[19] == vals[9],
                  "pr_note TEX batch slot values exact");
        } else {
            CHECK(pt.ms == expected_mask && pt.mx == 0, "pr_note SAMP batch mask %#x == %#x", pt.ms, expected_mask);
            CHECK(pt.s[0] == vals[0] && pt.s[1] == vals[1] && pt.s[31] == vals[2] && pt.s[5] == vals[8] && pt.s[19] == vals[9],
                  "pr_note SAMP batch slot values exact");
        }
    }

    // 2. Non-merging edge cases: idx >= 128, mixed tables, mixed TEX/SAMP, g_pr > 0
    blk->n = 0;
    real1->nlog = 0; real2->nlog = 0;
    rec_table_op(RO_T_TEX, tab1, 0x101ull, 128);
    rec_table_op(RO_T_TEX, tab1, 0x102ull, 2);
    CHECK(blk->n == 2 && blk->r[0].op == RO_T_TEX && blk->r[1].op == RO_T_TEX,
          "idx >= 128 does not merge with subsequent idx < 128");
    rec_table_op(RO_T_TEX, tab1, 0x103ull, 128);
    CHECK(blk->n == 3 && blk->r[2].op == RO_T_TEX, "idx >= 128 does not promote prior idx < 128");
    rec_table_op(RO_T_TEX, tab1, 0x104ull, 3);
    rec_table_op(RO_T_TEX, tab2, 0x201ull, 4);
    CHECK(blk->n == 5 && blk->r[3].op == RO_T_TEX && blk->r[4].op == RO_T_TEX,
          "different table pointers do not merge");
    rec_table_op(RO_T_SAMP, tab2, 0x202ull, 4);
    CHECK(blk->n == 6 && blk->r[5].op == RO_T_SAMP, "mixed TEX and SAMP on same table do not merge");
    rec_table_op(RO_T_ADDR, tab2, 0x3000ull, 0);
    CHECK(blk->n == 7 && blk->r[6].op == RO_T_ADDR, "mixed SAMP and ADDR on same table do not merge");

    // g_pr > 0 disables batching
    g_pr = 1;
    rec_table_op(RO_T_TEX, tab1, 0x501ull, 0);
    rec_table_op(RO_T_TEX, tab1, 0x502ull, 1);
    CHECK(blk->n == 9 && blk->r[7].op == RO_T_TEX && blk->r[8].op == RO_T_TEX,
          "g_pr > 0 disables RO_T_TEX batching");
    g_pr = 0;

    for (int i = 0; i < blk->n; i++) rec_exec_table(&blk->r[i]);
    CHECK(real1->nlog == 6 && real2->nlog == 3, "edge-case exec counts (tab1=%d tab2=%d)", real1->nlog, real2->nlog);

    // 3. Live Metal 4 ArgumentTable IMP dispatch smoke test (if Metal 4 GPU available)
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (dev) {
        MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
        atd.maxTextureBindCount = 128;
        atd.maxSamplerStateBindCount = 16;
        atd.maxBufferBindCount = 31;
        atd.initializeBindings = YES;
        NSError *err = nil;
        id<MTL4ArgumentTable> mtlAt = [dev newArgumentTableWithDescriptor:atd error:&err];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.supportArgumentBuffers = YES;
        id<MTLSamplerState> samp = [dev newSamplerStateWithDescriptor:sd];
        CHECK(mtlAt != nil && tex != nil && samp != nil, "live MTL4ArgumentTable + texture + sampler created");
        if (mtlAt && tex && samp) {
            MockRecTable *liveWrap = [MockRecTable new];
            liveWrap->real = mtlAt;
            blk->n = 0;
            const NSUInteger liveTexIdx[8] = {0, 1, 31, 32, 63, 64, 126, 127};
            const NSUInteger liveSampIdx[8] = {0, 1, 3, 5, 7, 10, 14, 15};
            for (int k = 0; k < 8; k++) rec_table_op(RO_T_TEX, liveWrap, tex.gpuResourceID._impl, liveTexIdx[k]);
            for (int k = 0; k < 8; k++) rec_table_op(RO_T_SAMP, liveWrap, samp.gpuResourceID._impl, liveSampIdx[k]);
            CHECK(blk->n == 2 && blk->r[0].op == RO_T_TEX_BATCH && blk->r[1].op == RO_T_SAMP_BATCH,
                  "live Metal 4 table packed 8 tex + 8 samp into 2 batch records");
            g_rx_at_imp.cls = Nil;
            for (int i = 0; i < blk->n; i++) rec_exec_table(&blk->r[i]);
            CHECK(g_rx_at_imp.ok == 1, "live MTL4ArgumentTable IMP lookup succeeded");
        }
    }

    g_rb_cur = NULL;
    free(blk);
}

static void test_hold_schedule(void) {
    static const long hold_ns[4] = {25000, 75000, 150000, 250000};
    long sum = 0;
    for (int k = 0; k < 4; k++) {
        sum += hold_ns[k];
        if (k > 0) CHECK(hold_ns[k] > hold_ns[k - 1], "hold_ns[%d] strictly increasing", k);
    }
    CHECK(sum == 500000, "4-step geometric hold schedule totals 500 us (got %ld ns)", sum);
}

static void test_vbuf_and_vlayout_fast_skips(void) {
    // 1. Verify VB_SLOT(st) < 30 and injective for all 16 streams
    uint32_t seen = 0;
    for (int st = 0; st < 16; st++) {
        int slot = VB_SLOT(st);
        CHECK(slot >= 14 && slot < 30, "VB_SLOT(%d) = %d in [14, 29]", st, slot);
        CHECK((seen & (1u << slot)) == 0, "VB_SLOT(%d) unique", st);
        seen |= 1u << slot;
    }

    // Reset mock state
    memset(&S, 0, sizeof S);
    g_vlayout_gen = 1;
    g_vbuf_state_gen = 1;
    g_vbuf_cache = 1;
    g_vt_valid = 0;
    g_vb_fast.rf = NULL;
    g_vbuf_need_mask = 0;
    g_vbuf_resolve = g_vbuf_reuse = g_vbuf_set = g_vbuf_skip = 0;
    g_vb_fast_hits = g_vs_streams_scans = 0;
    g_vcm_fmt_scans = g_vcm_fast_hits = g_vc_skip = g_vc_runs = 0;

    // 4 aligned shaders in distinct direct-mapped cache slots
    _Alignas(64) mock_shader_t sh[4];
    memset(sh, 0, sizeof sh);
    for (int i = 0; i < 4; i++) {
        sh[i].rf.nv = 4;
        sh[i].rf.v[0].nvn = 0;
        sh[i].rf.v[1].nvn = 1;
        sh[i].rf.v[2].nvn = 2;
        sh[i].rf.v[3].nvn = 3;
    }
    S.nattr = 4;
    S.attr[0] = (mock_va_st){0x2E, 0, 0};
    S.attr[1] = (mock_va_st){0x2E, 1, 0};
    S.attr[2] = (mock_va_st){0x16, 2, 0};
    S.attr[3] = (mock_va_st){0x0A, 15, 0};
    pso_vert_dirty();

    // 2. Test vs_streams 4-way cache + invalidation on pso_vert_dirty()
    unsigned expected_streams = (1u << 0) | (1u << 1) | (1u << 2) | (1u << 15);
    CHECK(vs_streams(NULL) == 0, "vs_streams(NULL) == 0");
    uint64_t scans0 = g_vs_streams_scans;
    for (int i = 0; i < 4; i++) CHECK(vs_streams(&sh[i].rf) == expected_streams, "vs_streams initial[%d]", i);
    CHECK(g_vs_streams_scans == scans0 + 4, "vs_streams scanned 4 cold shaders");
    for (int rep = 0; rep < 10; rep++) {
        for (int i = 0; i < 4; i++) CHECK(vs_streams(&sh[i].rf) == expected_streams, "vs_streams cached[%d]", i);
    }
    CHECK(g_vs_streams_scans == scans0 + 4, "vs_streams 40 cached lookups did 0 scans");
    S.attr[3].stream = 14;
    pso_vert_dirty();
    CHECK(vs_streams(&sh[0].rf) == ((1u << 0) | (1u << 1) | (1u << 2) | (1u << 14)),
          "vs_streams invalidated by pso_vert_dirty()");
    CHECK(g_vs_streams_scans == scans0 + 5, "vs_streams re-scanned once after pso_vert_dirty()");
    S.attr[3].stream = 15;
    pso_vert_dirty();

    // 3. Test state_op_vbuf dedup
    mock_vbuf_range vr[16];
    memset(vr, 0, sizeof vr);
    vr[0] = (mock_vbuf_range){0x100000, 4096};
    vr[1] = (mock_vbuf_range){0x104000, 4096};
    vr[2] = (mock_vbuf_range){0x108000, 4096};
    vr[15] = (mock_vbuf_range){0x10C000, 4096};
    uint64_t vgen0 = g_vbuf_state_gen;
    state_op_vbuf(0, 16, vr);
    CHECK(g_vbuf_state_gen == vgen0 + 1, "state_op_vbuf bumps gen on change");
    state_op_vbuf(0, 16, vr);
    CHECK(g_vbuf_state_gen == vgen0 + 1, "state_op_vbuf dedup keeps gen unchanged on identical rebind");

    // 4. Test vconv_bind_memo vcm_gen O(1) skip & invalidation
    vconv_bind_memo(&sh[0], 0);
    CHECK(g_vcm_fmt_scans == 1 && g_vcm_fast_hits == 0 && g_vc_skip == 1 && g_vc_runs == 0,
          "vconv_bind_memo cold scan (no conv)");
    for (int i = 0; i < 10; i++) vconv_bind_memo(&sh[0], 0);
    CHECK(g_vcm_fmt_scans == 1 && g_vcm_fast_hits == 10 && g_vc_skip == 11,
          "vconv_bind_memo skipped format loop 10x on matching vcm_gen");
    // Changing tf forces re-scan
    vconv_bind_memo(&sh[0], 1);
    CHECK(g_vcm_fmt_scans == 2 && sh[0].vcm_tf == 1 && sh[0].vcm_gen == g_vlayout_gen,
          "vconv_bind_memo re-scanned on tf change");
    // Changing format to require conversion + pso_vert_dirty()
    S.attr[1].fmt = 0xFE;
    pso_vert_dirty();
    vconv_bind_memo(&sh[0], 1);
    CHECK(g_vcm_fmt_scans == 3 && g_vc_runs == 1 && sh[0].vcm_state == 2,
          "vconv_bind_memo detected conv needed after pso_vert_dirty()");
    vconv_bind_memo(&sh[0], 1);
    CHECK(g_vcm_fmt_scans == 3 && g_vcm_fast_hits == 11 && g_vc_runs == 2,
          "vconv_bind_memo O(1) fast-path dispatches vconv_bind when vcm_state==2");
    S.attr[1].fmt = 0x2E;
    pso_vert_dirty();
    vconv_bind_memo(&sh[0], 0);
    CHECK(sh[0].vcm_state == 1, "vconv_bind_memo returns to no-conv state");

    // 5. Test bind_vbufs g_vb_fast O(1) fast-skip + all invalidation triggers
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1, "bind_vbufs initial call ok");
    CHECK(g_vb_fast_hits == 0 && g_vb_fast.rf == &sh[0].rf && g_vb_fast.nstreams == 4,
          "bind_vbufs populated g_vb_fast (nstreams=%u)", g_vb_fast.nstreams);
    uint32_t want_slots = (1u << 30) | (1u << VB_SLOT(0)) | (1u << VB_SLOT(1)) | (1u << VB_SLOT(2)) | (1u << VB_SLOT(15));
    CHECK(g_vb_fast.vt_slots == want_slots, "g_vb_fast.vt_slots exact (%#x == %#x)", g_vb_fast.vt_slots, want_slots);

    // Identical draw hits O(1) fast-skip with exact counter parity
    uint64_t r0 = g_vbuf_reuse, s0 = g_vbuf_skip, res0 = g_vbuf_resolve, set0 = g_vbuf_set;
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1, "bind_vbufs fast-skip draw");
    CHECK(g_vb_fast_hits == 1 && g_vbuf_resolve == res0 && g_vbuf_set == set0,
          "fast-skip avoided resolves and enc_r_vbuf sets");
    CHECK(g_vbuf_reuse == r0 + 4 && g_vbuf_skip == s0 + 5,
          "fast-skip counter parity: reuse +4, skip +5");

    // Rebinding identical vertex buffers via state_op_vbuf preserves g_vb_fast
    state_op_vbuf(0, 16, vr);
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 2,
          "identical state_op_vbuf rebind preserves g_vb_fast hit");

    // Per-draw vertex argument buffer update at slot 0 does NOT invalidate g_vb_fast
    enc_r_vbuf(0, 0xCAFE0000ull);
    CHECK(g_vb_fast.rf == &sh[0].rf, "enc_r_vbuf(slot 0) keeps g_vb_fast valid");
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 3,
          "g_vb_fast survives vertex argument-buffer slot 0 update");

    // Invalidation A: S.vbuf change via state_op_vbuf
    vr[1].address = 0x104100;
    state_op_vbuf(1, 1, &vr[1]);
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 3,
          "S.vbuf change invalidates g_vb_fast");
    CHECK(g_vt_addr[VB_SLOT(1)] == 0x104100 + MOCK_POOL_DELTA, "updated vbuf bound to slot");
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 4, "re-cached after vbuf change");

    // Invalidation B: pso_vert_dirty()
    pso_vert_dirty();
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 4,
          "pso_vert_dirty() invalidates g_vb_fast");
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 5, "re-cached after pso_vert_dirty");

    // Invalidation C: enc_r_vbuf overwrites a bound stream slot (e.g., PULL_SLOT=16=VB_SLOT(0))
    enc_r_vbuf(VB_SLOT(0), 0xDEAD0000ull);
    CHECK(g_vb_fast.rf == NULL, "enc_r_vbuf on bound stream slot clears g_vb_fast.rf");
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 5, "re-binds after stream slot overwrite");
    CHECK(g_vt_addr[VB_SLOT(0)] == 0x100000 + MOCK_POOL_DELTA, "stream 0 restored after overwrite");
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 6, "re-cached after restore");

    // Invalidation D: enc_r_vbuf overwrites slot 30
    enc_r_vbuf(30, 0xBEEF0000ull);
    CHECK(g_vb_fast.rf == NULL, "enc_r_vbuf on slot 30 clears g_vb_fast.rf");
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 6 && g_vt_addr[30] == MOCK_ZERO_GPU,
          "slot 30 restored after overwrite");
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 7, "re-cached after slot 30 restore");

    // Invalidation E: g_vt_valid cleared to 0
    g_vt_valid = 0;
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 7,
          "g_vt_valid = 0 invalidates g_vb_fast");
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 8, "re-cached after g_vt_valid reset");

    // Invalidation F: g_pool_drop_gen bump
    atomic_fetch_add(&g_pool_drop_gen, 1);
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 8,
          "g_pool_drop_gen bump invalidates g_vb_fast");
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 9, "re-cached after pool_drop_gen");

    // Invalidation G: g_vbuf_need_mask nonzero or misaligned stream
    g_vbuf_need_mask = 1u << 0;
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 9 && g_vb_fast.rf == NULL,
          "g_vbuf_need_mask prevents fast-skip and clears g_vb_fast");
    g_vbuf_need_mask = 0;
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast.rf == &sh[0].rf, "restored clean state");

    vr[2].address = 0x108002;
    state_op_vbuf(2, 1, &vr[2]);
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast.rf == NULL,
          "misaligned stream prevents populating g_vb_fast");
    vr[2].address = 0x108000;
    state_op_vbuf(2, 1, &vr[2]);
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast.rf == &sh[0].rf, "aligned stream restores g_vb_fast");

    // Invalidation H: g_vbuf_cache = 0 disables fast-skip
    g_vbuf_cache = 0;
    CHECK(bind_vbufs_impl(&sh[0].rf, 1) == -1 && g_vb_fast_hits == 9 && g_vb_fast.rf == NULL,
          "g_vbuf_cache=0 disables g_vb_fast");
    g_vbuf_cache = 1;
}

static void run_microbenchmarks(void) {
    const double ns_scale = mach_ns_scale();

    // Benchmark 1: Batched vs Unbatched RO_T_TEX / RO_T_SAMP emission + replay (8 tex + 8 samp / draw)
    rec_blk *blk = NULL;
    if (posix_memalign((void **)&blk, REC_ALIGN, sizeof *blk) != 0 || !blk) return;
    g_rb_cur = blk;

    MockArgTable *real = [MockArgTable new];
    real->track_log = 0;
    MockRecTable *tab = [MockRecTable new];
    tab->real = real;
    g_rx_at_imp.cls = Nil;
    rx_at_imp_ensure(real);

    const int N_REC_ITERS = 100000;
    uint64_t recs_unbatched = 0, recs_batched = 0;

    // Unbatched (g_pr = 1 bypasses coalescing)
    g_pr = 1;
    uint64_t t0 = mach_absolute_time();
    for (int it = 0; it < N_REC_ITERS; it++) {
        blk->n = 0;
        for (NSUInteger k = 0; k < 8; k++) rec_table_op(RO_T_TEX, tab, 0x10000ull + k + (uint64_t)it, k);
        for (NSUInteger k = 0; k < 8; k++) rec_table_op(RO_T_SAMP, tab, 0x20000ull + k + (uint64_t)it, k);
        recs_unbatched += (uint64_t)blk->n;
        for (int i = 0; i < blk->n; i++) rec_exec_table(&blk->r[i]);
    }
    uint64_t t1 = mach_absolute_time();
    uint64_t cs_unbatched = real->checksum;

    // Batched (g_pr = 0)
    g_pr = 0;
    real->checksum = 0;
    uint64_t t2 = mach_absolute_time();
    for (int it = 0; it < N_REC_ITERS; it++) {
        blk->n = 0;
        for (NSUInteger k = 0; k < 8; k++) rec_table_op(RO_T_TEX, tab, 0x10000ull + k + (uint64_t)it, k);
        for (NSUInteger k = 0; k < 8; k++) rec_table_op(RO_T_SAMP, tab, 0x20000ull + k + (uint64_t)it, k);
        recs_batched += (uint64_t)blk->n;
        for (int i = 0; i < blk->n; i++) rec_exec_table(&blk->r[i]);
    }
    uint64_t t3 = mach_absolute_time();
    uint64_t cs_batched = real->checksum;

    CHECK(cs_unbatched == cs_batched, "bench 1 batched vs unbatched checksum exact match");
    CHECK(recs_unbatched == (uint64_t)N_REC_ITERS * 16 && recs_batched == (uint64_t)N_REC_ITERS * 2,
          "bench 1 record count 16 -> 2 per draw");

    double unbatched_ns = (double)(t1 - t0) * ns_scale / (double)N_REC_ITERS;
    double batched_ns = (double)(t3 - t2) * ns_scale / (double)N_REC_ITERS;
    printf("[bench] tex/samp rec (8 tex + 8 samp): unbatched %.2f ns/draw (16 recs) -> batched %.2f ns/draw (2 recs), %.2fx speedup\n",
           unbatched_ns, batched_ns, batched_ns > 0.0 ? unbatched_ns / batched_ns : 0.0);

    g_rb_cur = NULL;
    free(blk);

    // Benchmark 2: bind_vbufs + vconv_bind_memo O(1) fast-skip vs legacy full scan (4 streams, 8 attrs)
    memset(&S, 0, sizeof S);
    S.nattr = 8;
    for (int a = 0; a < 8; a++) S.attr[a] = (mock_va_st){0x2E, (uint8_t)(a & 3), (uint16_t)(a * 16)};
    for (int s = 0; s < 4; s++) S.vbuf[s] = (mock_vbuf_range){0x200000ull + (uint64_t)s * 0x4000ull, 0x4000ull};
    pso_vert_dirty();
    g_vbuf_state_gen++;
    g_vt_valid = 0;
    g_vb_fast.rf = NULL;
    g_vbuf_need_mask = 0;
    g_vbuf_cache = 1;

    mock_shader_t bsh;
    memset(&bsh, 0, sizeof bsh);
    bsh.rf.nv = 8;
    for (int a = 0; a < 8; a++) bsh.rf.v[a].nvn = a;

    // Warm caches
    bind_vbufs_impl(&bsh.rf, 1);
    vconv_bind_memo(&bsh, 0);

    const int N_DRAW_ITERS = 500000;
    uint64_t d0 = mach_absolute_time();
    for (int it = 0; it < N_DRAW_ITERS; it++) {
        bind_vbufs_impl(&bsh.rf, 0);
        vconv_bind_memo_legacy(&bsh, 0);
    }
    uint64_t d1 = mach_absolute_time();

    // Re-warm fast-skip entry
    bind_vbufs_impl(&bsh.rf, 1);
    vconv_bind_memo(&bsh, 0);

    uint64_t d2 = mach_absolute_time();
    for (int it = 0; it < N_DRAW_ITERS; it++) {
        bind_vbufs_impl(&bsh.rf, 1);
        vconv_bind_memo(&bsh, 0);
    }
    uint64_t d3 = mach_absolute_time();

    double legacy_ns = (double)(d1 - d0) * ns_scale / (double)N_DRAW_ITERS;
    double fast_ns = (double)(d3 - d2) * ns_scale / (double)N_DRAW_ITERS;
    printf("[bench] bind_vbufs + vconv_bind_memo (4 streams, 8 attrs): legacy %.2f ns/draw -> W41 fast-skip %.2f ns/draw, %.2fx speedup\n",
           legacy_ns, fast_ns, fast_ns > 0.0 ? legacy_ns / fast_ns : 0.0);
}

int main(void) {
    @autoreleasepool {
        test_batched_tex_samp_records();
        test_hold_schedule();
        test_vbuf_and_vlayout_fast_skips();
        run_microbenchmarks();
    }
    printf("t_w41_draw_vbuf_rec_diet: %d checks, %d failures\n", g_checks, g_fails);
    return g_fails ? 1 : 0;
}
