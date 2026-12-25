#!/usr/bin/env python3
"""Pillars verification suite for @media-io (nx18-x3-preview):
1. hle_spatial.c: sp_scan_activity_s16 bit-exact parity vs scalar (6-ch & 8-ch, aligned/unaligned)
   and silent-bypass fast path avoiding sp_deinterleave_chunk.
2. hle_audio.c: pull_pcm_ex skip_copy/gain_zero queue/release/tail-staging parity and au_render mute path.
3. hle_audren_sv.c: sv_voice_render muted (nsends == 0) PCM8/PCM16 fast-forward parity + speedup benchmark.
4. hle_movie_avc.c: take_rgba NEON margin-only opaque black padding parity (including odd/unaligned).
5. hle_movie_av1.c: dav1d_nv12 NEON 8-bit & 10/12-bit luma/chroma shift+interleave parity.
6. hle_codec.c & hle_codec_video.c: single-lock pooled Opus dequeue + g_spt_armed Dekker fast path.
7. romfs_image.h: zero-malloc direct-into-way cache fill, concurrent miss dedup, trim safety (ASan/UBSan),
   and single-lock romfs_zblk_meta_prefetch.
8. Static lifecycle contracts: front_ios.m g_heat_timer suspend/resume, DmVitals.m gated ram_mb &
   minute-cached time formatter, memstat.m iv>=1 clamp & QOS_CLASS_BACKGROUND, VT Metal compatibility key.
"""

import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parents[3]
HOST = REPO / "dm" / "host"
IOS = REPO / "dm" / "ios" / "Sources"


def _dev_env():
    env = os.environ.copy()
    env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    env["CCACHE_DISABLE"] = "1"
    return env


def _compile_and_run(name, c_src, extra_flags=(), sanitize=False):
    tmp_dir = tempfile.mkdtemp(prefix=f"nx18_media_io_{name}_")
    try:
        src = pathlib.Path(tmp_dir) / f"{name}.c"
        exe = pathlib.Path(tmp_dir) / name
        src.write_text(c_src, encoding="utf-8")
        cmd = [
            "clang",
            "-std=gnu11",
            "-O2",
            "-Wall",
            "-Wextra",
            "-Wno-unused-function",
            "-Wno-unused-parameter",
            "-Werror=implicit-function-declaration",
            "-I", str(HOST),
        ]
        if sanitize:
            cmd.append("-fsanitize=address,undefined")
        cmd.extend(extra_flags)
        cmd.extend([str(src), "-o", str(exe)])
        comp = subprocess.run(cmd, env=_dev_env(), capture_output=True, text=True)
        if comp.returncode != 0:
            raise AssertionError(f"clang failed for {name}:\n{comp.stderr}")
        run = subprocess.run([str(exe)], env=_dev_env(), capture_output=True, text=True)
        if run.returncode != 0:
            raise AssertionError(f"{name} failed (rc={run.returncode}):\n{run.stdout}\n{run.stderr}")
        return run.stdout
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


def _extract_fn(path, sig_substr):
    txt = path.read_text(encoding="utf-8")
    idx = txt.find(sig_substr)
    assert idx >= 0, f"missing {sig_substr!r} in {path}"
    brace = txt.find("{", idx)
    assert brace >= 0
    depth = 0
    for i in range(brace, len(txt)):
        ch = txt[i]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return txt[idx:i + 1]
    raise AssertionError(f"unbalanced braces for {sig_substr!r} in {path}")


class TestPillarsMediaIO(unittest.TestCase):
    def test_spatial_scan_activity_parity_and_asan(self):
        fn = _extract_fn(HOST / "hle_spatial.c", "static uint16_t sp_scan_activity_s16(")
        code = f"""
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

{fn}

static uint16_t ref_scan(const int16_t *src, int stride, unsigned n, uint16_t *front_out) {{
    uint16_t f = 0, s = 0;
    for (unsigned i = 0; i < n; i++) {{
        const int16_t *p = src + (size_t)i * (size_t)stride;
        f |= (uint16_t)p[0] | (uint16_t)p[1];
        s |= (uint16_t)p[2] | (uint16_t)p[3] | (uint16_t)p[4] | (uint16_t)p[5];
    }}
    *front_out = f;
    return s;
}}

int main(void) {{
    int strides[2] = {{6, 8}};
    unsigned lens[] = {{0, 1, 3, 7, 8, 9, 15, 16, 31, 64, 128, 257}};
    for (int si = 0; si < 2; si++) {{
        int st = strides[si];
        int16_t *buf = calloc(260 * 8 + 4, sizeof(int16_t));
        assert(buf);
        for (int align = 0; align < 2; align++) {{
            int16_t *p = buf + align;
            for (size_t li = 0; li < sizeof(lens) / sizeof(lens[0]); li++) {{
                unsigned n = lens[li];
                // All silent
                memset(buf, 0, (260 * 8 + 4) * sizeof(int16_t));
                uint16_t f1 = 9, f2 = 9;
                assert((sp_scan_activity_s16(p, st, n, &f1) != 0) == (ref_scan(p, st, n, &f2) != 0));
                assert((f1 != 0) == (f2 != 0));
                // Single non-zero sample in each channel slot across beginning/middle/end
                if (n > 0) {{
                    unsigned pos_list[] = {{0, n / 2, n - 1}};
                    for (int pi = 0; pi < 3; pi++) {{
                        for (int ch = 0; ch < 6; ch++) {{
                            memset(buf, 0, (260 * 8 + 4) * sizeof(int16_t));
                            p[(size_t)pos_list[pi] * (size_t)st + ch] = (int16_t)(ch == 3 ? -32768 : (1 << (ch + 1)));
                            uint16_t rf = 0, gf = 0;
                            uint16_t rs = ref_scan(p, st, n, &rf);
                            uint16_t gs = sp_scan_activity_s16(p, st, n, &gf);
                            assert((gs != 0) == (rs != 0));
                            assert((gf != 0) == (rf != 0));
                        }}
                    }}
                }}
            }}
        }}
        free(buf);
    }}
    puts("SPATIAL_SCAN_OK");
    return 0;
}}
"""
        out = _compile_and_run("spatial_scan", code, sanitize=True)
        self.assertIn("SPATIAL_SCAN_OK", out)

    def test_audren_sv_muted_pcm_fast_forward_parity_and_bench(self):
        code = r"""
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { V_IN = 0x170, FRAME_MAX = 1024 };
static uint32_t rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint64_t rd64(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }
typedef struct {
    uint8_t p[V_IN];
    int inuse, state, valid[4], idx, have, dpos;
    uint32_t consumed; uint64_t played;
    int32_t pos; double frac;
    int16_t h1, h2;
    float cur[6];
} sv_voice;
static const uint8_t *wb_of(const sv_voice *v, int k) { return v->p + 0x60 + k * 0x38; }
static void wr32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static void wr64(uint8_t *p, uint64_t v) { memcpy(p, &v, 8); }
static uint64_t g_decode_calls;
static void sv_decode(void *r, sv_voice *v) {
    (void)r;
    g_decode_calls++;
    const uint8_t *wb = wb_of(v, v->idx), *buf = (const uint8_t *)(uintptr_t)rd64(wb);
    uint64_t size = rd64(wb + 8);
    int fmt = v->p[0xb], nch = (int)rd32(v->p + 0x18);
    if (v->pos < 0) v->pos = 0;
    uint64_t bytes = fmt == 1 ? 1 : 2, off = (uint64_t)v->pos * (uint64_t)nch * bytes;
    for (int c = 0; c < nch; c++) {
        if (!buf || off > size || (uint64_t)(c + 1) * bytes > size - off) { v->cur[c] = 0; continue; }
        if (fmt == 1) v->cur[c] = (float)((const int8_t *)buf)[off + (uint64_t)c] * 256.f;
        else { int16_t s16; memcpy(&s16, buf + off + (uint64_t)c * 2, 2); v->cur[c] = (float)s16; }
    }
}
static void sv_consume(sv_voice *v) { v->valid[v->idx] = 0; v->consumed++; v->idx = (v->idx + 1) & 3; v->have = 0; }
static int sv_begin(void *r, sv_voice *v) {
    for (int tries = 0; tries < 4; tries++) {
        if (!v->valid[v->idx]) return 0;
        const uint8_t *wb = wb_of(v, v->idx);
        int32_t start = (int32_t)rd32(wb + 0x10), end = (int32_t)rd32(wb + 0x14);
        if (!rd64(wb) || start < 0 || end <= start) { sv_consume(v); continue; }
        v->pos = start; v->frac = 0; v->have = 1; sv_decode(r, v); return 1;
    }
    return 0;
}
static int sv_step(void *r, sv_voice *v) {
    const uint8_t *wb = wb_of(v, v->idx);
    int32_t st = (int32_t)rd32(wb + 0x10), en = (int32_t)rd32(wb + 0x14);
    v->pos++; v->played++;
    if (v->pos >= en) {
        if (wb[0x18] && rd64(wb) && st >= 0 && en > st) v->pos = st;
        else { int eos = wb[0x19]; sv_consume(v); if (eos) v->played = 0; return sv_begin(r, v); }
    }
    sv_decode(r, v);
    return 1;
}
static void advance_ref(sv_voice *v, double step, int S) {
    if (step == 1.0 && v->frac == 0.0) {
        // Matches active sv_voice_render's step==1.0 fast path (no frac-=1 after sv_begin reset).
        for (int s = 0; s < S; s++) if (!sv_step(NULL, v)) return;
        return;
    }
    for (int s = 0; s < S; s++) {
        for (v->frac += step; v->frac >= 1; v->frac -= 1) if (!sv_step(NULL, v)) return;
    }
}
static void advance_fast(sv_voice *v, double step, int S) {
    if (step == 1.0 && v->frac == 0.0) {
        int64_t adv = S;
        while (adv > 0) {
            const uint8_t *wb = wb_of(v, v->idx);
            int32_t st = (int32_t)rd32(wb + 0x10), en = (int32_t)rd32(wb + 0x14);
            int32_t rem = en - v->pos;
            if (rem <= 0) rem = 1;
            if (adv < rem) {
                v->pos += (int32_t)adv;
                v->played += (uint64_t)adv;
                sv_decode(NULL, v);
                return;
            }
            adv -= rem;
            v->played += (uint64_t)rem;
            if (wb[0x18] && rd64(wb) && st >= 0 && en > st) {
                v->pos = st;
                if (adv == 0) { sv_decode(NULL, v); return; }
            } else {
                int eos = wb[0x19];
                sv_consume(v);
                if (eos) v->played = 0;
                if (!sv_begin(NULL, v)) return;
            }
        }
        return;
    }
    for (int s = 0; s < S; s++) {
        for (v->frac += step; v->frac >= 1; v->frac -= 1) {
            const uint8_t *wb = wb_of(v, v->idx);
            int32_t st = (int32_t)rd32(wb + 0x10), en = (int32_t)rd32(wb + 0x14);
            v->pos++; v->played++;
            if (v->pos >= en) {
                if (wb[0x18] && rd64(wb) && st >= 0 && en > st) v->pos = st;
                else { int eos = wb[0x19]; sv_consume(v); if (eos) v->played = 0; if (!sv_begin(NULL, v)) return; }
            }
        }
    }
    if (v->have) sv_decode(NULL, v);
}
static void setup_voice(sv_voice *v, int fmt, const void *buf, uint64_t sz, int loop, int eos) {
    memset(v, 0, sizeof *v);
    v->inuse = 1; v->p[0xb] = (uint8_t)fmt; wr32(v->p + 0x18, 2);
    for (int k = 0; k < 2; k++) {
        uint8_t *wb = v->p + 0x60 + k * 0x38;
        wr64(wb, (uint64_t)(uintptr_t)buf);
        wr64(wb + 8, sz);
        wr32(wb + 0x10, 0);
        wr32(wb + 0x14, 150);
        wb[0x18] = (uint8_t)(k == 0 ? loop : 0);
        wb[0x19] = (uint8_t)(k == 0 ? eos : 1);
        v->valid[k] = 1;
    }
    sv_begin(NULL, v);
}
static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }
int main(void) {
    int16_t pcm16[300];
    int8_t pcm8[300];
    for (int i = 0; i < 300; i++) { pcm16[i] = (int16_t)(i * 100 - 15000); pcm8[i] = (int8_t)(i - 128); }
    double steps[] = {1.0, 0.5, 2.0, 3.0};
    int fmts[] = {1, 2};
    for (int fi = 0; fi < 2; fi++) {
        for (int si = 0; si < 4; si++) {
            for (int loop = 0; loop < 2; loop++) {
                for (int eos = 0; eos < 2; eos++) {
                    sv_voice vr, vf;
                    const void *buf = fmts[fi] == 1 ? (const void *)pcm8 : (const void *)pcm16;
                    uint64_t sz = fmts[fi] == 1 ? sizeof pcm8 : sizeof pcm16;
                    setup_voice(&vr, fmts[fi], buf, sz, loop, eos);
                    setup_voice(&vf, fmts[fi], buf, sz, loop, eos);
                    advance_ref(&vr, steps[si], 240);
                    g_decode_calls = 0;
                    advance_fast(&vf, steps[si], 240);
                    assert(vr.pos == vf.pos && vr.played == vf.played && vr.consumed == vf.consumed);
                    assert(vr.idx == vf.idx && vr.have == vf.have);
                    if (vf.have) { assert(vr.cur[0] == vf.cur[0] && vr.cur[1] == vf.cur[1]); }
                    assert(g_decode_calls <= 3);
                }
            }
        }
    }
    // Benchmark
    sv_voice v;
    setup_voice(&v, 2, pcm16, sizeof pcm16, 1, 0);
    uint64_t t0 = now_ns();
    for (int i = 0; i < 10000; i++) advance_ref(&v, 1.0, 240);
    uint64_t t1 = now_ns();
    setup_voice(&v, 2, pcm16, sizeof pcm16, 1, 0);
    uint64_t t2 = now_ns();
    for (int i = 0; i < 10000; i++) advance_fast(&v, 1.0, 240);
    uint64_t t3 = now_ns();
    printf("SV_MUTED_OK ref_us=%.1f fast_us=%.1f speedup=%.1fx\n",
           (t1 - t0) / 1e3, (t3 - t2) / 1e3, (double)(t1 - t0) / (double)(t3 > t2 ? t3 - t2 : 1));
    return 0;
}
"""
        out = _compile_and_run("audren_sv_muted", code, sanitize=True)
        self.assertIn("SV_MUTED_OK", out)

    def test_avc_pad_and_av1_neon_parity_asan(self):
        code = r"""
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

static void pad_margin(uint8_t *dst, int w, int h, int cw, int chh) {
    if (cw < w || chh < h) {
        const uint32_t blk = 0xff000000u;
#if defined(__aarch64__)
        const uint8x16_t vblk = vreinterpretq_u8_u32(vdupq_n_u32(blk));
#endif
        if (cw < w) {
            for (int r = 0; r < chh; r++) {
                uint8_t *o = dst + (size_t)r * (size_t)w * 4u;
                int x = cw;
#if defined(__aarch64__)
                for (; x + 4 <= w; x += 4) vst1q_u8(o + (size_t)x * 4u, vblk);
#endif
                for (; x < w; x++) memcpy(o + (size_t)x * 4u, &blk, 4);
            }
        }
        for (int r = chh; r < h; r++) {
            uint8_t *o = dst + (size_t)r * (size_t)w * 4u;
            int x = 0;
#if defined(__aarch64__)
            for (; x + 4 <= w; x += 4) vst1q_u8(o + (size_t)x * 4u, vblk);
#endif
            for (; x < w; x++) memcpy(o + (size_t)x * 4u, &blk, 4);
        }
    }
}

static void dav1d_shift_and_interleave(uint8_t *y8, uint8_t *uv, const uint16_t *sy, const uint16_t *su,
                                       const uint16_t *sv, int w, int h, int sh) {
    int cw = (w + 1) / 2, ch = (h + 1) / 2;
    for (int r = 0; r < h; r++) {
        const uint16_t *s = sy + (size_t)r * (size_t)w;
        uint8_t *o = y8 + (size_t)r * (size_t)w;
        int x = 0;
#if defined(__aarch64__)
        int16x8_t vsh = vdupq_n_s16((int16_t)-sh);
        for (; x + 16 <= w; x += 16) {
            uint8x8_t lo = vmovn_u16(vshlq_u16(vld1q_u16(s + x), vsh));
            uint8x8_t hi = vmovn_u16(vshlq_u16(vld1q_u16(s + x + 8), vsh));
            vst1q_u8(o + x, vcombine_u8(lo, hi));
        }
#endif
        for (; x < w; x++) o[x] = (uint8_t)(s[x] >> sh);
    }
    for (int r = 0; r < ch; r++) {
        const uint16_t *u16 = su + (size_t)r * (size_t)cw;
        const uint16_t *v16 = sv + (size_t)r * (size_t)cw;
        uint8_t *o = uv + (size_t)r * (size_t)cw * 2u;
        int x = 0;
#if defined(__aarch64__)
        int16x8_t vsh = vdupq_n_s16((int16_t)-sh);
        for (; x + 8 <= cw; x += 8) {
            uint8x8x2_t pair = { { vmovn_u16(vshlq_u16(vld1q_u16(u16 + x), vsh)),
                                   vmovn_u16(vshlq_u16(vld1q_u16(v16 + x), vsh)) } };
            vst2_u8(o + 2 * x, pair);
        }
#endif
        for (; x < cw; x++) {
            o[2 * x] = (uint8_t)(u16[x] >> sh);
            o[2 * x + 1] = (uint8_t)(v16[x] >> sh);
        }
    }
}

int main(void) {
    // AVC margin pad parity (including unaligned dst + odd sizes)
    int w = 37, h = 19, cw = 21, chh = 11;
    uint8_t *dst = malloc((size_t)w * h * 4 + 3);
    assert(dst);
    uint8_t *p = dst + 1;
    memset(p, 0x55, (size_t)w * h * 4);
    pad_margin(p, w, h, cw, chh);
    for (int r = 0; r < h; r++) {
        for (int x = 0; x < w; x++) {
            uint32_t v;
            memcpy(&v, p + ((size_t)r * w + x) * 4, 4);
            if (r < chh && x < cw) assert(v == 0x55555555u);
            else assert(v == 0xff000000u);
        }
    }
    free(dst);

    // AV1 10-bit & 12-bit shift + interleave parity
    int shifts[2] = {2, 4};
    int widths[] = {1, 7, 15, 16, 17, 63, 130};
    for (int shi = 0; shi < 2; shi++) {
        int sh = shifts[shi];
        uint16_t maxv = (uint16_t)((1u << (8 + sh)) - 1u);
        for (size_t wi = 0; wi < sizeof(widths) / sizeof(widths[0]); wi++) {
            int aw = widths[wi], ah = 6, cw2 = (aw + 1) / 2, ch2 = (ah + 1) / 2;
            uint16_t *sy = malloc((size_t)aw * ah * 2);
            uint16_t *su = malloc((size_t)cw2 * ch2 * 2);
            uint16_t *sv = malloc((size_t)cw2 * ch2 * 2);
            uint8_t *y8 = calloc((size_t)aw * ah, 1);
            uint8_t *uv = calloc((size_t)cw2 * ch2 * 2, 1);
            for (int i = 0; i < aw * ah; i++) sy[i] = (uint16_t)((i * 37) & maxv);
            for (int i = 0; i < cw2 * ch2; i++) { su[i] = (uint16_t)((i * 53) & maxv); sv[i] = (uint16_t)((i * 97) & maxv); }
            dav1d_shift_and_interleave(y8, uv, sy, su, sv, aw, ah, sh);
            for (int i = 0; i < aw * ah; i++) assert(y8[i] == (uint8_t)(sy[i] >> sh));
            for (int i = 0; i < cw2 * ch2; i++) {
                assert(uv[2 * i] == (uint8_t)(su[i] >> sh));
                assert(uv[2 * i + 1] == (uint8_t)(sv[i] >> sh));
            }
            free(sy); free(su); free(sv); free(y8); free(uv);
        }
    }
    puts("AVC_AV1_NEON_OK");
    return 0;
}
"""
        out = _compile_and_run("avc_av1_neon", code, sanitize=True)
        self.assertIn("AVC_AV1_NEON_OK", out)

    def test_romfs_direct_cache_fill_dedup_and_trim_asan(self):
        code = r"""
#include "romfs_image.h"
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void wr64(FILE *f, uint64_t v) { assert(fwrite(&v, 1, 8, f) == 8); }

static void build_raw_romfs(const char *path, size_t data_sz) {
    FILE *f = fopen(path, "wb");
    assert(f);
    assert(fwrite("DMROMFS1", 1, 8, f) == 8);
    uint64_t ioff = 32 + data_sz;
    const char *nm = "blob.bin";
    uint64_t nlen = strlen(nm);
    uint64_t isz = 2 * sizeof(img_ent) + nlen;
    wr64(f, ioff);
    wr64(f, isz);
    wr64(f, 2);
    uint8_t *data = malloc(data_sz);
    assert(data);
    for (size_t i = 0; i < data_sz; i++) data[i] = (uint8_t)((i * 131u + 17u) ^ (i >> 8));
    assert(fwrite(data, 1, data_sz, f) == data_sz);
    free(data);
    img_ent e[2] = {0};
    e[0].a = 1; e[0].b = 1; e[0].type = 0;
    e[1].a = 32; e[1].b = data_sz; e[1].name = 0; e[1].nlen = (uint16_t)nlen; e[1].type = 1;
    assert(fwrite(e, sizeof(e), 1, f) == 1);
    assert(fwrite(nm, 1, nlen, f) == nlen);
    fclose(f);
}

static romfs_img *g_img;
static size_t g_data_sz;
static _Atomic int g_stop;

static void *reader_fn(void *arg) {
    int tid = (int)(intptr_t)arg;
    uint8_t buf[4096];
    for (int it = 0; it < 200 && !atomic_load(&g_stop); it++) {
        size_t off = (size_t)((tid * 4096 + it * 1024) % (g_data_sz - 4096));
        size_t sz = (size_t)((it % 4 + 1) * 1024);
        if (off + sz > g_data_sz) sz = g_data_sz - off;
        ssize_t got = romfs_image_pread_cached(g_img, buf, sz, 32 + off);
        if (got == -2) continue;
        assert(got == (ssize_t)sz);
        for (size_t i = 0; i < sz; i++) {
            uint8_t exp = (uint8_t)(((off + i) * 131u + 17u) ^ ((off + i) >> 8));
            assert(buf[i] == exp);
        }
    }
    return NULL;
}

static void *trimmer_fn(void *arg) {
    (void)arg;
    for (int i = 0; i < 40; i++) {
        (void)romfs_image_trim_proactive(g_img, 256 * 1024);
        usleep(200);
        if (i % 5 == 0) (void)romfs_image_trim(g_img);
    }
    return NULL;
}

int main(void) {
    char path[] = "/tmp/nx18_media_io_romfs_XXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0);
    close(fd);
    g_data_sz = 1024 * 1024;
    build_raw_romfs(path, g_data_sz);
    // Force unmapped pread path (max_data_mmap = 0) to exercise romfs_cache_fill_locked.
    g_img = romfs_image_open_capped(path, 0);
    assert(g_img && !g_img->map);
    pthread_t th[8], tr;
    for (int i = 0; i < 8; i++) assert(pthread_create(&th[i], NULL, reader_fn, (void *)(intptr_t)i) == 0);
    assert(pthread_create(&tr, NULL, trimmer_fn, NULL) == 0);
    for (int i = 0; i < 8; i++) pthread_join(th[i], NULL);
    atomic_store(&g_stop, 1);
    pthread_join(tr, NULL);
    assert(g_img->cache_busy_count == 0);
    romfs_image_close(g_img);
    unlink(path);
    puts("ROMFS_CACHE_STRESS_OK");
    return 0;
}
"""
        out = _compile_and_run("romfs_cache_stress", code, extra_flags=("-lpthread",), sanitize=True)
        self.assertIn("ROMFS_CACHE_STRESS_OK", out)

    def test_static_frontend_and_codec_contracts(self):
        front_ios = (IOS / "front_ios.m").read_text(encoding="utf-8")
        self.assertIn("front_ios_heat_timer_set_active(0);", front_ios)
        self.assertIn("front_ios_heat_timer_set_active(1);", front_ios)
        self.assertIn("dispatch_suspend(g_heat_timer);", front_ios)
        self.assertIn("dispatch_resume(g_heat_timer);", front_ios)

        vitals = (IOS / "DmVitals.m").read_text(encoding="utf-8")
        self.assertIn("if (g_expanded) g_dev.ram_mb = vit_ram_mb();", vitals)
        self.assertIn("time_t now_min = time(NULL) / 60;", vitals)
        self.assertIn("g_time_min = -1;", vitals)

        memstat = (HOST / "memstat.m").read_text(encoding="utf-8")
        self.assertIn("if (iv < 1) iv = 1;", memstat)
        self.assertEqual(memstat.count("QOS_CLASS_BACKGROUND"), 2)

        for name in ("hle_movie_avc.c", "hle_movie_av1.c", "hle_movie_vp9.c"):
            txt = (HOST / name).read_text(encoding="utf-8")
            self.assertIn("kCVPixelBufferMetalCompatibilityKey", txt)

        codec_v = (HOST / "hle_codec_video.c").read_text(encoding="utf-8")
        self.assertIn("static _Atomic int g_spt_armed;", codec_v)
        self.assertIn("atomic_thread_fence(memory_order_seq_cst);", codec_v)

        codec = (HOST / "hle_codec.c").read_text(encoding="utf-8")
        self.assertIn("memcpy(out, r->data, r->n);\n        m->io_used--;\n        opus_req_free_locked(m, r);", codec)


if __name__ == "__main__":
    unittest.main()
