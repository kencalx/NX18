#!/usr/bin/env bash
# Builds Capstone 5.0.9 (core + AArch64 only, full detail/regs_access/names) as static archives
# for iOS (arm64-apple-ios27.2) and macOS (arm64-apple-macos27.2), plus public headers under
# ${CAPSTONE_IOS_DIR:-/Volumes/LaCie/tools/capstone-ios}/include/capstone/.
#
# Idempotent: computes a content stamp over the pinned version, tarball SHA-256, deployment
# targets, SDK build versions, and this script, exiting quickly when outputs are up-to-date.
set -euo pipefail

VERSION="5.0.9"
TARBALL_URL="https://github.com/capstone-engine/capstone/archive/refs/tags/${VERSION}.tar.gz"
TARBALL_SHA256="0619da31af08152600af95c481527ef6d756c0a8404fca7544a4fdf6dfc2c0f9"
IOS_MIN="${IPHONEOS_DEPLOYMENT_TARGET:-27.2}"
MAC_MIN="${MACOSX_DEPLOYMENT_TARGET:-27.2}"

WORK="${CAPSTONE_IOS_DIR:-/Volumes/LaCie/tools/capstone-ios}"
TARBALL="$WORK/capstone-${VERSION}.tar.gz"
SRC_ROOT="$WORK/src"
SRC_DIR="$SRC_ROOT/capstone-${VERSION}"
INC_OUT_DIR="$WORK/include/capstone"
IOS_OUT_DIR="$WORK/iphoneos"
MAC_OUT_DIR="$WORK/macosx"
IOS_LIB="$IOS_OUT_DIR/libcapstone_ios.a"
MAC_LIB="$MAC_OUT_DIR/libcapstone_macos.a"
STAMP_FILE="$WORK/.build.stamp"

IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
MAC_SDK="$(xcrun --sdk macosx --show-sdk-path)"
IOS_SDK_VER="$(xcrun --sdk iphoneos --show-sdk-build-version)"
MAC_SDK_VER="$(xcrun --sdk macosx --show-sdk-build-version)"
IOS_CC="$(xcrun --sdk iphoneos -f clang)"
MAC_CC="$(xcrun --sdk macosx -f clang)"
LIBTOOL="$(xcrun --sdk iphoneos -f libtool)"

CURRENT_STAMP="$(
    {
        printf 'version=%s\nsha256=%s\nios_min=%s\nmac_min=%s\nios_sdk=%s\nmac_sdk=%s\n' \
            "$VERSION" "$TARBALL_SHA256" "$IOS_MIN" "$MAC_MIN" "$IOS_SDK_VER" "$MAC_SDK_VER"
        shasum -a 256 "${BASH_SOURCE[0]}"
    } | shasum -a 256 | awk '{print $1}'
)"

if [[ "${FORCE_REBUILD:-0}" != "1" && -f "$STAMP_FILE" && -f "$IOS_LIB" && -f "$MAC_LIB" && -f "$INC_OUT_DIR/capstone.h" ]]; then
    if [[ "$(cat "$STAMP_FILE")" == "$CURRENT_STAMP" ]]; then
        echo "==> Capstone iOS/macOS libraries are up-to-date ($CURRENT_STAMP)"
        echo "  iphoneos: $IOS_LIB"
        echo "  macosx:   $MAC_LIB"
        echo "  include:  $WORK/include"
        exit 0
    fi
fi

mkdir -p "$WORK" "$SRC_ROOT" "$IOS_OUT_DIR/obj" "$MAC_OUT_DIR/obj" "$INC_OUT_DIR"

verify_sha() {
    local got
    got="$(shasum -a 256 "$1" | awk '{print $1}')"
    [[ "$got" == "$2" ]]
}

if [[ ! -f "$TARBALL" ]] || ! verify_sha "$TARBALL" "$TARBALL_SHA256"; then
    rm -f "$TARBALL"
    echo "==> Downloading Capstone $VERSION source tarball"
    curl -fL --retry 3 --output "$TARBALL.tmp" "$TARBALL_URL"
    if ! verify_sha "$TARBALL.tmp" "$TARBALL_SHA256"; then
        rm -f "$TARBALL.tmp"
        echo "[RED] Capstone $VERSION SHA-256 mismatch" >&2
        exit 1
    fi
    mv -f "$TARBALL.tmp" "$TARBALL"
fi

if [[ ! -f "$SRC_DIR/cs.c" ]]; then
    rm -rf "$SRC_DIR"
    echo "==> Extracting Capstone $VERSION"
    tar -xzf "$TARBALL" -C "$SRC_ROOT"
fi

rm -rf "$INC_OUT_DIR"
mkdir -p "$INC_OUT_DIR"
cp -R "$SRC_DIR/include/capstone/." "$INC_OUT_DIR/"

CS_SRCS=()
for core_f in cs.c Mapping.c MCInst.c MCInstPrinter.c MCInstrDesc.c MCRegisterInfo.c SStream.c utils.c; do
    if [[ -f "$SRC_DIR/$core_f" ]]; then
        CS_SRCS+=("$SRC_DIR/$core_f")
    fi
done
for arch_f in "$SRC_DIR"/arch/AArch64/*.c; do
    [[ -f "$arch_f" ]] || continue
    CS_SRCS+=("$arch_f")
done

if [[ "${#CS_SRCS[@]}" -lt 8 ]]; then
    echo "[RED] Too few Capstone AArch64 sources found in $SRC_DIR" >&2
    exit 1
fi

COMMON_FLAGS=(
    -std=c11
    -O2
    -DNDEBUG
    -fvisibility=hidden
    -DCAPSTONE_HAS_ARM64
    -DCAPSTONE_USE_SYS_DYN_MEM
    -Wall -Wno-unused-parameter -Wno-unused-function -Wno-deprecated-declarations -Wno-sign-compare -Wno-missing-field-initializers
    -I"$SRC_DIR/include"
    -I"$SRC_DIR"
)

compile_target() {
    local label="$1"
    local cc="$2"
    local sdk="$3"
    local triple="$4"
    local obj_dir="$5"
    local out_a="$6"
    shift 6
    local extra_flags=("$@")

    echo "==> Compiling Capstone $VERSION AArch64 ($label: $triple, ${#CS_SRCS[@]} files)"
    rm -rf "$obj_dir"
    mkdir -p "$obj_dir"

    local pids=()
    local objs=()
    local idx=0
    for src in "${CS_SRCS[@]}"; do
        local base
        base="$(basename "$src" .c)"
        local obj="$obj_dir/${idx}_${base}.o"
        objs+=("$obj")
        idx=$((idx + 1))
        "$cc" -isysroot "$sdk" -target "$triple" "${COMMON_FLAGS[@]}" ${extra_flags[@]+"${extra_flags[@]}"} \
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

compile_target "iphoneos" "$IOS_CC" "$IOS_SDK" "arm64-apple-ios${IOS_MIN}" "$IOS_OUT_DIR/obj" "$IOS_LIB"
compile_target "macosx" "$MAC_CC" "$MAC_SDK" "arm64-apple-macos${MAC_MIN}" "$MAC_OUT_DIR/obj" "$MAC_LIB" -fPIC

printf '%s\n' "$CURRENT_STAMP" > "$STAMP_FILE"

echo "==> Done:"
ls -lh "$IOS_LIB" "$MAC_LIB"
