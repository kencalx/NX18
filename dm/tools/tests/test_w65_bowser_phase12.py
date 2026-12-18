"""Wave 65 Track 3 (W65-3): Bowser Phase 12 — Exogenous Audio-Underrun RLS
Isolation & Cool-Device Auto-HDR Step-Aside Hysteresis verification suite.
"""
from __future__ import annotations

import importlib.util
import platform
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
DM_GOV_H = HOST_DIR / "dm_gov.h"
HLE_GOV_C = HOST_DIR / "hle_gov.c"
C_TEST = HOST_DIR / "tests" / "test_w65_bowser_phase12.c"
THIS_TEST = Path(__file__).resolve()
ENV_SWITCHES_PY = REPO / "dm" / "tools" / "env_switches.py"
LINE128_PY = HOST_DIR / "tests" / "line128.py"

OWNED_FILES = (
    DM_GOV_H,
    HLE_GOV_C,
    C_TEST,
    THIS_TEST,
)

IS_DARWIN = platform.system() == "Darwin"


def _load_mod(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class TestW65BowserPhase12Static(unittest.TestCase):
    def test_pure_lf_across_owned_files(self) -> None:
        for path in OWNED_FILES:
            data = path.read_bytes()
            self.assertNotIn(b"\r", data, f"CR byte found in {path}")

    def test_env_switches_check_clean(self) -> None:
        r = subprocess.run(
            [sys.executable, str(ENV_SWITCHES_PY), "--check"],
            cwd=str(REPO),
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, f"env_switches.py --check failed:\n{r.stdout}\n{r.stderr}")

    def test_line128_zero_unpadded_shared_globals(self) -> None:
        mod = _load_mod("line128_w65", LINE128_PY)
        files = [DM_GOV_H, HLE_GOV_C]
        dm_names = mod.declared(files)
        unpadded = mod.declared_shared(files, dm_names)
        self.assertEqual(unpadded, {}, f"unpadded top-level shared globals: {unpadded}")

    def test_phase12_source_contracts(self) -> None:
        gov_h = DM_GOV_H.read_text(encoding="utf-8")
        gov_c = HLE_GOV_C.read_text(encoding="utf-8")
        self.assertIn("Bowser Phase 12", gov_h)
        self.assertIn('_Static_assert(sizeof(dm_gov_ctrl_line_t) == 128', gov_h)
        self.assertIn('_Static_assert(sizeof(dm_gov_telem_line_t) == 128', gov_h)
        self.assertIn("int exog_underrun =", gov_c)
        self.assertIn("int causal_underrun =", gov_c)
        self.assertIn("float ah_soft_margin_ms =", gov_c)
        self.assertIn("gpu_busy < 0.62f", gov_c)
        self.assertIn("? -2.5f", gov_c)


@unittest.skipUnless(IS_DARWIN, "macOS clang/ASan/line128 runtime checks require Darwin")
class TestW65BowserPhase12Runtime(unittest.TestCase):
    def _build_and_run(self, extra_flags: tuple[str, ...], check_line128: bool = False) -> None:
        with tempfile.TemporaryDirectory(prefix="w65_bowser_p12_") as td_s:
            td = Path(td_s)
            exe = td / "test_w65_bowser_phase12"
            cmd = [
                "clang",
                "-std=gnu11",
                "-Wall",
                "-Wextra",
                "-Werror",
                f"-I{HOST_DIR}",
                *extra_flags,
                str(C_TEST),
                str(HLE_GOV_C),
                "-lm",
                "-lpthread",
                "-o",
                str(exe),
            ]
            r_cc = subprocess.run(cmd, cwd=str(REPO), capture_output=True, text=True)
            self.assertEqual(
                r_cc.returncode,
                0,
                f"compile failed ({' '.join(cmd)}):\nSTDOUT:\n{r_cc.stdout}\nSTDERR:\n{r_cc.stderr}",
            )
            r_run = subprocess.run([str(exe)], cwd=str(td), capture_output=True, text=True)
            self.assertEqual(
                r_run.returncode,
                0,
                f"test binary failed:\nSTDOUT:\n{r_run.stdout}\nSTDERR:\n{r_run.stderr}",
            )
            self.assertIn("PASS: test_w65_bowser_phase12", r_run.stdout)

            if check_line128:
                mod = _load_mod("line128_w65_bin", LINE128_PY)
                bad, seen = mod.check(exe, set())
                self.assertEqual(bad, [], f"line128 cache-line violations: {bad}")
                self.assertIn("dm_gov_ctrl", seen)
                self.assertIn("dm_gov_telem", seen)
                r_audit = subprocess.run(
                    [
                        sys.executable,
                        str(LINE128_PY),
                        str(exe),
                        "--audit-shared",
                        "--strict",
                        "--src",
                        str(DM_GOV_H),
                        str(HLE_GOV_C),
                    ],
                    cwd=str(REPO),
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(
                    r_audit.returncode,
                    0,
                    f"line128 --audit-shared --strict failed:\n{r_audit.stdout}\n{r_audit.stderr}",
                )

    def test_c_suite_o2_and_line128(self) -> None:
        self._build_and_run(("-O2",), check_line128=True)

    def test_c_suite_asan_ubsan(self) -> None:
        self._build_and_run(
            ("-O1", "-g", "-fsanitize=address,undefined", "-fno-omit-frame-pointer"),
            check_line128=False,
        )


if __name__ == "__main__":
    unittest.main()
