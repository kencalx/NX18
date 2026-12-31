#!/bin/sh
# Builds the repository's two C# tools as native executables (NativeAOT), universal (arm64 and x86_64) as spirv-cross is, so running them needs no .NET (GitHub issue #1853);
# building them needs the .NET SDK 10:
#   dmsh_xlate → dm/gfx/tools/dmsh_xlate_bin/dmsh_xlate   the shader translator (Ryujinx's shader library, dm/third_party/ryujinx), part of the translation chain
#   nx_extract → dm/tools/nx_extract_bin/nx_extract        NSP extraction (LibHac)
# Each prints the digest of its sources with --source-sha (nx_extract embeds them; the translator has dmsh_chain.py --xlate-source-sha, which covers dm/third_party/ryujinx too, compiled in):
# tool_lock.py refuses a translator, and the NSP script an nx_extract, not built from the sources in the repository.
# The build is not byte-reproducible (the linker gives each build its own UUID): a rebuild of the same sources has another fingerprint. So rebuild only after changing a tool's sources, then:
#   dmsh_xlate: tool_lock.py --update-lock and dmsh_chain.py --header, commit the binary with the lock and the header (a chain change: rebuild the shaders), and check that the translator's
#               output is the same as before for the shaders of a game (or say why it changes);
#   nx_extract: commit the binary with the sources.
# Usage: native_tools.sh [dmsh_xlate] [nx_extract]   (default: both)   Environment: WORK=folder for the intermediate files (default: a temporary folder)
set -eu
REPO=$(cd "$(dirname "$0")/../.." && pwd)
WORK=${WORK:-$(mktemp -d -t native_tools)}
mkdir -p "$WORK"

build() {   # <name> <csproj> <output executable> [more dotnet publish arguments]
    command -v dotnet > /dev/null || { echo '[RED] building the native tools needs the .NET SDK 10 (brew install --cask dotnet-sdk); running them does not' >&2; exit 1; }
    name=$1; csproj=$2; out=$3; shift 3
    for rid in osx-arm64 osx-x64; do   # NativeAOT compiles one architecture per publish; the SDK cross-compiles the other
        dotnet publish "$csproj" -c Release -r "$rid" -nologo -v quiet --artifacts-path "$WORK/$name-artifacts" -o "$WORK/$name-$rid" "$@" > "$WORK/$name-$rid.log" 2>&1 \
            || { tail -20 "$WORK/$name-$rid.log" >&2; echo "[RED] $name did not build for $rid (log: $WORK/$name-$rid.log)" >&2; exit 1; }
        # A weak import is a libSystem function newer than the executable's minimum macOS: it binds to 0 on a Mac without it, and the runtime calls it unchecked. A .NET whose native
        # libraries were configured against the current SDK (a source-built one, such as Homebrew's formula) gives these; Microsoft's SDK (the cask) does not (GitHub issue #2190: pipe2)
        weak=$(nm -m -u "$WORK/$name-$rid/$name" | grep -w weak || true)
        [ -z "$weak" ] || { echo "$weak" >&2; echo "[RED] $name ($rid) imports functions its minimum macOS does not have, and would crash at address 0 there: build with Microsoft's .NET SDK (brew install --cask dotnet-sdk), not a source-built one" >&2; exit 1; }
    done
    lipo -create "$WORK/$name-osx-arm64/$name" "$WORK/$name-osx-x64/$name" -output "$out"
    for a in arm64 x86_64; do sha=$(arch -"$a" "$out" --source-sha); echo "$name ($a): source $sha"; done
    echo "$name: sha256 $(shasum -a 256 "$out" | cut -c1-64), $(wc -c < "$out" | tr -d ' ') bytes"
}

find_forge() {
    [ "${NX18_USE_FORGE:-1}" != "0" ] || return 1
    for cand in \
        "${FORGE_BIN:-}" \
        "$(command -v rforge 2>/dev/null || true)" \
        "$(command -v forge 2>/dev/null || true)" \
        "${FORGE_HOME:-/Volumes/LaCie/tools/forge}/bin/forge" \
        "$HOME/.forge/bin/forge"
    do
        [ -n "$cand" ] && [ -x "$cand" ] || continue
        if "$cand" --forge-version >/dev/null 2>&1; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

find_blaze() {
    [ "${NX18_USE_BLAZE:-1}" != "0" ] || return 1
    for cand in \
        "${BLAZE_BIN:-}" \
        "$(command -v blaze 2>/dev/null || true)" \
        "${BLAZE_HOME:-/Volumes/LaCie/tools/blaze}/bin/blaze" \
        "$HOME/.blaze/bin/blaze"
    do
        [ -n "$cand" ] && [ -x "$cand" ] || continue
        if "$cand" --version >/dev/null 2>&1; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

for t in ${*:-dmsh_xlate nx_extract}; do
    case $t in
        dmsh_xlate)   # its source digest, Ryujinx's sources included, compiled in (dmsh_xlate.csproj XlateSourceSha; upstream NXNative f856c78d5)
            xlate_sha=$(python3 "$REPO/dm/gfx/tools/dmsh_chain.py" --xlate-source-sha) || { echo '[RED] dmsh_chain.py --xlate-source-sha failed' >&2; exit 1; }
            build dmsh_xlate "$REPO/dm/gfx/tools/dmsh_xlate/dmsh_xlate.csproj" "$REPO/dm/gfx/tools/dmsh_xlate_bin/dmsh_xlate" "-p:XlateSourceSha=$xlate_sha" ;;
        nx_extract) build nx_extract "$REPO/dm/tools/nx_extract/nx_extract.csproj" "$REPO/dm/tools/nx_extract_bin/nx_extract" ;;
        nx18_fast)
            command -v cargo > /dev/null || { echo '[RED] building nx18-fast needs Rust (cargo)' >&2; exit 1; }
            if [ "${NX18_BLAZE_PRECHECK:-0}" = "1" ] && find_blaze >/dev/null 2>&1; then
                sh "$REPO/dm/tools/rust_blaze.sh" check nx18_fast
            fi
            fast_target_dir="${CARGO_TARGET_DIR:-$REPO/dm/tools/nx18_fast/target}"
            fast_builder="cargo"
            if forge_bin=$(find_forge); then
                if [ -z "${FORGE_HOME:-}" ]; then
                    case "$forge_bin" in
                        /Volumes/LaCie/tools/forge/bin/*) export FORGE_HOME="/Volumes/LaCie/tools/forge" ;;
                    esac
                fi
                if MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-27.2}" "$forge_bin" build --manifest-path "$REPO/dm/tools/nx18_fast/Cargo.toml" --release --bin nx18-fast; then
                    fast_builder="forge"
                else
                    echo "nx18-fast: forge build failed; falling back to cargo" >&2
                fi
            fi
            if [ "$fast_builder" != "forge" ]; then
                MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-27.2}" cargo build --manifest-path "$REPO/dm/tools/nx18_fast/Cargo.toml" --release --bin nx18-fast
            fi
            mkdir -p "$REPO/dm/tools/nx18_fast_bin"
            cp "$fast_target_dir/release/nx18-fast" "$REPO/dm/tools/nx18_fast_bin/nx18-fast.tmp"
            chmod +x "$REPO/dm/tools/nx18_fast_bin/nx18-fast.tmp"
            mv -f "$REPO/dm/tools/nx18_fast_bin/nx18-fast.tmp" "$REPO/dm/tools/nx18_fast_bin/nx18-fast"
            echo "nx18-fast ($fast_builder): source $("$REPO/dm/tools/nx18_fast_bin/nx18-fast" --source-sha), sha256 $(shasum -a 256 "$REPO/dm/tools/nx18_fast_bin/nx18-fast" | cut -c1-64)" ;;
        nx18_fast_check)
            sh "$REPO/dm/tools/rust_blaze.sh" check nx18_fast ;;
        ray_check)
            sh "$REPO/dm/tools/rust_blaze.sh" check ray ;;
        nuitka)
            py_bin="${NX18_PYTHON:-$REPO/.venv/bin/python3}"
            [ -x "$py_bin" ] || py_bin="python3"
            "$py_bin" "$REPO/dm/tools/nuitka_build.py" --modules ;;
        *) echo "usage: native_tools.sh [dmsh_xlate] [nx_extract] [nx18_fast] [nx18_fast_check] [ray_check] [nuitka]" >&2; exit 2 ;;
    esac
done
