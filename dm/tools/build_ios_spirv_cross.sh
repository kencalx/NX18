#!/usr/bin/env bash
# Builds SPIRV-Cross + nx18_spvc C wrapper as static archives for iOS (arm64-apple-ios27.2)
# and macOS (arm64-apple-macos27.2), plus a macOS shared library (.dylib) for Python ctypes tests.
#
# All source checkouts and build outputs live under ${SPIRV_CROSS_IOS_DIR:-/Volumes/LaCie/tools/spirv-cross-ios}.
# Idempotent: computes a content stamp over the pinned commit, patches, wrapper sources, and SDK
# build versions, and exits quickly when all outputs are already up-to-date.
set -euo pipefail

TAG="vulkan-sdk-1.4.363.0"
COMMIT="f11ba9f0b21ba8fc15153d50a2a1ae31ab1cf8f7"
IOS_MIN="${IPHONEOS_DEPLOYMENT_TARGET:-27.2}"
MAC_MIN="${MACOSX_DEPLOYMENT_TARGET:-27.2}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
WORK="${SPIRV_CROSS_IOS_DIR:-/Volumes/LaCie/tools/spirv-cross-ios}"

ORDERED_NE_PATCH="$REPO_ROOT/dm/gfx/tools/spirv_cross_bin/ordered-ne.patch"
WRAP_OPS_PATCH="$REPO_ROOT/dm/tools/spirv_cross_ios/emit_wrap_ops.patch"
WRAPPER_CPP="$REPO_ROOT/dm/tools/spirv_cross_ios/nx18_spvc.cpp"
WRAPPER_H="$REPO_ROOT/dm/host/nx18_spvc.h"

SRC_DIR="$WORK/src"
IOS_OUT_DIR="$WORK/iphoneos"
MAC_OUT_DIR="$WORK/macosx"
IOS_LIB="$IOS_OUT_DIR/libspirv_cross_ios.a"
MAC_LIB="$MAC_OUT_DIR/libspirv_cross_macos.a"
MAC_DYLIB="$MAC_OUT_DIR/libspirv_cross_macos.dylib"
STAMP_FILE="$WORK/.build.stamp"

IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
MAC_SDK="$(xcrun --sdk macosx --show-sdk-path)"
IOS_SDK_VER="$(xcrun --sdk iphoneos --show-sdk-build-version)"
MAC_SDK_VER="$(xcrun --sdk macosx --show-sdk-build-version)"
IOS_CXX="$(xcrun --sdk iphoneos -f clang++)"
MAC_CXX="$(xcrun --sdk macosx -f clang++)"
LIBTOOL="$(xcrun --sdk iphoneos -f libtool)"

# Compute build stamp so repeated runs are near-instant when nothing changed.
CURRENT_STAMP="$(
    {
        printf 'tag=%s\ncommit=%s\nios_min=%s\nmac_min=%s\nios_sdk=%s\nmac_sdk=%s\n' \
            "$TAG" "$COMMIT" "$IOS_MIN" "$MAC_MIN" "$IOS_SDK_VER" "$MAC_SDK_VER"
        shasum -a 256 "$ORDERED_NE_PATCH" "$WRAP_OPS_PATCH" "$WRAPPER_CPP" "$WRAPPER_H" "${BASH_SOURCE[0]}"
    } | shasum -a 256 | awk '{print $1}'
)"

if [[ "${FORCE_REBUILD:-0}" != "1" && -f "$STAMP_FILE" && -f "$IOS_LIB" && -f "$MAC_LIB" && -f "$MAC_DYLIB" ]]; then
    if [[ "$(cat "$STAMP_FILE")" == "$CURRENT_STAMP" ]]; then
        echo "==> SPIRV-Cross iOS/macOS libraries are up-to-date ($CURRENT_STAMP)"
        echo "  iphoneos:    $IOS_LIB"
        echo "  macosx:      $MAC_LIB"
        echo "  macosx dylib:$MAC_DYLIB"
        exit 0
    fi
fi

mkdir -p "$WORK" "$IOS_OUT_DIR/obj" "$MAC_OUT_DIR/obj"

# Ensure clean checkout at exact pinned commit.
if [[ ! -d "$SRC_DIR/.git" ]]; then
    rm -rf "$SRC_DIR"
    echo "==> Cloning SPIRV-Cross $TAG into $SRC_DIR"
    git clone --quiet --depth 1 --branch "$TAG" https://github.com/KhronosGroup/SPIRV-Cross.git "$SRC_DIR"
else
    got_head="$(git -C "$SRC_DIR" rev-parse HEAD 2>/dev/null || true)"
    if [[ "$got_head" != "$COMMIT" ]]; then
        rm -rf "$SRC_DIR"
        echo "==> Re-cloning SPIRV-Cross $TAG into $SRC_DIR"
        git clone --quiet --depth 1 --branch "$TAG" https://github.com/KhronosGroup/SPIRV-Cross.git "$SRC_DIR"
    else
        git -C "$SRC_DIR" reset --hard --quiet "$COMMIT"
        git -C "$SRC_DIR" clean -fdx --quiet
    fi
fi

got_head="$(git -C "$SRC_DIR" rev-parse HEAD)"
if [[ "$got_head" != "$COMMIT" ]]; then
    echo "[RED] SPIRV-Cross $TAG is commit $got_head, not pinned $COMMIT" >&2
    exit 1
fi

echo "==> Applying ordered-ne.patch and emit_wrap_ops.patch"
git -C "$SRC_DIR" apply "$ORDERED_NE_PATCH"
git -C "$SRC_DIR" apply "$WRAP_OPS_PATCH"

SPVC_SRCS=(
    "$SRC_DIR/spirv_cross.cpp"
    "$SRC_DIR/spirv_parser.cpp"
    "$SRC_DIR/spirv_cross_parsed_ir.cpp"
    "$SRC_DIR/spirv_cfg.cpp"
    "$SRC_DIR/spirv_glsl.cpp"
    "$SRC_DIR/spirv_msl.cpp"
    "$SRC_DIR/spirv_cross_util.cpp"
    "$WRAPPER_CPP"
)

COMMON_FLAGS=(
    -std=c++17
    -O2
    -DNDEBUG
    -fvisibility=hidden
    -fvisibility-inlines-hidden
    -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations
    -I"$SRC_DIR"
    -I"$REPO_ROOT/dm/host"
)

compile_target() {
    local label="$1"
    local cxx="$2"
    local sdk="$3"
    local triple="$4"
    local obj_dir="$5"
    local out_a="$6"
    shift 6
    local extra_flags=("$@")

    echo "==> Compiling SPIRV-Cross ($label: $triple)"
    rm -rf "$obj_dir"
    mkdir -p "$obj_dir"

    local pids=()
    local objs=()
    for src in "${SPVC_SRCS[@]}"; do
        local base
        base="$(basename "$src" .cpp)"
        local obj="$obj_dir/${base}.o"
        objs+=("$obj")
        "$cxx" -isysroot "$sdk" -target "$triple" "${COMMON_FLAGS[@]}" ${extra_flags[@]+"${extra_flags[@]}"} \
            -c "$src" -o "$obj" &
        pids+=("$!")
    done

    local fail=0
    for pid in "${pids[@]}"; do
        if ! wait "$pid"; then
            fail=1
        fi
    done
    if [[ "$fail" -ne 0 ]]; then
        echo "[RED] Compilation failed for $label" >&2
        exit 1
    fi

    "$LIBTOOL" -static -o "$out_a.tmp" "${objs[@]}"
    mv -f "$out_a.tmp" "$out_a"
}

compile_target "iphoneos" "$IOS_CXX" "$IOS_SDK" "arm64-apple-ios${IOS_MIN}" "$IOS_OUT_DIR/obj" "$IOS_LIB"
compile_target "macosx" "$MAC_CXX" "$MAC_SDK" "arm64-apple-macos${MAC_MIN}" "$MAC_OUT_DIR/obj" "$MAC_LIB" -fPIC

echo "==> Linking macOS shared library ($MAC_DYLIB)"
MAC_OBJS=()
for src in "${SPVC_SRCS[@]}"; do
    MAC_OBJS+=("$MAC_OUT_DIR/obj/$(basename "$src" .cpp).o")
done
"$MAC_CXX" -isysroot "$MAC_SDK" -target "arm64-apple-macos${MAC_MIN}" -dynamiclib \
    -install_name "$MAC_DYLIB" \
    -Wl,-dead_strip \
    "${MAC_OBJS[@]}" -o "$MAC_DYLIB.tmp"
mv -f "$MAC_DYLIB.tmp" "$MAC_DYLIB"

printf '%s\n' "$CURRENT_STAMP" > "$STAMP_FILE"

echo "==> Done:"
ls -lh "$IOS_LIB" "$MAC_LIB" "$MAC_DYLIB"
