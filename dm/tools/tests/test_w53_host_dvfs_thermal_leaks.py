"""Wave 53 Track 1 (W53-1) verification suite:
  1. Lock-free 128 B global thermal level (dm.h, dm_spin.h, hle_os.c, front_ios.m, front_mac.m).
  2. Pure-timer FEAT_WFxT wait (dm_wfit_until) & thermal-scaled spin diet (dm_spin.h, hle_thread.c).
  3. Cross-thread frame_wg.c deferred-acquire safety (os_unfair_lock + auto-join).
  4. Native HLE_FORCE memcpy/memmove/memset & Zlib/Gzip/uncompress/LZ4 decompression hijacks (hle.c).
  5. hle_svc.c autorelease pool leak fix, branchless CTZ bit-run scan, and 512 B NEON / weak SME2 guest_zero.
  6. RomFS pressure trim (romfs_image.h, hle_fs.c), movie/codec video leak fixes
     (hle_movie.c, hle_movie_vt.h, hle_codec_video.c), and memstat.m leak fixes.

Runs static invariants on all platforms and compiles + executes native ARM64 Darwin
correctness & microbenchmark harnesses on Apple Silicon Macs.
"""
from pathlib import Path
import gzip
import platform
import re
import subprocess
import tempfile
import unittest
import zlib

REPO = Path(__file__).resolve().parents[3]
HOST = REPO / "dm" / "host"
IOS_SRC = REPO / "dm" / "ios" / "Sources"
THIRD_PARTY = REPO / "dm" / "third_party"

DM_H = HOST / "dm.h"
DM_SPIN_H = HOST / "dm_spin.h"
HLE_OS_C = HOST / "hle_os.c"
HLE_THREAD_C = HOST / "hle_thread.c"
FRAME_WG_C = HOST / "frame_wg.c"
HLE_C = HOST / "hle.c"
HLE_SVC_C = HOST / "hle_svc.c"
HLE_FS_C = HOST / "hle_fs.c"
ROMFS_IMAGE_H = HOST / "romfs_image.h"
HLE_MOVIE_C = HOST / "hle_movie.c"
HLE_MOVIE_VT_H = HOST / "hle_movie_vt.h"
HLE_CODEC_VIDEO_C = HOST / "hle_codec_video.c"
MEMSTAT_M = HOST / "memstat.m"
FRONT_IOS_M = IOS_SRC / "front_ios.m"
FRONT_MAC_M = HOST / "front_mac.m"
THIS_TEST = Path(__file__).resolve()

IS_DARWIN_ARM64 = platform.system() == "Darwin" and platform.machine() == "arm64"


def _make_game_profile_dir(root: Path) -> Path:
    gdir = root / "gen_profile"
    gdir.mkdir(parents=True, exist_ok=True)
    hdr = gdir / "game_profile.h"
    if not hdr.exists():
        subprocess.run(
            ["python3", str(REPO / "dm" / "games" / "game.py"), "header", "01007EF00011E000", str(hdr)],
            check=True,
            capture_output=True,
            text=True,
        )
    return gdir


def _run_c(tmp: Path, name: str, code: str, extra_srcs=(), extra_flags=()):
    src = tmp / f"{name}.c"
    exe = tmp / name
    src.write_text(code, encoding="utf-8")
    gdir = _make_game_profile_dir(tmp)
    cmd = [
        "clang",
        "-O2",
        "-g",
        "-Wall",
        "-Werror",
        "-Wno-unused-function",
        f"-I{HOST}",
        f"-I{gdir}",
        str(src),
        *[str(s) for s in extra_srcs],
        *extra_flags,
        "-o",
        str(exe),
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise AssertionError(
            f"clang failed for {name} (rc={r.returncode}):\nCMD: {' '.join(cmd)}\nSTDOUT:\n{r.stdout}\nSTDERR:\n{r.stderr}"
        )
    run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
    if run.returncode != 0:
        raise AssertionError(
            f"{name} failed (rc={run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}"
        )
    for line in run.stdout.splitlines():
        if line.startswith(("BENCH ", "FRAME_WG ")):
            print(f"\n  [{name}] {line}")
    return run.stdout


class TestW53StaticInvariants(unittest.TestCase):
    OWNED_FILES = (
        DM_H,
        DM_SPIN_H,
        HLE_OS_C,
        HLE_THREAD_C,
        FRAME_WG_C,
        HLE_C,
        HLE_SVC_C,
        HLE_FS_C,
        ROMFS_IMAGE_H,
        HLE_MOVIE_C,
        HLE_MOVIE_VT_H,
        HLE_CODEC_VIDEO_C,
        MEMSTAT_M,
        FRONT_IOS_M,
        FRONT_MAC_M,
        THIS_TEST,
    )

    def test_pure_lf_across_all_16_owned_files(self):
        for p in self.OWNED_FILES:
            self.assertNotIn(b"\r", p.read_bytes(), f"CR byte found in {p}")

    def test_thermal_line_and_wfit_contracts(self):
        dm_h = DM_H.read_text(encoding="utf-8")
        self.assertIn("void dm_thermal_set(int level);", dm_h)

        spin = DM_SPIN_H.read_text(encoding="utf-8")
        self.assertIn("dm_thermal_level_line_ __attribute__((weak))", spin)
        self.assertIn("static inline int dm_thermal_fast(void)", spin)
        self.assertIn("static inline uint64_t dm_spin_scale_thermal(uint64_t ns)", spin)
        self.assertIn("static inline void dm_wfit_until(uint64_t deadline_ticks)", spin)
        self.assertIn(".inst 0xd5031000", spin)

        hle_os = HLE_OS_C.read_text(encoding="utf-8")
        self.assertIn("sizeof(dm_thermal_line_t) == 128", hle_os)
        self.assertIn("_Alignas(128) dm_thermal_line_t dm_thermal_level_line_ = {0};", hle_os)
        self.assertIn("void dm_thermal_set(int level)", hle_os)
        self.assertIn('getenv("DM_HEAT_FORCE")', hle_os)

        ios = FRONT_IOS_M.read_text(encoding="utf-8")
        self.assertIn("void dm_fs_memory_pressure(int level) __attribute__((weak));", ios)
        self.assertIn("UIApplicationDidReceiveMemoryWarningNotification", ios)
        self.assertIn("dm_thermal_set((int)NSProcessInfo.processInfo.thermalState);", ios)
        self.assertIn("if (dm_fs_memory_pressure) dm_fs_memory_pressure(2);", ios)

        mac = FRONT_MAC_M.read_text(encoding="utf-8")
        self.assertIn("dm_thermal_set((int)NSProcessInfo.processInfo.thermalState);", mac)
        self.assertIn("NSProcessInfoThermalStateDidChangeNotification", mac)

    def test_hle_thread_spin_diet_contracts(self):
        src = HLE_THREAD_C.read_text(encoding="utf-8")
        self.assertIn("#define BARRIER_RESCUE_HOT_NS 4000000ull", src)
        self.assertIn("#define NX_DEF_BO_START_NS    250000", src)
        self.assertIn("#define NX_DEF_SPIN_POLL_US   60u", src)
        self.assertIn("#define NX_DEF_PK_START_NS    15000ull", src)
        self.assertIn("dm_spin_scale_thermal((uint64_t)g_hw_spin_us * 1000)", src)
        self.assertIn("dm_spin_scale_thermal(15000ull)", src)
        self.assertIn("dm_wfit_until(dm_cntvctss() + ticks)", src)
        self.assertIn("dm_spin_scale_thermal(25000ull)", src)
        self.assertNotIn("t_sp_wfe", src)

    def test_frame_wg_contracts(self):
        src = FRAME_WG_C.read_text(encoding="utf-8")
        self.assertIn("#include <os/lock.h>", src)
        self.assertIn("os_unfair_lock g_wg_lock", src)
        self.assertIn("OS_WORKGROUP_INTERVAL_DATA_INITIALIZER", src)
        self.assertIn("g_wg_open", src)

    def test_hle_hijacks_and_svc_contracts(self):
        hle = HLE_C.read_text(encoding="utf-8")
        self.assertIn("__attribute__((weak)) void dm_copy_big(", hle)
        for sym in (
            '"memcpy"',
            '"memmove"',
            '"memset"',
            '"_ZN2nn4util14DecompressZlibEPvmPKvmS1_m"',
            '"_ZN2nn4util14DecompressGzipEPvmPKvmS1_m"',
            '"uncompress"',
            '"uncompress2"',
            '"LZ4_decompress_safe"',
            '"LZ4_decompress_safe_partial"',
        ):
            self.assertIn(sym, hle, f"missing HLE_FORCE hijack for {sym}")

        svc = HLE_SVC_C.read_text(encoding="utf-8")
        self.assertIn("extern int dm_sme2_try_enter(void) __attribute__((weak));", svc)
        self.assertIn("extern void dm_sme2_leave(void) __attribute__((weak));", svc)
        self.assertIn("extern void dm_ssve_zero_sparse(void *p, size_t n) __attribute__((weak));", svc)
        m_gft = re.search(r"static void \*guest_file_thread\(.*?\n\}", svc, re.S)
        assert m_gft is not None
        self.assertIn("objc_autoreleasePoolPush()", m_gft.group(0))
        self.assertIn("objc_autoreleasePoolPop(arp)", m_gft.group(0))
        m_gfs = re.search(r"static void guest_file_sweep\(void\) \{.*?\n\}", svc, re.S)
        assert m_gfs is not None
        self.assertNotIn("while (e < 64 && ((a >> e) & 1)) e++;", m_gfs.group(0))
        self.assertIn("__builtin_ctzll(~(a >> b))", m_gfs.group(0))
        m_gz = re.search(r"static void guest_zero\(.*?\n\}", svc, re.S)
        assert m_gz is not None
        self.assertIn("i < 4096; i += 512", m_gz.group(0))
        self.assertIn("dm_ssve_zero_sparse(a, (size_t)n)", m_gz.group(0))

    def test_media_romfs_memstat_leak_fixes(self):
        romfs = ROMFS_IMAGE_H.read_text(encoding="utf-8")
        self.assertIn("static inline size_t romfs_image_trim(romfs_img *m)", romfs)

        fs = HLE_FS_C.read_text(encoding="utf-8")
        self.assertIn("void dm_fs_memory_pressure(int level)", fs)
        self.assertIn("romfs_image_trim(img)", fs)

        movie = HLE_MOVIE_C.read_text(encoding="utf-8")
        m_wk = re.search(r"static void \*md_worker\(.*?\n\}", movie, re.S)
        assert m_wk is not None
        self.assertIn("objc_autoreleasePoolPush()", m_wk.group(0))
        self.assertIn("objc_autoreleasePoolPop(arp)", m_wk.group(0))
        m_pt = re.search(r"static void \*md_pump_thread\(.*?\n\}", movie, re.S)
        assert m_pt is not None
        self.assertIn("objc_autoreleasePoolPush()", m_pt.group(0))
        self.assertIn("objc_autoreleasePoolPop(arp)", m_pt.group(0))
        m_rst = re.search(r"static void md_reset\(.*?\n\}", movie, re.S)
        assert m_rst is not None
        self.assertIn("free(d->out[i].frm);", m_rst.group(0))
        self.assertIn("free(d->bgra);", m_rst.group(0))

        vt = HLE_MOVIE_VT_H.read_text(encoding="utf-8")
        self.assertIn("MOVIE_VT_HISTORY_MAX = 256", vt)
        self.assertIn("movie_vt_history_push", vt)

        cv = HLE_CODEC_VIDEO_C.read_text(encoding="utf-8")
        self.assertIn("cv_pool *last_pool;", cv)
        self.assertIn("objc_autoreleasePoolPush()", cv)
        self.assertIn("objc_autoreleasePoolPop(arp)", cv)
        m_dr = re.search(r"static void drain\(.*?\n\}", cv, re.S)
        assert m_dr is not None
        self.assertIn("b->pool->native", m_dr.group(0))
        m_cr = re.search(r"static Result cv_dec_reset\(.*?\n\}", cv, re.S)
        assert m_cr is not None
        self.assertIn("d->last_pool", m_cr.group(0))

        ms = MEMSTAT_M.read_text(encoding="utf-8")
        m_ms_th = re.search(r"static void \*memstat_thread\(.*?\n\}", ms, re.S)
        assert m_ms_th is not None
        self.assertIn("free(p); return NULL;", m_ms_th.group(0))
        m_tc_th = re.search(r"static void \*thrcpu_thread\(.*?\n\}", ms, re.S)
        assert m_tc_th is not None
        self.assertIn("free(p);", m_tc_th.group(0))
        m_ms_st = re.search(r"static void memstat_start\(.*?\n\}", ms, re.S)
        assert m_ms_st is not None
        self.assertIn("if (!path) path = strdup(p);", m_ms_st.group(0))
        m_tc_st = re.search(r"static void thrcpu_start\(.*?\n\}", ms, re.S)
        assert m_tc_st is not None
        self.assertIn("if (!spec) spec = strdup(p);", m_tc_st.group(0))


@unittest.skipUnless(IS_DARWIN_ARM64, "native ARM64 Darwin harness runs on Apple Silicon macOS")
class TestW53NativeDarwin(unittest.TestCase):
    def test_thermal_wfit_and_spin_diet(self):
        code = r'''
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <pthread.h>
#include "dm.h"
#include "dm_spin.h"
#include "hle_thread.c"

module_t *g_mod;
int g_nmod;
pthread_key_t g_keytls, g_keytlr, g_keygate;
int dm_sdk_ounce(void) { return 0; }
int dm_sdk_modules(module_t **out, int max) { (void)out; (void)max; return 0; }
void *module_sym(module_t *m, const char *n) { (void)m; (void)n; return NULL; }
void crash_watch_frame(void) {}
void dm_condvar_wake_all(void) {}
uint64_t svc_dispatch(int n, uint64_t *r, uint64_t a) { (void)n; (void)r; (void)a; return 0; }

int main(void) {
    // 1. Lock-free 128 B thermal line + DM_HEAT_FORCE parsing + clamping
    unsetenv("DM_HEAT_FORCE");
    dm_thermal_set(-5); assert(dm_thermal_fast() == 0);
    dm_thermal_set(0);  assert(dm_thermal_fast() == 0 && dm_spin_scale_thermal(16000) == 16000);
    dm_thermal_set(1);  assert(dm_thermal_fast() == 1 && dm_spin_scale_thermal(16000) == 4000);
    dm_thermal_set(2);  assert(dm_thermal_fast() == 2 && dm_spin_scale_thermal(16000) == 0);
    dm_thermal_set(3);  assert(dm_thermal_fast() == 3 && dm_spin_scale_thermal(16000) == 0);
    dm_thermal_set(99); assert(dm_thermal_fast() == 3);
    setenv("DM_HEAT_FORCE", "2", 1);
    dm_thermal_set(0);  assert(dm_thermal_fast() == 2);
    setenv("DM_HEAT_FORCE", "1:0,3:0", 1);
    dm_thermal_set(0);  assert(dm_thermal_fast() == 3);
    unsetenv("DM_HEAT_FORCE");
    dm_thermal_set(0);  assert(dm_thermal_fast() == 0);

    // 2. dm_wfit_until pure-timer wait (no SIGILL, accurate 15 us wait)
    uint64_t ticks15 = dm_cnt_ticks(15000);
    uint64_t sum_ns = 0;
    const int NW = 64;
    for (int i = 0; i < NW; i++) {
        uint64_t t0 = now_ns();
        uint64_t c0 = dm_cntvct();
        dm_wfit_until(c0 + ticks15);
        uint64_t dt = now_ns() - t0;
        assert(dt >= 14000);
        sum_ns += dt;
    }
    printf("BENCH dm_wfit_until_15us_avg_ns=%.1f\n", (double)sum_ns / NW);

    // 3. sleep_precise under Nominal / Fair / Serious (0 early wakes beyond SP_NEAR_NS)
    svc_thread_main_init();
    for (int th = 0; th <= 2; th++) {
        dm_thermal_set(th);
        int early = 0;
        for (int i = 0; i < 16; i++) {
            uint64_t t0 = now_ns(), dl = t0 + 400000ull;
            sleep_precise(dl);
            if (now_ns() + SP_NEAR_NS < dl) early++;
        }
        assert(early == 0);
    }
    dm_thermal_set(0);

    // 4. Spin diet defaults and thermal scaling in dm_spin_wait
    yield_spin_init();
    assert(g_bo_start == 250000);
    assert(g_spin_poll_ns == 60000);
    assert(atomic_load(&g_pk_start) == 15000);

    thr_t *me = thr_self();
    assert(me != NULL);
    // Nominal: at 30 us (< 60 us), no yield yet; at 70 us (>= 60 us), yields
    uint64_t y0 = me->nyield;
    me->srun_svc = me->nsvc; me->srun_t0 = now_ns() - 30000; me->spin_ret = now_ns(); me->srun_n = 0;
    dm_spin_wait(0, 1);
    assert(me->nyield == y0);
    me->srun_t0 = now_ns() - 70000; me->spin_ret = now_ns();
    dm_spin_wait(0, 1);
    assert(me->nyield == y0 + 1);

    // Fair: poll_ns scales 4x down to 15 us -> at 20 us yields immediately
    dm_thermal_set(1);
    y0 = me->nyield;
    me->srun_t0 = now_ns() - 20000; me->spin_ret = now_ns();
    dm_spin_wait(0, 1);
    assert(me->nyield == y0 + 1);

    // Serious: poll_ns scales to 0 -> parks immediately
    dm_thermal_set(2);
    uint64_t p0 = me->npark;
    y0 = me->nyield;
    me->srun_t0 = now_ns(); me->spin_ret = now_ns();
    dm_spin_wait(0, 1);
    assert(me->nyield == y0 + 1 && me->npark == p0 + 1);
    dm_thermal_set(0);
    puts("PASS: thermal_wfit_and_spin_diet");
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as td:
            out = _run_c(
                Path(td),
                "t_w53_thermal",
                code,
                extra_srcs=(HOST / "hle_os.c", HOST / "tests" / "t_condvar_stub.c"),
                extra_flags=("-DDM_TEST_GUEST_CLOCK", "-DNX_TEST_A20_SPIN_DEFAULTS=1", "-lpthread"),
            )
            self.assertIn("PASS: thermal_wfit_and_spin_diet", out)
            self.assertIn("BENCH dm_wfit_until_15us_avg_ns=", out)

    def test_frame_wg_cross_thread_defer_safety(self):
        code = r'''
#include <assert.h>
#include <stdio.h>
#include <pthread.h>
#include <dispatch/dispatch.h>
#include <unistd.h>
#include "frame_wg.c"

static dispatch_semaphore_t s_started, s_settled;

static void *thread_b_defer_settle(void *arg) {
    (void)arg;
    pthread_setname_np("Render Thread Defer");
    // Explicit join matching W53-4 acq_defer_settle: joined settling thread finishes/starts across threads with 0 skips
    assert(dm_frame_wg_join("Render Thread Defer") == 0);
    for (int f = 0; f < 40; f++) {
        dispatch_semaphore_wait(s_started, DISPATCH_TIME_FOREVER);
        dm_frame_wg_end();
        dm_frame_wg_begin(16666667ull);
        dm_frame_wg_end();
        dispatch_semaphore_signal(s_settled);
    }
    return NULL;
}

static void *thread_c_outsider(void *arg) {
    (void)arg;
    // Unjoined outsider must skip instead of crashing or auto-joining (t_framewg contract)
    dm_frame_wg_begin(16666667ull);
    dm_frame_wg_end();
    return NULL;
}

int main(void) {
    s_started = dispatch_semaphore_create(0);
    s_settled = dispatch_semaphore_create(0);
    pthread_t tb, tc;
    assert(pthread_create(&tb, NULL, thread_b_defer_settle, NULL) == 0);
    assert(dm_frame_wg_join("0x1001 main thread") == 0);
    for (int f = 0; f < 40; f++) {
        dm_frame_wg_begin(16666667ull);
        dispatch_semaphore_signal(s_started);
        dispatch_semaphore_wait(s_settled, DISPATCH_TIME_FOREVER);
    }
    pthread_join(tb, NULL);
    dm_frame_wg_counts c;
    dm_frame_wg_counts_read(&c);
    printf("FRAME_WG started=%llu finished=%llu skipped=%llu start_err=%llu finish_err=%llu\n",
           (unsigned long long)c.started, (unsigned long long)c.finished,
           (unsigned long long)c.skipped, (unsigned long long)c.start_err, (unsigned long long)c.finish_err);
    assert(c.started == 80 && c.finished == 80);
    assert(c.skipped == 0 && c.start_err == 0 && c.finish_err == 0);
    assert(pthread_create(&tc, NULL, thread_c_outsider, NULL) == 0);
    pthread_join(tc, NULL);
    dm_frame_wg_counts_read(&c);
    assert(c.skipped == 1 && c.start_err == 0 && c.finish_err == 0);
    puts("PASS: frame_wg_cross_thread_defer");
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as td:
            out = _run_c(Path(td), "t_w53_framewg", code, extra_flags=("-framework", "AudioToolbox", "-lpthread"))
            self.assertIn("PASS: frame_wg_cross_thread_defer", out)

    def test_hle_memcpy_zlib_lz4_hijacks(self):
        # Generate real zlib & gzip streams in Python to validate bit-exact decompression in C
        raw = bytes(((i * 31 + (i >> 3)) & 0xFF) if (i % 17 < 5) else (0x41 + (i % 7)) for i in range(128 * 1024))
        z_data = zlib.compress(raw, 6)
        gz_data = gzip.compress(raw, compresslevel=6)

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            (tmp / "raw.bin").write_bytes(raw)
            (tmp / "z.bin").write_bytes(z_data)
            (tmp / "gz.bin").write_bytes(gz_data)

            code = rf'''
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdatomic.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#include <mach/mach_time.h>
#include <zlib.h>
#include "hle.h"

struct dm_flags g_flag;
uint64_t g_t0_ns;
module_t *g_mod;
int g_nmod;
pthread_key_t g_key18, g_keytls, g_keytlr, g_keygate;
__thread _Atomic int dm_host_work;
uint64_t unimpl_stubs[4096];
uint64_t now_ns(void) {{ return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }}
uint64_t guest_ticks(void) {{ return 0; }}
void guest_clock_read_wait(void) {{}}
int dm_sdk_ounce(void) {{ return 0; }}
void *hlecount_wrap(const char *k, const char *n, void *fn) {{ (void)k; (void)n; return fn; }}
void thr_svc_enter(uint64_t *r, uint64_t a) {{ (void)r; (void)a; }}
void thr_svc_leave(void) {{}}
void dm_spin_wait(uint64_t r, uint64_t a) {{ (void)r; (void)a; }}
uint64_t svc_dispatch(int n, uint64_t *r, uint64_t a) {{ (void)n; (void)r; (void)a; return 0; }}

static _Atomic uint64_t g_prep_calls, g_copy_big_calls;
void dm_guest_write_prepare(void *addr, size_t len) {{ (void)addr; (void)len; atomic_fetch_add(&g_prep_calls, 1); }}
void dm_copy_big(void *dst, const void *src, size_t n, int site) {{
    assert(site == 5);
    atomic_fetch_add(&g_copy_big_calls, 1);
    memcpy(dst, src, n);
}}

static void *swforce_lookup(const char *name) {{
    unsigned long bytes = 0;
    const hle_force_ent *e = (const hle_force_ent *)getsectiondata(&_mh_execute_header, "__DATA", "swforce", &bytes);
    assert(e != NULL);
    for (size_t i = 0; i < bytes / sizeof *e; i++)
        if (e[i].name && strcmp(e[i].name, name) == 0) return e[i].fn;
    return NULL;
}}

static uint8_t *slurp(const char *path, size_t *out_n) {{
    FILE *f = fopen(path, "rb");
    assert(f);
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    assert(sz >= 0);
    fseek(f, 0, SEEK_SET);
    uint8_t *b = malloc((size_t)sz + 1);
    assert(b && fread(b, 1, (size_t)sz, f) == (size_t)sz);
    fclose(f);
    *out_n = (size_t)sz;
    return b;
}}

// Minimal exact LZ4 block encoder for deterministic round-trip & microbenchmark verification
static int lz4_encode_test(const uint8_t *src, int src_len, uint8_t *dst, int dst_cap) {{
    uint8_t *op = dst, *oend = dst + dst_cap;
    int anchor = 0, ip = 0;
    int ht[4096];
    memset(ht, -1, sizeof ht);
    while (ip + 12 < src_len) {{
        uint32_t v;
        memcpy(&v, src + ip, 4);
        uint32_t h = (v * 2654435761u) >> 20;
        int ref = ht[h];
        ht[h] = ip;
        if (ref >= 0 && ip - ref <= 65535 && ip - ref > 0 && memcmp(src + ref, src + ip, 4) == 0) {{
            int mlen = 4;
            while (ip + mlen < src_len - 5 && src[ref + mlen] == src[ip + mlen]) mlen++;
            int lit = ip - anchor;
            int off = ip - ref;
            int mc = mlen - 4;
            assert(op + 1 + lit / 255 + 1 + lit + 2 + mc / 255 + 1 <= oend);
            *op++ = (uint8_t)(((lit >= 15 ? 15 : lit) << 4) | (mc >= 15 ? 15 : mc));
            if (lit >= 15) {{ int r = lit - 15; while (r >= 255) {{ *op++ = 255; r -= 255; }} *op++ = (uint8_t)r; }}
            memcpy(op, src + anchor, (size_t)lit); op += lit;
            *op++ = (uint8_t)(off & 0xff); *op++ = (uint8_t)((off >> 8) & 0xff);
            if (mc >= 15) {{ int r = mc - 15; while (r >= 255) {{ *op++ = 255; r -= 255; }} *op++ = (uint8_t)r; }}
            ip += mlen;
            anchor = ip;
            continue;
        }}
        ip++;
    }}
    int lit = src_len - anchor;
    assert(op + 1 + lit / 255 + 1 + lit <= oend);
    *op++ = (uint8_t)((lit >= 15 ? 15 : lit) << 4);
    if (lit >= 15) {{ int r = lit - 15; while (r >= 255) {{ *op++ = 255; r -= 255; }} *op++ = (uint8_t)r; }}
    memcpy(op, src + anchor, (size_t)lit); op += lit;
    return (int)(op - dst);
}}

int main(void) {{
    void *(*fn_memcpy)(void *, const void *, size_t) = swforce_lookup("memcpy");
    void *(*fn_memmove)(void *, const void *, size_t) = swforce_lookup("memmove");
    void *(*fn_memset)(void *, int, size_t) = swforce_lookup("memset");
    unsigned (*fn_dzlib)(void *, size_t, const void *, size_t, void *, size_t) = swforce_lookup("_ZN2nn4util14DecompressZlibEPvmPKvmS1_m");
    unsigned (*fn_dgzip)(void *, size_t, const void *, size_t, void *, size_t) = swforce_lookup("_ZN2nn4util14DecompressGzipEPvmPKvmS1_m");
    int (*fn_uncomp)(Bytef *, uLongf *, const Bytef *, uLong) = swforce_lookup("uncompress");
    int (*fn_uncomp2)(Bytef *, uLongf *, const Bytef *, uLong *) = swforce_lookup("uncompress2");
    int (*fn_lz4)(const char *, char *, int, int) = swforce_lookup("LZ4_decompress_safe");
    int (*fn_lz4p)(const char *, char *, int, int, int) = swforce_lookup("LZ4_decompress_safe_partial");
    assert(fn_memcpy && fn_memmove && fn_memset && fn_dzlib && fn_dgzip && fn_uncomp && fn_uncomp2 && fn_lz4 && fn_lz4p);

    // 1. memcpy / memmove / memset HLE_FORCE_DIRECT
    uint8_t *a = malloc(256 * 1024), *b = malloc(256 * 1024);
    for (size_t i = 0; i < 256 * 1024; i++) a[i] = (uint8_t)(i * 7 + 3);
    assert(fn_memcpy(b, a, 1024) == b && memcmp(a, b, 1024) == 0);
    assert(atomic_load(&g_copy_big_calls) == 0 && atomic_load(&g_prep_calls) == 0);
    assert(fn_memcpy(b, a, 128 * 1024) == b && memcmp(a, b, 128 * 1024) == 0);
    assert(atomic_load(&g_copy_big_calls) == 1 && atomic_load(&g_prep_calls) == 1);
    // Overlapping memmove >= 64 KiB must NOT call dm_copy_big
    memcpy(b, a, 256 * 1024);
    assert(fn_memmove(b + 100, b, 128 * 1024) == b + 100 && memcmp(b + 100, a, 128 * 1024) == 0);
    assert(atomic_load(&g_copy_big_calls) == 1 && atomic_load(&g_prep_calls) == 2);
    // Non-overlapping memmove >= 64 KiB uses dm_copy_big
    assert(fn_memmove(b, a, 128 * 1024) == b && memcmp(b, a, 128 * 1024) == 0);
    assert(atomic_load(&g_copy_big_calls) == 2 && atomic_load(&g_prep_calls) == 3);
    // memset >= 64 KiB calls dm_guest_write_prepare
    assert(fn_memset(b, 0x5A, 128 * 1024) == b && b[0] == 0x5A && b[128 * 1024 - 1] == 0x5A);
    assert(atomic_load(&g_prep_calls) == 4);

    // 2. nn::util::DecompressZlib / DecompressGzip / uncompress / uncompress2 (via HLE_FORCE_BIG stubs!)
    size_t raw_n = 0, z_n = 0, gz_n = 0;
    uint8_t *raw = slurp("{tmp / 'raw.bin'}", &raw_n);
    uint8_t *zbuf = slurp("{tmp / 'z.bin'}", &z_n);
    uint8_t *gzbuf = slurp("{tmp / 'gz.bin'}", &gz_n);
    uint8_t *out = calloc(1, raw_n + 64);

    assert(fn_dzlib(out, raw_n, zbuf, z_n, NULL, 0) == 1);
    assert(memcmp(out, raw, raw_n) == 0);
    assert(fn_dzlib(out, raw_n - 1, zbuf, z_n, NULL, 0) == 0);
    assert(fn_dzlib(out, raw_n, zbuf, z_n / 2, NULL, 0) == 0);

    memset(out, 0, raw_n);
    assert(fn_dgzip(out, raw_n, gzbuf, gz_n, NULL, 0) == 1);
    assert(memcmp(out, raw, raw_n) == 0);
    assert(fn_dgzip(out, raw_n - 1, gzbuf, gz_n, NULL, 0) == 0);

    memset(out, 0, raw_n);
    uLongf dlen = (uLongf)raw_n;
    assert(fn_uncomp(out, &dlen, zbuf, (uLong)z_n) == Z_OK && dlen == raw_n && memcmp(out, raw, raw_n) == 0);

    memset(out, 0, raw_n);
    dlen = (uLongf)raw_n;
    uLong slen = (uLong)z_n;
    assert(fn_uncomp2(out, &dlen, zbuf, &slen) == Z_OK && dlen == raw_n && slen == z_n && memcmp(out, raw, raw_n) == 0);

    // 3. LZ4_decompress_safe & LZ4_decompress_safe_partial edge cases
    char ztok[1] = {{0}};
    assert(fn_lz4(ztok, (char *)out, 1, (int)raw_n) == 0);
    assert(fn_lz4(ztok, (char *)out, 0, (int)raw_n) < 0);
    uint8_t bad_off0[] = {{0x10, 'A', 0x00, 0x00}};
    assert(fn_lz4((const char *)bad_off0, (char *)out, sizeof bad_off0, 64) < 0);
    uint8_t bad_oob[] = {{0x10, 'A', 0x05, 0x00}};
    assert(fn_lz4((const char *)bad_oob, (char *)out, sizeof bad_oob, 64) < 0);
    for (int off = 1; off <= 32; off++) {{
        uint8_t pat[1024];
        for (int i = 0; i < off; i++) pat[i] = (uint8_t)('a' + i);
        for (int i = off; i < 512; i++) pat[i] = pat[i - off];
        uint8_t enc[2048];
        int clen = lz4_encode_test(pat, 512, enc, sizeof enc);
        memset(out, 0, 512);
        int d = fn_lz4((const char *)enc, (char *)out, clen, 512);
        assert(d == 512 && memcmp(out, pat, 512) == 0);
        assert(fn_lz4((const char *)enc, (char *)out, clen, 200) < 0);
        memset(out, 0xCC, 512);
        int dp = fn_lz4p((const char *)enc, (char *)out, clen, 137, 512);
        assert(dp == 137 && memcmp(out, pat, 137) == 0 && out[137] == 0xCC);
    }}

    // 4. Round-trip & microbenchmark on 128 KiB payload
    uint8_t *lz4_enc = malloc(raw_n + 65536);
    int lz4_n = lz4_encode_test(raw, (int)raw_n, lz4_enc, (int)(raw_n + 65536));
    memset(out, 0, raw_n);
    assert(fn_lz4((const char *)lz4_enc, (char *)out, lz4_n, (int)raw_n) == (int)raw_n);
    assert(memcmp(out, raw, raw_n) == 0);

    uint64_t t0 = now_ns();
    for (int i = 0; i < 64; i++) assert(fn_dzlib(out, raw_n, zbuf, z_n, NULL, 0) == 1);
    uint64_t dt_z = now_ns() - t0;

    t0 = now_ns();
    for (int i = 0; i < 256; i++) assert(fn_lz4((const char *)lz4_enc, (char *)out, lz4_n, (int)raw_n) == (int)raw_n);
    uint64_t dt_lz4 = now_ns() - t0;

    printf("BENCH zlib_decompress_MBps=%.1f lz4_decompress_MBps=%.1f\n",
           ((double)raw_n * 64.0) / ((double)dt_z / 1e3),
           ((double)raw_n * 256.0) / ((double)dt_lz4 / 1e3));

    free(lz4_enc); free(out); free(raw); free(zbuf); free(gzbuf); free(a); free(b);
    puts("PASS: hle_memcpy_zlib_lz4_hijacks");
    return 0;
}}
'''
            out = _run_c(tmp, "t_w53_hle", code, extra_srcs=(HLE_C,), extra_flags=("-lpthread",))
            self.assertIn("PASS: hle_memcpy_zlib_lz4_hijacks", out)
            self.assertIn("BENCH zlib_decompress_MBps=", out)

    def test_hle_svc_ctz_and_guest_zero(self):
        code = r'''
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <sys/mman.h>
#include <mach/mach_time.h>
#include "hle_svc.c"

struct dm_flags g_flag;
uint64_t g_t0_ns;
module_t *g_mod;
int g_nmod;
pthread_key_t g_key18, g_keytls, g_keytlr, g_keygate;
__thread _Atomic int dm_host_work;
uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
uint64_t guest_ns(void) { return now_ns(); }
uint64_t guest_ticks(void) { return 0; }
int dm_sdk_ounce(void) { return 0; }
void guest_clock_read_wait(void) {}
uint64_t dm_entropy64(void) { return 0; }
void dm_guest_write_prepare(void *a, size_t n) { (void)a; (void)n; }
void hlecount_svc(int num) { (void)num; }
int thr_limit_used(void) { return 0; }
int dm_ue_heap_owns(uint64_t a, uint64_t n) { (void)a; (void)n; return 0; }
void gate_obs_set(int id, void (*fn)(uint64_t *, int)) { (void)id; (void)fn; }
module_t *module_of(const void *p) { (void)p; return NULL; }
int svc_thread(int n, uint64_t *r) { (void)n; (void)r; return 0; }
uint64_t svc_sf(int n, uint64_t *r) { (void)n; (void)r; return 0; }
void dm_backtrace(uint64_t fp) { (void)fp; }

extern int g_sme2_enable, g_sme2_enters, g_sme2_leaves, g_ssve_zeros;

static unsigned ctz_run_end(uint64_t a, unsigned *b_out) {
    unsigned b = (unsigned)__builtin_ctzll(a);
    unsigned run = (a >> b) == ~UINT64_C(0) ? 64u - b : (unsigned)__builtin_ctzll(~(a >> b));
    *b_out = b;
    return b + run;
}

int main(void) {
    // 1. Branchless CTZ bit-run exhaustively verified against serial loop
    const uint64_t pats[] = {
        1ull, 1ull << 63, ~0ull, 0xfull << 60, 0x5555555555555555ull,
        0xaaaaaaaaaaaaaaaaull, 0x00ff00ff00ff00ffull, 0xff000000000000ffull,
        0x0000ffff00000000ull, 0x8000000000000001ull, 0x7fffffffffffffffull,
    };
    for (size_t i = 0; i < sizeof pats / sizeof *pats; i++) {
        uint64_t w1 = pats[i], w2 = pats[i];
        while (w1) {
            unsigned b1 = 0, e1 = ctz_run_end(w1, &b1);
            unsigned b2 = (unsigned)__builtin_ctzll(w2), e2 = b2;
            while (e2 < 64 && ((w2 >> e2) & 1)) e2++;
            assert(b1 == b2 && e1 == e2);
            uint64_t m = (e1 == 64 ? ~UINT64_C(0) : ((UINT64_C(1) << e1) - 1)) & (~UINT64_C(0) << b1);
            w1 &= ~m; w2 &= ~m;
        }
        assert(w2 == 0);
    }

    // 2. guest_zero preserves clean pages (verified with PROT_READ mapping!) and zeroes dirty pages
    size_t sz = 16 * 1024;
    uint8_t *ro_zero = mmap(NULL, sz, PROT_READ, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(ro_zero != MAP_FAILED);
    g_sme2_enable = 0;
    guest_zero(ro_zero, sz);   // must NOT write to PROT_READ clean pages (would SIGBUS/SIGSEGV!)
    munmap(ro_zero, sz);

    // Dirty byte at edge offsets within 512 B NEON batches
    uint8_t *rw = mmap(NULL, 64 * 1024, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(rw != MAP_FAILED);
    const size_t offs[] = {0, 1, 63, 64, 511, 512, 1023, 2048, 4095};
    for (size_t i = 0; i < sizeof offs / sizeof *offs; i++) {
        rw[offs[i]] = 0xAB;
        guest_zero(rw, 4096);
        for (size_t k = 0; k < 4096; k++) assert(rw[k] == 0);
    }

    // 3. Weak SME2 dispatch on >= 16 KiB 4 KiB-aligned spans
    memset(rw, 0x77, 32 * 1024);
    g_sme2_enable = 1;
    guest_zero(rw, 32 * 1024);
    assert(g_sme2_enters == 1 && g_sme2_leaves == 1 && g_ssve_zeros == 1);
    for (size_t k = 0; k < 32 * 1024; k++) assert(rw[k] == 0);
    // < 16 KiB does not enter SME2
    rw[100] = 0x33;
    guest_zero(rw, 8192);
    assert(g_sme2_enters == 1 && rw[100] == 0);
    munmap(rw, 64 * 1024);

    // 4. Microbenchmark: 16 MiB clean scan via 512 B batched NEON guest_zero
    size_t bsz = 16u << 20;
    uint8_t *buf = mmap(NULL, bsz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(buf != MAP_FAILED);
    memset(buf, 0, bsz);   // fault in zero pages
    g_sme2_enable = 0;
    uint64_t t0 = now_ns();
    for (int i = 0; i < 16; i++) guest_zero(buf, bsz);
    uint64_t dt_clean = now_ns() - t0;
    printf("BENCH guest_zero_512B_clean_GBps=%.2f\n", ((double)bsz * 16.0) / (double)dt_clean);
    munmap(buf, bsz);

    puts("PASS: hle_svc_ctz_and_guest_zero");
    return 0;
}
'''
        sme2_stub = r'''
#include <stddef.h>
#include <string.h>
int g_sme2_enable, g_sme2_enters, g_sme2_leaves, g_ssve_zeros;
int dm_sme2_try_enter(void) {
    if (!g_sme2_enable) return 0;
    g_sme2_enters++;
    return 1;
}
void dm_sme2_leave(void) { g_sme2_leaves++; }
void dm_ssve_zero_sparse(void *p, size_t n) {
    g_ssve_zeros++;
    memset(p, 0, n);
}
'''
        with tempfile.TemporaryDirectory() as td:
            sme2_c = Path(td) / "sme2_strong.c"
            sme2_c.write_text(sme2_stub, encoding="utf-8")
            out = _run_c(
                Path(td),
                "t_w53_svc",
                code,
                extra_srcs=(sme2_c,),
                extra_flags=("-framework", "CoreFoundation", "-lpthread"),
            )
            self.assertIn("PASS: hle_svc_ctz_and_guest_zero", out)
            self.assertIn("BENCH guest_zero_512B_clean_GBps=", out)

    def test_romfs_trim_and_vt_history_cap(self):
        code = r'''
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <VideoToolbox/VideoToolbox.h>
#include "dm.h"
#include "romfs_image.h"
#include "hle_movie_vt.h"

void movie_vt_cancel(movie_vt_control *c) { if (c) c->cancelled = 1; }
void movie_vt_continue(movie_vt_control *c) { if (c) c->cancelled = 0; }
int movie_vt_wait(movie_vt_control *c) { (void)c; return 1; }
int movie_vt_wait_unavailable(movie_vt_control *c) { (void)c; return 0; }

int main(void) {
    // 1. romfs_image_trim frees cache_slab, zcache ways, and zblk_cache ends under locks
    romfs_img *m = NULL;
    assert(posix_memalign((void **)&m, 128, sizeof *m) == 0 && m);
    memset(m, 0, sizeof *m);
    m->fd = -1;
    assert(pthread_mutex_init(&m->cache_mu, NULL) == 0); m->cache_mu_init = 1;
    assert(pthread_mutex_init(&m->zblk_mu, NULL) == 0); m->zblk_mu_init = 1;
    for (int b = 0; b < ROMFS_ZCACHE_BUCKETS; b++) {
        assert(pthread_mutex_init(&m->zcache[b].mu, NULL) == 0);
        m->zcache[b].mu_init = 1;
    }
    m->cache_slab = malloc((size_t)ROMFS_CACHE_WAYS * (size_t)ROMFS_CACHE_BLK);
    assert(m->cache_slab);
    for (int b = 0; b < ROMFS_ZCACHE_BUCKETS; b++) {
        uint8_t *blk = malloc(16384);
        assert(blk);
        romfs_zcache_put(m, (uint64_t)(b + 1) << 12, (uint32_t)b, &blk, 16384, 16384);
        assert(blk == NULL);
    }
    m->zblk_cache[0].ends = calloc(64, sizeof(uint64_t));
    m->zblk_cache[0].nblk = 64;
    size_t freed = romfs_image_trim(m);
    assert(freed >= (size_t)ROMFS_CACHE_WAYS * ROMFS_CACHE_BLK + (size_t)ROMFS_ZCACHE_BUCKETS * 16384 + 64 * sizeof(uint64_t));
    assert(m->cache_slab == NULL);
    assert(m->zblk_cache[0].ends == NULL);
    for (int b = 0; b < ROMFS_ZCACHE_BUCKETS; b++)
        for (int w = 0; w < ROMFS_ZCACHE_WAYS; w++)
            assert(m->zcache[b].ways[w].data == NULL);
    assert(romfs_image_trim(m) == 0);
    for (int b = 0; b < ROMFS_ZCACHE_BUCKETS; b++) pthread_mutex_destroy(&m->zcache[b].mu);
    pthread_mutex_destroy(&m->zblk_mu);
    pthread_mutex_destroy(&m->cache_mu);
    free(m);

    // 2. movie_vt_history_push caps at MOVIE_VT_HISTORY_MAX (256), preserving samples[0] and releasing evicted samples
    movie_vt_history h = {0};
    h.key = 1;
    CMSampleBufferRef refs[320];
    for (int i = 0; i < 320; i++) {
        CMBlockBufferRef bb = NULL;
        assert(CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, 16, kCFAllocatorDefault, NULL, 0, 16, 0, &bb) == noErr);
        size_t sz = 16;
        assert(CMSampleBufferCreateReady(kCFAllocatorDefault, bb, NULL, 1, 0, NULL, 1, &sz, &refs[i]) == noErr);
        CFRelease(bb);
        movie_vt_history_push(&h, refs[i]);
    }
    assert(h.count == MOVIE_VT_HISTORY_MAX);
    assert(h.samples[0] == refs[0]);          // initial key/param packet preserved
    assert(h.samples[1] == refs[65]);         // oldest 64 non-parameter packets (refs[1..64]) evicted
    assert(h.samples[255] == refs[319]);
    for (int i = 1; i <= 64; i++) assert(CFGetRetainCount(refs[i]) == 1);
    movie_vt_clear(&h);
    assert(h.count == 0 && h.samples == NULL);
    for (int i = 0; i < 320; i++) {
        assert(CFGetRetainCount(refs[i]) == 1);
        CFRelease(refs[i]);
    }

    printf("ROMFS_TRIM_FREED=%zu VT_CAP=%d\n", freed, MOVIE_VT_HISTORY_MAX);
    puts("PASS: romfs_trim_and_vt_history_cap");
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as td:
            out = _run_c(
                Path(td),
                "t_w53_media_romfs",
                code,
                extra_srcs=(THIRD_PARTY / "zstd" / "zstddeclib.c",),
                extra_flags=(
                    "-DDM_ZSTD=1",
                    f"-I{THIRD_PARTY / 'zstd'}",
                    "-framework",
                    "CoreFoundation",
                    "-framework",
                    "CoreMedia",
                    "-framework",
                    "VideoToolbox",
                    "-lpthread",
                ),
            )
            self.assertIn("PASS: romfs_trim_and_vt_history_cap", out)


if __name__ == "__main__":
    unittest.main()
