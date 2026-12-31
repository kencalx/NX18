#!/usr/bin/env python3
"""Compile ReShade FX (.fx) post-processing shaders to SPIR-V, MSL 4.1, GLSL, or binary .metallib.

Uses the committed universal reshadefx compiler (dm/gfx/tools/reshadefx_bin/reshadefx, built from
crosire/reshade) and spirv-cross (dm/gfx/tools/spirv_cross_bin/spirv-cross).

Modes:
  1. Custom single-effect compilation (for user .fx -> precompiled .metallib loaded via DM_POST_FX_LIB):
       python3 dm/gfx/tools/reshade_fx.py my_shader.fx --metallib my_shader.metallib [--sdk macosx|iphoneos]
  2. Bake NX 18's built-in presets (dm/gfx/fx/*.fx) into dm/gfx/msl/postfx.metal:
       python3 dm/gfx/tools/reshade_fx.py --bake-presets
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
GFX_DIR = HERE.parent
REPO = GFX_DIR.parent.parent
RESHADEFX_BIN = HERE / "reshadefx_bin" / "reshadefx"
SPIRV_CROSS_BIN = HERE / "spirv_cross_bin" / "spirv-cross"
FX_DIR = GFX_DIR / "fx"
OUT_POSTFX_METAL = GFX_DIR / "msl" / "postfx.metal"

BUILTIN_PRESETS: tuple[tuple[str, str, str], ...] = (
    ("crt", "crt_aperture.fx", "fs_postfx_crt"),
    ("vibrance", "vibrance.fx", "fs_postfx_vibrance"),
    ("deband", "deband.fx", "fs_postfx_deband"),
    ("cinema", "cinema_warm.fx", "fs_postfx_cinema"),
)

VS_POSTFX_MSL = """\
struct PostFxVertexOut
{
    float4 position [[position]];
    float2 uv [[user(locn0)]];
};

vertex PostFxVertexOut vs_postfx(uint id [[vertex_id]])
{
    float2 uv = float2((id << 1) & 2, id & 2);
    PostFxVertexOut o;
    o.position = float4(uv * float2(2.0f, -2.0f) + float2(-1.0f, 1.0f), 0.0f, 1.0f);
    o.uv = uv;
    return o;
}
"""


def _metal_env() -> dict[str, str]:
    env = os.environ.copy()
    if "DEVELOPER_DIR" not in env and Path("/Applications/Xcode.app/Contents/Developer").is_dir():
        env["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
    return env


def compile_fx_to_spv(
    fx_path: Path,
    spv_out: Path,
    entry: str | None = None,
    includes: list[Path] | None = None,
    defines: list[str] | None = None,
) -> dict[str, object]:
    if not RESHADEFX_BIN.is_file():
        raise SystemExit(f"reshade_fx.py: missing reshadefx binary at {RESHADEFX_BIN}; run build.sh")
    spv_out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="nx18_reshade_refl_") as rtd:
        json_out = Path(rtd) / "effect.reflect.json"
        cmd = [str(RESHADEFX_BIN), str(fx_path), "-o", str(spv_out), "--json", str(json_out)]
        if entry:
            cmd += ["--entry", entry]
        if FX_DIR.is_dir():
            cmd += ["-I", str(FX_DIR)]
        for inc in includes or []:
            cmd += ["-I", str(inc)]
        for df in defines or []:
            cmd += ["-D", df]
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0:
            msg = (res.stderr or res.stdout).strip()
            raise RuntimeError(f"reshadefx failed on {fx_path}:\n{msg}")
        return json.loads(json_out.read_text(encoding="utf-8"))


def _validate_reflection(refl: dict[str, object], fx_path: Path, check_custom_abi: bool) -> str:
    spv_entry = str(refl.get("selected_entry_point") or "")
    eps = refl.get("entry_points")
    if isinstance(eps, list):
        stage_map = {str(ep.get("name")): str(ep.get("stage")) for ep in eps if isinstance(ep, dict)}
        stage = stage_map.get(spv_entry)
        if stage is not None and stage != "pixel":
            raise RuntimeError(f"reshade_fx.py: {fx_path.name}: selected entry point {spv_entry!r} is a {stage} shader; only pixel shaders are supported")
    if check_custom_abi:
        techs = refl.get("techniques")
        if isinstance(techs, list):
            for t in techs:
                if isinstance(t, dict) and isinstance(t.get("passes"), list) and len(t["passes"]) > 1:
                    print(
                        f"reshade_fx.py: warning: {fx_path.name}: technique {t.get('name')!r} has {len(t['passes'])} passes; "
                        f"only single-pass entry point {spv_entry!r} will be compiled",
                        file=sys.stderr,
                    )
        raw_uni_sz = refl.get("total_uniform_size")
        uni_sz = raw_uni_sz if isinstance(raw_uni_sz, int) else 0
        if uni_sz > 64:
            raise RuntimeError(
                f"reshade_fx.py: {fx_path.name}: uniform buffer size {uni_sz} B exceeds NX 18 postfx ABI limit (64 B)"
            )
        texs = refl.get("textures")
        if isinstance(texs, list) and len(texs) > 1:
            raise RuntimeError(
                f"reshade_fx.py: {fx_path.name}: declares {len(texs)} textures; NX 18 postfx ABI supports at most 1 (BackBufferTex)"
            )
        samps = refl.get("samplers")
        if isinstance(samps, list) and len(samps) > 1:
            raise RuntimeError(
                f"reshade_fx.py: {fx_path.name}: declares {len(samps)} samplers; NX 18 postfx ABI supports at most 1 (BackBuffer)"
            )
    return spv_entry


def spv_to_msl(spv_path: Path, spv_entry: str, msl_entry: str) -> str:
    if not SPIRV_CROSS_BIN.is_file():
        raise SystemExit(f"reshade_fx.py: missing spirv-cross binary at {SPIRV_CROSS_BIN}")
    cmd = [
        str(SPIRV_CROSS_BIN),
        str(spv_path),
        "--msl",
        "--msl-version",
        "30200",
        "--rename-entry-point",
        spv_entry,
        msl_entry,
        "frag",
    ]
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        msg = (res.stderr or res.stdout).strip()
        raise RuntimeError(f"spirv-cross --msl failed on {spv_path}:\n{msg}")
    return res.stdout


def spv_to_glsl(spv_path: Path, spv_entry: str, es: bool = False) -> str:
    cmd = [
        str(SPIRV_CROSS_BIN),
        str(spv_path),
        "--entry",
        spv_entry,
        "--stage",
        "frag",
        "--version",
        "300" if es else "330",
    ]
    if es:
        cmd.append("--es")
    else:
        cmd.append("--no-420pack-extension")
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        msg = (res.stderr or res.stdout).strip()
        raise RuntimeError(f"spirv-cross GLSL failed on {spv_path}:\n{msg}")
    return res.stdout


def _extract_body_and_wrap(msl_src: str, ns: str, fn_name: str) -> str:
    """Place spirv-cross's private structs/helpers inside `namespace <ns>` while keeping `fragment <fn_name>` unmangled at global scope."""
    lines = []
    for line in msl_src.splitlines():
        s = line.strip()
        if s.startswith(("#pragma clang diagnostic", "#include <metal_stdlib>", "#include <simd/simd.h>")) or s == "using namespace metal;":
            continue
        lines.append(line)
    body = "\n".join(lines).strip()
    marker = f"fragment {fn_name}_out {fn_name}("
    idx = body.find(marker)
    if idx < 0:
        raise RuntimeError(f"reshade_fx.py: could not locate `{marker}` in spirv-cross output")
    preamble = body[:idx].strip()
    frag_fn = body[idx:].strip()
    # Replace internal helper/struct references in the fragment signature & body with namespace-qualified names.
    frag_fn = re.sub(rf"\b{re.escape(fn_name)}_out\b", f"{ns}::{fn_name}_out", frag_fn)
    frag_fn = re.sub(rf"\b{re.escape(fn_name)}_in\b", f"{ns}::{fn_name}_in", frag_fn)
    # Qualify struct `_<N>` and helper function calls `_<N>(` declared inside `ns` without touching local vars.
    declared_structs = set(re.findall(r"\bstruct\s+(_\d+)\b", preamble))
    declared_helpers = set(re.findall(r"\n(?:float\d*|int\d*|uint\d*|bool\d*|void)\s+(_\d+)\(", preamble))
    for st in sorted(declared_structs):
        frag_fn = re.sub(rf"\bconstant\s+{st}&", f"constant {ns}::{st}&", frag_fn)
    for hf in sorted(declared_helpers):
        frag_fn = re.sub(rf"\b{hf}\(", f"{ns}::{hf}(", frag_fn)
    return f"namespace {ns}\n{{\n{preamble}\n}}\n\n{frag_fn}\n"


def compile_msl_to_metallib(msl_src: str, out_metallib: Path, sdk: str = "macosx", min_os: str = "27.2") -> None:
    os_flag = f"-m{'ios' if sdk == 'iphoneos' else 'macosx'}-version-min={min_os}"
    with tempfile.TemporaryDirectory(prefix="nx18_reshade_metal_") as td:
        src_file = Path(td) / "effect.metal"
        src_file.write_text(msl_src, encoding="utf-8")
        out_metallib.parent.mkdir(parents=True, exist_ok=True)
        cmd = ["xcrun", "-sdk", sdk, "metal", os_flag, "-std=metal4.1", "-o", str(out_metallib), str(src_file)]
        res = subprocess.run(cmd, capture_output=True, text=True, env=_metal_env())
        if res.returncode != 0:
            msg = (res.stderr or res.stdout).strip()
            raise RuntimeError(f"xcrun metal ({sdk}) failed:\n{msg}")


def bake_presets(out_path: Path = OUT_POSTFX_METAL, verify_metal: bool = True) -> None:
    parts = [
        "// Generated by dm/gfx/tools/reshade_fx.py --bake-presets from dm/gfx/fx/*.fx via crosire/reshade (reshadefx) + spirv-cross.",
        "// Do not hand-edit; edit dm/gfx/fx/*.fx and re-run `python3 dm/gfx/tools/reshade_fx.py --bake-presets`.",
        "#pragma clang diagnostic ignored \"-Wmissing-prototypes\"",
        "#include <metal_stdlib>",
        "#include <simd/simd.h>",
        "",
        "using namespace metal;",
        "",
        VS_POSTFX_MSL,
    ]
    with tempfile.TemporaryDirectory(prefix="nx18_reshade_presets_") as td:
        td_path = Path(td)
        for key, filename, fn_name in BUILTIN_PRESETS:
            fx_path = FX_DIR / filename
            spv_path = td_path / f"{key}.spv"
            refl = compile_fx_to_spv(fx_path, spv_path)
            spv_entry = str(refl["selected_entry_point"])
            msl = spv_to_msl(spv_path, spv_entry, fn_name)
            parts.append(f"// ---- Preset: {key} ({filename} -> {fn_name}) ----")
            parts.append(_extract_body_and_wrap(msl, f"nx18_pfx_{key}", fn_name))
    combined = "\n".join(parts)
    if verify_metal:
        with tempfile.TemporaryDirectory(prefix="nx18_reshade_verify_") as td:
            for sdk in ("macosx", "iphoneos"):
                compile_msl_to_metallib(combined, Path(td) / f"postfx_{sdk}.metallib", sdk=sdk, min_os="27.2")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = out_path.with_suffix(".metal.tmp")
    tmp.write_text(combined, encoding="utf-8")
    os.replace(tmp, out_path)
    print(f"reshade_fx.py: baked {len(BUILTIN_PRESETS)} ReShade FX presets into {out_path} ({len(combined)} bytes)")


def compile_single(args: argparse.Namespace) -> None:
    fx_path = Path(args.input).resolve()
    if not fx_path.is_file():
        raise SystemExit(f"reshade_fx.py: input file not found: {fx_path}")
    with tempfile.TemporaryDirectory(prefix="nx18_reshade_single_") as td:
        spv_path = Path(args.spv).resolve() if args.spv else Path(td) / "effect.spv"
        refl = compile_fx_to_spv(
            fx_path,
            spv_path,
            entry=args.entry,
            includes=[Path(p) for p in args.include],
            defines=args.define,
        )
        msl_entry = args.msl_entry or "fs_postfx_custom"
        spv_entry = _validate_reflection(refl, fx_path, check_custom_abi=bool(args.metallib or msl_entry == "fs_postfx_custom"))
        msl_frag = spv_to_msl(spv_path, spv_entry, msl_entry)
        full_msl = (
            "#pragma clang diagnostic ignored \"-Wmissing-prototypes\"\n"
            "#include <metal_stdlib>\n"
            "#include <simd/simd.h>\n\n"
            "using namespace metal;\n\n"
            + VS_POSTFX_MSL
            + "\n"
            + _extract_body_and_wrap(msl_frag, "nx18_pfx_custom", msl_entry)
        )
        if args.msl:
            out_msl = Path(args.msl)
            out_msl.parent.mkdir(parents=True, exist_ok=True)
            out_msl.write_text(full_msl, encoding="utf-8")
        if args.glsl:
            out_glsl = Path(args.glsl)
            out_glsl.parent.mkdir(parents=True, exist_ok=True)
            out_glsl.write_text(spv_to_glsl(spv_path, spv_entry, es=args.gles), encoding="utf-8")
        if args.metallib:
            compile_msl_to_metallib(full_msl, Path(args.metallib), sdk=args.sdk, min_os=args.min_os)
        if args.json:
            out_json = Path(args.json)
            out_json.parent.mkdir(parents=True, exist_ok=True)
            out_json.write_text(json.dumps(refl, indent=2) + "\n", encoding="utf-8")
    print(f"reshade_fx.py: compiled {fx_path.name} ({spv_entry} -> {msl_entry})")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Compile ReShade FX (.fx) post-processing shaders for NX 18 Metal 4 and Ray.")
    ap.add_argument("input", nargs="?", help="Path to a .fx shader file (omit with --bake-presets)")
    ap.add_argument("--bake-presets", action="store_true", help="Compile dm/gfx/fx/*.fx into dm/gfx/msl/postfx.metal")
    ap.add_argument("--no-verify-metal", action="store_true", help="Skip xcrun metal verification during --bake-presets")
    ap.add_argument("--entry", help="ReShade pixel shader entry point name (auto-detected if omitted)")
    ap.add_argument("--msl-entry", default="fs_postfx_custom", help="Metal fragment function name (default: fs_postfx_custom)")
    ap.add_argument("-I", "--include", action="append", default=[], help="Extra include directory for #include")
    ap.add_argument("-D", "--define", action="append", default=[], help="Preprocessor macro KEY=VAL")
    ap.add_argument("--spv", help="Write SPIR-V binary to this path")
    ap.add_argument("--msl", help="Write Metal 4 MSL source to this path")
    ap.add_argument("--glsl", help="Write OpenGL/GLES GLSL source to this path")
    ap.add_argument("--gles", action="store_true", help="Emit OpenGL ES 3.00 instead of desktop GLSL 3.30 for --glsl")
    ap.add_argument("--metallib", help="Compile binary .metallib (loaded via DM_POST_FX_LIB with zero runtime MSL compile)")
    ap.add_argument("--sdk", choices=("macosx", "iphoneos"), default="macosx", help="Apple SDK for --metallib (default: macosx)")
    ap.add_argument("--min-os", default="27.2", help="Minimum OS version for --metallib (default: 27.2)")
    ap.add_argument("--json", help="Write ReShade FX reflection JSON to this path")
    args = ap.parse_args(argv)
    if args.bake_presets:
        bake_presets(verify_metal=not args.no_verify_metal)
        return 0
    if not args.input:
        ap.error("provide an input .fx file or --bake-presets")
    compile_single(args)
    return 0


if __name__ == "__main__":
    sys.exit(main())
