#!/usr/bin/env python3
"""Split-Mac shader compile worker for NX 18 Beam over local Wi-Fi (Beam Link).

Subcommands:
  compile-job  Unpack a shader_job.zip, run dmsh_build.py (and optional pso_offline.py),
               and pack shader_out.zip containing msl/b-<DMSH_CHAIN>.img and optional
               dm/c1_full.tsv, dm/cb_extent.tsv, and pso/ artifacts.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path, PurePosixPath

REPO_ROOT = Path(__file__).resolve().parents[2]
TITLE_ID_RE = re.compile(r"^[0-9A-F]{16}$")

_KNOWN_PROFILE_FILES = (
    "game.tsv",
    "shader_map.tsv",
    "shader_map.tsv.conflicts.tsv",
    "shader_facts.tsv",
    "shader_pairs.tsv",
    "pso_pairs.tsv",
    "pso_manifest.tsv",
    "bf_want.tsv",
    "geo_mesh.tsv",
    "dual_want.tsv",
    "pass_compute.tsv",
    "patches.py",
)

_STORED_SUFFIXES = (".img", ".mtl4a", ".metallib")
MAX_ZIP_ENTRIES = 100_000
MAX_ZIP_UNCOMPRESSED_BYTES = 4 * 1024 * 1024 * 1024  # 4 GiB total cap
MAX_ZIP_ENTRY_BYTES = 2 * 1024 * 1024 * 1024         # 2 GiB single-entry cap
DEFAULT_GPU_ARCH = "g19p"
_GPU_ARCH_RE = re.compile(r"^(?:applegpu_)?[A-Za-z0-9]+$")


class WorkerInputError(ValueError):
    """Client-side input validation failure (maps to CLI exit code 2 / HTTP 400)."""


def normalize_gpu_arg(raw_gpu: str) -> str:
    """Validate and normalize comma-separated Metal GPU arch names (mapping legacy 'apple9' -> 'g19p')."""
    if not isinstance(raw_gpu, str) or not raw_gpu.strip():
        raise WorkerInputError("GPU architecture must not be empty")
    tokens: list[str] = []
    for part in raw_gpu.split(","):
        tok = part.strip()
        if not tok:
            continue
        if tok.startswith("-"):
            raise WorkerInputError(f"Invalid GPU architecture token: {tok!r}")
        if tok.lower() == "apple9":
            tok = DEFAULT_GPU_ARCH
        if not _GPU_ARCH_RE.fullmatch(tok):
            raise WorkerInputError(f"Invalid GPU architecture token: {tok!r}")
        if tok not in tokens:
            tokens.append(tok)
    if not tokens:
        raise WorkerInputError("GPU architecture must not be empty")
    return ",".join(tokens)


def safe_extract_zip(zip_path: Path, dest_dir: Path) -> None:
    """Safely extract zip_path into dest_dir, rejecting traversal, absolute paths, symlinks, and AppleDouble."""
    if not zip_path.is_file():
        raise WorkerInputError(f"Job archive not found: {zip_path}")
    dest_dir.mkdir(parents=True, exist_ok=True)
    dest_root = os.path.realpath(dest_dir)

    try:
        zf = zipfile.ZipFile(zip_path, "r")
    except zipfile.BadZipFile as exc:
        raise WorkerInputError(f"Invalid ZIP archive: {exc}") from exc

    with zf:
        infos = zf.infolist()
        if len(infos) > MAX_ZIP_ENTRIES:
            raise WorkerInputError(f"Rejected zip with too many entries ({len(infos)} > {MAX_ZIP_ENTRIES})")
        total_written = 0
        for info in infos:
            raw_name = info.filename
            if not raw_name or "\x00" in raw_name:
                raise WorkerInputError(f"Rejected empty or NUL zip member: {raw_name!r}")

            norm = raw_name.replace("\\", "/")
            if norm.startswith("/") or (len(norm) >= 2 and norm[1] == ":"):
                raise WorkerInputError(f"Rejected absolute path in zip: {raw_name!r}")

            parts = [p for p in PurePosixPath(norm).parts if p not in ("", ".")]
            if not parts:
                continue
            if any(p == ".." for p in parts):
                raise WorkerInputError(f"Rejected path traversal in zip: {raw_name!r}")
            if any(p == "__MACOSX" or p.startswith("._") for p in parts):
                raise WorkerInputError(f"Rejected AppleDouble entry in zip: {raw_name!r}")

            mode = info.external_attr >> 16
            ftype = stat.S_IFMT(mode)
            if ftype == stat.S_IFLNK:
                raise WorkerInputError(f"Rejected symlink in zip: {raw_name!r}")
            if ftype != 0 and ftype not in (stat.S_IFREG, stat.S_IFDIR):
                raise WorkerInputError(f"Rejected special file in zip: {raw_name!r}")

            if info.file_size > MAX_ZIP_ENTRY_BYTES:
                raise WorkerInputError(f"Rejected oversized zip member {raw_name!r} ({info.file_size} bytes)")

            target = dest_dir.joinpath(*parts)
            target_real = os.path.realpath(target)
            if os.path.commonpath([dest_root, target_real]) != dest_root:
                raise WorkerInputError(f"Rejected escaping path in zip: {raw_name!r}")

            if info.is_dir() or norm.endswith("/"):
                target.mkdir(parents=True, exist_ok=True)
                continue

            target.parent.mkdir(parents=True, exist_ok=True)
            entry_written = 0
            try:
                with zf.open(info, "r") as src_f, open(target, "wb") as dst_f:
                    while True:
                        chunk = src_f.read(1024 * 1024)
                        if not chunk:
                            break
                        entry_written += len(chunk)
                        total_written += len(chunk)
                        if entry_written > MAX_ZIP_ENTRY_BYTES:
                            raise WorkerInputError(f"Rejected oversized zip member {raw_name!r} (exceeded {MAX_ZIP_ENTRY_BYTES} bytes)")
                        if total_written > MAX_ZIP_UNCOMPRESSED_BYTES:
                            raise WorkerInputError(f"Rejected zip archive exceeding {MAX_ZIP_UNCOMPRESSED_BYTES} uncompressed bytes")
                        dst_f.write(chunk)
            except Exception:
                try:
                    target.unlink()
                except OSError:
                    pass
                raise


def _read_job_meta(extract_dir: Path) -> tuple[str, dict]:
    meta_path = extract_dir / "job_meta.json"
    if not meta_path.is_file():
        raise WorkerInputError("Missing job_meta.json in shader job archive")
    try:
        meta = json.loads(meta_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise WorkerInputError(f"Invalid job_meta.json: {exc}") from exc
    if not isinstance(meta, dict):
        raise WorkerInputError("job_meta.json must be a JSON object")

    raw_tid = meta.get("title_id")
    if not isinstance(raw_tid, str):
        raise WorkerInputError("job_meta.json missing string title_id")
    tid = raw_tid.strip().upper()
    if not TITLE_ID_RE.fullmatch(tid):
        raise WorkerInputError(f"Invalid title_id in job_meta.json (expected 16 uppercase hex chars): {raw_tid!r}")
    return tid, meta


def _stage_job_inputs(extract_dir: Path, stage_root: Path, tid: str, meta: dict) -> tuple[Path, Path, Path]:
    profile_root = stage_root / "profile"
    prof_dir = profile_root / tid
    prof_dir.mkdir(parents=True, exist_ok=True)

    for fname in _KNOWN_PROFILE_FILES:
        src = extract_dir / fname
        if src.is_file():
            shutil.copy2(src, prof_dir / fname)

    extracted_profile = extract_dir / "profile"
    if extracted_profile.is_dir():
        for entry in sorted(extracted_profile.iterdir()):
            if entry.is_file() and not entry.name.startswith("."):
                shutil.copy2(entry, prof_dir / entry.name)
        extracted_tid_dir = extracted_profile / tid
        if extracted_tid_dir.is_dir():
            for entry in sorted(extracted_tid_dir.iterdir()):
                if entry.is_file() and not entry.name.startswith("."):
                    shutil.copy2(entry, prof_dir / entry.name)

    game_tsv = prof_dir / "game.tsv"
    if not game_tsv.is_file():
        raw_name = meta.get("name")
        raw_name = raw_name if isinstance(raw_name, str) else tid
        clean_name = raw_name.replace("\t", " ").replace("\n", " ").strip() or tid
        game_tsv.write_text(
            f"title_id\t{tid}\nprogram_id\t{tid}\nname\t{clean_name}\nmodules\tmain\n",
            encoding="utf-8",
        )
    for required in ("shader_map.tsv", "shader_map.tsv.conflicts.tsv", "shader_facts.tsv", "shader_pairs.tsv"):
        p = prof_dir / required
        if not p.is_file():
            p.write_text("", encoding="utf-8")

    raw_shaders = stage_root / "raw_shaders"
    extracted_raw = extract_dir / "raw_shaders"
    if extracted_raw.is_dir():
        shutil.copytree(extracted_raw, raw_shaders)
    else:
        raw_shaders.mkdir(parents=True, exist_ok=True)

    return profile_root, prof_dir, raw_shaders


def _has_shader_map_entries(shader_map: Path) -> bool:
    if not shader_map.is_file():
        return False
    for line in shader_map.read_text(encoding="utf-8", errors="replace").splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        cols = line.split("\t")
        if len(cols) > 4 and cols[0].endswith(".bin"):
            return True
    return False


def _has_raw_shader_files(raw_shaders: Path) -> bool:
    if not raw_shaders.is_dir():
        return False
    for entry in raw_shaders.rglob("*"):
        if entry.is_file() and not entry.name.startswith("."):
            return True
    return False


def _has_shader_pairs(shader_pairs: Path) -> bool:
    if not shader_pairs.is_file():
        return False
    for line in shader_pairs.read_text(encoding="utf-8", errors="replace").splitlines():
        stripped = line.strip()
        if stripped and not stripped.startswith("#"):
            return True
    return False


def _metal_tt_available() -> bool:
    if shutil.which("metal-tt"):
        return True
    try:
        res = subprocess.run(
            ["xcrun", "-sdk", "iphoneos", "-f", "metal-tt"],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        return res.returncode == 0 and bool(res.stdout.strip())
    except (OSError, subprocess.SubprocessError):
        return False


def _import_repo_modules():
    gfx_tools = str(REPO_ROOT / "dm/gfx/tools")
    dm_tools = str(REPO_ROOT / "dm/tools")
    dm_games = str(REPO_ROOT / "dm/games")
    for p in (gfx_tools, dm_tools, dm_games):
        if p not in sys.path:
            sys.path.insert(0, p)
    import dmsh_chain  # type: ignore[import-not-found]
    import game as game_mod  # type: ignore[import-not-found]
    import shader_lib  # type: ignore[import-not-found]
    return dmsh_chain, game_mod, shader_lib


def _write_empty_stamped_image(
    dmsh_chain,
    game_mod,
    shader_lib,
    prof_dir: Path,
    tid: str,
    dst_img: Path,
) -> None:
    dst_img.parent.mkdir(parents=True, exist_ok=True)
    g = game_mod.Game(prof_dir)
    inputs_digest = dmsh_chain.inputs(g)
    stamp = (
        "# the game and the profile inputs this library was built from (dm/gfx/tools/dmsh_chain.py inputs)\n"
        f"game\t{tid}\n"
        f"inputs\t{inputs_digest}\n"
    ).encode("utf-8")
    shader_lib.write({dmsh_chain.STAMP: stamp}, str(dst_img))


def _pack_out_zip(
    out_zip: Path,
    chain: str,
    msl_ios_img: Path,
    prof_dir: Path,
    pso_dir: Path | None,
) -> None:
    if not msl_ios_img.is_file():
        raise RuntimeError(f"Expected compiled shader library image at {msl_ios_img}")

    out_zip.parent.mkdir(parents=True, exist_ok=True)
    tmp_zip = out_zip.with_name(f".{out_zip.name}.tmp.{os.getpid()}")
    try:
        with zipfile.ZipFile(tmp_zip, "w") as zf:
            zf.write(msl_ios_img, arcname=f"msl/b-{chain}.img", compress_type=zipfile.ZIP_STORED)

            for table_name in ("c1_full.tsv", "cb_extent.tsv"):
                table_path = prof_dir / table_name
                if table_path.is_file():
                    zf.write(table_path, arcname=f"dm/{table_name}", compress_type=zipfile.ZIP_DEFLATED)

            if pso_dir is not None and pso_dir.is_dir():
                for item in sorted(pso_dir.rglob("*")):
                    if not item.is_file() or item.name.startswith("."):
                        continue
                    rel = item.relative_to(pso_dir).as_posix()
                    ctype = (
                        zipfile.ZIP_STORED
                        if item.suffix.lower() in _STORED_SUFFIXES
                        else zipfile.ZIP_DEFLATED
                    )
                    zf.write(item, arcname=f"pso/{rel}", compress_type=ctype)

        os.replace(tmp_zip, out_zip)
    finally:
        if tmp_zip.exists():
            try:
                tmp_zip.unlink()
            except OSError:
                pass


def compile_job(
    job_zip: Path,
    out_zip: Path,
    *,
    build_pso: bool = False,
    gpu: str = DEFAULT_GPU_ARCH,
    expected_title_id: str | None = None,
) -> None:
    normalized_gpu = normalize_gpu_arg(gpu)
    expected_tid: str | None = None
    if expected_title_id is not None:
        expected_tid = expected_title_id.strip().upper()
        if not TITLE_ID_RE.fullmatch(expected_tid):
            raise WorkerInputError(f"Invalid --title-id (expected 16 uppercase hex chars): {expected_title_id!r}")

    dmsh_chain, game_mod, shader_lib = _import_repo_modules()
    chain = dmsh_chain.version()

    with tempfile.TemporaryDirectory(prefix="nx18-split-mac-") as td:
        stage_root = Path(td)
        extract_dir = stage_root / "in"
        safe_extract_zip(job_zip, extract_dir)
        tid, meta = _read_job_meta(extract_dir)
        if expected_tid is not None and tid != expected_tid:
            raise WorkerInputError(
                f"job_meta.json title_id ({tid}) does not match expected title_id ({expected_tid})"
            )
        profile_root, prof_dir, raw_shaders = _stage_job_inputs(extract_dir, stage_root, tid, meta)

        msl_mac_dir = stage_root / "msl_mac"
        msl_ios_dir = stage_root / "msl_ios"
        work_dir = stage_root / "work"
        msl_mac_dir.mkdir(parents=True, exist_ok=True)
        msl_ios_dir.mkdir(parents=True, exist_ok=True)
        work_dir.mkdir(parents=True, exist_ok=True)

        msl_ios_img = msl_ios_dir / f"b-{chain}.img"
        pso_out_dir: Path | None = None

        has_shaders = _has_shader_map_entries(prof_dir / "shader_map.tsv") and _has_raw_shader_files(raw_shaders)
        if not has_shaders:
            _write_empty_stamped_image(dmsh_chain, game_mod, shader_lib, prof_dir, tid, msl_ios_img)
            _pack_out_zip(out_zip, chain, msl_ios_img, prof_dir, None)
            return

        env = os.environ.copy()
        env["DM_GAME"] = tid
        env["DM_GAMES_DIR"] = str(profile_root)
        env["DM_GAMES_FIRST"] = "1"
        env["IOSOUT"] = str(msl_ios_dir)
        env["DM_ROOT"] = str(work_dir)
        env.setdefault("DMSH_TARGETS", "ios")

        build_script = (
            REPO_ROOT / "dm/gfx/tools/own_compilers.py"
            if env.get("DM_ALLOW_OTHER_METAL") == "1"
            else REPO_ROOT / "dm/gfx/tools/dmsh_build.py"
        )
        cmd = [sys.executable, str(build_script), str(raw_shaders), str(msl_mac_dir)]
        res = subprocess.run(cmd, env=env, cwd=str(REPO_ROOT), check=False)
        if res.returncode != 0:
            raise RuntimeError(f"dmsh_build.py exited with status {res.returncode}")

        if not msl_ios_img.is_file():
            ios_folder = msl_ios_dir / f"b-{chain}"
            if ios_folder.is_dir():
                shader_lib.pack(str(ios_folder))
        if not msl_ios_img.is_file():
            raise RuntimeError(f"dmsh_build.py did not produce {msl_ios_img}")

        if build_pso and _has_shader_pairs(prof_dir / "shader_pairs.tsv") and _metal_tt_available():
            candidate_pso = stage_root / "pso"
            pso_work = stage_root / "pso_work"
            pso_cmd = [
                sys.executable,
                str(REPO_ROOT / "dm/gfx/tools/pso_offline.py"),
                "--game", tid,
                "--msl", str(msl_ios_img),
                "--out", str(candidate_pso),
                "--work", str(pso_work),
                "--gpu", normalized_gpu,
                "--platform", "ios",
            ]
            pso_res = subprocess.run(pso_cmd, env=env, cwd=str(REPO_ROOT), check=False)
            if pso_res.returncode == 0 and candidate_pso.is_dir():
                pso_out_dir = candidate_pso
            else:
                print(
                    f"warning: pso_offline.py exited with status {pso_res.returncode}; "
                    "continuing without precompiled pipeline archive",
                    file=sys.stderr,
                    flush=True,
                )

        _pack_out_zip(out_zip, chain, msl_ios_img, prof_dir, pso_out_dir)


def _build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        prog="split_mac_worker.py",
        description="NX 18 Split-Mac shader compile worker for local Wi-Fi Beam Link",
    )
    sub = ap.add_subparsers(dest="command", required=True)

    cp = sub.add_parser("compile-job", help="Compile a shader_job.zip into shader_out.zip")
    cp.add_argument("--job-zip", required=True, type=Path, help="Input shader_job.zip path")
    cp.add_argument("--out-zip", required=True, type=Path, help="Output shader_out.zip path")
    cp.add_argument("--build-pso", action="store_true", help="Also attempt offline PSO archive compilation via metal-tt")
    cp.add_argument("--gpu", default=DEFAULT_GPU_ARCH, help=f"Target Apple GPU arch for pso_offline.py (default: {DEFAULT_GPU_ARCH}; legacy 'apple9' maps to '{DEFAULT_GPU_ARCH}')")
    cp.add_argument("--title-id", dest="title_id", default=None, help="Optional expected 16-hex Title ID to verify against job_meta.json")

    return ap


def main(argv: list[str] | None = None) -> int:
    args = _build_parser().parse_args(argv)
    try:
        if args.command == "compile-job":
            compile_job(
                args.job_zip,
                args.out_zip,
                build_pso=bool(args.build_pso),
                gpu=args.gpu,
                expected_title_id=args.title_id,
            )
            return 0
    except WorkerInputError as exc:
        print(f"[RED] split_mac_worker: {exc}", file=sys.stderr)
        return 2
    except Exception as exc:
        print(f"[RED] split_mac_worker: {exc}", file=sys.stderr)
        return 1
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
