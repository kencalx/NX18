#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
MANIFEST="$REPO_ROOT/dm/tools/nx18_fast/Cargo.toml"

export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-/Volumes/LaCie/tools/cargo-target/nx18_ios_core}"
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-27.2}"

mkdir -p "$CARGO_TARGET_DIR/iphoneos" "$CARGO_TARGET_DIR/iphonesimulator" "$REPO_ROOT/dm/tools/nx18_fast_bin"

echo "==> Building libnx18_ios_core.a for aarch64-apple-ios (IPHONEOS_DEPLOYMENT_TARGET=$IPHONEOS_DEPLOYMENT_TARGET)"
cargo rustc --release --manifest-path "$MANIFEST" --lib \
  --target aarch64-apple-ios --crate-type staticlib -- -C lto=fat
cp -f "$CARGO_TARGET_DIR/aarch64-apple-ios/release/libnx18_ios_core.a" \
      "$CARGO_TARGET_DIR/iphoneos/libnx18_ios_core.a"

echo "==> Building libnx18_ios_core.a for aarch64-apple-ios-sim (IPHONEOS_DEPLOYMENT_TARGET=$IPHONEOS_DEPLOYMENT_TARGET)"
cargo rustc --release --manifest-path "$MANIFEST" --lib \
  --target aarch64-apple-ios-sim --crate-type staticlib -- -C lto=fat
cp -f "$CARGO_TARGET_DIR/aarch64-apple-ios-sim/release/libnx18_ios_core.a" \
      "$CARGO_TARGET_DIR/iphonesimulator/libnx18_ios_core.a"

echo "==> Building macOS nx18-fast binary"
cargo build --release --manifest-path "$MANIFEST" --bin nx18-fast
BIN_OUT="$REPO_ROOT/dm/tools/nx18_fast_bin/nx18-fast"
cp -f "$CARGO_TARGET_DIR/release/nx18-fast" "$BIN_OUT.tmp"
chmod +x "$BIN_OUT.tmp"
mv -f "$BIN_OUT.tmp" "$BIN_OUT"

echo "==> Done:"
echo "  iphoneos:        $CARGO_TARGET_DIR/iphoneos/libnx18_ios_core.a"
echo "  iphonesimulator: $CARGO_TARGET_DIR/iphonesimulator/libnx18_ios_core.a"
echo "  macOS CLI:       $BIN_OUT ($("$BIN_OUT" --source-sha))"
