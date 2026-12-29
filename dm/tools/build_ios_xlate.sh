#!/usr/bin/env bash
set -euo pipefail

# Build NativeAOT C-ABI shader translator libraries (wrapping dm/gfx/tools/dmsh_xlate/Program.cs
# + vendored Ryujinx.Graphics.Shader) for:
#   - macOS arm64 (osx-arm64): shared dylib + static archive for macOS C & Python parity tests
#   - iOS arm64   (ios-arm64): static archive + bundled NativeAOT runtime archives + ldflags.txt
#
# Outputs under ${XLATE_IOS_DIR:-/Volumes/LaCie/tools/dmsh-xlate-ios}:
#   macosx/libdmsh_xlate_macos.dylib   - macOS arm64 shared C-ABI library
#   macosx/libdmsh_xlate_macos.a       - macOS arm64 static C-ABI archive
#   macosx/runtime/                    - macOS NativeAOT static runtime archives + bootstrapper
#   macosx/ldflags.txt                 - exact static linker flags for macOS arm64
#   iphoneos/libdmsh_xlate_ios.a       - iOS arm64 static C-ABI archive
#   iphoneos/runtime/                  - iOS NativeAOT static runtime archives + bootstrapper
#   iphoneos/ldflags.txt               - exact static linker flags for arm64-apple-ios
#
# Usage: build_ios_xlate.sh [all|macos|ios]   (default: all)

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
CSPROJ="$REPO/dm/gfx/tools/dmsh_xlate_ios/dmsh_xlate_ios.csproj"
HEADER_DIR="$REPO/dm/host"

OUT_ROOT="${XLATE_IOS_DIR:-/Volumes/LaCie/tools/dmsh-xlate-ios}"
export NUGET_PACKAGES="${NUGET_PACKAGES:-/Volumes/LaCie/tools/nuget-packages}"
export DOTNET_CLI_HOME="${DOTNET_CLI_HOME:-$OUT_ROOT/dotnet-home}"
export DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1
export DOTNET_CLI_TELEMETRY_OPTOUT=1

IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-27.2}"
TARGET="${1:-all}"

command -v dotnet >/dev/null 2>&1 || {
  echo "[RED] dotnet SDK 11 is required to build dmsh_xlate_ios" >&2
  exit 1
}

if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

XLATE_SHA="$(python3 "$REPO/dm/gfx/tools/dmsh_chain.py" --xlate-source-sha)"
echo "==> dmsh_xlate_ios source sha: $XLATE_SHA"

mkdir -p "$OUT_ROOT" "$NUGET_PACKAGES" "$DOTNET_CLI_HOME"

resolve_nativeaot_runtime_dir() {
  local rid="$1"
  local pkg_root="$NUGET_PACKAGES/microsoft.netcore.app.runtime.nativeaot.${rid}"
  local found=""
  if [[ -d "$pkg_root" ]]; then
    found="$(ls -d "$pkg_root"/*/runtimes/"$rid"/native 2>/dev/null | sort -V | tail -n 1 || true)"
  fi
  if [[ -z "$found" || ! -d "$found" ]]; then
    echo "[RED] Could not locate NativeAOT runtime pack for $rid under $pkg_root" >&2
    exit 1
  fi
  printf '%s\n' "$found"
}

stage_runtime_libs() {
  local src_dir="$1"
  local dst_dir="$2"
  rm -rf "$dst_dir"
  mkdir -p "$dst_dir"

  local libs=(
    libbootstrapperdll.o
    libSystem.Native.a
    libSystem.Globalization.Native.a
    libSystem.IO.Compression.Native.a
    libSystem.Net.Security.Native.a
    libSystem.Security.Cryptography.Native.Apple.a
    libRuntime.WorkstationGC.a
    libeventpipe-disabled.a
    libRuntime.VxsortDisabled.a
    libstandalonegc-disabled.a
    libaotminipal.a
    libstdc++compat.a
    libz.a
    libbrotlienc.a
    libbrotlidec.a
    libbrotlicommon.a
    libzstd.a
  )

  for f in "${libs[@]}"; do
    if [[ -f "$src_dir/$f" ]]; then
      cp -f "$src_dir/$f" "$dst_dir/$f"
    fi
  done
}

write_ldflags() {
  local main_archive="$1"
  local rt_dir="$2"
  local out_file="$3"
  local os_kind="$4"

  local flags=("$main_archive")
  local ordered_rt=(
    libbootstrapperdll.o
    libSystem.Native.a
    libSystem.Globalization.Native.a
    libSystem.IO.Compression.Native.a
    libSystem.Net.Security.Native.a
    libSystem.Security.Cryptography.Native.Apple.a
    libRuntime.WorkstationGC.a
    libeventpipe-disabled.a
    libRuntime.VxsortDisabled.a
    libstandalonegc-disabled.a
    libaotminipal.a
    libstdc++compat.a
    libz.a
    libbrotlienc.a
    libbrotlidec.a
    libbrotlicommon.a
    libzstd.a
  )

  for f in "${ordered_rt[@]}"; do
    if [[ -f "$rt_dir/$f" ]]; then
      flags+=("$rt_dir/$f")
    fi
  done

  flags+=(-lc++ -ldl -lobjc -licucore -lm)
  if [[ ! -f "$rt_dir/libz.a" ]]; then
    flags+=(-lz)
  fi
  if [[ "$os_kind" == "macos" ]]; then
    flags+=(-L/usr/lib/swift -lswiftCore -lswiftFoundation)
  fi
  flags+=(
    -framework CoreFoundation
    -framework CryptoKit
    -framework Foundation
    -framework Network
    -framework Security
    -framework GSS
  )

  printf '%s\n' "${flags[*]}" > "$out_file"
}

verify_exported_symbols() {
  local bin="$1"
  local nm_flags="$2"
  local syms
  # shellcheck disable=SC2086
  syms="$(nm $nm_flags "$bin")"
  for sym in _nx18_xlate_source_sha _nx18_xlate_batch; do
    if ! printf '%s\n' "$syms" | grep -E " [TS] ${sym}$" >/dev/null; then
      echo "[RED] Missing exported symbol $sym in $bin" >&2
      exit 1
    fi
  done
}

build_macos() {
  local mac_dir="$OUT_ROOT/macosx"
  mkdir -p "$mac_dir"

  echo "==> Building macOS arm64 NativeAOT shared library (osx-arm64)"
  dotnet publish "$CSPROJ" \
    -c Release \
    -p:XlateRid=osx-arm64 \
    -p:NativeLib=Shared \
    -p:SharedLibraryInstallName="@rpath/libdmsh_xlate_macos.dylib" \
    -p:XlateSourceSha="$XLATE_SHA" \
    --artifacts-path "$OUT_ROOT/artifacts-macos-shared" \
    -o "$OUT_ROOT/publish-macos-shared" \
    -nologo -v minimal

  cp -f "$OUT_ROOT/publish-macos-shared/libdmsh_xlate_ios.dylib" "$mac_dir/libdmsh_xlate_macos.dylib"
  verify_exported_symbols "$mac_dir/libdmsh_xlate_macos.dylib" "-gU"

  echo "==> Building macOS arm64 NativeAOT static archive (osx-arm64)"
  dotnet publish "$CSPROJ" \
    -c Release \
    -p:XlateRid=osx-arm64 \
    -p:NativeLib=Static \
    -p:XlateSourceSha="$XLATE_SHA" \
    --artifacts-path "$OUT_ROOT/artifacts-macos-static" \
    -o "$OUT_ROOT/publish-macos-static" \
    -nologo -v minimal

  cp -f "$OUT_ROOT/publish-macos-static/libdmsh_xlate_ios.a" "$mac_dir/libdmsh_xlate_macos.a"
  verify_exported_symbols "$mac_dir/libdmsh_xlate_macos.a" "-g"

  local rt_src
  rt_src="$(resolve_nativeaot_runtime_dir osx-arm64)"
  stage_runtime_libs "$rt_src" "$mac_dir/runtime"
  write_ldflags "$mac_dir/libdmsh_xlate_macos.a" "$mac_dir/runtime" "$mac_dir/ldflags.txt" "macos"

  echo "==> macOS outputs:"
  ls -lh "$mac_dir/libdmsh_xlate_macos.dylib" "$mac_dir/libdmsh_xlate_macos.a" "$mac_dir/ldflags.txt"
}

build_ios() {
  local ios_dir="$OUT_ROOT/iphoneos"
  local verify_dir="$OUT_ROOT/verify-ios-link"
  mkdir -p "$ios_dir" "$verify_dir"

  echo "==> Building iOS arm64 NativeAOT static archive (ios-arm64)"
  dotnet publish "$CSPROJ" \
    -c Release \
    -p:XlateRid=ios-arm64 \
    -p:NativeLib=Static \
    -p:XlateSourceSha="$XLATE_SHA" \
    --artifacts-path "$OUT_ROOT/artifacts-ios-static" \
    -o "$OUT_ROOT/publish-ios-static" \
    -nologo -v minimal

  cp -f "$OUT_ROOT/publish-ios-static/libdmsh_xlate_ios.a" "$ios_dir/libdmsh_xlate_ios.a"
  verify_exported_symbols "$ios_dir/libdmsh_xlate_ios.a" "-g"

  local rt_src
  rt_src="$(resolve_nativeaot_runtime_dir ios-arm64)"
  stage_runtime_libs "$rt_src" "$ios_dir/runtime"
  write_ldflags "$ios_dir/libdmsh_xlate_ios.a" "$ios_dir/runtime" "$ios_dir/ldflags.txt" "ios"

  echo "==> Running arm64-apple-ios${IPHONEOS_DEPLOYMENT_TARGET} link test"
  cat > "$verify_dir/test_ios_xlate.c" <<'EOF'
#include <stddef.h>
#include "nx18_xlate.h"

int main(void) {
    char sha[64] = {0};
    char err[256] = {0};
    int r1 = nx18_xlate_source_sha(sha, sizeof(sha));
    int r2 = nx18_xlate_batch("/tmp/job.json", "/tmp/out", err, sizeof(err));
    return (r1 == 0 && r2 == 0) ? 0 : 1;
}
EOF

  # shellcheck disable=SC2046
  xcrun --sdk iphoneos clang \
    -target "arm64-apple-ios${IPHONEOS_DEPLOYMENT_TARGET}" \
    -Wl,-dead_strip \
    -I"$HEADER_DIR" \
    "$verify_dir/test_ios_xlate.c" \
    $(cat "$ios_dir/ldflags.txt") \
    -o "$verify_dir/test_ios_xlate"

  file "$verify_dir/test_ios_xlate"
  otool -L "$verify_dir/test_ios_xlate"
  echo "==> iOS outputs:"
  ls -lh "$ios_dir/libdmsh_xlate_ios.a" "$ios_dir/ldflags.txt"
}

case "$TARGET" in
  all)
    build_macos
    build_ios
    ;;
  macos)
    build_macos
    ;;
  ios)
    build_ios
    ;;
  *)
    echo "usage: build_ios_xlate.sh [all|macos|ios]" >&2
    exit 2
    ;;
esac
