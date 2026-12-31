"""Tests for SHA-256 source-stamped Nuitka extension loading (dm/tools/nuitka_loader.py & nuitka_build.py)."""
from __future__ import annotations

import importlib.machinery
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import types
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / "dm/tools"))
import nuitka_loader  # noqa: E402


class NuitkaLoaderTests(unittest.TestCase):
    def test_disabled_under_pytest_and_explicit_env(self) -> None:
        # When PYTEST_CURRENT_TEST or NX18_USE_NUITKA=0 is set, activate() must be a no-op unless forced.
        with mock.patch.dict(os.environ, {"PYTEST_CURRENT_TEST": "test_nuitka_loader.py::test"}, clear=False):
            self.assertTrue(nuitka_loader.is_disabled())
            self.assertEqual(nuitka_loader.activate(), [])
        with mock.patch.dict(os.environ, {"NX18_USE_NUITKA": "0"}, clear=False):
            os.environ.pop("PYTEST_CURRENT_TEST", None)
            self.assertTrue(nuitka_loader.is_disabled())
            self.assertEqual(nuitka_loader.activate(), [])

    def test_manifest_validation_and_stale_sha_rejection(self) -> None:
        with tempfile.TemporaryDirectory(prefix="nx18_nuitka_loader_") as td:
            root = Path(td)
            src = root / "sample_mod.py"
            src.write_text("VALUE = 42\n", encoding="utf-8")
            fake_so = root / "sample_mod.so"
            fake_so.write_bytes(b"placeholder")
            sha = nuitka_loader.file_sha256(src)
            manifest = {
                "version": 1,
                "cache_tag": sys.implementation.cache_tag,
                "modules": {
                    "sample_mod": {"source": str(src), "sha256": sha, "artifact": fake_so.name},
                },
            }
            (root / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")

            # Matching SHA-256 resolves to the compiled artifact.
            verified = nuitka_loader.load_verified_map(mod_dir=root, repo=root)
            self.assertEqual(verified, {"sample_mod": fake_so})

            # Editing the .py source immediately invalidates the stale .so.
            src.write_text("VALUE = 99\n", encoding="utf-8")
            self.assertEqual(nuitka_loader.load_verified_map(mod_dir=root, repo=root), {})

            # Mismatched Python ABI cache_tag is rejected.
            src.write_text("VALUE = 42\n", encoding="utf-8")
            manifest["cache_tag"] = "cpython-999"
            (root / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            self.assertEqual(nuitka_loader.load_verified_map(mod_dir=root, repo=root), {})

    def test_sitecustomize_export_sets_pythonpath(self) -> None:
        with tempfile.TemporaryDirectory(prefix="nx18_nuitka_site_") as td:
            root = Path(td)
            (root / "manifest.json").write_text("{}", encoding="utf-8")
            site_dir = nuitka_loader.ensure_sitecustomize(root)
            sc = site_dir / "sitecustomize.py"
            self.assertTrue(sc.is_file())
            self.assertIn("nuitka_loader", sc.read_text(encoding="utf-8"))

            # Run a clean subprocess without PYTEST_CURRENT_TEST to confirm export_subprocess_env prepends site_dir.
            probe = (
                f"import os, sys; sys.path.insert(0, {str(REPO / 'dm/tools')!r}); "
                "import nuitka_loader; "
                f"e = nuitka_loader.export_subprocess_env({{'PYTHONPATH': '/tmp/existing'}}, {str(root)!r}); "
                "print(e.get('PYTHONPATH', ''))"
            )
            clean_env = {k: v for k, v in os.environ.items() if k not in ("PYTEST_CURRENT_TEST", "COVERAGE_PROCESS_START", "COVERAGE_RUN", "NX18_USE_NUITKA")}
            r = subprocess.run([sys.executable, "-c", probe], env=clean_env, capture_output=True, text=True, check=True)
            parts = r.stdout.strip().split(os.pathsep)
            self.assertEqual(parts[0], str(site_dir))
            self.assertIn("/tmp/existing", parts)

    def test_source_stamped_loader_restores_readable_file_and_spec_origin(self) -> None:
        with tempfile.TemporaryDirectory(prefix="nx18_nuitka_file_") as td:
            root = Path(td)
            src = root / "real_dir" / "dmsh_rewrite.py"
            src.parent.mkdir(parents=True)
            src.write_text("VALUE = 123\n", encoding="utf-8")
            so_dir = root / "nuitka-mods"
            so_dir.mkdir(parents=True)
            so_path = so_dir / "dmsh_rewrite.cpython-315-darwin.so"
            so_path.write_bytes(b"fake")

            finder = nuitka_loader._NuitkaManifestFinder({"dmsh_rewrite": (so_path, src)})
            spec = finder.find_spec("dmsh_rewrite")
            self.assertIsNotNone(spec)
            assert spec is not None and spec.loader is not None
            mod = types.ModuleType("dmsh_rewrite")
            mod.__spec__ = spec

            def fake_nuitka_exec(_self: object, module: types.ModuleType) -> None:
                # Simulate Nuitka overwriting __file__ to a non-existent .py inside the .so dir.
                module.__file__ = str(so_dir / "dmsh_rewrite.py")

            with mock.patch.object(importlib.machinery.ExtensionFileLoader, "exec_module", fake_nuitka_exec):
                spec.loader.exec_module(mod)

            self.assertEqual(mod.__file__, str(src))
            assert mod.__file__ is not None
            self.assertEqual(spec.origin, str(src))
            self.assertEqual(getattr(mod, "__nuitka_binary__", ""), str(so_path))
            self.assertEqual(Path(mod.__file__).read_text(encoding="utf-8"), "VALUE = 123\n")


if __name__ == "__main__":
    unittest.main()
