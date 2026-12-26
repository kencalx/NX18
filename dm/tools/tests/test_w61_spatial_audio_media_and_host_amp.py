#!/usr/bin/env python3
"""Wave 61 Track 2 (W61-2) verification suite:
1. hle_audren_sv.c: 8-channel 5.1 sink & upsampler NEON vectorization (0-LSB bit-exact with
   sv_clamp_s16), vDSP_vsma contiguous mix-bus accumulation, and AArch64 FPCR.FZ|FZ16 on startup.
2. hle_spatial.c & hle_audio.c: 6-ch vld3q_u32 front-LR copy, NEON sp_crossfade_s16, zero
   redundant in_ch[3] stores, silent-surround transition crossfade + AudioUnitReset, 128 B ctx
   & 64 B scratch alignment, FPCR.FZ save/set/restore, aout 128 B producer/consumer isolation,
   DM_LINE g_render_calls, post-boot underrun gate, and #ifdef NX_GOV_AUDIO_RT_TELEM EMA load.
3. hle_codec_video.c, hle_movie.c, hle_movie_avc.c: Switch 2 nn::codec & movie::Decoder memory
   pressure trim (CVPixelBufferRef pools, history, last, idle VT sessions, unowned in[], out[],
   bgra), EOS trim, mavc_trim_idle, and weak dm_fast_swizzle_rb_u8 acceleration in take_rgba.
4. dm_zstd.h, hle_fs.c, hle_svc.c, fuzzlib.py: dctx_busy parked-thread ZSTD_DCtx trim, .zs check
   before romfs_head_memo, g_dir_index pressure eviction, 2P+4E iOS Zstd QoS steering, off-lock
   F_PUNCHHOLE in guest_file_sweep with overlap condvar serialization, and fuzzlib Windows safety.
"""

from __future__ import annotations

import importlib.util
import math
from pathlib import Path
import platform
import re
import signal
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
TESTS_DIR = HOST_DIR / "tests"
ZSTD_DIR = REPO / "dm" / "third_party" / "zstd"
IS_DARWIN_ARM64 = sys.platform == "darwin" and platform.machine() == "arm64"

OWNED_FILES = (
    "dm/host/hle_spatial.c",
    "dm/host/hle_audio.c",
    "dm/host/hle_audren_sv.c",
    "dm/host/hle_movie.c",
    "dm/host/hle_movie_avc.c",
    "dm/host/hle_codec_video.c",
    "dm/host/dm_zstd.h",
    "dm/host/hle_fs.c",
    "dm/host/hle_svc.c",
    "dm/tools/fuzz/fuzzlib.py",
    "dm/ios/tests/test_movie_media_wiring.py",
    "dm/ios/tests/test_art_focus.py",
    "dm/tools/tests/test_w61_spatial_audio_media_and_host_amp.py",
)


def _read(rel: str) -> str:
    return (REPO / rel).read_text(encoding="utf-8")


def _load_mod(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _fn_body(src: str, header: str) -> str:
    i = src.index(header)
    j = src.index("{", i)
    depth = 0
    for k in range(j, len(src)):
        c = src[k]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return src[j : k + 1]
    raise AssertionError(f"Unclosed function: {header}")


def _make_game_profile_dir(root: Path) -> Path:
    gdir = root / "gen_profile"
    gdir.mkdir(parents=True, exist_ok=True)
    hdr = gdir / "game_profile.h"
    if not hdr.exists():
        subprocess.run(
            [sys.executable, str(REPO / "dm" / "games" / "game.py"), "header", "01007EF00011E000", str(hdr)],
            check=True,
            capture_output=True,
            text=True,
        )
    return gdir


def _compile_and_run_darwin(
    name: str,
    code: str,
    extra_srcs: tuple[Path, ...] = (),
    extra_flags: tuple[str, ...] = (),
) -> str:
    with tempfile.TemporaryDirectory(prefix=f"w61_t2_{name}_") as td:
        tdir = Path(td)
        gdir = _make_game_profile_dir(tdir)
        src = tdir / f"{name}.c"
        exe = tdir / name
        src.write_text(code, encoding="utf-8", newline="\n")
        cmd = [
            "clang",
            "-std=gnu11",
            "-O2",
            "-g",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-Wno-unused-function",
            f"-I{tdir}",
            f"-I{gdir}",
            f"-I{HOST_DIR}",
            str(src),
            *(str(p) for p in extra_srcs),
            *extra_flags,
            "-o",
            str(exe),
        ]
        comp = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if comp.returncode != 0:
            raise AssertionError(
                f"clang failed for {name} (rc={comp.returncode}):\nCMD: {' '.join(cmd)}\n"
                f"STDOUT:\n{comp.stdout}\nSTDERR:\n{comp.stderr}"
            )
        run = subprocess.run([str(exe)], capture_output=True, text=True, check=False, timeout=60)
        if run.returncode != 0:
            raise AssertionError(
                f"{name} failed (rc={run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}"
            )
        return run.stdout


class TestW61HygieneAndStaticContracts(unittest.TestCase):
    def test_pure_lf_across_all_owned_files(self) -> None:
        for rel in OWNED_FILES:
            p = REPO / rel
            self.assertTrue(p.exists(), f"missing owned file: {rel}")
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR byte found in {rel}")

    def test_env_switches_zero_changes(self) -> None:
        res = subprocess.run(
            [sys.executable, str(REPO / "dm" / "tools" / "env_switches.py"), "--check"],
            cwd=REPO,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(res.returncode, 0, f"env_switches.py --check failed:\n{res.stdout}\n{res.stderr}")

    def test_line128_isolation_on_audio_spatial_and_zstd(self) -> None:
        mod = _load_mod("line128_w61", TESTS_DIR / "line128.py")
        # hle_spatial.c and dm_zstd.h must have ZERO unpadded shared globals
        for rel in ("dm/host/hle_spatial.c", "dm/host/dm_zstd.h"):
            p = [str(REPO / rel)]
            self.assertEqual(mod.declared_shared(p, mod.declared(p)), {}, f"unpadded globals in {rel}")

        # hle_audio.c: g_render_calls must be in DM_LINE (not unpadded)
        au_files = [str(HOST_DIR / "hle_audio.c")]
        dml = mod.declared(au_files)
        self.assertIn("g_render_calls", dml)
        unpadded = mod.declared_shared(au_files, dml)
        self.assertNotIn("g_render_calls", unpadded)

    def test_audren_sv_neon_sink_upsampler_vdsp_and_ftz_contracts(self) -> None:
        sv = _read("dm/host/hle_audren_sv.c")
        self.assertIn("sv_clamp_f32x8_s16(", sv)
        self.assertIn("vbslq_f32(vceqq_f32(v0, v0), v0, vzero)", sv)
        self.assertIn("vqmovn_high_s32(vqmovn_s32(vcvtnq_s32_f32(v0)), vcvtnq_s32_f32(v1))", sv)
        self.assertIn("sv_enable_ftz(void)", sv)
        self.assertIn("(1ULL << 24) | (1ULL << 19)", sv)

        sink_body = _fn_body(sv, "static void sv_render_sink(sv_rnd *r, int16_t *dst8)")
        self.assertIn("sv_clamp_f32x8_s16(", sink_body)
        self.assertIn("vst1q_s16(dst8 +", sink_body)

        up_body = _fn_body(sv, "static void sv_to_48k_sink(sv_rnd *r, int16_t *dst8)")
        self.assertIn("sv_clamp_f32x8_s16(v0, v1)", up_body)
        self.assertIn("#pragma STDC FP_CONTRACT OFF", up_body)

        mixes_body = _fn_body(sv, "static int sv_render_mixes(sv_rnd *r)")
        self.assertIn("sv_voice_mix_add(o, src, g, S);", mixes_body)

        # W59 invariant: sv_mix_add remains strictly non-FMA vDSP_vsmul + vDSP_vadd without vDSP_vsma
        ma_body = _fn_body(sv, "static inline void sv_mix_add(float *o, const float *src, float g, int S)")
        self.assertIn("vDSP_vsmul(", ma_body)
        self.assertIn("vDSP_vadd(", ma_body)
        self.assertNotIn("vDSP_vsma", ma_body)

        main_body = _fn_body(sv, "static void sv_render_main(void *arg)")
        self.assertIn("sv_enable_ftz();", main_body)

    def test_spatial_and_audio_rt_neon_isolation_and_telemetry_contracts(self) -> None:
        sp = _read("dm/host/hle_spatial.c")
        self.assertIn("posix_memalign((void **)&ctx, 128, sizeof *ctx)", sp)
        self.assertIn("_Alignas(64) float in_ch[6][SP_MAX_FRAMES];", sp)
        self.assertIn("_Alignas(64) int16_t fold_lr[SP_MAX_FRAMES * 2];", sp)

        copy_body = _fn_body(sp, "static void sp_copy_front_lr_s16(")
        self.assertIn("src_stride == 6", copy_body)
        self.assertIn("vld3q_u32(", copy_body)
        self.assertIn("vst1q_u32(", copy_body)

        xf_body = _fn_body(sp, "static void sp_crossfade_s16(")
        self.assertIn("vld2_s16(", xf_body)
        self.assertIn("vcvtnq_s32_f32(", xf_body)
        self.assertIn("vqmovn_s32(", xf_body)

        deint_body = _fn_body(sp, "static uint16_t sp_deinterleave_chunk(")
        self.assertNotIn("vst1q_f32(ctx->in_ch[3]", deint_body)

        render_body = _fn_body(sp, "int dm_spatial_render_s16(")
        self.assertIn("(1ULL << 24) | (1ULL << 19)", render_body)
        self.assertIn("AudioUnitReset(ctx->mixer, kAudioUnitScope_Global, 0)", render_body)
        self.assertIn("was_silent_bypass", render_body)

        au = _read("dm/host/hle_audio.c")
        self.assertIn("_Alignas(128) pthread_mutex_t m;", au)
        self.assertIn("_Alignas(128) _Atomic uint32_t q_head;", au)
        self.assertIn("posix_memalign((void **)&a, 128, sizeof *a)", au)
        self.assertIn("DM_LINE(_Atomic uint64_t, g_render_calls, 0);", au)
        self.assertIn("audio_underrun_post_boot()", au)
        self.assertIn("NX_GOV_PHASE_LOADING_0FPS", au)
        self.assertIn("dm_present_done_ns", au)
        self.assertIn("#ifdef NX_GOV_AUDIO_RT_TELEM", au)
        self.assertIn("dm_gov_note_audio_rt_telemetry(", au)

    def test_video_codec_trim_and_sme2_swizzle_contracts(self) -> None:
        cv = _read("dm/host/hle_codec_video.c")
        self.assertIn("void dm_codec_video_memory_pressure(int level)", cv)
        self.assertIn("cv_trim_idle_codec_locked(", cv)
        self.assertIn("pool_clear_imgs(", cv)
        self.assertIn("mavc_trim_idle", cv)
        self.assertIn("mav1_reset(d->av1)", cv)
        self.assertIn("mvpx_reset(d->vpx)", cv)

        mv = _read("dm/host/hle_movie.c")
        self.assertIn("void dm_movie_register_cv_mp(", mv)
        self.assertIn("void dm_movie_register_mavc_trim(", mv)
        mp_body = _fn_body(mv, "void dm_movie_memory_pressure(int level)")
        self.assertIn("g_dm_cv_mp_cb", mp_body)
        self.assertIn("g_dm_mavc_trim_cb", mp_body)
        self.assertIn("pthread_mutex_trylock(&d->dmu)", mp_body)
        self.assertLess(mp_body.index("trylock(&d->dmu)"), mp_body.index("trylock(&d->mu)"))

        avc = _read("dm/host/hle_movie_avc.c")
        self.assertIn("void mavc_trim_idle(mavc *a)", avc)
        self.assertIn("dm_movie_register_mavc_trim(mavc_trim_idle);", avc)
        self.assertIn("dm_movie_register_cv_mp(dm_codec_video_memory_pressure);", cv)
        tr_body = _fn_body(avc, "static void take_rgba(")
        self.assertIn("dm_fast_swizzle_rb_u8", tr_body)
        self.assertIn("vld4q_u8(", tr_body)

    def test_zstd_fs_svc_and_fuzzlib_contracts(self) -> None:
        zstd = _read("dm/host/dm_zstd.h")
        self.assertIn("_Atomic uint32_t dctx_busy;", zstd)
        self.assertIn("dm_zstd_tls_dctx_acquire(void)", zstd)
        self.assertIn("dm_zstd_tls_dctx_release(void)", zstd)
        trim_body = _fn_body(zstd, "static inline size_t dm_zstd_tls_trim_all(void)")
        self.assertIn("ZSTD_freeDCtx(t->dctx);", trim_body)
        self.assertIn("dctx_busy", trim_body)

        fs = _read("dm/host/hle_fs.c")
        open_body = _fn_body(fs, 'HLE_FORCE("_ZN2nn2fs8OpenFileEPNS0_10FileHandleEPKci"')
        self.assertLess(open_body.index('".zs"'), open_body.index("romfs_head_memo_get("))
        self.assertIn("dir_index_evict_all(", fs)
        mp_fs = _fn_body(fs, "void dm_fs_memory_pressure(int level)")
        self.assertIn("dir_index_evict_all()", mp_fs)
        self.assertIn("fs_zstd_amp_target_qos(", fs)
        self.assertIn("NX_GOV_PHASE_LOADING_0FPS", fs)
        self.assertIn("NX_GOV_PHASE_STEADY_3D", fs)
        self.assertIn("QOS_CLASS_USER_INITIATED", fs)
        self.assertIn("QOS_CLASS_UTILITY", fs)

        svc = _read("dm/host/hle_svc.c")
        # Standing W55 invariant: alias_mask..svc_bitmap_find_free slice contains only bitmap helpers
        bm_m = re.search(
            r"static uint64_t alias_mask\(.*?^static inline uint64_t svc_bitmap_find_free\(.*?^\}",
            svc,
            re.M | re.S,
        )
        self.assertIsNotNone(bm_m)
        assert bm_m is not None
        self.assertNotIn("F_PUNCHHOLE", bm_m.group(0))
        self.assertNotIn("g_gf_punch", bm_m.group(0))

        sweep_body = _fn_body(svc, "static void guest_file_sweep(void) {")
        self.assertIn("guest_file_punch_unlocked(", sweep_body)
        self.assertIn("g_gf_punch_lo = punch_lo;", sweep_body)
        self.assertIn("pthread_cond_broadcast(&g_gf_punch_cv);", sweep_body)
        # Verify unlock occurs BEFORE guest_file_punch_unlocked
        self.assertLess(
            sweep_body.index("pthread_mutex_unlock(&g_map_lock);"),
            sweep_body.index("guest_file_punch_unlocked("),
        )
        # Standing W57 QoS restore invariant
        self.assertIn("if (boost_qos) (void)pthread_set_qos_class_self_np(prev_qos, prev_rel);", sweep_body)

        fz = _read("dm/tools/fuzz/fuzzlib.py")
        self.assertIn("hasattr(signal, 'SIGALRM')", fz)
        self.assertLess(fz.index("try:"), fz.index("_limit[0] = allowed(len(data))"))


class TestW61PortableLogic(unittest.TestCase):
    def test_fuzzlib_run_safe_with_alarm_and_limit_restore(self) -> None:
        fuzzlib = _load_mod("fuzzlib_w61", REPO / "dm" / "tools" / "fuzz" / "fuzzlib.py")
        seen = []

        def ok_check(data: bytes) -> None:
            seen.append(len(data))
            self.assertEqual(fuzzlib._limit[0], fuzzlib.allowed(len(data)))

        fuzzlib.run(ok_check, b"hello", alarm=True)
        self.assertEqual(seen, [5])
        self.assertEqual(fuzzlib._limit[0], 1 << 62)

        def boom_check(_data: bytes) -> None:
            raise ValueError("synthetic boom")

        with self.assertRaises(fuzzlib.Finding) as ctx:
            fuzzlib.run(boom_check, b"abc", alarm=True)
        self.assertIn("ValueError@", ctx.exception.signature)
        self.assertEqual(fuzzlib._limit[0], 1 << 62)

        # Verify SIGALRM presence matches platform expectation without crashing
        self.assertEqual(hasattr(signal, "SIGALRM"), sys.platform != "win32")

    def test_clamp_s16_round_to_nearest_even_oracle(self) -> None:
        def clamp_s16_ref(v: float) -> int:
            if math.isnan(v):
                v = 0.0
            if v > 32767.0:
                v = 32767.0
            elif v < -32768.0:
                v = -32768.0
            return int(round(v))  # Python round() uses IEEE-754 ties-to-even (matches lrintf & vcvtnq_s32_f32)

        cases = [
            (float("nan"), 0),
            (float("inf"), 32767),
            (float("-inf"), -32768),
            (40000.0, 32767),
            (-40000.0, -32768),
            (0.5, 0),
            (1.5, 2),
            (2.5, 2),
            (-0.5, 0),
            (-1.5, -2),
            (-2.5, -2),
            (32767.0, 32767),
            (-32768.0, -32768),
        ]
        for x, want in cases:
            self.assertEqual(clamp_s16_ref(x), want)


@unittest.skipUnless(IS_DARWIN_ARM64, "Darwin arm64 native runtime harnesses run on Apple Silicon")
class TestW61DarwinArm64Runtime(unittest.TestCase):
    def test_audren_sv_neon_sink_upsampler_bit_exact_and_ftz(self) -> None:
        code = r"""
#define NX_DM_GOV_STRONG 1
#include "hle.h"
#include "dm_gov.h"
#include "dm_spin.h"
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

uint64_t g_t0_ns = 0;
uint64_t now_ns(void) { return 1000000ull; }
void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int prio, size_t ss) { (void)fn;(void)arg;(void)prio;(void)ss; return NULL; }
void dm_guest_thread_join(void *tt) { (void)tt; }
void *dm_pcmout_open(int ch) { (void)ch; return NULL; }
void dm_pcmout_close(void *k) { (void)k; }
void dm_pcmout_start(void *k) { (void)k; }
int dm_pcmout_append(void *k, void *b) { (void)k;(void)b; return 1; }
void *dm_pcmout_released(void *k) { (void)k; return NULL; }
void dm_pcmout_wait(void *k, int ms) { (void)k;(void)ms; }
size_t dm_audren_work_size(const uint8_t *p, uint32_t rev) { (void)p;(void)rev; return 0x10000; }
uint32_t hle_new_event(uint32_t *w) { if (w) *w = 2; return 1; }
uint32_t hle_dup_readable_handle(uint32_t r) { return r; }
int hle_signal_event_handle(uint32_t w) { (void)w; return 1; }
uint32_t sf_session(const char *n, Result (*fn)(sf_req *), void *c, void (*cl)(void *)) { (void)n;(void)fn;(void)c;(void)cl; return 1; }

#include "hle_audren_sv.c"

int main(void) {
    // 1. sv_clamp_f32x8_s16 0-LSB bit-exactness vs sv_clamp_s16 (NaN, +/-Inf, ties-to-even, edges)
    const float vals[16] = {
        NAN, INFINITY, -INFINITY, 40000.f, -40000.f, 32767.f, -32768.f, 0.5f,
        1.5f, 2.5f, -0.5f, -1.5f, -2.5f, 1234.499f, -9876.501f, -0.0f
    };
    for (int off = 0; off < 16; off += 8) {
        int16x8_t v = sv_clamp_f32x8_s16(vld1q_f32(vals + off), vld1q_f32(vals + off + 4));
        int16_t got[8];
        vst1q_s16(got, v);
        for (int i = 0; i < 8; i++) {
            assert(got[i] == sv_clamp_s16(vals[off + i]));
        }
    }

    // 2. sv_to_48k_sink 32 kHz -> 48 kHz 0-LSB exact parity vs scalar reference
    sv_rnd *r = calloc(1, sizeof *r);
    assert(r != NULL);
    r->rate = 32000; r->samples = 160;
    for (int c = 0; c < 8; c++) r->up_last_sink[c] = (float)((c - 3) * 1111);
    for (int i = 0; i < 160; i++) {
        for (int c = 0; c < 8; c++) {
            r->frame_sink[8 * i + c] = (int16_t)(((i * 97 + c * 313) % 60001) - 30000);
        }
    }
    int16_t got8[240 * 8], ref8[240 * 8];
    double base_pos = r->up_pos;
    for (int k = 0; k < 240; k++) {
        double pos = base_pos + (double)k * r->rate / OUT_RATE;
        int idx = (int)pos;
        if (idx < 0) idx = 0;
        float f = (float)(pos - idx);
        int i0 = idx > 0 ? (idx - 1 < r->samples ? idx - 1 : r->samples - 1) : 0;
        int i1 = idx < r->samples ? idx : r->samples - 1;
        for (int c = 0; c < 8; c++) {
            float a = idx == 0 ? r->up_last_sink[c] : r->frame_sink[8 * i0 + c];
            float b = r->frame_sink[8 * i1 + c];
            ref8[8 * k + c] = sv_clamp_s16(a + (b - a) * f);
        }
    }
    sv_to_48k_sink(r, got8);
    assert(memcmp(got8, ref8, sizeof got8) == 0);
    free(r);

    // 3. sv_enable_ftz sets FPCR.FZ | FPCR.FZ16
    uint64_t fpcr0 = 0, fpcr1 = 0;
    __asm__ volatile("mrs %0, fpcr" : "=r"(fpcr0));
    sv_enable_ftz();
    __asm__ volatile("mrs %0, fpcr" : "=r"(fpcr1));
    assert((fpcr1 & ((1ULL << 24) | (1ULL << 19))) == ((1ULL << 24) | (1ULL << 19)));
    __asm__ volatile("msr fpcr, %0" : : "r"(fpcr0));

    puts("PASS: w61_audren_sv");
    return 0;
}
"""
        out = _compile_and_run_darwin(
            "audren_sv_w61",
            code,
            extra_flags=("-fsanitize=address,undefined", "-lm", "-lpthread"),
        )
        self.assertIn("PASS: w61_audren_sv", out)

    def test_spatial_6ch_copy_neon_crossfade_align_and_fpcr(self) -> None:
        code = r"""
#define NX_DM_GOV_STRONG 1
#include "hle_spatial.c"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

uint64_t g_t0_ns = 0;
uint64_t now_ns(void) { return 1000000ull; }

int main(void) {
    // 1. 6-ch NEON sp_copy_front_lr_s16 parity across unaligned and tail counts
    const unsigned lens[] = {0, 1, 3, 4, 5, 7, 8, 13, 128};
    for (size_t li = 0; li < sizeof lens / sizeof lens[0]; li++) {
        unsigned n = lens[li];
        _Alignas(16) int16_t src[128 * 6];
        _Alignas(16) int16_t out[128 * 2];
        for (unsigned i = 0; i < n * 6; i++) src[i] = (int16_t)((i * 173) - 15000);
        memset(out, 0x55, sizeof out);
        sp_copy_front_lr_s16(out, src, 6, n);
        for (unsigned i = 0; i < n; i++) {
            assert(out[2u * i] == src[6u * i]);
            assert(out[2u * i + 1u] == src[6u * i + 1u]);
        }
    }

    // 2. NEON sp_crossfade_s16 parity vs scalar (within <= 1 LSB, including xf=32 & in-place)
    int16_t a[128 * 2], b[128 * 2], got[128 * 2], ref[128 * 2];
    for (unsigned i = 0; i < 128 * 2; i++) {
        a[i] = (int16_t)(((i * 317) % 65535) - 32768);
        b[i] = (int16_t)(((i * 199 + 777) % 65535) - 32768);
    }
    sp_crossfade_s16(got, a, b, 128, 32);
    for (unsigned k = 0; k < 32; k++) {
        float wb = (float)k / 32.0f, wa = 1.0f - wb;
        for (unsigned c = 0; c < 2; c++) {
            float v = (float)a[2u * k + c] * wa + (float)b[2u * k + c] * wb;
            ref[2u * k + c] = (int16_t)lrintf(v > 32767.f ? 32767.f : v < -32768.f ? -32768.f : v);
            assert(abs((int)got[2u * k + c] - (int)ref[2u * k + c]) <= 1);
        }
    }
    for (unsigned i = 64; i < 256; i++) assert(got[i] == b[i]);

    // 3. 128 B ctx alignment, 64 B scratch alignment, and FPCR.FZ save/restore
    dm_spatial_audio_set("fixed");
    dm_spatial_ctx *ctx = NULL;
    dm_spatial_sync(&ctx, DM_SP_PORT_HEADPHONES, 1, 48000.0);
    assert(ctx != NULL);
    assert(((uintptr_t)ctx & 127u) == 0u);
    assert(((uintptr_t)ctx->in_ch & 63u) == 0u);
    assert(((uintptr_t)ctx->fold_lr & 63u) == 0u);

    uint64_t f0 = 0, f1 = 0;
    __asm__ volatile("mrs %0, fpcr" : "=r"(f0));
    uint64_t cleared = f0 & ~((1ULL << 24) | (1ULL << 19));
    __asm__ volatile("msr fpcr, %0" : : "r"(cleared));
    int16_t src8[128 * 8] = {0}, out2[128 * 2] = {0};
    src8[2] = 1000;
    assert(dm_spatial_render_s16(ctx, out2, src8, 8, 128, 0) == 1);
    __asm__ volatile("mrs %0, fpcr" : "=r"(f1));
    assert(f1 == cleared);
    __asm__ volatile("msr fpcr, %0" : : "r"(f0));

    dm_spatial_dispose(&ctx);
    puts("PASS: w61_spatial");
    return 0;
}
"""
        out = _compile_and_run_darwin(
            "spatial_w61",
            code,
            extra_flags=(
                "-Wno-missing-field-initializers",
                "-fsanitize=address,undefined",
                "-framework", "AudioToolbox",
                "-framework", "CoreAudio",
                "-framework", "CoreFoundation",
                "-lm", "-lpthread",
            ),
        )
        self.assertIn("PASS: w61_spatial", out)

    def test_audio_aout_layout_underrun_gate_and_rt_telem(self) -> None:
        code = r"""
#define NX_DM_GOV_STRONG 1
#include "hle.h"
#include "dm_gov.h"
#ifndef NX_GOV_AUDIO_RT_TELEM
#define NX_GOV_AUDIO_RT_TELEM 1
static _Atomic uint32_t g_rt_load_q8;
static _Atomic uint32_t g_rt_sp_tier;
static inline void dm_gov_note_audio_rt_telemetry(uint8_t load_q8, uint8_t sp_tier, int surr_active) {
    (void)surr_active;
    atomic_store_explicit(&g_rt_load_q8, load_q8, memory_order_relaxed);
    atomic_store_explicit(&g_rt_sp_tier, sp_tier, memory_order_relaxed);
}
static inline uint8_t dm_gov_audio_rt_load_q8(void) {
    return (uint8_t)atomic_load_explicit(&g_rt_load_q8, memory_order_relaxed);
}
#endif

static _Atomic uint64_t g_fake_ns = 1000000ull;
uint64_t g_t0_ns = 0;
uint64_t now_ns(void) { return atomic_fetch_add(&g_fake_ns, 500000ull); }
__thread _Atomic int dm_host_work;
module_t *g_mod; int g_nmod;
module_t *module_of(const void *p) { (void)p; return NULL; }
void objmap_put(const void *g, void *h) { (void)g;(void)h; }
void *objmap_get(const void *g) { (void)g; return NULL; }
void *objmap_del(const void *g) { (void)g; return NULL; }
void hle_bind_system_event(void *g, int ac) { (void)g;(void)ac; }
void hle_signal_system_event(void *g) { (void)g; }
int hle_signal_bound_system_event(void *g) { (void)g; return 1; }
void dm_host_helper_qos(qos_class_t q) { (void)q; }
void dm_audio_device_changed(void) {}
void dm_bigstack_enter(void) {}
void *dm_bigstack_caller(void *lr) { return lr; }

#include "hle_audio.c"
#include <assert.h>
#include <stddef.h>
#include <stdio.h>

int main(void) {
    // 1. 128 B cache-line separation between producer (m/q_tail/rel_head) and consumer (q_head/rel_tail/pos/played_bytes)
    assert(offsetof(aout, m) % 128u == 0u);
    assert(offsetof(aout, q_head) % 128u == 0u);
    assert(offsetof(aout, q_head) - offsetof(aout, m) >= 128u);
    assert(offsetof(aout, q_tail) < offsetof(aout, q_head));
    assert(offsetof(aout, rel_head) < offsetof(aout, q_head));
    assert(offsetof(aout, rel_tail) >= offsetof(aout, q_head));
    assert(offsetof(aout, pos) >= offsetof(aout, q_head));
    assert(offsetof(aout, played_bytes) >= offsetof(aout, q_head));

    // 2. Post-boot underrun gate
    atomic_store(&dm_present_done_ns, 0ull);
    atomic_store(&dm_gov_ctrl_line_.active, 0u);
    atomic_store(&dm_gov_ctrl_line_.evals, 0u);
    assert(audio_underrun_post_boot() == 0);

    // Loading phase stays gated even with evals > 0
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.evals, 4u);
    atomic_store(&dm_gov_ctrl_line_.phase, NX_GOV_PHASE_LOADING_0FPS);
    assert(audio_underrun_post_boot() == 0);

    // Steady gameplay allows underrun notification
    atomic_store(&dm_gov_ctrl_line_.phase, NX_GOV_PHASE_STEADY_3D);
    assert(audio_underrun_post_boot() == 1);

    // Present completed allows underrun notification even in cold sleep
    atomic_store(&dm_gov_ctrl_line_.active, 0u);
    atomic_store(&dm_gov_ctrl_line_.evals, 0u);
    atomic_store(&dm_present_done_ns, 42000000ull);
    assert(audio_underrun_post_boot() == 1);

    // 3. au_render measures callback load and publishes EMA + spatial tier
    aout *a = NULL;
    assert(posix_memalign((void **)&a, 128, sizeof *a) == 0 && a != NULL);
    memset(a, 0, sizeof *a);
    a->ch = 2; a->dev_ch = 2; a->mute = 1;
    atomic_store(&a->hold_device, 0);
    int16_t pcm[240 * 2] = {0};
    AudioBufferList abl = {1, {{2, sizeof pcm, pcm}}};
    AudioUnitRenderActionFlags fl = 0;
    AudioTimeStamp ts = {0};
    assert(au_render(a, &fl, &ts, 0, 240, &abl) == noErr);
    assert(a->rt_load_ema_pm > 0u);
    assert(dm_gov_audio_rt_load_q8() > 0u);
    free(a);

    puts("PASS: w61_audio");
    return 0;
}
"""
        out = _compile_and_run_darwin(
            "audio_w61",
            code,
            extra_flags=(
                "-Wno-missing-field-initializers",
                "-fsanitize=address,undefined",
                "-framework", "AudioToolbox",
                "-framework", "CoreAudio",
                "-framework", "CoreFoundation",
                "-lm", "-lpthread",
            ),
        )
        self.assertIn("PASS: w61_audio", out)

    def test_zstd_dctx_busy_parked_thread_trim(self) -> None:
        if not (ZSTD_DIR / "zstd.h").is_file():
            self.skipTest("bundled zstd.h not present")
        code = r"""
#define DM_ZSTD 1
#include "dm_zstd.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static _Atomic int g_dctx_freed;
ZSTD_DCtx *ZSTD_createDCtx(void) { return (ZSTD_DCtx *)calloc(1, 64); }
size_t ZSTD_freeDCtx(ZSTD_DCtx *dctx) { if (dctx) { atomic_fetch_add(&g_dctx_freed, 1); free(dctx); } return 0; }
size_t ZSTD_decompress(void *d, size_t dc, const void *s, size_t ss) { (void)d;(void)dc;(void)s;(void)ss; return 0; }
size_t ZSTD_decompressDCtx(ZSTD_DCtx *c, void *d, size_t dc, const void *s, size_t ss) { (void)c;(void)d;(void)dc;(void)s;(void)ss; return 0; }
size_t ZSTD_decompress_usingDDict(ZSTD_DCtx *c, void *d, size_t dc, const void *s, size_t ss, const ZSTD_DDict *dd) { (void)c;(void)d;(void)dc;(void)s;(void)ss;(void)dd; return 0; }
unsigned ZSTD_isError(size_t code) { (void)code; return 0; }
size_t ZSTD_DCtx_reset(ZSTD_DCtx *c, ZSTD_ResetDirective r) { (void)c;(void)r; return 0; }
size_t ZSTD_DCtx_refDDict(ZSTD_DCtx *c, const ZSTD_DDict *d) { (void)c;(void)d; return 0; }
ZSTD_DDict *ZSTD_createDDict(const void *b, size_t s) { (void)b;(void)s; return NULL; }
size_t ZSTD_freeDDict(ZSTD_DDict *d) { (void)d; return 0; }

static _Atomic int g_stage;
static _Atomic(dm_zstd_tls *) g_wt;

static void *worker(void *arg) {
    (void)arg;
    ZSTD_DCtx *ctx = dm_zstd_tls_dctx_acquire();
    assert(ctx != NULL);
    atomic_store_explicit(&g_wt, dm_zstd_tls_get(), memory_order_release);
    atomic_store_explicit(&g_stage, 1, memory_order_release);
    while (atomic_load_explicit(&g_stage, memory_order_acquire) < 2) usleep(500);
    dm_zstd_tls_dctx_release();
    atomic_store_explicit(&g_stage, 3, memory_order_release);
    while (atomic_load_explicit(&g_stage, memory_order_acquire) < 4) usleep(500);
    return NULL;
}

int main(void) {
    pthread_t th;
    assert(pthread_create(&th, NULL, worker, NULL) == 0);
    while (atomic_load_explicit(&g_stage, memory_order_acquire) < 1) usleep(500);
    dm_zstd_tls *wt = atomic_load_explicit(&g_wt, memory_order_acquire);
    assert(wt != NULL);

    // While dctx_busy == 1: dm_zstd_tls_trim_all MUST NOT free t->dctx!
    (void)dm_zstd_tls_trim_all();
    assert(atomic_load(&g_dctx_freed) == 0);
    pthread_mutex_lock(&wt->mu);
    assert(wt->dctx != NULL);
    pthread_mutex_unlock(&wt->mu);

    // Once released on parked thread: dm_zstd_tls_trim_all MUST free t->dctx!
    atomic_store_explicit(&g_stage, 2, memory_order_release);
    while (atomic_load_explicit(&g_stage, memory_order_acquire) < 3) usleep(500);
    size_t freed = dm_zstd_tls_trim_all();
    assert(freed >= 128u * 1024u);
    assert(atomic_load(&g_dctx_freed) == 1);
    pthread_mutex_lock(&wt->mu);
    assert(wt->dctx == NULL);
    pthread_mutex_unlock(&wt->mu);

    atomic_store_explicit(&g_stage, 4, memory_order_release);
    pthread_join(th, NULL);
    puts("PASS: w61_zstd_dctx_trim");
    return 0;
}
"""
        out = _compile_and_run_darwin(
            "zstd_dctx_w61",
            code,
            extra_flags=(f"-I{ZSTD_DIR}", "-fsanitize=address,undefined", "-lpthread"),
        )
        self.assertIn("PASS: w61_zstd_dctx_trim", out)


if __name__ == "__main__":
    unittest.main()
