#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
BIN_SRC=${1:-"$SCRIPT_DIR/../target/release/nx18-builder"}
BIN_DIR="${XDG_BIN_HOME:-$HOME/.local/bin}"
APPS_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/applications"

if [ ! -x "$BIN_SRC" ]; then
    echo "Error: executable not found at $BIN_SRC" >&2
    echo "Build it first with: cargo build --release --manifest-path builder-linux/Cargo.toml" >&2
    exit 1
fi

install -d "$BIN_DIR" "$APPS_DIR"
install -m 0755 "$BIN_SRC" "$BIN_DIR/nx18-builder"
install -m 0644 "$SCRIPT_DIR/com.nx18.builder.desktop" "$APPS_DIR/com.nx18.builder.desktop"
echo "Installed nx18-builder -> $BIN_DIR/nx18-builder"
echo "Installed desktop entry -> $APPS_DIR/com.nx18.builder.desktop"
