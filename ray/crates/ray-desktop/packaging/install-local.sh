#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ -n "${1:-}" ]; then
    BIN_SRC="$1"
elif [ -x "$SCRIPT_DIR/nx18-ray" ]; then
    BIN_SRC="$SCRIPT_DIR/nx18-ray"
else
    BIN_SRC="$SCRIPT_DIR/../../../target/release/nx18-ray"
fi
if [ -f "$SCRIPT_DIR/nx18-ray-mark.png" ]; then
    ICON_SRC="$SCRIPT_DIR/nx18-ray-mark.png"
else
    ICON_SRC="$SCRIPT_DIR/../../../assets/nx18-ray-mark.png"
fi
BIN_DIR="${XDG_BIN_HOME:-$HOME/.local/bin}"
APPS_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
ICON_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor/512x512/apps"

if [ ! -x "$BIN_SRC" ]; then
    echo "Error: executable not found at $BIN_SRC" >&2
    echo "Build it first with: cargo build --release --manifest-path ray/Cargo.toml -p nx18-ray" >&2
    exit 1
fi

install -d "$BIN_DIR" "$APPS_DIR" "$ICON_DIR"
install -m 0755 "$BIN_SRC" "$BIN_DIR/nx18-ray"
install -m 0644 "$SCRIPT_DIR/org.nx18.ray.desktop" "$APPS_DIR/org.nx18.ray.desktop"
if [ -f "$ICON_SRC" ]; then
    install -m 0644 "$ICON_SRC" "$ICON_DIR/nx18-ray.png"
fi
echo "Installed nx18-ray -> $BIN_DIR/nx18-ray"
echo "Installed desktop entry -> $APPS_DIR/org.nx18.ray.desktop"
