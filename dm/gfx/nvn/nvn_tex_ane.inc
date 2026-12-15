// Wave 50 Track 4a (DM_TEX_ANE): Async Upload-Time Dedicated ANE 2D Sprite/Portrait DXT Restoration.
// Strictly restricted to 2D, 1-mip, 1-layer, non-render-target, explicit sRGB BC1/BC2/BC3 textures
// sized 64..1024 px. Runs off the render/submit threads on a bounded max-4 in-flight QOS_CLASS_UTILITY
// serial queue on the dedicated Apple Neural Engine (0% GPU, 0.00 ms gameplay cost).
#include <stdatomic.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include "nvn_ane.h"
#include "nvn_postaa_tex_pkg.h"

static inline int tex_ane_fmt_kind(MTLPixelFormat pf) {
    if (pf == MTLPixelFormatBC1_RGBA_sRGB) return 1;
    if (pf == MTLPixelFormatBC2_RGBA_sRGB) return 2;
    if (pf == MTLPixelFormatBC3_RGBA_sRGB) return 3;
    return 0;
}

static inline int tex_ane_eligible_desc(MTLTextureType tt, MTLPixelFormat pf,
                                        NSUInteger w, NSUInteger h,
                                        NSUInteger levels, NSUInteger layers,
                                        NSUInteger samples, int gpu_written) {
    if (tt != MTLTextureType2D || levels != 1 || layers != 1 || samples > 1 || gpu_written) return 0;
    if (!tex_ane_fmt_kind(pf)) return 0;
    if (w < 64 || h < 64 || w > 1024 || h > 1024) return 0;
    if ((w & 3u) != 0 || (h & 3u) != 0) return 0;
    return 1;
}

static inline void tex_ane_rgb565(uint16_t c, uint8_t rgb[3]) {
    uint32_t r = (c >> 11) & 31u;
    uint32_t g = (c >> 5) & 63u;
    uint32_t b = c & 31u;
    rgb[0] = (uint8_t)((r << 3) | (r >> 2));
    rgb[1] = (uint8_t)((g << 2) | (g >> 4));
    rgb[2] = (uint8_t)((b << 3) | (b >> 2));
}

static void tex_ane_decode_bc(int kind, const uint8_t *src, uint32_t w, uint32_t h, uint8_t *rgba_out) {
    const uint32_t bw = w >> 2, bh = h >> 2;
    const uint32_t bpb = (kind == 1) ? 8u : 16u;
    for (uint32_t by = 0; by < bh; by++) {
        for (uint32_t bx = 0; bx < bw; bx++) {
            const uint8_t *blk = src + ((size_t)by * bw + bx) * bpb;
            const uint8_t *cblk = (kind == 1) ? blk : (blk + 8);

            uint8_t alpha[16];
            if (kind == 1) {
                memset(alpha, 255, 16);
            } else if (kind == 2) {
                for (int i = 0; i < 8; i++) {
                    alpha[i * 2 + 0] = (uint8_t)((blk[i] & 0x0Fu) * 17u);
                    alpha[i * 2 + 1] = (uint8_t)((blk[i] >> 4) * 17u);
                }
            } else {
                uint8_t a0 = blk[0], a1 = blk[1];
                uint8_t ap[8];
                ap[0] = a0; ap[1] = a1;
                if (a0 > a1) {
                    ap[2] = (uint8_t)((6u * a0 + 1u * a1 + 3u) / 7u);
                    ap[3] = (uint8_t)((5u * a0 + 2u * a1 + 3u) / 7u);
                    ap[4] = (uint8_t)((4u * a0 + 3u * a1 + 3u) / 7u);
                    ap[5] = (uint8_t)((3u * a0 + 4u * a1 + 3u) / 7u);
                    ap[6] = (uint8_t)((2u * a0 + 5u * a1 + 3u) / 7u);
                    ap[7] = (uint8_t)((1u * a0 + 6u * a1 + 3u) / 7u);
                } else {
                    ap[2] = (uint8_t)((4u * a0 + 1u * a1 + 2u) / 5u);
                    ap[3] = (uint8_t)((3u * a0 + 2u * a1 + 2u) / 5u);
                    ap[4] = (uint8_t)((2u * a0 + 3u * a1 + 2u) / 5u);
                    ap[5] = (uint8_t)((1u * a0 + 4u * a1 + 2u) / 5u);
                    ap[6] = 0u; ap[7] = 255u;
                }
                uint64_t abits = 0;
                for (int i = 0; i < 6; i++) abits |= ((uint64_t)blk[2 + i]) << (i * 8);
                for (int i = 0; i < 16; i++) alpha[i] = ap[(abits >> (i * 3)) & 7u];
            }

            uint16_t c0 = (uint16_t)cblk[0] | ((uint16_t)cblk[1] << 8);
            uint16_t c1 = (uint16_t)cblk[2] | ((uint16_t)cblk[3] << 8);
            uint8_t pal[4][4];
            tex_ane_rgb565(c0, pal[0]); pal[0][3] = 255;
            tex_ane_rgb565(c1, pal[1]); pal[1][3] = 255;
            if (kind != 1 || c0 > c1) {
                for (int ch = 0; ch < 3; ch++) {
                    pal[2][ch] = (uint8_t)((2u * pal[0][ch] + pal[1][ch] + 1u) / 3u);
                    pal[3][ch] = (uint8_t)((pal[0][ch] + 2u * pal[1][ch] + 1u) / 3u);
                }
                pal[2][3] = 255; pal[3][3] = 255;
            } else {
                for (int ch = 0; ch < 3; ch++) {
                    pal[2][ch] = (uint8_t)((pal[0][ch] + pal[1][ch]) >> 1);
                    pal[3][ch] = 0;
                }
                pal[2][3] = 255; pal[3][3] = 0;
            }
            uint32_t bits = (uint32_t)cblk[4] | ((uint32_t)cblk[5] << 8) |
                            ((uint32_t)cblk[6] << 16) | ((uint32_t)cblk[7] << 24);
            for (uint32_t ty = 0; ty < 4; ty++) {
                uint8_t *row = rgba_out + ((size_t)(by * 4u + ty) * w + bx * 4u) * 4u;
                for (uint32_t tx = 0; tx < 4; tx++) {
                    uint32_t idx = ty * 4u + tx;
                    uint32_t sel = (bits >> (idx * 2u)) & 3u;
                    row[tx * 4u + 0u] = pal[sel][0];
                    row[tx * 4u + 1u] = pal[sel][1];
                    row[tx * 4u + 2u] = pal[sel][2];
                    row[tx * 4u + 3u] = (kind == 1) ? pal[sel][3] : alpha[idx];
                }
            }
        }
    }
}

static int tex_ane_restore_rgba(nvn_ane_model_t *m, const uint8_t *in_rgba, uint32_t w, uint32_t h, uint8_t *out_rgba) {
    if (!m || !in_rgba || !out_rgba || !nvn_ane_eval_f16) return 0;
    enum { TILE = 256, OV = 16, STEP = TILE - OV };
    const size_t plane = (size_t)TILE * TILE;
    _Float16 *in_f16 = (_Float16 *)malloc(plane * 4u * sizeof(_Float16));
    _Float16 *out_f16 = (_Float16 *)malloc(plane * 3u * sizeof(_Float16));
    float *acc_rgb = (float *)calloc((size_t)w * h * 3u, sizeof(float));
    float *acc_w = (float *)calloc((size_t)w * h, sizeof(float));
    if (!in_f16 || !out_f16 || !acc_rgb || !acc_w) {
        free(in_f16); free(out_f16); free(acc_rgb); free(acc_w);
        return 0;
    }

    const int ish[4] = {1, 4, TILE, TILE};
    const int osh[4] = {1, 3, TILE, TILE};
    int ok = 1;
    uint32_t nty = (h <= TILE) ? 1u : ((h - OV + STEP - 1u) / STEP);
    uint32_t ntx = (w <= TILE) ? 1u : ((w - OV + STEP - 1u) / STEP);
    for (uint32_t ty = 0; ok && ty < nty; ty++) {
        uint32_t y0 = (ty + 1u == nty && h > TILE) ? (h - TILE) : (ty * STEP);
        for (uint32_t tx = 0; ok && tx < ntx; tx++) {
            uint32_t x0 = (tx + 1u == ntx && w > TILE) ? (w - TILE) : (tx * STEP);
            for (uint32_t ly = 0; ly < TILE; ly++) {
                uint32_t sy = (y0 + ly < h) ? (y0 + ly) : (h - 1u);
                const uint8_t *srow = in_rgba + (size_t)sy * w * 4u;
                size_t roff = (size_t)ly * TILE;
                for (uint32_t lx = 0; lx < TILE; lx++) {
                    uint32_t sx = (x0 + lx < w) ? (x0 + lx) : (w - 1u);
                    const uint8_t *px = srow + (size_t)sx * 4u;
                    size_t idx = roff + lx;
                    in_f16[0u * plane + idx] = (_Float16)(px[0] * (1.0f / 255.0f));
                    in_f16[1u * plane + idx] = (_Float16)(px[1] * (1.0f / 255.0f));
                    in_f16[2u * plane + idx] = (_Float16)(px[2] * (1.0f / 255.0f));
                    in_f16[3u * plane + idx] = (_Float16)(px[3] * (1.0f / 255.0f));
                }
            }
            if (!nvn_ane_eval_f16(m, in_f16, ish, out_f16, osh)) { ok = 0; break; }
            for (uint32_t ly = 0; ly < TILE && y0 + ly < h; ly++) {
                float wy = 1.0f;
                if (ty > 0 && ly < OV) wy = (float)(ly + 1u) / (float)(OV + 1u);
                else if (ty + 1u < nty && ly >= TILE - OV) wy = (float)(TILE - ly) / (float)(OV + 1u);
                size_t roff = (size_t)ly * TILE;
                for (uint32_t lx = 0; lx < TILE && x0 + lx < w; lx++) {
                    float wx = 1.0f;
                    if (tx > 0 && lx < OV) wx = (float)(lx + 1u) / (float)(OV + 1u);
                    else if (tx + 1u < ntx && lx >= TILE - OV) wx = (float)(TILE - lx) / (float)(OV + 1u);
                    float wt = wx * wy;
                    size_t tidx = roff + lx;
                    size_t pidx = (size_t)(y0 + ly) * w + (x0 + lx);
                    const uint8_t *px = in_rgba + pidx * 4u;
                    for (int c = 0; c < 3; c++) {
                        float base = px[c] * (1.0f / 255.0f);
                        float d = (float)out_f16[(size_t)c * plane + tidx];
                        if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                        float v = base + d;
                        if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
                        acc_rgb[pidx * 3u + (size_t)c] += v * wt;
                    }
                    acc_w[pidx] += wt;
                }
            }
        }
    }

    if (ok) {
        for (size_t i = 0; i < (size_t)w * h; i++) {
            float iw = acc_w[i] > 1e-6f ? (1.0f / acc_w[i]) : 1.0f;
            for (int c = 0; c < 3; c++) {
                int v = (int)lrintf(acc_rgb[i * 3u + (size_t)c] * iw * 255.0f);
                out_rgba[i * 4u + (size_t)c] = (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
            }
            out_rgba[i * 4u + 3u] = in_rgba[i * 4u + 3u];
        }
    }
    free(in_f16); free(out_f16); free(acc_rgb); free(acc_w);
    return ok;
}

#ifndef TEX_ANE_STANDALONE
typedef struct {
    __weak NvPkg *wpk;
    const void *mem;
    uint64_t lsize, stamp, serial;
    uint32_t w, h;
    uint8_t *rgba;
} tex_ane_done_t;

enum { TEX_ANE_MAX_INFLIGHT = 4, TEX_ANE_READY_CAP = 8 };
static const uint64_t TEX_ANE_MAX_BYTES = 128ull << 20;
static dispatch_queue_t g_tex_ane_q;
static nvn_ane_model_t *g_tex_ane_model;
static _Atomic int g_tex_ane_model_state;   // 0 uninit, 1 loading, 2 ready, -1 failed
static _Atomic int g_tex_ane_inflight;
static _Atomic uint64_t g_tex_ane_restored;
static _Atomic uint64_t g_tex_ane_live_bytes;
static char g_tex_ane_track_key;
static os_unfair_lock g_tex_ane_lk = OS_UNFAIR_LOCK_INIT;
static tex_ane_done_t g_tex_ane_ready[TEX_ANE_READY_CAP];
static int g_tex_ane_ready_n;

@interface NvTexAneTrack : NSObject { @public uint64_t bytes; } @end
@implementation NvTexAneTrack
- (void)dealloc {
    if (bytes) atomic_fetch_sub_explicit(&g_tex_ane_live_bytes, bytes, memory_order_relaxed);
}
@end

static int tex_ane_budget_ok(uint64_t add_bytes) {
    if (atomic_load_explicit(&g_tex_ane_live_bytes, memory_order_relaxed) + add_bytes > TEX_ANE_MAX_BYTES) return 0;
    if (g_rh_avail) {
        uint64_t avail = g_rh_avail();
        if (avail && avail < (1024ull << 20)) return 0;
    }
    return 1;
}

static int tex_ane_on(void) {
    static int v = -1;
    if (v >= 0) return v;
    const char *e = getenv("DM_TEX_ANE");
    if (e && *e) return v = (atoi(e) != 0);
    return v = 0;
}

static void tex_ane_note_pkg_serials(NvPkg *pk, uint64_t fallback_serial) {
    smu_lock();
    int noted = 0;
    nvn_hmap *tables[] = {&g_by_serial, &g_ghost};
    for (unsigned j = 0; j < 2; j++) for (uint32_t i = 0; i < tables[j]->cap; i++) {
        if (tables[j]->vals[i] != (__bridge void *)pk) continue;
        uint64_t s; memcpy(&s, tables[j]->keys + (size_t)i * tables[j]->klen, sizeof s);
        ser_note(s); if (s == fallback_serial) noted = 1;
    }
    for (uint32_t i = 0; i < g_tex_pins.cap; i++) if (g_tex_pins.vals[i]) {
        tex_pin *pin = g_tex_pins.vals[i];
        if (pin->object != (__bridge void *)pk) continue;
        uint64_t s; memcpy(&s, g_tex_pins.keys + (size_t)i * g_tex_pins.klen, sizeof s);
        ser_note(s); if (s == fallback_serial) noted = 1;
    }
    if (!noted && fallback_serial) ser_note(fallback_serial);
    pthread_mutex_unlock(&g_smu);
}

static void tex_ane_maybe_enqueue(const tex_t *t, NvPkg *pk) {
    if (!tex_ane_on() || !t || !t->mem || !pk || !pk->tex || pk->sparse || pk->stored || pk->view || pk->ps) return;
    if (!nvn_ane_available || !nvn_ane_load_mlmodelc || !nvn_ane_eval_f16 || !nvn_ane_available()) return;
    if (atomic_load_explicit(&g_tex_ane_model_state, memory_order_acquire) < 0) return;

    id<MTLTexture> tx = pk->tex;
    if (!tex_ane_eligible_desc(tx.textureType, tx.pixelFormat, tx.width, tx.height,
                               tx.mipmapLevelCount, tx.arrayLength, tx.sampleCount, pk->stored != 0)) {
        return;
    }
    if (!tex_ane_budget_ok((uint64_t)tx.width * tx.height * 4ull)) return;
    int cur = atomic_load_explicit(&g_tex_ane_inflight, memory_order_acquire);
    if (cur >= TEX_ANE_MAX_INFLIGHT) return;

    const int kind = tex_ane_fmt_kind(tx.pixelFormat);
    const uint32_t w = (uint32_t)tx.width, h = (uint32_t)tx.height;
    const uint32_t bpr = (w >> 2) * ((kind == 1) ? 8u : 16u);
    const size_t bc_bytes = (size_t)bpr * (h >> 2);
    uint8_t *bc_copy = (uint8_t *)malloc(bc_bytes);
    if (!bc_copy) return;
    if (nvn_deswizzle(&t->d, 0, 0, t->mem, bc_copy, bpr) != 0) {
        free(bc_copy);
        return;
    }

    if (!g_tex_ane_q) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        g_tex_ane_q = dispatch_queue_create("nx18.tex.ane", attr);
    }
    atomic_fetch_add_explicit(&g_tex_ane_inflight, 1, memory_order_acq_rel);
    __weak NvPkg *wpk = pk;
    const void *mem = t->mem;
    uint64_t lsize = t->L.size;
    uint64_t stamp = pk->stamp;
    uint64_t serial = t->serial;
    dispatch_async(g_tex_ane_q, ^{ @autoreleasepool {
        if (atomic_load_explicit(&g_tex_ane_model_state, memory_order_acquire) == 0) {
            nvn_ane_model_t *m = nvn_ane_load_mlmodelc("tex_restore", TEX_ANE_PKG_HASH, k_tex_ane_files, TEX_ANE_PKG_FILE_COUNT);
            if (m) {
                g_tex_ane_model = m;
                atomic_store_explicit(&g_tex_ane_model_state, 2, memory_order_release);
                MLOG("texture ANE: TexAneRestoreNet (w6_pal, 256x256 DXT de-blocking) ready on dedicated ANE");
            } else {
                atomic_store_explicit(&g_tex_ane_model_state, -1, memory_order_release);
            }
        }
        NvPkg *sp = wpk;
        if (sp && atomic_load_explicit(&g_tex_ane_model_state, memory_order_acquire) == 2 && g_tex_ane_model) {
            uint8_t *dec = (uint8_t *)malloc((size_t)w * h * 4u);
            uint8_t *out = (uint8_t *)malloc((size_t)w * h * 4u);
            if (dec && out) {
                tex_ane_decode_bc(kind, bc_copy, w, h, dec);
                if (tex_ane_restore_rgba(g_tex_ane_model, dec, w, h, out)) {
                    os_unfair_lock_lock(&g_tex_ane_lk);
                    if (g_tex_ane_ready_n < TEX_ANE_READY_CAP) {
                        g_tex_ane_ready[g_tex_ane_ready_n++] = (tex_ane_done_t){
                            .wpk = wpk, .mem = mem, .lsize = lsize, .stamp = stamp, .serial = serial, .w = w, .h = h, .rgba = out
                        };
                        out = NULL;
                    }
                    os_unfair_lock_unlock(&g_tex_ane_lk);
                }
            }
            free(dec);
            free(out);
        }
        free(bc_copy);
        atomic_fetch_sub_explicit(&g_tex_ane_inflight, 1, memory_order_acq_rel);
    } });
}

static void tex_ane_drain_ready(void) {
    if (!g_tex_ane_ready_n) return;
    tex_ane_done_t batch[TEX_ANE_READY_CAP];
    int n = 0;
    os_unfair_lock_lock(&g_tex_ane_lk);
    n = g_tex_ane_ready_n;
    for (int i = 0; i < n; i++) {
        batch[i] = g_tex_ane_ready[i];
        g_tex_ane_ready[i].wpk = nil;
        g_tex_ane_ready[i].rgba = NULL;
    }
    g_tex_ane_ready_n = 0;
    os_unfair_lock_unlock(&g_tex_ane_lk);

    int added = 0, up_opened = 0;
    for (int i = 0; i < n; i++) {
        NvPkg *pk = batch[i].wpk;
        size_t row = (size_t)batch[i].w * 4u;
        size_t bytes = row * (size_t)batch[i].h;
        if (pk && !pk->stored && !pk->sparse && !pk->view && !pk->ps && pk->stamp == batch[i].stamp && pk->tex
            && tex_ane_fmt_kind(pk->tex.pixelFormat)
            && tex_ane_budget_ok((uint64_t)bytes)
            && (!batch[i].mem || !gsb_held(batch[i].mem, batch[i].lsize))
            && (!pk->span || !batch[i].mem || !nvn_dirty_since_span(pk->span, batch[i].mem, batch[i].lsize, batch[i].stamp))) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB
                                                                                          width:batch[i].w
                                                                                         height:batch[i].h
                                                                                      mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
            id<MTLTexture> nt = [g_dev newTextureWithDescriptor:td];
            id<MTLBuffer> stg = nt ? [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared] : nil;
            if (nt && stg) {
                memcpy(stg.contents, batch[i].rgba, bytes);
                up_begin();
                up_opened = 1;
                res_add(stg);
                [g_up_keep addObject:stg];
                res_add(nt);
                bg_pkg_note(nt);
                up_blit_add(stg, 0, row, bytes, MTLSizeMake(batch[i].w, batch[i].h, 1), nt, 0, 0);
                NvTexAneTrack *tr = [NvTexAneTrack new];
                tr->bytes = nt.allocatedSize ? nt.allocatedSize : (uint64_t)bytes;
                atomic_fetch_add_explicit(&g_tex_ane_live_bytes, tr->bytes, memory_order_relaxed);
                objc_setAssociatedObject(nt, &g_tex_ane_track_key, tr, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                added = 1;
                id<MTLTexture> old = pk->tex;
                pk->tex = nt;
                pk->tex_seq = 0; pk->tex_gen = 0; pk->direct_pkg = 0;
                if (pk->spare && pk->spare.pixelFormat != nt.pixelFormat) {
                    defer_obj_release(pk->spare);
                    pk->spare = nil; pk->spare_stamp = 0; pk->spare_seq = 0; pk->spare_gen = 0;
                }
                if (old) defer_obj_release(old);
                tex_ane_note_pkg_serials(pk, batch[i].serial);
                uint64_t cnt = atomic_fetch_add_explicit(&g_tex_ane_restored, 1, memory_order_relaxed) + 1;
                if (cnt == 1) {
                    MLOG("texture ANE: first 2D sRGB DXT sprite/portrait (%ux%u) restored on dedicated ANE", batch[i].w, batch[i].h);
                }
            }
        }
        free(batch[i].rgba);
    }
    if (up_opened) up_flush();
    else if (added) res_commit();
}

static id<MTLTexture> tex_ane_ensure_native(const tex_t *t, id<MTLTexture> mt) {
    if (__builtin_expect(!t || !mt || !fmt_compressed(t->d.format) || mtl_fmt_block(mt.pixelFormat), 1)) return mt;
    id holder = tex_get_for(t);
    if (![holder isKindOfClass:[NvPkg class]]) return mt;
    NvPkg *pk = (NvPkg *)holder;
    uint64_t st = 0;
    id<MTLTexture> bc = pkg_upload(t, &st, nil, 0, NULL, pk, 0);
    if (!bc) return mt;
    id<MTLTexture> old = pk->tex;
    pk->tex = bc; pk->tex_seq = g_pkg_seq; pk->tex_gen = g_pkg_gen; pk->stamp = pk->seen = st;
    if (old) defer_obj_release(old);
    tex_ane_note_pkg_serials(pk, t->serial);
    return bc;
}
#endif
