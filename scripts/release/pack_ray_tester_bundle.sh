#!/usr/bin/env bash
# pack_ray_tester_bundle.sh: packages all 5 NX18 Ray System X3.0 Preview apps:
# Windows (x64), Linux (x64), Android (arm64-v8a), iOS/iPadOS (18.0+), and Apple TV (tvOS 27.2+).
#
# Output: /Volumes/LaCie/NX18-Ray-X3.0-Preview-Testers.zip (override with --out-zip PATH)
# Contents:
#   - NX18-Ray-X3.0-preview-Windows-x64.exe
#   - NX18-Ray-X3.0-preview-Linux-x64.tar.gz
#   - NX18-Ray-X3.0-preview-Android-arm64.apk
#   - NX18-Ray-X3.0-preview-iOS-unsigned.ipa
#   - NX18-Ray-X3.0-preview-tvOS-unsigned.ipa
#   - NX18-Manual.pdf
#   - START-HERE.md       (RAY-TESTER-GUIDE.md stamped with branch, commit, date, and CI run ID)
#   - RAY-TESTING-PLAN.md (8-suite Ray checklist + Discord report template)
#   - SHA256SUMS.txt      (verified SHA-256 checksums for all payload files)
#
# Options:
#   --out-zip PATH   Destination ZIP path (default: /Volumes/LaCie/NX18-Ray-X3.0-Preview-Testers.zip)
#   --run-id ID      Reuse an existing ray-release.yml workflow run ID instead of triggering a new run
#   --ref BRANCH     Git ref to build when triggering workflow (default: x3-preview)
#   --skip-ios       Reuse existing /Volumes/LaCie/tools/dd-ray-ios/NX18RayIOS-unsigned.ipa
#   --skip-tvos      Reuse existing /Volumes/LaCie/tools/dd-beam-tvos/NX18BeamTV-unsigned.ipa
#   -h, --help       Show this help

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
GH_REPO="kencalx/NX18"
DEFAULT_OUT_DIR=$([ -d /Volumes/LaCie ] && echo /Volumes/LaCie || echo "${TMPDIR:-/tmp}")
DEFAULT_TOOLS_DIR=$([ -d /Volumes/LaCie/tools ] && echo /Volumes/LaCie/tools || echo "${TMPDIR:-/tmp}/nx18-tools")
DEFAULT_TMP_BASE="$DEFAULT_TOOLS_DIR/tmp"
OUT_ZIP="${NX18_OUT_ZIP:-$DEFAULT_OUT_DIR/NX18-Ray-X3.0-Preview-Testers.zip}"
RUN_ID=""
REF="x3-preview"
SKIP_IOS=0
SKIP_TVOS=0

while [ $# -gt 0 ]; do
    case "$1" in
        --out-zip) [ $# -ge 2 ] || { echo "pack_ray_tester_bundle: --out-zip needs a path" >&2; exit 2; }; OUT_ZIP="$2"; shift ;;
        --out-zip=*) OUT_ZIP="${1#--out-zip=}" ;;
        --run-id) [ $# -ge 2 ] || { echo "pack_ray_tester_bundle: --run-id needs an ID" >&2; exit 2; }; RUN_ID="$2"; shift ;;
        --run-id=*) RUN_ID="${1#--run-id=}" ;;
        --ref) [ $# -ge 2 ] || { echo "pack_ray_tester_bundle: --ref needs a branch or tag" >&2; exit 2; }; REF="$2"; shift ;;
        --ref=*) REF="${1#--ref=}" ;;
        --skip-ios) SKIP_IOS=1 ;;
        --skip-tvos) SKIP_TVOS=1 ;;
        -h|--help) sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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
mkdir -p "$DEFAULT_TMP_BASE"
TMP_DIR="${NX18_TMP_DIR:-$DEFAULT_TMP_BASE/nx18-ray-pack-$$}"
WT="$DEFAULT_TMP_BASE/nx18-ray-wt-$$"
DL_DIR="$TMP_DIR/artifacts"
STAGE_DIR="$TMP_DIR/NX18-Ray-X3.0-Preview-Testers"
mkdir -p "$DL_DIR" "$STAGE_DIR"

cleanup() {
    if [ -d "$WT" ]; then
        git -C "$REPO_ROOT" worktree remove --force "$WT" >/dev/null 2>&1 || rm -rf "$WT"
        git -C "$REPO_ROOT" worktree prune >/dev/null 2>&1 || true
    fi
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# 1. Build local Apple Ray IPAs (iOS 18.0+ & Apple TV tvOS 27.2+) from a clean detached worktree at HEAD
if [ "$SKIP_IOS" -eq 0 ] || [ "$SKIP_TVOS" -eq 0 ]; then
    say "Creating clean temporary worktree at HEAD ($SOURCE_COMMIT) for Apple Ray IPAs..."
    git -C "$REPO_ROOT" worktree add --detach "$WT" HEAD >/dev/null
fi

IOS_RAY_DD="${RAY_IOS_DERIVED_DATA:-$DEFAULT_TOOLS_DIR/dd-ray-ios}"
IOS_RAY_IPA="$IOS_RAY_DD/NX18RayIOS-unsigned.ipa"
if [ "$SKIP_IOS" -eq 0 ]; then
    say "Building iOS/iPadOS NX18 Ray unsigned IPA (iOS 18.0+)..."
    DERIVED_DATA="$IOS_RAY_DD" bash "$WT/ray/ios/build_ray_ios.sh"
fi
[ -s "$IOS_RAY_IPA" ] || die "expected iOS Ray IPA missing: $IOS_RAY_IPA"

TVOS_RAY_DD="${TVOS_DERIVED_DATA:-$DEFAULT_TOOLS_DIR/dd-beam-tvos}"
TVOS_RAY_IPA="$TVOS_RAY_DD/NX18BeamTV-unsigned.ipa"
if [ "$SKIP_TVOS" -eq 0 ]; then
    say "Building Apple TV (tvOS 27.2+) NX18 Ray unsigned IPA..."
    DERIVED_DATA="$TVOS_RAY_DD" bash "$WT/beam/tvos/build_beam_tvos.sh"
fi
[ -s "$TVOS_RAY_IPA" ] || die "expected tvOS Ray IPA missing: $TVOS_RAY_IPA"

# 2. Trigger or watch ray-release.yml CI run for Windows, Linux, and Android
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
    say "Using workflow run $RUN_ID..."
    RUN_STATUS="$(gh run view "$RUN_ID" --repo "$GH_REPO" --json status --jq '.status')"
    if [ "$RUN_STATUS" != "completed" ]; then
        say "Workflow run $RUN_ID is $RUN_STATUS; watching until completion..."
        gh run watch "$RUN_ID" --repo "$GH_REPO" --exit-status
    else
        RUN_CONC="$(gh run view "$RUN_ID" --repo "$GH_REPO" --json conclusion --jq '.conclusion')"
        [ "$RUN_CONC" = "success" ] || die "workflow run $RUN_ID finished with conclusion '$RUN_CONC'"
    fi
fi

# 3. Download all 3 CI-built artifacts (Windows, Linux, Android)
say "Downloading Windows, Linux, and Android artifacts from run $RUN_ID..."
gh run download "$RUN_ID" --repo "$GH_REPO" --dir "$DL_DIR"

WIN_SRC="$DL_DIR/nx18-ray-windows-x64/nx18-ray.exe"
LIN_SRC="$DL_DIR/nx18-ray-linux-x64/nx18-ray-linux-x64.tar.gz"
AND_SRC="$DL_DIR/nx18-ray-android-arm64/NX18-Ray-X3.0-preview-Android-arm64.apk"

for f in "$WIN_SRC" "$LIN_SRC" "$AND_SRC"; do
    [ -s "$f" ] || die "missing or empty artifact: $f"
done

# 4. Stage all 5 Ray apps + documentation + tester checklist
say "Staging NX18 Ray tester bundle..."
cp "$WIN_SRC" "$STAGE_DIR/NX18-Ray-X3.0-preview-Windows-x64.exe"
cp "$LIN_SRC" "$STAGE_DIR/NX18-Ray-X3.0-preview-Linux-x64.tar.gz"
cp "$AND_SRC" "$STAGE_DIR/NX18-Ray-X3.0-preview-Android-arm64.apk"
cp "$IOS_RAY_IPA" "$STAGE_DIR/NX18-Ray-X3.0-preview-iOS-unsigned.ipa"
cp "$TVOS_RAY_IPA" "$STAGE_DIR/NX18-Ray-X3.0-preview-tvOS-unsigned.ipa"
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

# 5. Generate and verify SHA256SUMS.txt
(
    cd "$STAGE_DIR"
    shasum -a 256 \
        NX18-Ray-X3.0-preview-Windows-x64.exe \
        NX18-Ray-X3.0-preview-Linux-x64.tar.gz \
        NX18-Ray-X3.0-preview-Android-arm64.apk \
        NX18-Ray-X3.0-preview-iOS-unsigned.ipa \
        NX18-Ray-X3.0-preview-tvOS-unsigned.ipa \
        NX18-Manual.pdf \
        START-HERE.md \
        RAY-TESTING-PLAN.md > SHA256SUMS.txt
    shasum -a 256 -c SHA256SUMS.txt >/dev/null
)

# 6. Create final ZIP atomically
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
