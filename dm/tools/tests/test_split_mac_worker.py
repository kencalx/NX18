"""Unit tests for dm/tools/split_mac_worker.py (Split-Mac shader worker)."""

from __future__ import annotations

import json
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO_ROOT / "dm/tools"))
sys.path.insert(0, str(REPO_ROOT / "dm/gfx/tools"))

import dmsh_chain  # noqa: E402
import shader_lib  # noqa: E402
import split_mac_worker as worker  # noqa: E402


class TestSafeZipExtraction(unittest.TestCase):
    def test_rejects_path_traversal(self):
        with tempfile.TemporaryDirectory(prefix="nx18-zip-sec-") as td:
            root = Path(td)
            bad_zip = root / "traversal.zip"
            with zipfile.ZipFile(bad_zip, "w") as zf:
                zf.writestr("../escape.txt", "pwned")
            with self.assertRaises(worker.WorkerInputError):
                worker.safe_extract_zip(bad_zip, root / "out")
            self.assertFalse((root / "escape.txt").exists())

    def test_rejects_absolute_path_symlink_and_appledouble(self):
        with tempfile.TemporaryDirectory(prefix="nx18-zip-sec2-") as td:
            root = Path(td)

            abs_zip = root / "abs.zip"
            with zipfile.ZipFile(abs_zip, "w") as zf:
                zf.writestr("/etc/passwd", "nope")
            with self.assertRaises(worker.WorkerInputError):
                worker.safe_extract_zip(abs_zip, root / "out1")

            sym_zip = root / "sym.zip"
            with zipfile.ZipFile(sym_zip, "w") as zf:
                zi = zipfile.ZipInfo("link")
                zi.create_system = 3
                zi.external_attr = (stat.S_IFLNK | 0o777) << 16
                zf.writestr(zi, "/etc/passwd")
            with self.assertRaises(worker.WorkerInputError):
                worker.safe_extract_zip(sym_zip, root / "out2")

            ad_zip = root / "ad.zip"
            with zipfile.ZipFile(ad_zip, "w") as zf:
                zf.writestr("profile/._game.tsv", "detritus")
            with self.assertRaises(worker.WorkerInputError):
                worker.safe_extract_zip(ad_zip, root / "out3")


class TestCompileJobSmoke(unittest.TestCase):
    def test_empty_shader_job_produces_stamped_out_zip(self):
        tid = "0100999900001000"
        chain = dmsh_chain.version()
        with tempfile.TemporaryDirectory(prefix="nx18-compile-smoke-") as td:
            root = Path(td)
            job_zip = root / "shader_job.zip"
            out_zip = root / "shader_out.zip"

            with zipfile.ZipFile(job_zip, "w") as zf:
                zf.writestr("job_meta.json", json.dumps({"title_id": tid, "name": "Smoke Test"}))
                zf.writestr(f"profile/{tid}/game.tsv", f"title_id\t{tid}\nprogram_id\t{tid}\nname\tSmoke Test\nmodules\tmain\n")
                zf.writestr(f"profile/{tid}/shader_map.tsv", "# empty shader map\n")
                zf.writestr(f"profile/{tid}/shader_facts.tsv", "")
                zf.writestr(f"profile/{tid}/shader_pairs.tsv", "")

            r = subprocess.run(
                [
                    sys.executable,
                    str(REPO_ROOT / "dm/tools/split_mac_worker.py"),
                    "compile-job",
                    "--job-zip", str(job_zip),
                    "--out-zip", str(out_zip),
                    "--build-pso",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertTrue(out_zip.is_file())

            expected_img = f"msl/b-{chain}.img"
            with zipfile.ZipFile(out_zip, "r") as zf:
                names = zf.namelist()
                self.assertIn(expected_img, names)
                info = zf.getinfo(expected_img)
                self.assertEqual(info.compress_type, zipfile.ZIP_STORED)

                extracted_img = root / f"b-{chain}.img"
                extracted_img.write_bytes(zf.read(expected_img))

            stamp = shader_lib.read_stamp(str(extracted_img))
            self.assertEqual(stamp.get("game"), tid)
            self.assertTrue(stamp.get("inputs"))

    def test_default_gpu_and_apple9_normalization(self):
        parser = worker._build_parser()
        parsed = parser.parse_args(["compile-job", "--job-zip", "a.zip", "--out-zip", "b.zip"])
        self.assertEqual(parsed.gpu, "g19p")
        self.assertEqual(worker.normalize_gpu_arg("apple9"), "g19p")
        self.assertEqual(worker.normalize_gpu_arg("g18p, apple9, applegpu_g17p"), "g18p,g19p,applegpu_g17p")
        with self.assertRaises(worker.WorkerInputError):
            worker.normalize_gpu_arg("--out-zip")
        with self.assertRaises(worker.WorkerInputError):
            worker.normalize_gpu_arg("-h")

    def test_safe_extract_zip_enforces_entry_and_byte_limits(self):
        with tempfile.TemporaryDirectory(prefix="nx18-zip-bomb-") as td:
            root = Path(td)
            zpath = root / "big.zip"
            with zipfile.ZipFile(zpath, "w", compression=zipfile.ZIP_DEFLATED) as zf:
                zf.writestr("a.bin", b"A" * (2 * 1024 * 1024))
            orig_cap = worker.MAX_ZIP_UNCOMPRESSED_BYTES
            orig_entries = worker.MAX_ZIP_ENTRIES
            try:
                worker.MAX_ZIP_UNCOMPRESSED_BYTES = 1024 * 1024
                with self.assertRaises(worker.WorkerInputError):
                    worker.safe_extract_zip(zpath, root / "out1")
                self.assertFalse((root / "out1" / "a.bin").exists())

                worker.MAX_ZIP_UNCOMPRESSED_BYTES = orig_cap
                worker.MAX_ZIP_ENTRIES = 0
                with self.assertRaises(worker.WorkerInputError):
                    worker.safe_extract_zip(zpath, root / "out2")
            finally:
                worker.MAX_ZIP_UNCOMPRESSED_BYTES = orig_cap
                worker.MAX_ZIP_ENTRIES = orig_entries

    def test_has_raw_shader_files_recurses_subdirectories(self):
        with tempfile.TemporaryDirectory(prefix="nx18-raw-sub-") as td:
            root = Path(td)
            nested = root / "raw_shaders" / "main"
            nested.mkdir(parents=True)
            self.assertFalse(worker._has_raw_shader_files(root / "raw_shaders"))
            (nested / "shader.bin").write_bytes(b"\x01\x02")
            self.assertTrue(worker._has_raw_shader_files(root / "raw_shaders"))

    def test_compile_job_rejects_mismatched_title_id(self):
        with tempfile.TemporaryDirectory(prefix="nx18-tid-check-") as td:
            root = Path(td)
            job_zip = root / "shader_job.zip"
            out_zip = root / "shader_out.zip"
            with zipfile.ZipFile(job_zip, "w") as zf:
                zf.writestr("job_meta.json", json.dumps({"title_id": "0100999900001000", "name": "Mismatch Test"}))
            with self.assertRaises(worker.WorkerInputError):
                worker.compile_job(job_zip, out_zip, expected_title_id="0100111100002000")


if __name__ == "__main__":
    unittest.main()
