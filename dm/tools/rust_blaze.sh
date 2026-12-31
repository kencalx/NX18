#!/bin/sh
# Incremental Rust check/test helper powered by Indexable Blaze (indexable-inc/blaze),
# with automatic fallback to standard Cargo on unsupported crate features or hosts without Blaze.
#
# Usage: rust_blaze.sh [check|test] [nx18_fast|ray|all]
# Environment:
#   NX18_USE_BLAZE=0   disable Blaze and run Cargo directly
#   BLAZE_HOME         Blaze cache/install root (defaults to /Volumes/LaCie/tools/blaze if present)
#   BLAZE_BIN          explicit path to blaze executable
set -eu

REPO=$(cd "$(dirname "$0")/../.." && pwd)
ACTION=${1:-check}
TARGET=${2:-all}

case "$ACTION" in
    check|test) ;;
    *) echo "usage: rust_blaze.sh [check|test] [nx18_fast|ray|all]" >&2; exit 2 ;;
esac
case "$TARGET" in
    nx18_fast|ray|all) ;;
    *) echo "usage: rust_blaze.sh [check|test] [nx18_fast|ray|all]" >&2; exit 2 ;;
esac

if [ -z "${BLAZE_HOME:-}" ] && [ -d "/Volumes/LaCie/tools/blaze" ]; then
    export BLAZE_HOME="/Volumes/LaCie/tools/blaze"
fi

find_blaze() {
    [ "${NX18_USE_BLAZE:-1}" != "0" ] || return 1
    for cand in \
        "${BLAZE_BIN:-}" \
        "$(command -v blaze 2>/dev/null || true)" \
        "${BLAZE_HOME:-/Volumes/LaCie/tools/blaze}/bin/blaze" \
        "$HOME/.blaze/bin/blaze"
    do
        [ -n "$cand" ] && [ -x "$cand" ] || continue
        if "$cand" --version >/dev/null 2>&1; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

BLAZE_EXE=""
if BLAZE_EXE=$(find_blaze); then
    :
else
    BLAZE_EXE=""
fi

run_workspace() {
    name=$1
    dir=$2
    if [ -n "$BLAZE_EXE" ]; then
        echo "rust_blaze: [$name] running blaze $ACTION ($BLAZE_EXE)..."
        if (cd "$dir" && "$BLAZE_EXE" "$ACTION"); then
            echo "rust_blaze: [$name] blaze $ACTION succeeded"
            return 0
        fi
        echo "rust_blaze: [$name] blaze $ACTION fell back to cargo (unsupported crate/feature or platform target)" >&2
    fi
    echo "rust_blaze: [$name] running cargo $ACTION..."
    (cd "$dir" && cargo "$ACTION")
}

case "$TARGET" in
    nx18_fast)
        run_workspace nx18_fast "$REPO/dm/tools/nx18_fast"
        ;;
    ray)
        run_workspace ray "$REPO/ray"
        ;;
    all)
        run_workspace nx18_fast "$REPO/dm/tools/nx18_fast"
        run_workspace ray "$REPO/ray"
        ;;
esac
