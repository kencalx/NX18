"""Bowser Phase 13 verification suite: static contracts, -O2 + line128, ASan+UBSan, and TSan."""
from __future__ import annotations

import importlib.util
import os
import platform
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
DM_GOV_H = HOST_DIR / "dm_gov.h"
HLE_GOV_C = HOST_DIR / "hle_gov.c"
HLE_LIFECYCLE_C = HOST_DIR / "hle_lifecycle.c"
C_TEST = HOST_DIR / "tests" / "test_bowser_phase13.c"
THIS_TEST = Path(__file__).resolve()
LINE128_PY = HOST_DIR / "tests" / "line128.py"

OWNED_FILES = (
    DM_GOV_H,
    HLE_GOV_C,
    HLE_LIFECYCLE_C,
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


class TestBowserPhase13Static(unittest.TestCase):
    def test_pure_lf_and_zero_new_dm_switches(self) -> None:
        for path in OWNED_FILES:
            data = path.read_bytes()
            self.assertNotIn(b"\r", data, f"CR found in {path}")
        for path in (DM_GOV_H, HLE_GOV_C, C_TEST):
            txt = path.read_text(encoding="utf-8")
            hits = re.findall(r'["\'](DM_[A-Z0-9_]*[A-Z0-9])=?["\']', txt)
            self.assertEqual(hits, [], f"Unexpected DM_* switch in {path}: {hits}")

    def test_line128_zero_unpadded_shared_globals(self) -> None:
        mod = _load_mod("line128_bp13", LINE128_PY)
        files = [DM_GOV_H, HLE_GOV_C]
        dm_names = mod.declared(files)
        unpadded = mod.declared_shared(files, dm_names)
        self.assertEqual(unpadded, {}, f"unpadded top-level shared globals: {unpadded}")

    def test_phase13_source_contracts(self) -> None:
        gov_h = DM_GOV_H.read_text(encoding="utf-8")
        gov_c = HLE_GOV_C.read_text(encoding="utf-8")
        self.assertIn("#define NX_GOV_PHASE13_API", gov_h)
        self.assertIn("present_margin_min_us", gov_h)
        self.assertIn("present_margin_gen", gov_h)
        self.assertIn("NX_GOV_CACHE_NORM_EPOCH", gov_c)
        self.assertIn("gov_project_ctx_ball", gov_c)
        self.assertIn("[bowser-win]", gov_c)
        self.assertIn("fire_gpu_trim_tier", gov_c)
        self.assertIn("fire_trim_tier", gov_c)
        self.assertIn("rt_fps_distress", gov_c)
        self.assertIn("(c == 8 || c == 9) ? 0.26f : 0.08f", gov_c)
        # Ensure dm_gov_tick_250ms never calls blocking nvn_hyper_gov_ane_poll(
        tick_fn = gov_c[gov_c.index("void dm_gov_tick_250ms("):]
        self.assertNotIn("nvn_hyper_gov_ane_poll(", tick_fn)


@unittest.skipUnless(IS_DARWIN, "macOS clang/ASan/TSan/line128 runtime checks require Darwin")
class TestBowserPhase13Runtime(unittest.TestCase):
    def _build_and_run(self, extra_flags: tuple[str, ...], check_line128: bool = False) -> None:
        with tempfile.TemporaryDirectory(prefix="bp13_runtime_") as td_s:
            td = Path(td_s)
            exe = td / "test_bowser_phase13"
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
            self.assertEqual(r_cc.returncode, 0, f"compile failed:\n{r_cc.stderr}")
            env = dict(os.environ)
            env["TMPDIR"] = str(td)
            r_run = subprocess.run([str(exe)], cwd=str(td), env=env, capture_output=True, text=True)
            self.assertEqual(r_run.returncode, 0, f"run failed:\nSTDOUT:\n{r_run.stdout}\nSTDERR:\n{r_run.stderr}")
            self.assertIn("PASS: test_bowser_phase13", r_run.stdout)

            if check_line128:
                mod = _load_mod("line128_bp13_bin", LINE128_PY)
                bad, seen = mod.check(exe, set())
                self.assertEqual(bad, [], f"line128 violations: {bad}")
                self.assertIn("dm_gov_ctrl", seen)
                self.assertIn("dm_gov_telem", seen)

    def test_c_suite_o2_and_line128(self) -> None:
        self._build_and_run(("-O2",), check_line128=True)

    def test_c_suite_asan_ubsan(self) -> None:
        self._build_and_run(("-O1", "-g", "-fsanitize=address,undefined", "-fno-omit-frame-pointer"))

    def test_c_suite_tsan(self) -> None:
        self._build_and_run(("-O1", "-g", "-fsanitize=thread", "-fno-omit-frame-pointer"))


if __name__ == "__main__":
    unittest.main()
