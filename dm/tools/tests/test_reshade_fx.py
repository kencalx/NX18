"""Tests for NX 18's standalone ReShade FX compiler (reshadefx_bin/reshadefx), reshade_fx.py, and DM_POST_FX settings."""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / "dm/games"))
sys.path.insert(0, str(REPO / "dm/gfx/tools"))
import reshade_fx  # noqa: E402
import settings  # noqa: E402


class ReshadeFxTests(unittest.TestCase):
    def test_reshadefx_binary_version(self) -> None:
        self.assertTrue(reshade_fx.RESHADEFX_BIN.is_file(), f"missing {reshade_fx.RESHADEFX_BIN}")
        r = subprocess.run([str(reshade_fx.RESHADEFX_BIN), "--version"], capture_output=True, text=True, timeout=30)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("reshadefx v", r.stdout)

    def test_compile_custom_fx_to_spv_msl_and_glsl(self) -> None:
        sample_fx = (
            '#include "NX18ReShade.fxh"\n'
            "float4 PS_Invert(float4 vpos : SV_Position, float2 texcoord : TEXCOORD) : SV_Target\n"
            "{\n"
            "    float4 c = tex2D(BackBuffer, texcoord);\n"
            "    return float4(1.0 - c.rgb, c.a);\n"
            "}\n"
            "technique T { pass { VertexShader = PostProcessVS; PixelShader = PS_Invert; } }\n"
        )
        with tempfile.TemporaryDirectory(prefix="nx18_test_rfx_") as td:
            td_p = Path(td)
            fx_file = td_p / "invert.fx"
            fx_file.write_text(sample_fx, encoding="utf-8")
            spv = td_p / "invert.spv"
            msl = td_p / "invert.metal"
            glsl = td_p / "invert.frag"
            refl = td_p / "invert.json"
            r = subprocess.run(
                [
                    sys.executable,
                    str(REPO / "dm/gfx/tools/reshade_fx.py"),
                    str(fx_file),
                    "--spv",
                    str(spv),
                    "--msl",
                    str(msl),
                    "--glsl",
                    str(glsl),
                    "--json",
                    str(refl),
                ],
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertGreater(spv.stat().st_size, 64)
            msl_text = msl.read_text(encoding="utf-8")
            self.assertIn("vertex PostFxVertexOut vs_postfx", msl_text)
            self.assertIn("fragment ", msl_text)
            self.assertIn("fs_postfx_custom", msl_text)
            self.assertIn("#version 330", glsl.read_text(encoding="utf-8"))
            meta = json.loads(refl.read_text(encoding="utf-8"))
            self.assertEqual(meta["selected_entry_point"], "E__PS_Invert")

    def test_invalid_fx_reports_diagnostic_error(self) -> None:
        with tempfile.TemporaryDirectory(prefix="nx18_test_rfx_bad_") as td:
            fx_file = Path(td) / "broken.fx"
            fx_file.write_text("float4 PS_Bad() : SV_Target { return undeclared_ident; }\n", encoding="utf-8")
            r = subprocess.run(
                [str(reshade_fx.RESHADEFX_BIN), str(fx_file), "-o", str(Path(td) / "out.spv")],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("undeclared_ident", r.stderr)

    def test_baked_postfx_metal_contains_all_presets(self) -> None:
        text = reshade_fx.OUT_POSTFX_METAL.read_text(encoding="utf-8")
        for fn in ("vs_postfx", "fs_postfx_crt", "fs_postfx_vibrance", "fs_postfx_deband", "fs_postfx_cinema"):
            self.assertIn(fn, text)

    def test_dm_post_fx_setting_row(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, patch.object(settings.nacp, "languages", return_value=["en-US"]):
            (Path(tmp) / "main.fixups.tsv").write_text("", encoding="utf-8")
            with patch.dict(os.environ, {"GFXAPI": "nvn", "SETTINGS_PLATFORM": "ios"}):
                rows = {s["env"]: s for s in settings.build("010015100B514000", tmp, "unused")["settings"]}
        self.assertIn("DM_POST_FX", rows)
        row = rows["DM_POST_FX"]
        self.assertEqual((row["kind"], row["section"], row["label"], row["default"]), ("choice", "Game", "Visual filter", "off"))
        self.assertEqual(
            row["options"],
            [["off", "Off"], ["crt", "CRT Scanlines"], ["vibrance", "Vibrance"], ["deband", "Deband"], ["cinema", "Cinema Warm"]],
        )
        self.assertEqual(row["preset"]["battery"], "off")


if __name__ == "__main__":
    unittest.main()
