#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
MANIFEST="$REPO_ROOT/dm/tools/nx18_fast/Cargo.toml"

export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-/Volumes/LaCie/tools/cargo-target/nx18_ios_core}"
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-27.2}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-27.2}"

find_forge() {
  [[ "${NX18_USE_FORGE:-1}" != "0" ]] || return 1
  local cand
  for cand in \
    "${FORGE_BIN:-}" \
    "$(command -v rforge 2>/dev/null || true)" \
    "$(command -v forge 2>/dev/null || true)" \
    "${FORGE_HOME:-/Volumes/LaCie/tools/forge}/bin/forge" \
    "$HOME/.forge/bin/forge"
  do
    [[ -n "$cand" && -x "$cand" ]] || continue
    if "$cand" --forge-version >/dev/null 2>&1; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

FORGE_CMD=""
if FORGE_CMD="$(find_forge)"; then
  if [[ -z "${FORGE_HOME:-}" && "$FORGE_CMD" == /Volumes/LaCie/tools/forge/bin/* ]]; then
    export FORGE_HOME="/Volumes/LaCie/tools/forge"
  fi
  # Ensure iOS cross targets exist on Forge's pinned rustc toolchain when rustup is available.
  FORGE_MANIFEST="${FORGE_HOME:-$HOME/.forge}/manifest.json"
  if [[ -f "$FORGE_MANIFEST" ]] && command -v rustup >/dev/null 2>&1; then
    FORGE_TC="$(sed -n 's/.*"rustc_toolchain": *"\([^"]*\)".*/\1/p' "$FORGE_MANIFEST" | head -n 1 || true)"
    if [[ -n "$FORGE_TC" ]]; then
      installed_tgts="$(rustup target list --toolchain "$FORGE_TC" --installed 2>/dev/null || true)"
      for tgt in aarch64-apple-ios aarch64-apple-ios-sim; do
        if ! printf '%s\n' "$installed_tgts" | grep -qx "$tgt"; then
          rustup target add --toolchain "$FORGE_TC" "$tgt" || true
        fi
      done
    fi
  fi
  echo "==> Using Forge backend: $FORGE_CMD ($("$FORGE_CMD" --forge-version | head -n 1))"
fi

build_ios_staticlib() {
  local target="$1"
  local out_dir="$2"
  echo "==> Building libnx18_ios_core.a for $target (IPHONEOS_DEPLOYMENT_TARGET=$IPHONEOS_DEPLOYMENT_TARGET)"
  local used="cargo"
  if [[ -n "$FORGE_CMD" ]]; then
    if "$FORGE_CMD" build --release --manifest-path "$MANIFEST" --lib --target "$target"; then
      used="forge"
    else
      echo "==> Warning: forge build failed for $target; falling back to cargo" >&2
    fi
  fi
  if [[ "$used" != "forge" ]]; then
    cargo rustc --release --manifest-path "$MANIFEST" --lib \
      --target "$target" --crate-type staticlib -- -C lto=fat
  fi
  cp -f "$CARGO_TARGET_DIR/$target/release/libnx18_ios_core.a" \
        "$out_dir/libnx18_ios_core.a"
}

mkdir -p "$CARGO_TARGET_DIR/iphoneos" "$CARGO_TARGET_DIR/iphonesimulator" "$CARGO_TARGET_DIR/macosx" "$REPO_ROOT/dm/tools/nx18_fast_bin"

build_ios_staticlib "aarch64-apple-ios" "$CARGO_TARGET_DIR/iphoneos"
build_ios_staticlib "aarch64-apple-ios-sim" "$CARGO_TARGET_DIR/iphonesimulator"

echo "==> Building macOS nx18-fast binary"
mac_used="cargo"
if [[ -n "$FORGE_CMD" ]]; then
  if "$FORGE_CMD" build --release --manifest-path "$MANIFEST" --bin nx18-fast; then
    mac_used="forge"
  else
    echo "==> Warning: forge build failed for macOS nx18-fast; falling back to cargo" >&2
  fi
fi
if [[ "$mac_used" != "forge" ]]; then
  cargo build --release --manifest-path "$MANIFEST" --bin nx18-fast
fi
BIN_OUT="$REPO_ROOT/dm/tools/nx18_fast_bin/nx18-fast"
cp -f "$CARGO_TARGET_DIR/release/nx18-fast" "$BIN_OUT.tmp"
chmod +x "$BIN_OUT.tmp"
mv -f "$BIN_OUT.tmp" "$BIN_OUT"

echo "==> Building macOS libnx18_ios_core.dylib"
cargo rustc --release --manifest-path "$MANIFEST" --lib --crate-type cdylib
DYLIB_OUT="$CARGO_TARGET_DIR/macosx/libnx18_ios_core.dylib"
cp -f "$CARGO_TARGET_DIR/release/libnx18_ios_core.dylib" "$DYLIB_OUT.tmp"
install_name_tool -id "@rpath/libnx18_ios_core.dylib" "$DYLIB_OUT.tmp"
codesign --force --sign - "$DYLIB_OUT.tmp"
mv -f "$DYLIB_OUT.tmp" "$DYLIB_OUT"

echo "==> Done:"
echo "  iphoneos:        $CARGO_TARGET_DIR/iphoneos/libnx18_ios_core.a"
echo "  iphonesimulator: $CARGO_TARGET_DIR/iphonesimulator/libnx18_ios_core.a"
echo "  macosx dylib:    $DYLIB_OUT"
echo "  macOS CLI:       $BIN_OUT ($("$BIN_OUT" --source-sha))"
