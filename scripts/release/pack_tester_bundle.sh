#!/usr/bin/env bash
# pack_tester_bundle.sh: builds and packages the NX 18 System X3.0 Preview Tester ZIP (Apple platforms).
#
# Output: /Volumes/LaCie/NX18-X3.0-Preview-Testers.zip (override with --out-zip PATH)
# Contents:
#   - NX18-Beam-X3.0-preview.dmg               (Developer ID signed, notarized, stapled, spctl-verified)
#   - NX18-Beam-X3.0-preview-iOS-unsigned.ipa  (Universal iPhone + iPad, DM_UI_FONT=0, no private fonts)
#   - NX18-Beam-X3.0-preview-tvOS-unsigned.ipa (Apple TV living-room dock, tvOS 27.2+)
#   - NX18-Manual.pdf                          (22-page A5 System X3.0 Manual)
#   - START-HERE.md                            (TESTER-GUIDE.md stamped with commit & UTC date)
#   - TESTING-PLAN.md                          (9-suite checklist + Discord report template)
#   - nx18-setup.sh / nx18-build.sh            (standalone scripts defaulting to x3-preview)
#   - SHA256SUMS.txt                           (verified SHA-256 checksums for all payload files)
#
# Options:
#   --out-zip PATH   Destination ZIP path (default: /Volumes/LaCie/NX18-X3.0-Preview-Testers.zip)
#   --unsigned-mac   Dry-run mode: ad-hoc signed Mac DMG (no Developer ID / notarization)
#   --skip-ios       Reuse existing /Volumes/LaCie/tools/dd-beam-ios/NX18BeamIOS-unsigned.ipa
#   --skip-tvos      Reuse existing /Volumes/LaCie/tools/dd-beam-tvos/NX18BeamTV-unsigned.ipa
#   -h, --help       Show this help

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DEFAULT_OUT_DIR=$([ -d /Volumes/LaCie ] && echo /Volumes/LaCie || echo "${TMPDIR:-/tmp}")
DEFAULT_TOOLS_DIR=$([ -d /Volumes/LaCie/tools ] && echo /Volumes/LaCie/tools || echo "${TMPDIR:-/tmp}/nx18-tools")
OUT_ZIP="${NX18_OUT_ZIP:-$DEFAULT_OUT_DIR/NX18-X3.0-Preview-Testers.zip}"
UNSIGNED_MAC=0
SKIP_IOS=0
SKIP_TVOS=0

while [ $# -gt 0 ]; do
    case "$1" in
        --out-zip) [ $# -ge 2 ] || { echo "pack_tester_bundle: --out-zip needs a path" >&2; exit 2; }; OUT_ZIP="$2"; shift ;;
        --out-zip=*) OUT_ZIP="${1#--out-zip=}" ;;
        --unsigned-mac) UNSIGNED_MAC=1 ;;
        --skip-ios) SKIP_IOS=1 ;;
        --skip-tvos) SKIP_TVOS=1 ;;
        -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "pack_tester_bundle: unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

say() { printf '==> %s\n' "$1"; }
die() { printf 'ERROR: %s\n' "$1" >&2; exit 1; }

SOURCE_COMMIT="$(git -C "$REPO_ROOT" rev-parse --short HEAD)"
BUILD_DATE="$(date -u +%Y-%m-%d)"
TMP_BASE="${NX18_TMP_BASE:-$DEFAULT_TOOLS_DIR/tmp}"
mkdir -p "$TMP_BASE"

WT="$TMP_BASE/nx18-tester-wt-$$"
STAGE_PARENT="$TMP_BASE/nx18-tester-stage-$$"
STAGE_DIR="$STAGE_PARENT/NX18-X3.0-Preview-Testers"

cleanup() {
    if [ -d "$WT" ]; then
        git -C "$REPO_ROOT" worktree remove --force "$WT" >/dev/null 2>&1 || rm -rf "$WT"
        git -C "$REPO_ROOT" worktree prune >/dev/null 2>&1 || true
    fi
    rm -rf "$STAGE_PARENT"
}
trap cleanup EXIT

# 1. Pre-flight check for Developer ID signing & notarization (unless --unsigned-mac)
if [ "$UNSIGNED_MAC" -eq 0 ]; then
    say "Checking Mac Developer ID signing and notarization setup..."
    bash "$REPO_ROOT/beam/scripts/release.sh" --check
    [ -f "$REPO_ROOT/beam/Config/Local.xcconfig" ] || die "missing beam/Config/Local.xcconfig"
fi

# 2. Build Mac Beam DMG inside a clean detached git worktree at HEAD
say "Creating clean temporary worktree at HEAD ($SOURCE_COMMIT)..."
git -C "$REPO_ROOT" worktree add --detach "$WT" HEAD >/dev/null

# Overlay clean X3 tester release scripts if updated locally
for rel in \
    scripts/release/nx18-setup.sh \
    scripts/release/nx18-build.sh \
    beam/Sources/Model/Setup.swift \
    beam/Sources/Views/WhatsNew.swift; do
    cp "$REPO_ROOT/$rel" "$WT/$rel"
done

if [ -n "$(git -C "$WT" status --porcelain)" ]; then
    git -C "$WT" add -- \
        scripts/release/nx18-setup.sh \
        scripts/release/nx18-build.sh \
        beam/Sources/Model/Setup.swift \
        beam/Sources/Views/WhatsNew.swift
    git -C "$WT" commit -m "ephemeral tester package build" --quiet
fi

if [ "$UNSIGNED_MAC" -eq 1 ]; then
    say "Building ad-hoc unsigned Mac Beam DMG (dry run)..."
    bash "$WT/beam/scripts/release.sh" --unsigned
else
    # Configure Developer ID release signing without printing or logging the team ID
    TEAM_ID="$(sed -n 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*\([A-Z0-9]\{10\}\).*/\1/p' "$REPO_ROOT/beam/Config/Local.xcconfig" | head -n 1)"
    [ -n "$TEAM_ID" ] || die "could not read 10-character DEVELOPMENT_TEAM from beam/Config/Local.xcconfig"
    cat > "$WT/beam/Config/Local.xcconfig" <<EOF
DEVELOPMENT_TEAM = $TEAM_ID
CODE_SIGN_STYLE = Manual
CODE_SIGN_IDENTITY = Developer ID Application
BEAM_ENTITLEMENTS = Config/BeamAdHoc.entitlements
EOF
    unset TEAM_ID

    say "Building, signing, notarizing, and stapling Mac Beam DMG..."
    bash "$WT/beam/scripts/release.sh"
fi

MAC_DMG="$WT/beam/build/release/NX18-Beam-X3.0.dmg"
[ -f "$MAC_DMG" ] || die "expected Mac DMG missing: $MAC_DMG"
if [ "$UNSIGNED_MAC" -eq 0 ]; then
    xcrun stapler validate -q "$MAC_DMG" || die "Mac DMG is not stapled"
    spctl --assess --type open --context context:primary-signature "$MAC_DMG" || die "Gatekeeper rejected Mac DMG"
fi

# 3. Build or verify iOS universal unsigned IPA with DM_UI_FONT=0 (never embed private local fonts)
IOS_DD="${DERIVED_DATA:-$DEFAULT_TOOLS_DIR/dd-beam-ios}"
IOS_APP="$IOS_DD/Build/Products/Release-iphoneos/NX 18 Beam.app"
IOS_IPA="$IOS_DD/NX18BeamIOS-unsigned.ipa"

if [ "$SKIP_IOS" -eq 0 ]; then
    say "Building universal iOS/iPadOS Beam IPA with DM_UI_FONT=0..."
    DM_UI_FONT=0 bash "$REPO_ROOT/beam/ios/build_beam_ios.sh"
fi

[ -f "$IOS_IPA" ] || die "expected iOS IPA missing: $IOS_IPA"
if [ -e "$IOS_APP/dm/uifont/ui.ttf" ]; then
    die "refusing to package: private UI font found in $IOS_APP/dm/uifont/ui.ttf"
fi
if unzip -l "$IOS_IPA" | grep -q "uifont/ui\.ttf"; then
    die "refusing to package: private UI font found inside $IOS_IPA"
fi

# 4. Build or verify Apple TV (tvOS) unsigned IPA
TVOS_DD="${TVOS_DERIVED_DATA:-$DEFAULT_TOOLS_DIR/dd-beam-tvos}"
TVOS_IPA="$TVOS_DD/NX18BeamTV-unsigned.ipa"

if [ "$SKIP_TVOS" -eq 0 ]; then
    say "Building Apple TV (tvOS) Beam IPA..."
    bash "$REPO_ROOT/beam/tvos/build_beam_tvos.sh"
fi

[ -f "$TVOS_IPA" ] || die "expected tvOS IPA missing: $TVOS_IPA"

# 5. Stage tester bundle files
say "Staging tester bundle..."
mkdir -p "$STAGE_DIR"
cp "$MAC_DMG" "$STAGE_DIR/NX18-Beam-X3.0-preview.dmg"
cp "$IOS_IPA" "$STAGE_DIR/NX18-Beam-X3.0-preview-iOS-unsigned.ipa"
cp "$TVOS_IPA" "$STAGE_DIR/NX18-Beam-X3.0-preview-tvOS-unsigned.ipa"
cp "$REPO_ROOT/docs/manual/NX18-Manual.pdf" "$STAGE_DIR/NX18-Manual.pdf"
cp "$REPO_ROOT/scripts/release/TESTING-PLAN.md" "$STAGE_DIR/TESTING-PLAN.md"
cp "$REPO_ROOT/scripts/release/nx18-setup.sh" "$STAGE_DIR/nx18-setup.sh"
cp "$REPO_ROOT/scripts/release/nx18-build.sh" "$STAGE_DIR/nx18-build.sh"
chmod +x "$STAGE_DIR/nx18-setup.sh" "$STAGE_DIR/nx18-build.sh"

# Stamp START-HERE.md with branch, commit, and UTC build date right under the title
python3 - "$REPO_ROOT/scripts/release/TESTER-GUIDE.md" "$STAGE_DIR/START-HERE.md" "$SOURCE_COMMIT" "$BUILD_DATE" <<'PY'
import pathlib, sys
src, dst, commit, date = sys.argv[1:]
lines = pathlib.Path(src).read_text(encoding='utf-8').splitlines()
stamp = f"> **Build:** System X3.0 Preview (`x3-preview` @ `{commit}`, built `{date}`)"
if lines and lines[0].startswith('# '):
    out = [lines[0], '', stamp] + lines[1:]
else:
    out = [stamp, ''] + lines
pathlib.Path(dst).write_text('\n'.join(out) + '\n', encoding='utf-8', newline='\n')
PY

# 6. Generate and verify SHA256SUMS.txt
(
    cd "$STAGE_DIR"
    shasum -a 256 \
        NX18-Beam-X3.0-preview.dmg \
        NX18-Beam-X3.0-preview-iOS-unsigned.ipa \
        NX18-Beam-X3.0-preview-tvOS-unsigned.ipa \
        NX18-Manual.pdf \
        START-HERE.md \
        TESTING-PLAN.md \
        nx18-setup.sh \
        nx18-build.sh > SHA256SUMS.txt
    shasum -a 256 -c SHA256SUMS.txt >/dev/null
)

# 7. Create final ZIP atomically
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
