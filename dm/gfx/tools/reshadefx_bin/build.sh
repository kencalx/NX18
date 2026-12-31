#!/bin/sh
# Builds dm/gfx/tools/reshadefx_bin/reshadefx, the standalone ReShade FX (.fx -> SPIR-V)
# compiler from a pinned crosire/reshade commit (BSD-3-Clause), universal arm64 + x86_64.
# Usage: build.sh [work folder]
set -eu
TAG=v6.9.1
COMMIT=564c6c1b0c5fe5861ce3adc3ce8573ef9ecd492a
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${1:-$(mktemp -d -t reshadefx)}
mkdir -p "$WORK"
if [ ! -d "$WORK/src/.git" ]; then
    rm -rf "$WORK/src"
    git clone --quiet --depth 1 --branch "$TAG" https://github.com/crosire/reshade.git "$WORK/src"
fi
got=$(git -C "$WORK/src" rev-parse HEAD)
[ "$got" = "$COMMIT" ] || { echo "[RED] $TAG is commit $got, not the pinned $COMMIT" >&2; exit 1; }
if [ ! -f "$WORK/src/deps/spirv/include/spirv/unified1/spirv.hpp" ]; then
    git -C "$WORK/src" submodule update --init --depth 1 deps/spirv
fi

SRC="$WORK/src/source"
SPV_INC="$WORK/src/deps/spirv/include/spirv/unified1"
[ -f "$SPV_INC/spirv.hpp" ] || { echo "[RED] missing SPIRV-Headers at $SPV_INC" >&2; exit 1; }

COMPAT="$WORK/compat"
mkdir -p "$COMPAT"
cat > "$COMPAT/malloc.h" <<'EOF'
#pragma once
#include <alloca.h>
#include <stdlib.h>
EOF

clang++ -std=c++17 -O2 -Wall -Wno-switch -Wno-unused-function -Wno-c++11-narrowing -Wno-missing-braces \
    -arch arm64 -arch x86_64 -mmacosx-version-min=26.0 -Wl,-S,-x \
    -DRESHADEFX_VERSION_STR="\"$TAG\"" \
    -DRESHADEFX_COMMIT_STR="\"$COMMIT\"" \
    -I"$COMPAT" -I"$SRC" -I"$SPV_INC" \
    "$SRC/effect_lexer.cpp" \
    "$SRC/effect_preprocessor.cpp" \
    "$SRC/effect_expression.cpp" \
    "$SRC/effect_symbol_table.cpp" \
    "$SRC/effect_parser_exp.cpp" \
    "$SRC/effect_parser_stmt.cpp" \
    "$SRC/effect_codegen_spirv.cpp" \
    "$HERE/reshadefx_cli.cpp" \
    -o "$HERE/reshadefx.tmp"

mv -f "$HERE/reshadefx.tmp" "$HERE/reshadefx"
chmod +x "$HERE/reshadefx"
cp "$WORK/src/LICENSE.md" "$HERE/LICENSE.md"
echo "reshadefx $TAG ($COMMIT): sha256 $(shasum -a 256 "$HERE/reshadefx" | cut -c1-64), $(wc -c < "$HERE/reshadefx" | tr -d ' ') bytes"
"$HERE/reshadefx" --version
