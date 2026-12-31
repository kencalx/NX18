#!/bin/sh
# Compiles ray/shaders/ray-postfx-gpu (Rust-GPU) -> SPIR-V -> OpenGL 3.3 / GLES 3.00 / Metal MSL
# using cargo-gpu and NX 18's committed spirv-cross binary.
# The generated shaders in ray/shaders/gen/ are committed so ray-release.yml builds on stable Rust.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
CRATE="$HERE/ray-postfx-gpu"
GEN="$HERE/gen"
SPIRV_CROSS="$REPO/dm/gfx/tools/spirv_cross_bin/spirv-cross"

CARGO_GPU="${CARGO_GPU_BIN:-$(command -v cargo-gpu 2>/dev/null || true)}"
if [ -z "$CARGO_GPU" ] && [ -x "/Volumes/LaCie/tools/rust-gpu/bin/cargo-gpu" ]; then
    CARGO_GPU="/Volumes/LaCie/tools/rust-gpu/bin/cargo-gpu"
fi
[ -n "$CARGO_GPU" ] && [ -x "$CARGO_GPU" ] || {
    echo "[RED] cargo-gpu not found. Install with: cargo install cargo-gpu --root /Volumes/LaCie/tools/rust-gpu --locked" >&2
    exit 1
}
[ -x "$SPIRV_CROSS" ] || { echo "[RED] missing spirv-cross at $SPIRV_CROSS" >&2; exit 1; }

mkdir -p "$GEN"
TMP=$(mktemp -d -t ray_postfx_spv)
trap 'rm -rf "$TMP"' EXIT

export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-/Volumes/LaCie/tools/rust-gpu-target}"
"$CARGO_GPU" build \
    --shader-crate "$CRATE" \
    --output-dir "$TMP" \
    --target spirv-unknown-vulkan1.2 \
    --spirv-metadata name-variables \
    --auto-install-rust-toolchain

SPV=$(ls "$TMP"/*.spv 2>/dev/null | head -n 1 || true)
[ -n "$SPV" ] && [ -f "$SPV" ] || { echo "[RED] cargo-gpu produced no .spv in $TMP" >&2; ls -la "$TMP" >&2; exit 1; }
cp "$SPV" "$GEN/ray_postfx.spv"

# Desktop OpenGL 3.3 Core (Windows & Linux ray-desktop eframe/glow)
"$SPIRV_CROSS" "$GEN/ray_postfx.spv" --entry main_vs --stage vert --version 330 --no-420pack-extension --rename-interface-variable out 0 v_uv --output "$GEN/ray_postfx_gl330.vert"
"$SPIRV_CROSS" "$GEN/ray_postfx.spv" --entry main_fs --stage frag --version 330 --no-420pack-extension --rename-interface-variable in 0 v_uv --output "$GEN/ray_postfx_gl330.frag"

# OpenGL ES 3.00 (Linux Wayland/EGL & Android)
"$SPIRV_CROSS" "$GEN/ray_postfx.spv" --entry main_vs --stage vert --version 300 --es --rename-interface-variable out 0 v_uv --output "$GEN/ray_postfx_gles300.vert"
"$SPIRV_CROSS" "$GEN/ray_postfx.spv" --entry main_fs --stage frag --version 300 --es --rename-interface-variable in 0 v_uv --output "$GEN/ray_postfx_gles300.frag"

# Metal MSL 3.2 (Apple platforms): validate main_vs compilation into temp output;
# only main_fs is emitted to ray_postfx.metal because Apple clients provide their own fullscreen triangle VS.
"$SPIRV_CROSS" "$GEN/ray_postfx.spv" --entry main_vs --stage vert --msl --msl-version 30200 --output "$TMP/vs.metal"
"$SPIRV_CROSS" "$GEN/ray_postfx.spv" --entry main_fs --stage frag --msl --msl-version 30200 --output "$GEN/ray_postfx.metal"

echo "build_shaders.sh: generated ray_postfx.spv ($(wc -c < "$GEN/ray_postfx.spv" | tr -d ' ') bytes) + GL330 / GLES300 / MSL in $GEN"
