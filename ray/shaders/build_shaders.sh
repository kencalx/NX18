#!/bin/sh
# Compiles ray/shaders/ray-postfx-gpu (Rust-GPU) -> SPIR-V -> OpenGL 3.3 / GLES 3.00
# using cargo-gpu and NX 18's committed spirv-cross binary.
# The generated shaders in ray/shaders/gen/ are committed so ray-release.yml builds on stable Rust.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
CRATE="$HERE/ray-postfx-gpu"
GEN="$HERE/gen"
SPIRV_CROSS="$REPO/dm/gfx/tools/spirv_cross_bin/spirv-cross"

[ -x "$SPIRV_CROSS" ] || { echo "[RED] missing spirv-cross at $SPIRV_CROSS" >&2; exit 1; }

mkdir -p "$GEN"

if [ "${1:-}" != "--from-spv" ]; then
    CARGO_GPU="${CARGO_GPU_BIN:-$(command -v cargo-gpu 2>/dev/null || true)}"
    if [ -z "$CARGO_GPU" ] && [ -x "/Volumes/LaCie/tools/rust-gpu/bin/cargo-gpu" ]; then
        CARGO_GPU="/Volumes/LaCie/tools/rust-gpu/bin/cargo-gpu"
    fi
    [ -n "$CARGO_GPU" ] && [ -x "$CARGO_GPU" ] || {
        echo "[RED] cargo-gpu not found. Install with: cargo install cargo-gpu --root /Volumes/LaCie/tools/rust-gpu --locked" >&2
        exit 1
    }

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
else
    [ -f "$GEN/ray_postfx.spv" ] || { echo "[RED] missing $GEN/ray_postfx.spv" >&2; exit 1; }
fi

# Strip unused module-scope structs/private globals that spirv-cross emits from shared VS/FS SPIR-V.
strip_unused_vert_globals() {
    python3 - "$1" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
m = re.search(r"(?m)^void\s+main\s*\(", text)
if not m:
    sys.exit(0)

preamble = text[: m.start()]
body = text[m.start() :]

# Parse top-level preamble items (preprocessor lines, struct blocks, single-line declarations)
items = []
lines = preamble.splitlines(keepends=True)
i = 0
while i < len(lines):
    line = lines[i]
    stripped = line.strip()
    if not stripped:
        i += 1
        continue
    sm = re.match(r"^struct\s+([A-Za-z_]\w*)\b", stripped)
    if sm:
        name = sm.group(1)
        block = [line]
        i += 1
        while i < len(lines):
            block.append(lines[i])
            if lines[i].strip().endswith("};"):
                i += 1
                break
            i += 1
        items.append(("struct", name, "".join(block)))
        continue
    vm = re.match(
        r"^(?:(?:highp|mediump|lowp)\s+)?[A-Za-z_]\w*\s+([A-Za-z_]\w*)\s*(?:\[\s*\d+\s*\])?\s*;$",
        stripped,
    )
    if vm and not re.match(r"^(?:in|out|uniform|layout|precision|buffer|attribute|varying|const)\b", stripped):
        items.append(("var", vm.group(1), line))
        i += 1
        continue
    items.append(("keep", None, line))
    i += 1

# Keep declarations referenced by body or transitively by other kept declarations
kept_flags = [kind == "keep" for kind, _, _ in items]
changed = True
while changed:
    changed = False
    active_text = body + "".join(src for keep, (_, _, src) in zip(kept_flags, items) if keep)
    for idx, (kind, name, _) in enumerate(items):
        if kept_flags[idx] or name is None:
            continue
        if re.search(rf"\b{re.escape(name)}\b", active_text):
            kept_flags[idx] = True
            changed = True

kept_items = [src for keep, (_, _, src) in zip(kept_flags, items) if keep]
# Reassemble preserving clean blank lines between #version/directives, declarations, and main()
out_chunks = []
prev_is_pp = None
for src in kept_items:
    is_pp = src.lstrip().startswith("#")
    if prev_is_pp is not None and prev_is_pp != is_pp:
        out_chunks.append("\n")
    out_chunks.append(src)
    prev_is_pp = is_pp
if out_chunks:
    out_chunks.append("\n")
out_chunks.append(body)
path.write_text("".join(out_chunks), encoding="utf-8")
PY
}

# Desktop OpenGL 3.3 Core (Windows & Linux ray-desktop eframe/glow)
"$SPIRV_CROSS" "$GEN/ray_postfx.spv" --entry main_vs --stage vert --version 330 --no-420pack-extension --rename-interface-variable out 0 v_uv --output "$GEN/ray_postfx_gl330.vert"
strip_unused_vert_globals "$GEN/ray_postfx_gl330.vert"
"$SPIRV_CROSS" "$GEN/ray_postfx.spv" --entry main_fs --stage frag --version 330 --no-420pack-extension --rename-interface-variable in 0 v_uv --output "$GEN/ray_postfx_gl330.frag"

# OpenGL ES 3.00 (Linux Wayland/EGL ray-desktop eframe/glow)
"$SPIRV_CROSS" "$GEN/ray_postfx.spv" --entry main_vs --stage vert --version 300 --es --rename-interface-variable out 0 v_uv --output "$GEN/ray_postfx_gles300.vert"
strip_unused_vert_globals "$GEN/ray_postfx_gles300.vert"
"$SPIRV_CROSS" "$GEN/ray_postfx.spv" --entry main_fs --stage frag --version 300 --es --rename-interface-variable in 0 v_uv --output "$GEN/ray_postfx_gles300.frag"

echo "build_shaders.sh: generated ray_postfx.spv ($(wc -c < "$GEN/ray_postfx.spv" | tr -d ' ') bytes) + GL330 / GLES300 in $GEN"
