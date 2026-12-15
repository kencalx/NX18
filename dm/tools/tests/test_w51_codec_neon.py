"""Wave 51 Track W51-1 verification:
  Zero-Copy VideoToolbox NV12 Pipeline & AArch64 NEON BT.601/709/2020 Movie Color Engine.

  1. Source/API invariants across all owned headers and C sources (runs on any OS).
  2. Pure LF (zero CR) and no new DM_* environment variables across owned files.
  3. On macOS arm64:
     - Builds and runs dm/host/tests/build/t_codec_video and build/t_codec_video_nodav1d
       (ASan + UBSan + -Wall -Werror, verifying zero-copy fb_priv != NULL, CV_PACE skip,
       non-16-aligned strided pool_native_write, separate-plane h_cv_nv12, and bit-exact
       NEON md_rgba_strided across BT.601/709/2020, studio/full, I420/NV12, crop/pad).
     - Compiles and runs an -O2 C microbenchmark verifying bit-exactness (0 LSB diff) and
       measuring NEON md_rgba_strided throughput at 1080p & 1440p and md_nv12_planes speed.
"""
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
HOST = REPO / 'dm' / 'host'
HOST_TESTS = HOST / 'tests'

OWNED_FILES = (
    HOST / 'hle_movie_yuv.h',
    HOST / 'hle_movie.c',
    HOST / 'hle_codec_video.c',
    HOST / 'hle_movie_av1.h',
    HOST / 'hle_movie_av1.c',
    HOST / 'hle_movie_avc.h',
    HOST / 'hle_movie_avc.c',
    HOST / 'hle_movie_vp9.h',
    HOST / 'hle_movie_vp9.c',
    HOST_TESTS / 't_codec_video.c',
    Path(__file__).resolve(),
)

ALLOWED_DM_ENVS = {
    'DM_AAC_FLUSH',
    'DM_AAC_LAYOUT',
    'DM_AV1_DAV1D',
    'DM_CODEC_PACE',
    'DM_MOVIE_RESTART',
    'DM_MOVIE_TRACE',
    'DM_VP9_LIBVPX',
}

IS_MACOS_ARM64 = sys.platform == 'darwin' and platform.machine() == 'arm64'


def pick_game_id():
    env_game = os.environ.get('GAME') or os.environ.get('DM_GAME')
    if env_game:
        return env_game
    games_dir = REPO / 'dm' / 'games'
    for entry in sorted(games_dir.iterdir()):
        if entry.is_dir() and (entry / 'game.tsv').is_file():
            return entry.name
    raise RuntimeError(f'no game profile found under {games_dir}')


BENCH_C = r'''
#include "hle.h"
#undef HLE_FORCE
#define HLE_FORCE(mangled, why, ret, cname, ...) static ret cname(__VA_ARGS__)
#include "hle_movie.c"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
__thread _Atomic int dm_host_work;
void dm_host_lock(pthread_mutex_t *m) { pthread_mutex_lock(m); }
void dm_host_helper_qos(qos_class_t q) { (void)q; }
void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int prio, size_t stack_size) { (void)fn; (void)arg; (void)prio; (void)stack_size; return NULL; }
void *guest_sym(const char *n) { (void)n; return NULL; }
mavc *mavc_new(struct movie_vt_control *c) { (void)c; abort(); }
void mavc_free(mavc *a) { (void)a; abort(); }
void mavc_drop(mavc *a) { (void)a; }
void mavc_set_rgba(mavc *a) { (void)a; abort(); }
void mavc_param_sets(mavc *a, const uint8_t *p, size_t n) { (void)a; (void)p; (void)n; abort(); }
void mavc_avcc(mavc *a, const uint8_t *p, size_t n) { (void)a; (void)p; (void)n; abort(); }
int mavc_decode(mavc *a, const uint8_t *p, int n, int64_t pts_us) { (void)a; (void)p; (void)n; (void)pts_us; abort(); }
int mavc_take(mavc *a, int flush, uint8_t *nv12, int w, int h, int64_t *pts_us) { (void)a; (void)flush; (void)nv12; (void)w; (void)h; (void)pts_us; abort(); }
int mavc_bt709(const mavc *a, int h) { (void)a; (void)h; abort(); }
int mavc_ready(const mavc *a) { (void)a; abort(); }
mvpx *mvpx_new(int vp9, unsigned w, unsigned h, struct movie_vt_control *c) { (void)vp9; (void)w; (void)h; (void)c; abort(); }
void mvpx_free(mvpx *v) { (void)v; abort(); }
void mvpx_reset(mvpx *v) { (void)v; }
void mvpx_flush(mvpx *v) { (void)v; }
int mvpx_decode(mvpx *v, const uint8_t *p, size_t n, const vpx_image_t **out) { (void)v; (void)p; (void)n; (void)out; abort(); }
const char *mvpx_error(mvpx *v) { (void)v; return ""; }
const char *mvpx_backend(const mvpx *v) { (void)v; return ""; }
unsigned mvpx_fallbacks(const mvpx *v) { (void)v; return 0; }
unsigned mvpx_vt_streams(const mvpx *v) { (void)v; return 0; }

__attribute__((noinline))
static void scalar_rgba_strided(const vpx_image_t *im, uint8_t *dst, int w, int h, size_t dst_stride) {
    int full = im->range == VPX_CR_FULL_RANGE;
    int b2020 = im->cs == VPX_CS_BT_2020;
    int b709 = !b2020 && (im->cs == VPX_CS_BT_709 || (im->cs == VPX_CS_UNKNOWN && h >= 720));
    double ky = full ? 1.0 : 255.0 / 219.0, kc = full ? 1.0 : 255.0 / 224.0;
    double rv = b2020 ? 1.4746 : b709 ? 1.5748 : 1.402;
    double gu = b2020 ? 0.1646 : b709 ? 0.1873 : 0.3441;
    double gv = b2020 ? 0.5714 : b709 ? 0.4681 : 0.7141;
    double bu = b2020 ? 1.8814 : b709 ? 1.8556 : 1.772;
    int Y = (int)(ky * 65536), RV = (int)(rv * kc * 65536), GU = (int)(gu * kc * 65536), GV = (int)(gv * kc * 65536), BU = (int)(bu * kc * 65536), y0 = full ? 0 : 16;
    int cw = im->d_w < (unsigned)w ? (int)im->d_w : w;
    int ch = im->d_h < (unsigned)h ? (int)im->d_h : h;
    int nv12 = im->fmt == VPX_IMG_FMT_NV12;
    const uint8_t *pv_base = nv12 ? im->planes[1] + 1 : im->planes[2];
    int sv = nv12 ? im->stride[1] : im->stride[2];
    int cs = nv12 ? 2 : 1;
    for (int y = 0; y < ch; y++) {
        const uint8_t *py = im->planes[0] + (ptrdiff_t)y * im->stride[0];
        const uint8_t *pu = im->planes[1] + (ptrdiff_t)(y >> 1) * im->stride[1];
        const uint8_t *pv = pv_base + (ptrdiff_t)(y >> 1) * sv;
        uint8_t *o = dst + (size_t)y * dst_stride;
        #pragma clang loop vectorize(disable)
        for (int x = 0; x < cw; x++) {
            int l = (py[x] - y0) * Y, u = pu[(x >> 1) * cs] - 128, v = pv[(x >> 1) * cs] - 128;
            int r = (l + RV * v + 32768) >> 16, g = (l - GU * u - GV * v + 32768) >> 16, b = (l + BU * u + 32768) >> 16;
            o[4 * x] = (uint8_t)(r < 0 ? 0 : r > 255 ? 255 : r);
            o[4 * x + 1] = (uint8_t)(g < 0 ? 0 : g > 255 ? 255 : g);
            o[4 * x + 2] = (uint8_t)(b < 0 ? 0 : b > 255 ? 255 : b);
            o[4 * x + 3] = 255;
        }
    }
}

static void fill_pattern(uint8_t *p, size_t n, uint32_t seed) {
    uint32_t s = seed;
    for (size_t i = 0; i < n; i++) { s = s * 1664525u + 1013904223u; p[i] = (uint8_t)(s >> 24); }
}

static void bench_res(const char *label, int w, int h, int iters) {
    size_t y_bytes = (size_t)w * (size_t)h;
    size_t uv_bytes = (size_t)w * (size_t)(h / 2);
    size_t rgba_stride = ((size_t)w * 4 + 63u) & ~63u;
    size_t rgba_bytes = rgba_stride * (size_t)h;
    uint8_t *py = malloc(y_bytes), *puv = malloc(uv_bytes);
    uint8_t *pu = malloc(uv_bytes / 2), *pv = malloc(uv_bytes / 2);
    uint8_t *out_neon = malloc(rgba_bytes), *out_ref = malloc(rgba_bytes);
    uint8_t *dst_y = malloc(y_bytes), *dst_uv = malloc(uv_bytes);
    assert(py && puv && pu && pv && out_neon && out_ref && dst_y && dst_uv);
    fill_pattern(py, y_bytes, 0x11223344u);
    fill_pattern(puv, uv_bytes, 0x55667788u);
    for (size_t i = 0; i < uv_bytes / 2; i++) { pu[i] = puv[2 * i]; pv[i] = puv[2 * i + 1]; }

    vpx_image_t im_nv12 = {0};
    im_nv12.fmt = VPX_IMG_FMT_NV12; im_nv12.cs = VPX_CS_BT_2020; im_nv12.range = VPX_CR_STUDIO_RANGE;
    im_nv12.w = im_nv12.d_w = (unsigned)w; im_nv12.h = im_nv12.d_h = (unsigned)h;
    im_nv12.planes[0] = py; im_nv12.stride[0] = w;
    im_nv12.planes[1] = puv; im_nv12.stride[1] = w;
    im_nv12.planes[2] = NULL; im_nv12.stride[2] = 0;

    vpx_image_t im_i420 = im_nv12;
    im_i420.fmt = VPX_IMG_FMT_I420;
    im_i420.planes[1] = pu; im_i420.stride[1] = w / 2;
    im_i420.planes[2] = pv; im_i420.stride[2] = w / 2;

    // Bit-exactness across all 3 matrices and both ranges for NV12 and I420
    static const vpx_color_space_t css[] = {VPX_CS_BT_601, VPX_CS_BT_709, VPX_CS_BT_2020};
    static const vpx_color_range_t crs[] = {VPX_CR_STUDIO_RANGE, VPX_CR_FULL_RANGE};
    for (int ci = 0; ci < 3; ci++) {
        for (int ri = 0; ri < 2; ri++) {
            im_nv12.cs = css[ci]; im_nv12.range = crs[ri];
            md_rgba_strided(&im_nv12, out_neon, w, h, rgba_stride);
            scalar_rgba_strided(&im_nv12, out_ref, w, h, rgba_stride);
            assert(!memcmp(out_neon, out_ref, rgba_bytes));

            im_i420.cs = css[ci]; im_i420.range = crs[ri];
            md_rgba_strided(&im_i420, out_neon, w, h, rgba_stride);
            scalar_rgba_strided(&im_i420, out_ref, w, h, rgba_stride);
            assert(!memcmp(out_neon, out_ref, rgba_bytes));
        }
    }

    // Warmup & timing: NEON NV12 -> RGBA vs scalar
    im_nv12.cs = VPX_CS_BT_709; im_nv12.range = VPX_CR_STUDIO_RANGE;
    md_rgba_strided(&im_nv12, out_neon, w, h, rgba_stride);
    scalar_rgba_strided(&im_nv12, out_ref, w, h, rgba_stride);

    uint64_t t0 = now_ns();
    for (int i = 0; i < iters; i++) md_rgba_strided(&im_nv12, out_neon, w, h, rgba_stride);
    uint64_t t1 = now_ns();
    for (int i = 0; i < iters; i++) scalar_rgba_strided(&im_nv12, out_ref, w, h, rgba_stride);
    uint64_t t2 = now_ns();

    double neon_ms = (double)(t1 - t0) / 1e6 / iters;
    double scalar_ms = (double)(t2 - t1) / 1e6 / iters;
    double speedup = scalar_ms / neon_ms;

    // Warmup & timing: md_nv12_planes NV12 contiguous fast path & I420 NEON interleave
    md_nv12_planes(&im_nv12, dst_y, (size_t)w, dst_uv, (size_t)w, w, h);
    assert(!memcmp(dst_y, py, y_bytes) && !memcmp(dst_uv, puv, uv_bytes));
    uint64_t t3 = now_ns();
    for (int i = 0; i < iters; i++) md_nv12_planes(&im_nv12, dst_y, (size_t)w, dst_uv, (size_t)w, w, h);
    uint64_t t4 = now_ns();
    md_nv12_planes(&im_i420, dst_y, (size_t)w, dst_uv, (size_t)w, w, h);
    assert(!memcmp(dst_y, py, y_bytes) && !memcmp(dst_uv, puv, uv_bytes));
    uint64_t t5 = now_ns();
    for (int i = 0; i < iters; i++) md_nv12_planes(&im_i420, dst_y, (size_t)w, dst_uv, (size_t)w, w, h);
    uint64_t t6 = now_ns();

    double nv12_copy_ms = (double)(t4 - t3) / 1e6 / iters;
    double i420_int_ms = (double)(t6 - t5) / 1e6 / iters;
    printf("BENCH %s (%dx%d): rgba_neon=%.3f ms rgba_scalar=%.3f ms speedup=%.2fx nv12_copy=%.3f ms i420_to_nv12=%.3f ms\n",
           label, w, h, neon_ms, scalar_ms, speedup, nv12_copy_ms, i420_int_ms);
    assert(neon_ms < scalar_ms);

    free(py); free(puv); free(pu); free(pv); free(out_neon); free(out_ref); free(dst_y); free(dst_uv);
}

int main(void) {
    bench_res("1080p", 1920, 1080, 20);
    bench_res("1440p", 2560, 1440, 12);
    puts("BENCH_OK");
    return 0;
}
'''


class TestW51CodecNeonStatic(unittest.TestCase):
    def test_pure_lf_across_owned_files(self):
        for p in OWNED_FILES:
            raw = p.read_bytes()
            self.assertNotIn(b'\r', raw, f'CR byte found in {p}')

    def test_no_new_dm_env_vars(self):
        found = set()
        for p in OWNED_FILES:
            if p.suffix not in ('.c', '.h') or p.name == 't_codec_video.c':
                continue
            src = p.read_text(encoding='utf-8')
            for m in re.finditer(r'getenv\(\s*"(DM_[A-Z0-9_]+)"\s*\)', src):
                found.add(m.group(1))
        extra = found - ALLOWED_DM_ENVS
        self.assertFalse(extra, f'Unexpected new DM_* env vars: {sorted(extra)}')

    def test_headers_and_zero_copy_contracts(self):
        av1_h = (HOST / 'hle_movie_av1.h').read_text(encoding='utf-8')
        self.assertIn('struct __CVBuffer *pb;', av1_h)
        self.assertNotIn('CoreVideo/CoreVideo.h', av1_h)

        av1_c = (HOST / 'hle_movie_av1.c').read_text(encoding='utf-8')
        self.assertIn('kCVPixelFormatType_420YpCbCr8BiPlanarFullRange', av1_c)

        vp9_h = (HOST / 'hle_movie_vp9.h').read_text(encoding='utf-8')
        self.assertIn('struct __CVBuffer *mvpx_pixel_buffer(const mvpx *v);', vp9_h)
        self.assertNotIn('CoreVideo/CoreVideo.h', vp9_h)

        vp9_c = (HOST / 'hle_movie_vp9.c').read_text(encoding='utf-8')
        self.assertIn('struct __CVBuffer *mvpx_pixel_buffer(const mvpx *v) { return v ? v->locked : NULL; }', vp9_c)

        avc_h = (HOST / 'hle_movie_avc.h').read_text(encoding='utf-8')
        self.assertIn('int mavc_take(mavc *a, int flush, uint8_t *nv12, int w, int h, int64_t *pts_us);', avc_h)
        self.assertIn('int mavc_take_pb(mavc *a, int flush, struct __CVBuffer **pb_out, int *bt709_out, int *full_out, int64_t *pts_us);', avc_h)
        self.assertNotIn('CoreVideo/CoreVideo.h', avc_h)

        yuv_h = (HOST / 'hle_movie_yuv.h').read_text(encoding='utf-8')
        self.assertIn('void md_nv12_planes(', yuv_h)
        self.assertIn('void md_rgba_strided(', yuv_h)

        movie_c = (HOST / 'hle_movie.c').read_text(encoding='utf-8')
        self.assertIn('VPX_CS_BT_2020', movie_c)
        self.assertIn('vzip1q_s32', movie_c)
        self.assertIn('vqmovun_s32', movie_c)
        self.assertIn('vst4q_u8', movie_c)

        codec_c = (HOST / 'hle_codec_video.c').read_text(encoding='utf-8')
        self.assertIn('#include <CoreVideo/CoreVideo.h>', codec_c)
        for sym in ('cv_img_from_pb', 'cv_img_free', 'cv_img_map', 'cv_img_unmap',
                    'mavc_take_pb', 'mvpx_pixel_buffer', 'md_rgba_strided', 'md_nv12_planes'):
            self.assertIn(sym, codec_c)
        self.assertNotIn('nv12_to_i420', codec_c)
        self.assertNotIn('av1_to_i420', codec_c)


@unittest.skipUnless(IS_MACOS_ARM64, 'native VideoToolbox and AArch64 NEON tests require macOS arm64')
class TestW51CodecNeonNative(unittest.TestCase):
    def test_build_and_run_t_codec_video_and_nodav1d(self):
        game = pick_game_id()
        env = os.environ | {'GAME': game}
        build = subprocess.run(
            ['make', '-C', str(HOST_TESTS), f'GAME={game}', 'build/t_codec_video', 'build/t_codec_video_nodav1d'],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(build.returncode, 0, build.stdout + build.stderr)

        for name in ('t_codec_video', 't_codec_video_nodav1d'):
            binary = HOST_TESTS / 'build' / name
            self.assertTrue(binary.is_file(), f'missing {binary}')
            run = subprocess.run([str(binary)], env=env, capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, f'{name} failed:\n{run.stdout}\n{run.stderr}')
            self.assertIn('t_codec_video: all passed', run.stdout)
            self.assertIn('NEON color engine:', run.stdout)
            self.assertIn('Zero-copy VideoToolbox NV12 pipeline', run.stdout)

    def test_neon_microbenchmark_1080p_1440p(self):
        game = pick_game_id()
        env = os.environ | {'GAME': game}
        prep = subprocess.run(
            ['make', '-C', str(HOST), f'GAME={game}', 'game_profile', 'gen/vpx/libvpx.a'],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(prep.returncode, 0, prep.stdout + prep.stderr)

        with tempfile.TemporaryDirectory() as tmp:
            src_path = Path(tmp) / 'bench.c'
            bin_path = Path(tmp) / 'bench'
            src_path.write_text(BENCH_C, encoding='utf-8')
            cmd = [
                'clang', '-O2', '-g', '-Wall', '-Werror', '-Wno-unused-function', '-Wno-tautological-compare',
                f'-I{HOST}',
                f'-I{HOST / "gen" / game}',
                f'-I{REPO / "dm" / "games" / game}',
                f'-I{REPO / "dm" / "third_party" / "libvpx"}',
                f'-I{REPO / "dm" / "third_party" / "libvpx" / "config"}',
                f'-I{REPO / "dm" / "third_party" / "stb_vorbis"}',
                '-Wl,-dead_strip',
                '-o', str(bin_path),
                str(src_path),
                str(HOST / 'gen' / 'vpx' / 'libvpx.a'),
                '-framework', 'AudioToolbox',
                '-framework', 'CoreAudio',
                '-framework', 'CoreFoundation',
            ]
            cc = subprocess.run(cmd, env=env, capture_output=True, text=True)
            self.assertEqual(cc.returncode, 0, cc.stdout + cc.stderr)
            run = subprocess.run([str(bin_path)], env=env, capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn('BENCH 1080p', run.stdout)
            self.assertIn('BENCH 1440p', run.stdout)
            self.assertIn('BENCH_OK', run.stdout)


if __name__ == '__main__':
    unittest.main()
