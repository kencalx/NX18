#!/usr/bin/env python3
"""Build the universal DM_GAME_DYNAMIC iOS Metal 4 host static archive (libnx18_ios_host.a).

Links dm/host (with DM_GAME_DYNAMIC runtime profile), dm/gfx (NVN on Metal 4),
dm/ios/Sources (front_ios.m, DmGamepad.m, DmCapture.m, DmVitals.m, CloudSaves.m,
SaveSync.m, and the isolated DmIOSHostUI Swift module), libvpx, libzstd, libdeflate, and rpmalloc into
a single arm64-apple-ios static archive linked via `-force_load` into NX 18 Beam for iOS.
"""
import argparse
import concurrent.futures
import glob
import hashlib
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

DEFAULT_IOS_MIN = "27.2"
IOS_CPU = "apple-m3"  # LSE atomics; runs on all supported Metal 4 iPads (M3/M4+) and iPhones (A20+)

WARN_FLAGS = [
    "-Wno-everything",
    "-Wdeprecated-declarations",
    "-Wunguarded-availability-new",
    "-Werror=implicit-function-declaration",
    "-Werror=implicit-int",
    "-Werror=int-conversion",
    "-Werror=incompatible-function-pointer-types",
]


def read_ios_min(dm_dir: Path) -> str:
    yml = dm_dir / "ios" / "project.yml"
    if yml.is_file():
        m = re.search(r'^\s*iOS:\s*"([^"]+)"', yml.read_text(encoding="utf-8"), re.M)
        if m:
            return m.group(1)
    return DEFAULT_IOS_MIN


def parse_host_makefile(host_dir: Path) -> tuple[list[str], set[str]]:
    """Derive host source names and LTO_SKIP files from dm/host/Makefile (excluding *_mac.*)."""
    mk = host_dir / "Makefile"
    explicit: list[str] = []
    lto_skip: set[str] = {"hle_bigstack.c"}
    if mk.is_file():
        txt = mk.read_text(encoding="utf-8")
        m_src = re.search(r"^SRC\s*=\s*(.+)$", txt, re.M)
        if m_src:
            rhs = re.sub(r"\$\([^)]*\)", "", m_src.group(1))
            for tok in rhs.split():
                if tok.endswith((".c", ".m", ".S")) and not Path(tok).stem.endswith("_mac"):
                    if tok not in explicit:
                        explicit.append(tok)
        m_lto = re.search(r"^LTO_SKIP\s*=\s*(.+)$", txt, re.M)
        if m_lto:
            lto_skip = {tok for tok in m_lto.group(1).split() if tok}
    if not explicit:
        explicit = [
            "main.c",
            "loader.c",
            "hle.c",
            "crash.c",
            "stall.c",
            "probe.c",
            "thread.c",
            "frame_wg.c",
            "save_sync.c",
            "pgo.c",
            "runtime_profile.c",
            "memstat.m",
            "state_report.m",
            "haptics_apple.m",
            "pad_switch2_apple.m",
            "net_apple.m",
            "replay_clip.m",
            "dm_stream.m",
            "dm_ioreport.c",
            "dm_cssc.c",
            "web_apple.m",
            "entry.S",
        ]
    hle_files = sorted(
        Path(p).name
        for p in glob.glob(str(host_dir / "hle_*.c"))
        if not Path(p).stem.endswith("_mac")
    )
    ordered = list(dict.fromkeys([*explicit, *hle_files]))
    return ordered, lto_skip


def run_capture(cmd):
    return subprocess.check_output(cmd, text=True).strip()


def depfile_inputs(dep_path: Path):
    if not dep_path.is_file():
        return None
    raw = dep_path.read_text(encoding="utf-8", errors="replace").replace("\\\n", " ")
    if ":" not in raw:
        return None
    rhs = raw.split(":", 1)[1]
    return [Path(tok) for tok in shlex.split(rhs)]


def needs_rebuild(out_path: Path, cmd_key: str, extra_deps, dep_path: Path | None = None) -> bool:
    stamp_path = out_path.with_suffix(out_path.suffix + ".key")
    if not out_path.is_file() or not stamp_path.is_file():
        return True
    if stamp_path.read_text(encoding="utf-8") != cmd_key:
        return True
    out_mtime = out_path.stat().st_mtime
    for p in extra_deps:
        if not p.is_file() or p.stat().st_mtime > out_mtime:
            return True
    if dep_path is not None:
        deps = depfile_inputs(dep_path)
        if deps is None:
            return True
        for p in deps:
            if not p.is_file() or p.stat().st_mtime > out_mtime:
                return True
    return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument(
        "--out-dir",
        default=os.environ.get("NX18_IOS_HOST_BUILD_DIR", "/Volumes/LaCie/tools/nx18-ios-host-build"),
        help="Build directory for objects and libnx18_ios_host.a",
    )
    ap.add_argument("--print-lib", action="store_true", help="Print archive path on stdout when done")
    ap.add_argument(
        "--include-swift-ui",
        action="store_true",
        help="Also compile dm/ios/Sources/*.swift into DmIOSHostUI inside libnx18_ios_host.a (omitted by default when NX18BeamIOS compiles GateUI directly)",
    )
    args = ap.parse_args()

    repo_root = Path(__file__).resolve().parents[2]
    dm_dir = repo_root / "dm"
    host_dir = dm_dir / "host"
    gfx_dir = dm_dir / "gfx"
    ios_src_dir = dm_dir / "ios" / "Sources"
    vpx_dir = dm_dir / "third_party" / "libvpx"
    zstd_dir = dm_dir / "third_party" / "zstd"
    libdeflate_dir = dm_dir / "third_party" / "libdeflate"
    rpmalloc_dir = dm_dir / "third_party" / "rpmalloc"

    out_dir = Path(args.out_dir).resolve()
    gen_dir = out_dir / "gen"
    obj_dir = out_dir / "obj"
    gen_dir.mkdir(parents=True, exist_ok=True)
    obj_dir.mkdir(parents=True, exist_ok=True)
    lib_out = out_dir / "libnx18_ios_host.a"

    sdk = run_capture(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"])
    clang = run_capture(["xcrun", "--sdk", "iphoneos", "-f", "clang"])
    swiftc = run_capture(["xcrun", "--sdk", "iphoneos", "-f", "swiftc"])
    libtool = run_capture(["xcrun", "--sdk", "iphoneos", "-f", "libtool"])
    sdk_ver = run_capture(["xcrun", "--sdk", "iphoneos", "--show-sdk-build-version"])
    ios_min = read_ios_min(dm_dir)
    use_lto = os.environ.get("NX18_LTO", "0") not in ("0", "", "false", "False")

    # 1. Generate dynamic game_profile.h (DM_GAME_DYNAMIC=1)
    profile_h = gen_dir / "game_profile.h"
    subprocess.run(
        [sys.executable, str(dm_dir / "games" / "game.py"), "runtime_header", str(profile_h)],
        check=True,
    )

    # 2. Generate iOS host Metal shaders header (host_msl_gen.h)
    msl_h = gen_dir / "host_msl_gen.h"
    msl_files = sorted(glob.glob(str(gfx_dir / "msl" / "*.metal")))
    subprocess.run(
        [
            sys.executable,
            str(gfx_dir / "tools" / "host_msl.py"),
            "--sdk",
            "iphoneos",
            "--min",
            ios_min,
            str(msl_h),
            *msl_files,
        ],
        check=True,
    )

    # 3. Tiny strong marker so BeamIOSMain can verify real host linkage
    marker_c = gen_dir / "beam_host_marker.c"
    marker_src = "int beam_ios_has_real_host(void) { return 1; }\n"
    if not marker_c.is_file() or marker_c.read_text(encoding="utf-8") != marker_src:
        marker_c.write_text(marker_src, encoding="utf-8")

    # 4. Collect C / ObjC / Assembly compile jobs
    common_target = ["-isysroot", sdk, "-target", f"arm64-apple-ios{ios_min}", f"-mcpu={IOS_CPU}"]
    host_incs = [
        f"-I{gen_dir}",
        f"-I{host_dir}",
        f"-I{gfx_dir / 'nvn' / 'include'}",
        f"-I{gfx_dir / 'nvn'}",
        f"-I{gfx_dir / 'tex'}",
        f"-I{gfx_dir}",
        f"-I{ios_src_dir}",
        f"-I{vpx_dir}",
        f"-I{zstd_dir}",
        f"-I{libdeflate_dir}",
        f"-I{rpmalloc_dir}",
        f"-I{dm_dir / 'third_party' / 'stb_vorbis'}",
    ]
    host_defs = [
        "-DDM_NO_DAV1D",
        "-DDM_ZSTD=1",
        "-DDM_LIBDEFLATE=1",
        "-DDM_RPMALLOC=1",
        "-DDM_ACCELERATE=1",
        "-DNX18_HAS_BIGSTACK=1",
    ]
    libzt_dir = Path(os.environ.get("LIBZT_DIR", "/Volumes/LaCie/tools/libzt"))
    if (libzt_dir / "iphoneos" / "libzt.a").is_file() and (libzt_dir / "include" / "ZeroTierSockets.h").is_file():
        host_incs.append(f"-I{libzt_dir / 'include'}")
        host_defs.append("-DNX18_HAS_LIBZT=1")

    jobs = []  # (src_path, obj_path, flags)

    def add_job(src: Path, rel_tag: str, flags: list[str]):
        flat = rel_tag.replace("/", "__")
        obj = obj_dir / f"{flat}.o"
        jobs.append((src, obj, flags))

    # Host C / ObjC / Assembly (derived directly from dm/host/Makefile excluding *_mac.*)
    host_sources, lto_skip = parse_host_makefile(host_dir)
    for name in host_sources:
        if Path(name).stem.endswith("_mac"):
            continue
        src = host_dir / name
        if not src.is_file():
            continue
        fl = [*common_target, "-O2", "-g", *WARN_FLAGS, *host_incs, *host_defs]
        if src.suffix in (".c", ".m"):
            fl.extend(["-std=gnu11", "-fobjc-arc"])
            if name in lto_skip:
                fl.append("-fno-lto")
            elif use_lto:
                fl.append("-flto=thin")
        if name == "main.c":
            fl.append("-Dmain=dm_main")
        add_job(src, f"host/{name}", fl)

    # GFX (NVN on Metal 4 + tex)
    gfx_patterns = [
        gfx_dir / "*.c",
        gfx_dir / "nvn" / "*.c",
        gfx_dir / "nvn" / "*.m",
        gfx_dir / "nvn" / "*.S",
        gfx_dir / "tex" / "*.c",
        gfx_dir / "tex" / "*.m",
    ]
    gfx_sources = sorted(Path(p) for pat in gfx_patterns for p in glob.glob(str(pat)))
    for src in gfx_sources:
        if src.stem.endswith("_mac"):
            continue
        fl = [*common_target, "-O2", "-g", *WARN_FLAGS, *host_incs, *host_defs]
        if src.suffix in (".c", ".m"):
            fl.extend(["-std=gnu11", "-fobjc-arc"])
            if use_lto:
                fl.append("-flto=thin")
        add_job(src, f"gfx/{src.relative_to(gfx_dir)}", fl)

    # iOS front-end ObjC sources (excluding main.m, which BeamIOSMain.m replaces)
    for src in sorted(ios_src_dir.glob("*.m")):
        if src.name == "main.m":
            continue
        fl = [*common_target, "-O2", "-g", "-std=gnu11", "-fobjc-arc", "-fmodules", *WARN_FLAGS, *host_incs, *host_defs]
        add_job(src, f"ios/{src.name}", fl)

    # Host marker
    add_job(marker_c, "gen/beam_host_marker.c", [*common_target, "-O2", "-g", "-std=gnu11"])

    # Third-party libvpx
    for src in sorted(vpx_dir.rglob("*.c")):
        fl = [*common_target, "-O2", "-g", *WARN_FLAGS, f"-I{vpx_dir}", f"-I{vpx_dir / 'config'}"]
        add_job(src, f"vpx/{src.relative_to(vpx_dir)}", fl)

    # Third-party zstd
    zstd_c = zstd_dir / "zstddeclib.c"
    add_job(zstd_c, "zstd/zstddeclib.c", [*common_target, "-O3", "-g", *WARN_FLAGS, f"-I{zstd_dir}"])

    # Third-party libdeflate (decompressor + checksums + CPU dispatch)
    for src in sorted((libdeflate_dir / "lib").rglob("*.c")):
        fl = [*common_target, "-O3", "-g", "-fvisibility=hidden", *WARN_FLAGS, f"-I{libdeflate_dir}"]
        add_job(src, f"libdeflate/{src.relative_to(libdeflate_dir)}", fl)

    # Third-party rpmalloc (v1.4.5, lock-free per-thread Unreal small/medium allocator)
    rpmalloc_c = rpmalloc_dir / "rpmalloc.c"
    add_job(
        rpmalloc_c,
        "rpmalloc/rpmalloc.c",
        [
            *common_target,
            "-O3",
            "-g",
            *(["-flto=thin"] if use_lto else []),
            "-fvisibility=hidden",
            "-DENABLE_OVERRIDE=0",
            "-DENABLE_PRELOAD=0",
            *WARN_FLAGS,
            f"-I{rpmalloc_dir}",
        ],
    )

    rebuilt_any = False

    def compile_one(job):
        src, obj, fl = job
        dep = obj.with_suffix(".d")
        cmd = [clang, *fl, "-MMD", "-MP", "-MF", str(dep), "-c", str(src), "-o", str(obj)]
        key = hashlib.sha256(f"{sdk_ver}\0{' '.join(cmd)}".encode()).hexdigest()
        if not needs_rebuild(obj, key, [src], dep_path=dep):
            return False, obj
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError(f"clang failed for {src}:\n{r.stderr}\n{r.stdout}")
        obj.with_suffix(obj.suffix + ".key").write_text(key, encoding="utf-8")
        return True, obj

    objs = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 8) as pool:
        futs = [pool.submit(compile_one, j) for j in jobs]
        for fut in concurrent.futures.as_completed(futs):
            did_build, obj = fut.result()
            if did_build:
                rebuilt_any = True
            objs.append(obj)

    # 5. Optionally compile dm/ios/Sources/*.swift as isolated DmIOSHostUI Swift module
    swift_obj = obj_dir / "dm_ios_swift.o"
    if args.include_swift_ui:
        swift_files = sorted(ios_src_dir.glob("*.swift"))
        bridging_h = ios_src_dir / "DmIOS-Bridging-Header.h"
        swift_cache = out_dir / "swift-module-cache"
        swift_cache.mkdir(parents=True, exist_ok=True)
        swift_cmd = [
            swiftc,
            "-c",
            "-wmo",
            "-O",
            "-g",
            "-swift-version",
            "6",
            "-parse-as-library",
            "-sdk",
            sdk,
            "-target",
            f"arm64-apple-ios{ios_min}",
            "-module-name",
            "DmIOSHostUI",
            "-module-cache-path",
            str(swift_cache),
            "-import-objc-header",
            str(bridging_h),
            "-I",
            str(ios_src_dir),
            "-I",
            str(host_dir),
            "-I",
            str(gen_dir),
            "-o",
            str(swift_obj),
            *[str(p) for p in swift_files],
        ]
        swift_headers = sorted(ios_src_dir.glob("*.h")) + [host_dir / "save_sync.h", host_dir / "dm_input.h"]
        swift_deps = [*swift_files, *[h for h in swift_headers if h.is_file()]]
        swift_key = hashlib.sha256(f"{sdk_ver}\0{' '.join(swift_cmd)}".encode()).hexdigest()
        if needs_rebuild(swift_obj, swift_key, swift_deps):
            r = subprocess.run(swift_cmd, capture_output=True, text=True)
            if r.returncode != 0:
                raise RuntimeError(f"swiftc failed for DmIOSHostUI:\n{r.stderr}\n{r.stdout}")
            swift_obj.with_suffix(swift_obj.suffix + ".key").write_text(swift_key, encoding="utf-8")
            rebuilt_any = True
        objs.append(swift_obj)
    else:
        for stale in (swift_obj, swift_obj.with_suffix(swift_obj.suffix + ".key")):
            if stale.exists():
                stale.unlink()
                rebuilt_any = True

    objs.sort()
    # 6. Archive into libnx18_ios_host.a
    if rebuilt_any or not lib_out.is_file():
        tmp_lib = out_dir / f".libnx18_ios_host.{os.getpid()}.a"
        try:
            subprocess.run(
                [libtool, "-static", "-no_warning_for_no_symbols", "-o", str(tmp_lib), *[str(o) for o in objs]],
                check=True,
            )
            os.replace(tmp_lib, lib_out)
        finally:
            if tmp_lib.exists():
                tmp_lib.unlink()
        print(f"==> Built {lib_out} ({len(objs)} objects, {lib_out.stat().st_size / (1024 * 1024):.1f} MB)", file=sys.stderr)
    else:
        print(f"==> Up-to-date {lib_out} ({len(objs)} objects)", file=sys.stderr)

    if args.print_lib:
        print(str(lib_out))


if __name__ == "__main__":
    main()
