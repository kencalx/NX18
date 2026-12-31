#!/usr/bin/env bash
# pack_ray_tester_bundle.sh: triggers (or downloads from) .github/workflows/ray-release.yml
# and packages NX18 Ray release binaries for Windows (x64), Linux (x64), and Android (arm64-v8a).
#
# Output: /Volumes/LaCie/NX18-Ray-X3.0-Preview-Testers.zip (override with --out-zip PATH)
# Contents:
#   - NX18-Ray-X3.0-preview-Windows-x64.exe
#   - NX18-Ray-X3.0-preview-Linux-x64.tar.gz
#   - NX18-Ray-X3.0-preview-Android-arm64.apk
#   - NX18-Manual.pdf
#   - START-HERE.md       (RAY-TESTER-GUIDE.md stamped with branch, commit, date, and run ID)
#   - RAY-TESTING-PLAN.md (6-suite checklist + Discord report template)
#   - SHA256SUMS.txt      (verified SHA-256 checksums for all payload files)
#
# Options:
#   --out-zip PATH   Destination ZIP path (default: /Volumes/LaCie/NX18-Ray-X3.0-Preview-Testers.zip)
#   --run-id ID      Reuse an existing ray-release.yml workflow run ID instead of triggering a new run
#   --ref BRANCH     Git ref to build when triggering workflow (default: x3-preview)
#   -h, --help       Show this help

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
GH_REPO="kencalx/NX18"
DEFAULT_OUT_DIR=$([ -d /Volumes/LaCie ] && echo /Volumes/LaCie || echo "${TMPDIR:-/tmp}")
DEFAULT_TMP_BASE=$([ -d /Volumes/LaCie/tools ] && echo /Volumes/LaCie/tools/tmp || echo "${TMPDIR:-/tmp}")
OUT_ZIP="${NX18_OUT_ZIP:-$DEFAULT_OUT_DIR/NX18-Ray-X3.0-Preview-Testers.zip}"
RUN_ID=""
REF="x3-preview"

while [ $# -gt 0 ]; do
    case "$1" in
        --out-zip) [ $# -ge 2 ] || { echo "pack_ray_tester_bundle: --out-zip needs a path" >&2; exit 2; }; OUT_ZIP="$2"; shift ;;
        --out-zip=*) OUT_ZIP="${1#--out-zip=}" ;;
        --run-id) [ $# -ge 2 ] || { echo "pack_ray_tester_bundle: --run-id needs an ID" >&2; exit 2; }; RUN_ID="$2"; shift ;;
        --run-id=*) RUN_ID="${1#--run-id=}" ;;
        --ref) [ $# -ge 2 ] || { echo "pack_ray_tester_bundle: --ref needs a branch or tag" >&2; exit 2; }; REF="$2"; shift ;;
        --ref=*) REF="${1#--ref=}" ;;
        -h|--help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "pack_ray_tester_bundle: unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

say() { printf '==> %s\n' "$1"; }
die() { printf 'ERROR: %s\n' "$1" >&2; exit 1; }

command -v gh >/dev/null || die "gh CLI is required (brew install gh)"
gh auth status >/dev/null 2>&1 || die "gh is not signed in (run gh auth login)"

SOURCE_COMMIT="$(git -C "$REPO_ROOT" rev-parse --short HEAD)"
BUILD_DATE="$(date -u +%Y-%m-%d)"
TMP_DIR="${NX18_TMP_DIR:-$DEFAULT_TMP_BASE/nx18-ray-pack-$$}"
DL_DIR="$TMP_DIR/artifacts"
STAGE_DIR="$TMP_DIR/NX18-Ray-X3.0-Preview-Testers"
mkdir -p "$DL_DIR" "$STAGE_DIR"
trap 'rm -rf "$TMP_DIR"' EXIT

# 1. Trigger workflow_dispatch if no --run-id was supplied
if [ -z "$RUN_ID" ]; then
    BEFORE_ID="$(gh run list --repo "$GH_REPO" --workflow ray-release.yml --branch "$REF" --limit 1 --json databaseId --jq '.[0].databaseId // ""' 2>/dev/null || true)"
    say "Triggering ray-release.yml on $GH_REPO ($REF)..."
    gh workflow run ray-release.yml --repo "$GH_REPO" --ref "$REF"
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
        sleep 3
        CAND="$(gh run list --repo "$GH_REPO" --workflow ray-release.yml --branch "$REF" --limit 1 --json databaseId --jq '.[0].databaseId // ""' 2>/dev/null || true)"
        if [ -n "$CAND" ] && [ "$CAND" != "$BEFORE_ID" ]; then
            RUN_ID="$CAND"
            break
        fi
    done
    [ -n "$RUN_ID" ] || die "could not find newly triggered ray-release.yml run ID"
    say "Watching workflow run $RUN_ID..."
    gh run watch "$RUN_ID" --repo "$GH_REPO" --exit-status
else
    say "Reusing existing workflow run $RUN_ID..."
fi

# 2. Download all 3 native build artifacts
say "Downloading artifacts from run $RUN_ID..."
gh run download "$RUN_ID" --repo "$GH_REPO" --dir "$DL_DIR"

WIN_SRC="$DL_DIR/nx18-ray-windows-x64/nx18-ray.exe"
LIN_SRC="$DL_DIR/nx18-ray-linux-x64/nx18-ray-linux-x64.tar.gz"
AND_SRC="$DL_DIR/nx18-ray-android-arm64/NX18-Ray-X3.0-preview-Android-arm64.apk"

for f in "$WIN_SRC" "$LIN_SRC" "$AND_SRC"; do
    [ -s "$f" ] || die "missing or empty artifact: $f"
done

# 3. Stage tester bundle files
say "Staging NX18 Ray tester bundle..."
cp "$WIN_SRC" "$STAGE_DIR/NX18-Ray-X3.0-preview-Windows-x64.exe"
cp "$LIN_SRC" "$STAGE_DIR/NX18-Ray-X3.0-preview-Linux-x64.tar.gz"
cp "$AND_SRC" "$STAGE_DIR/NX18-Ray-X3.0-preview-Android-arm64.apk"
cp "$REPO_ROOT/docs/manual/NX18-Manual.pdf" "$STAGE_DIR/NX18-Manual.pdf"
cp "$REPO_ROOT/scripts/release/RAY-TESTING-PLAN.md" "$STAGE_DIR/RAY-TESTING-PLAN.md"

python3 - "$REPO_ROOT/scripts/release/RAY-TESTER-GUIDE.md" "$STAGE_DIR/START-HERE.md" "$REF" "$SOURCE_COMMIT" "$BUILD_DATE" "$RUN_ID" <<'PY'
import pathlib, sys
src, dst, ref, commit, date, run_id = sys.argv[1:]
lines = pathlib.Path(src).read_text(encoding='utf-8').splitlines()
stamp = f"> **Build:** NX18 Ray System X3.0 Preview (`{ref}` @ `{commit}`, built `{date}`, CI run `{run_id}`)"
if lines and lines[0].startswith('# '):
    out = [lines[0], '', stamp] + lines[1:]
else:
    out = [stamp, ''] + lines
pathlib.Path(dst).write_text('\n'.join(out) + '\n', encoding='utf-8', newline='\n')
PY

# 4. Generate and verify SHA256SUMS.txt
(
    cd "$STAGE_DIR"
    shasum -a 256 \
        NX18-Ray-X3.0-preview-Windows-x64.exe \
        NX18-Ray-X3.0-preview-Linux-x64.tar.gz \
        NX18-Ray-X3.0-preview-Android-arm64.apk \
        NX18-Manual.pdf \
        START-HERE.md \
        RAY-TESTING-PLAN.md > SHA256SUMS.txt
    shasum -a 256 -c SHA256SUMS.txt >/dev/null
)

# 5. Create final ZIP atomically
mkdir -p "$(dirname "$OUT_ZIP")"
rm -f "$OUT_ZIP.tmp"
say "Creating ZIP archive: $OUT_ZIP"
ditto -c -k --sequesterRsrc --keepParent "$STAGE_DIR" "$OUT_ZIP.tmp"
mv -f "$OUT_ZIP.tmp" "$OUT_ZIP"

ZIP_SIZE="$(du -h "$OUT_ZIP" | awk '{print $1}')"
ZIP_SHA="$(shasum -a 256 "$OUT_ZIP" | awk '{print $1}')"
say "Done!"
printf '    Archive: %s\n' "$OUT_ZIP"
printf '    Size:    %s\n' "$ZIP_SIZE"
printf '    SHA-256: %s\n' "$ZIP_SHA"
printf '    Run ID:  %s\n' "$RUN_ID"
