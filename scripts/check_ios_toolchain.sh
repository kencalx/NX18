#!/bin/bash
# Preflight check for NX 18 Beam for iOS + macOS cross-compilation dev environment.
# Verifies Xcode 27.x, iOS/Simulator/macOS SDKs, Metal 4 toolchain + metal-tt,
# Rust + aarch64-apple-{darwin,ios,ios-sim} targets, .NET SDK, C/C++ build tools,
# Python venv modules, and in-repo native tools. Exits non-zero if any required tool is missing.
set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
FAIL=0
WARN=0

ok()   { printf "  [OK]   %s\n" "$*"; }
warn() { printf "  [WARN] %s\n" "$*"; WARN=$((WARN + 1)); }
red()  { printf "  [RED]  %s\n" "$*"; FAIL=$((FAIL + 1)); }

echo "=== NX 18 Beam for iOS Dev Toolchain Check ==="

# 1. Xcode & Apple SDKs
if xc_ver=$(xcodebuild -version 2>/dev/null | tr '\n' ' ' | sed 's/  */ /g; s/ $//'); then
  ok "Xcode: $xc_ver ($(xcode-select -p 2>/dev/null || echo unknown))"
else
  red "Xcode not found or xcode-select not configured"
fi

for sdk in macosx iphoneos iphonesimulator; do
  if sv=$(xcrun --sdk "$sdk" --show-sdk-version 2>/dev/null); then
    ok "SDK $sdk: $sv"
  else
    red "SDK $sdk missing"
  fi
done

if mtl=$(xcrun --sdk iphoneos metal --version 2>&1 | head -n 1); then
  ok "Metal compiler (iphoneos): $mtl"
else
  red "Metal toolchain (iphoneos) missing (run: xcodebuild -downloadComponent MetalToolchain)"
fi

if mtt=$(xcrun --sdk iphoneos -f metal-tt 2>/dev/null); then
  ok "metal-tt: $mtt"
else
  warn "metal-tt not found via xcrun --sdk iphoneos -f metal-tt (offline PSO archive build disabled)"
fi

# 2. Rust & iOS cross-compilation targets
if command -v rustc >/dev/null 2>&1 && command -v cargo >/dev/null 2>&1 && command -v rustup >/dev/null 2>&1; then
  ok "Rust: $(rustc --version) | $(cargo --version)"
  installed_targets=$(rustup target list --installed 2>/dev/null || true)
  for tgt in aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim; do
    if printf '%s\n' "$installed_targets" | grep -qx "$tgt"; then
      ok "Rust target: $tgt"
    else
      red "Rust target missing: $tgt (run: rustup target add $tgt)"
    fi
  done
  forge_found=""
  for cand in \
    "${FORGE_BIN:-}" \
    "$(command -v rforge 2>/dev/null || true)" \
    "$(command -v forge 2>/dev/null || true)" \
    "${FORGE_HOME:-/Volumes/LaCie/tools/forge}/bin/forge" \
    "$HOME/.forge/bin/forge"
  do
    if [ -n "$cand" ] && [ -x "$cand" ] && "$cand" --forge-version >/dev/null 2>&1; then
      forge_found="$cand"
      break
    fi
  done
  if [ -n "$forge_found" ]; then
    forge_ver=$("$forge_found" --forge-version 2>/dev/null | head -n 1 || true)
    ok "Forge: $forge_ver ($forge_found)"
  fi
else
  red "Rust toolchain (rustc/cargo/rustup) missing"
fi

# 3. .NET SDK (macOS NativeAOT + Milestone 5 iOS NativeAOT workload check)
if command -v dotnet >/dev/null 2>&1; then
  sdks=$(dotnet --list-sdks 2>/dev/null | tr '\n' ';' | sed 's/;*$//')
  ok ".NET SDK: $sdks"
  if dotnet workload list 2>/dev/null | grep -Eq '^[[:space:]]*ios[[:space:]]'; then
    ok ".NET iOS workload: installed (ready for Milestone 5 net11.0-ios NativeAOT)"
  else
    warn ".NET iOS workload not installed yet (only needed for Milestone 5 offline on-device dmsh_xlate; install with: sudo dotnet workload install ios)"
  fi
else
  red ".NET SDK missing"
fi

# 4. Build & packaging CLI tools
for bin in cmake ninja xcodegen pkg-config zstd lz4 ldid git; do
  if p=$(command -v "$bin" 2>/dev/null); then
    v=$("$bin" --version 2>&1 | head -n 1 || true)
    ok "$bin: $p ($v)"
  else
    red "$bin missing (install via Homebrew)"
  fi
done

# 5. Python 3 & NX 18 venv modules
PY="$REPO/.venv/bin/python3"
[ -x "$PY" ] || PY="/Volumes/LaCie/venv/bin/python3"
[ -x "$PY" ] || PY="$(command -v python3 2>/dev/null || true)"
if [ -n "$PY" ] && [ -x "$PY" ]; then
  if "$PY" -c 'import lz4, capstone, fontTools, nsz, zbic
try:
    import compression.zstd
except ImportError:
    import backports.zstd' 2>/dev/null; then
    ok "Python venv: $PY ($("$PY" --version 2>&1)) with lz4, capstone, fontTools, nsz, zbic, zstd (compression.zstd / backports.zstd)"
  else
    red "Python at $PY is missing one or more NX 18 modules (lz4, capstone, fontTools, nsz, zbic, compression.zstd/backports.zstd)"
  fi
else
  red "Python 3 not found"
fi

# 6. Repo native tools
if [ -x "$REPO/dm/tools/nx18_fast_bin/nx18-fast" ]; then
  sha=$("$REPO/dm/tools/nx18_fast_bin/nx18-fast" --source-sha 2>/dev/null || true)
  ok "nx18-fast: ready (source-sha $sha)"
else
  red "dm/tools/nx18_fast_bin/nx18-fast missing"
fi

if [ -x "$REPO/dm/gfx/tools/dmsh_xlate_bin/dmsh_xlate" ]; then
  sha=$("$REPO/dm/gfx/tools/dmsh_xlate_bin/dmsh_xlate" --source-sha 2>/dev/null || true)
  ok "dmsh_xlate: ready (source-sha $sha)"
else
  red "dm/gfx/tools/dmsh_xlate_bin/dmsh_xlate missing"
fi

if [ -x "$REPO/dm/gfx/tools/spirv_cross_bin/spirv-cross" ]; then
  ok "spirv-cross: ready"
else
  red "dm/gfx/tools/spirv_cross_bin/spirv-cross missing"
fi

# 7. Milestone 5 iOS offline shader & canonical prep static libraries
for entry in \
  "libspirv_cross_ios.a:/Volumes/LaCie/tools/spirv-cross-ios/iphoneos/libspirv_cross_ios.a" \
  "libdmsh_xlate_ios.a:/Volumes/LaCie/tools/dmsh-xlate-ios/iphoneos/libdmsh_xlate_ios.a" \
  "libpython3.13.a:/Volumes/LaCie/tools/python-ios/iphoneos/libpython3.13.a" \
  "libcapstone_ios.a:/Volumes/LaCie/tools/capstone-ios/iphoneos/libcapstone_ios.a"; do
  label="${entry%%:*}"
  path="${entry#*:}"
  if [ -f "$path" ]; then
    sz=$(stat -f %z "$path" 2>/dev/null || echo 0)
    ok "iOS static lib $label: $path ($(( sz / 1048576 )) MiB)"
  else
    warn "iOS static lib $label not found at $path (100% offline on-device build degraded)"
  fi
done
if [ -f "/Volumes/LaCie/tools/capstone-ios/include/capstone/capstone.h" ]; then
  ok "Capstone header: /Volumes/LaCie/tools/capstone-ios/include/capstone/capstone.h"
else
  warn "Capstone header missing at /Volumes/LaCie/tools/capstone-ios/include/capstone/capstone.h"
fi

echo "=== Summary: $FAIL failed, $WARN warnings ==="
exit $(( FAIL > 0 ? 1 : 0 ))
