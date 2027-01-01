#!/usr/bin/env bash
# Build script for NX 18 Beam for iOS & iPadOS (NX18BeamIOS + NX18IOSWidget + NX18BuildActivity).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

RES_DIR="$SCRIPT_DIR/Resources"
ASSETS_DIR="$RES_DIR/Assets.xcassets"
ICONSET_DIR="$ASSETS_DIR/AppIcon.appiconset"
WIDGET_SEED_DIR="$RES_DIR/WidgetSeed"
DERIVED_DATA="${DERIVED_DATA:-/Volumes/LaCie/tools/dd-beam-ios}"
CORE_LIB="${CORE_LIB:-${CARGO_TARGET_DIR:-/Volumes/LaCie/tools/cargo-target/nx18_ios_core}/iphoneos/libnx18_ios_core.a}"

SHARED_ICON_BUNDLE="$SCRIPT_DIR/../Resources/AppIcon.icon"

mkdir -p "$ASSETS_DIR" "$WIDGET_SEED_DIR"

# 1. Generate Assets.xcassets; prefer shared Liquid Glass AppIcon.icon when present
cat > "$ASSETS_DIR/Contents.json" <<'JSON'
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON

if [[ -d "$SHARED_ICON_BUNDLE" ]]; then
  rm -rf "$RES_DIR/AppIcon.icon"
  cp -R "$SHARED_ICON_BUNDLE" "$RES_DIR/AppIcon.icon"
  rm -rf "$ICONSET_DIR"
else
  mkdir -p "$ICONSET_DIR"
  SRC_ICON="$SCRIPT_DIR/../../docs/images/nx18/nx18-icon-square-1024.png"
  if [[ -f "$SRC_ICON" ]]; then
    cp "$SRC_ICON" "$ICONSET_DIR/AppIcon-1024.png"
  else
    echo "warn: $SRC_ICON not found; generating placeholder AppIcon-1024.png"
    python3 - "$ICONSET_DIR/AppIcon-1024.png" <<'PY'
import struct, sys, zlib
def png_rgba(w, h, rgba):
    raw = b"".join(b"\x00" + bytes(rgba) * w for _ in range(h))
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
with open(sys.argv[1], "wb") as f:
    f.write(png_rgba(1024, 1024, (14, 18, 28, 255)))
PY
  fi

  cat > "$ICONSET_DIR/Contents.json" <<'JSON'
{
  "images" : [
    {
      "filename" : "AppIcon-1024.png",
      "idiom" : "universal",
      "platform" : "ios",
      "size" : "1024x1024"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON
fi

# 1b. Copy shared BeamTitle.imageset (NX 18 Beam X3 vector lockup) so iOS Beam always matches Mac Beam
SHARED_TITLE_SET="$SCRIPT_DIR/../Resources/Assets.xcassets/BeamTitle.imageset"
if [[ -d "$SHARED_TITLE_SET" ]]; then
  rm -rf "$ASSETS_DIR/BeamTitle.imageset"
  cp -R "$SHARED_TITLE_SET" "$ASSETS_DIR/BeamTitle.imageset"
fi

# 2. Copy x3-mark.png (prefer docs/images/nx18/x3-mark.png, fallback to beam/Resources/Assets.xcassets/NX18X3Mark.imageset/x3-mark.png, else generate placeholder)
X3_OUT="$RES_DIR/x3-mark.png"
if [[ -f "$SCRIPT_DIR/../../docs/images/nx18/x3-mark.png" ]]; then
  cp "$SCRIPT_DIR/../../docs/images/nx18/x3-mark.png" "$X3_OUT"
elif [[ -f "$SCRIPT_DIR/../Resources/Assets.xcassets/NX18X3Mark.imageset/x3-mark.png" ]]; then
  cp "$SCRIPT_DIR/../Resources/Assets.xcassets/NX18X3Mark.imageset/x3-mark.png" "$X3_OUT"
elif [[ ! -f "$X3_OUT" ]]; then
  python3 - "$X3_OUT" <<'PY'
import struct, sys, zlib
def png_rgba(w, h, rgba):
    raw = b"".join(b"\x00" + bytes(rgba) * w for _ in range(h))
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
with open(sys.argv[1], "wb") as f:
    f.write(png_rgba(64, 32, (54, 209, 245, 255)))
PY
fi

# 3. Ensure WidgetSeed has a valid snapshot.json
if [[ ! -f "$WIDGET_SEED_DIR/snapshot.json" ]]; then
  cat > "$WIDGET_SEED_DIR/snapshot.json" <<'JSON'
{
  "deviceName": "NX 18 Beam",
  "games": [],
  "updatedAt": "2026-12-27T00:00:00Z"
}
JSON
fi

# 3a. Always reset NX18UserSeed to a clean unpopulated marker for CLI builds so unsigned tester IPAs never bundle personal data.
USER_SEED_DIR="$RES_DIR/NX18UserSeed"
rm -rf "$USER_SEED_DIR"
mkdir -p "$USER_SEED_DIR"
cat > "$USER_SEED_DIR/manifest.json" <<'JSON'
{
  "populated": false,
  "schema": 1
}
JSON

# 3b. Sync shared dynamic profile & C-ABI headers into Sources/Boot/ (runtime_profile.c comes from libnx18_ios_host.a)
rm -f "$SCRIPT_DIR/Sources/Boot/runtime_profile.c"
for fname in nx18_cartridge.h nx18_ios_core.h runtime_profile.h nx18_spvc.h nx18_xlate.h nx18_offline_shaders.h nx18_ios_codecs.h nx18_ios_codecs.c nx18_capstone_py.h nx18_capstone_py.c romfs_image.h ui_font.h; do
  if [[ -f "$SCRIPT_DIR/../../dm/host/$fname" ]]; then
    cp "$SCRIPT_DIR/../../dm/host/$fname" "$SCRIPT_DIR/Sources/Boot/$fname"
  elif [[ "$fname" == "romfs_image.h" ]]; then
    echo "ERROR: Required header dm/host/romfs_image.h is missing." >&2
    exit 1
  fi
done
if [[ -f "$SCRIPT_DIR/../../dm/gfx/nvn/dmsh_chain.h" ]]; then
  cp "$SCRIPT_DIR/../../dm/gfx/nvn/dmsh_chain.h" "$SCRIPT_DIR/Sources/Boot/dmsh_chain.h"
fi

# 3b1. Stage Yaz0 & LZHAM codec sources for NX18BeamIOS ONLY (never widgets/extensions)
CODECS_STAGE="$SCRIPT_DIR/Sources/Boot/Codecs"
rm -rf "$CODECS_STAGE"
mkdir -p "$CODECS_STAGE"
for cf in "$SCRIPT_DIR/../../dm/gfx/tools/yaz0.c" "$SCRIPT_DIR/../../dm/gfx/tools/lzham_api.cpp"; do
  [[ -f "$cf" ]] && cp "$cf" "$CODECS_STAGE/"
done
for lzf in "$SCRIPT_DIR/../../dm/third_party/lzham/lzhamdecomp"/*.cpp; do
  [[ -f "$lzf" ]] && cp "$lzf" "$CODECS_STAGE/"
done

# 3b1b. Stage dm/ios/Sources Swift Gate UI + headers into Sources/GateUI/ (NX18BeamIOS ONLY)
GATE_UI_STAGE="$SCRIPT_DIR/Sources/GateUI"
rm -rf "$GATE_UI_STAGE"
mkdir -p "$GATE_UI_STAGE"
for gf in "$SCRIPT_DIR/../../dm/ios/Sources"/*.swift "$SCRIPT_DIR/../../dm/ios/Sources"/*.h; do
  [[ -f "$gf" ]] && cp "$gf" "$GATE_UI_STAGE/"
done

# 3b1c. Stage Gate dm/ bundle resources (ThirdPartyNotices.txt + NX 18 Manual) into Resources/dm/ (NX18BeamIOS ONLY)
GATE_DM_RES="$RES_DIR/dm"
rm -rf "$GATE_DM_RES"
mkdir -p "$GATE_DM_RES"
if [[ -f "$SCRIPT_DIR/../../dm/ios/Resources/ThirdPartyNotices.txt" ]]; then
  cp "$SCRIPT_DIR/../../dm/ios/Resources/ThirdPartyNotices.txt" "$GATE_DM_RES/ThirdPartyNotices.txt"
fi
if [[ -f "$SCRIPT_DIR/../../docs/manual/NX18-Manual.pdf" ]]; then
  cp "$SCRIPT_DIR/../../docs/manual/NX18-Manual.pdf" "$GATE_DM_RES/nx18-manual.pdf"
fi
UI_FONT_SRC="${DM_UI_FONT:-}"
if [[ -z "$UI_FONT_SRC" && -d "$SCRIPT_DIR/../../local/fonts" ]]; then
  for _f in "$SCRIPT_DIR/../../local/fonts"/*.ttf "$SCRIPT_DIR/../../local/fonts"/*.otf "$SCRIPT_DIR/../../local/fonts"/*.ttc; do
    [[ -f "$_f" ]] && UI_FONT_SRC="$_f" && break
  done
fi
if [[ -n "$UI_FONT_SRC" && "$UI_FONT_SRC" != "0" && -f "$UI_FONT_SRC" ]]; then
  mkdir -p "$GATE_DM_RES/uifont"
  cp "$UI_FONT_SRC" "$GATE_DM_RES/uifont/ui.ttf"
  echo "==> Bundled NX 18 UI font: $UI_FONT_SRC -> Resources/dm/uifont/ui.ttf"
fi

# 3b2. Stage Resources/OfflineShaders/ (ONLY bundled into NX18BeamIOS, never into widgets/extensions)
OFFLINE_RES_DIR="$RES_DIR/OfflineShaders"
rm -rf "$OFFLINE_RES_DIR"
mkdir -p "$OFFLINE_RES_DIR/dmsh_py/tools" "$OFFLINE_RES_DIR/dmsh_py/nvn" "$OFFLINE_RES_DIR/ios_shims" "$OFFLINE_RES_DIR/dm_py/dm/tools" "$OFFLINE_RES_DIR/dm_py/dm/gfx/tools" "$OFFLINE_RES_DIR/dm_py/dm/games"

if [[ -f "$SCRIPT_DIR/../../dm/tools/bundle_ios_profiles.py" ]]; then
  echo "==> Bundling iOS game profiles, cuts catalog & PSO prewarm seeds..."
  python3 "$SCRIPT_DIR/../../dm/tools/bundle_ios_profiles.py" \
    --out "$WIDGET_SEED_DIR/bundled_profiles.json" \
    --profiles-zip "$OFFLINE_RES_DIR/profiles.zip" \
    --pso-seeds-dir "$OFFLINE_RES_DIR/pso_seeds"
fi

PY_STDLIB_ZIP="/Volumes/LaCie/tools/python-ios/python313.zip"
if [[ -f "$PY_STDLIB_ZIP" ]]; then
  cp "$PY_STDLIB_ZIP" "$OFFLINE_RES_DIR/python313.zip"
fi

for f in "$SCRIPT_DIR/../../dm/gfx/tools"/dmsh_*.py; do
  [[ -f "$f" ]] || continue
  base="$(basename "$f")"
  [[ "$base" == test_* ]] && continue
  cp "$f" "$OFFLINE_RES_DIR/dmsh_py/tools/$base"
done
for extra in dmsh_pull.metal c1_guard.py cb_extent.py; do
  if [[ -f "$SCRIPT_DIR/../../dm/gfx/tools/$extra" ]]; then
    cp "$SCRIPT_DIR/../../dm/gfx/tools/$extra" "$OFFLINE_RES_DIR/dmsh_py/tools/$extra"
  fi
done
for helper in romfs.py shader_lib.py; do
  if [[ -f "$SCRIPT_DIR/../../dm/tools/$helper" ]]; then
    cp "$SCRIPT_DIR/../../dm/tools/$helper" "$OFFLINE_RES_DIR/dmsh_py/tools/$helper"
  fi
done
for hdr in dmsh_abi.h dmsh_chain.h; do
  if [[ -f "$SCRIPT_DIR/../../dm/gfx/nvn/$hdr" ]]; then
    cp "$SCRIPT_DIR/../../dm/gfx/nvn/$hdr" "$OFFLINE_RES_DIR/dmsh_py/nvn/$hdr"
  fi
done

# Stage iOS pure-Python shims & unmodified NX18 canonical Python tools
if [[ -d "$SCRIPT_DIR/../../dm/tools/ios_py_shims" ]]; then
  cp -R "$SCRIPT_DIR/../../dm/tools/ios_py_shims/." "$OFFLINE_RES_DIR/ios_shims/"
  find "$OFFLINE_RES_DIR/ios_shims" -name '__pycache__' -type d -exec rm -rf {} + 2>/dev/null || true
fi
for sub in "dm/tools" "dm/gfx/tools" "dm/games"; do
  src_sub="$SCRIPT_DIR/../../$sub"
  dst_sub="$OFFLINE_RES_DIR/dm_py/$sub"
  [[ -d "$src_sub" ]] || continue
  for pyf in "$src_sub"/*.py; do
    [[ -f "$pyf" ]] || continue
    base="$(basename "$pyf")"
    [[ "$base" == test_* ]] && continue
    [[ "$base" == "split_mac_worker.py" || "$base" == "split_cloud_worker.py" ]] && continue
    cp "$pyf" "$dst_sub/$base"
  done
done
if [[ -d "$SCRIPT_DIR/../../dm/gfx/tools/easf" ]]; then
  rm -rf "$OFFLINE_RES_DIR/dm_py/dm/gfx/tools/easf"
  cp -R "$SCRIPT_DIR/../../dm/gfx/tools/easf" "$OFFLINE_RES_DIR/dm_py/dm/gfx/tools/easf"
  find "$OFFLINE_RES_DIR/dm_py/dm/gfx/tools/easf" -name '__pycache__' -type d -exec rm -rf {} + 2>/dev/null || true
fi
if [[ -f "$SCRIPT_DIR/../../dm/games/settings.tsv" ]]; then
  cp "$SCRIPT_DIR/../../dm/games/settings.tsv" "$OFFLINE_RES_DIR/dm_py/dm/games/settings.tsv"
fi

# 3b9. Ensure out-of-tree ZeroTier libzt 1.8.10 static libraries exist before compiling libnx18_ios_host.a
LIBZT_DIR="${LIBZT_DIR:-/Volumes/LaCie/tools/libzt}"
LIBZT_IOS="$LIBZT_DIR/iphoneos/libzt.a"
if [[ ! -f "$LIBZT_IOS" && -f "$SCRIPT_DIR/../../dm/tools/build_libzt.sh" ]]; then
  echo "==> Building ZeroTier libzt 1.8.10 static archives..."
  if ! bash "$SCRIPT_DIR/../../dm/tools/build_libzt.sh"; then
    echo "==> WARNING: build_libzt.sh failed; continuing cleanly without embedded ZeroTier" >&2
  fi
fi

# 3c. Build/refresh the universal DM_GAME_DYNAMIC iOS Metal 4 host static archive
HOST_LIB=""
if [[ -f "$SCRIPT_DIR/../../dm/tools/build_ios_host.py" ]]; then
  echo "==> Ensuring universal DM_GAME_DYNAMIC iOS host archive..."
  HOST_LIB="$(python3 "$SCRIPT_DIR/../../dm/tools/build_ios_host.py" --print-lib)"
fi

# 4. Generate Xcode project via XcodeGen
echo "==> Generating NX18BeamIOS.xcodeproj via xcodegen..."
xcodegen generate --spec "$SCRIPT_DIR/project.yml"

MULTICAST_ON="${NX18_IOS_MULTICAST:-0}"
NFC_ON="${NX18_IOS_NFC:-}"
CLOUDKIT_ON="${NX18_IOS_CLOUDKIT:-}"
APP_GROUP="${NX18_APP_GROUP:-}"
if [[ -z "$NFC_ON" ]]; then
  if [[ "$MULTICAST_ON" == "1" || -n "${NX18_TEAM_ID:-}" ]]; then
    NFC_ON="1"
  else
    NFC_ON="0"
  fi
fi
if [[ -z "$CLOUDKIT_ON" ]]; then
  if [[ "$MULTICAST_ON" == "1" || -n "${NX18_TEAM_ID:-}" ]]; then
    CLOUDKIT_ON="1"
  else
    CLOUDKIT_ON="0"
  fi
fi

mkdir -p "$SCRIPT_DIR/Gen"
if [[ "$MULTICAST_ON" == "1" || "$NFC_ON" == "1" || "$CLOUDKIT_ON" == "1" || -n "$APP_GROUP" ]]; then
  ENT_LABELS=""
  if [[ "$MULTICAST_ON" == "1" || "$CLOUDKIT_ON" == "1" ]]; then
    ENT_LABELS="IML + EVA"
  fi
  [[ "$MULTICAST_ON" == "1" ]] && ENT_LABELS="${ENT_LABELS:+$ENT_LABELS + }com.apple.developer.networking.multicast"
  [[ "$NFC_ON" == "1" ]] && ENT_LABELS="${ENT_LABELS:+$ENT_LABELS + }NFC(TAG)"
  [[ "$CLOUDKIT_ON" == "1" ]] && ENT_LABELS="${ENT_LABELS:+$ENT_LABELS + }CloudKit"
  [[ -n "$APP_GROUP" ]] && ENT_LABELS="${ENT_LABELS:+$ENT_LABELS + }AppGroup($APP_GROUP)"
  echo "==> Enabling $ENT_LABELS in Gen/NX18BeamIOS.entitlements..."
  {
    cat <<'PLIST_HEAD'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
PLIST_HEAD
    if [[ "$MULTICAST_ON" == "1" || "$CLOUDKIT_ON" == "1" ]]; then
      cat <<'PLIST_MEM'
	<key>com.apple.developer.kernel.increased-memory-limit</key>
	<true/>
	<key>com.apple.developer.kernel.extended-virtual-addressing</key>
	<true/>
PLIST_MEM
    fi
    if [[ "$MULTICAST_ON" == "1" ]]; then
      cat <<'PLIST_MULTI'
	<key>com.apple.developer.networking.multicast</key>
	<true/>
PLIST_MULTI
    fi
    if [[ "$NFC_ON" == "1" ]]; then
      cat <<'PLIST_NFC'
	<key>com.apple.developer.nfc.readersession.formats</key>
	<array>
		<string>TAG</string>
	</array>
PLIST_NFC
    fi
    if [[ "$CLOUDKIT_ON" == "1" ]]; then
      cat <<'PLIST_CK'
	<key>com.apple.developer.icloud-services</key>
	<array>
		<string>CloudKit</string>
	</array>
	<key>com.apple.developer.icloud-container-identifiers</key>
	<array>
		<string>iCloud.org.nx18.beam</string>
	</array>
PLIST_CK
    fi
    if [[ -n "$APP_GROUP" ]]; then
      cat <<PLIST_AG
	<key>com.apple.security.application-groups</key>
	<array>
		<string>${APP_GROUP}</string>
	</array>
PLIST_AG
    fi
    cat <<'PLIST_TAIL'
</dict>
</plist>
PLIST_TAIL
  } > "$SCRIPT_DIR/Gen/NX18BeamIOS.entitlements"
else
  cat <<'PLIST_EMPTY' > "$SCRIPT_DIR/Gen/NX18BeamIOS.entitlements"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict/>
</plist>
PLIST_EMPTY
fi

if [[ -n "$APP_GROUP" ]]; then
  mkdir -p "$SCRIPT_DIR/Gen"
  for ext_ent in "$SCRIPT_DIR/Gen/NX18IOSWidget.entitlements" "$SCRIPT_DIR/Gen/NX18BuildActivity.entitlements"; do
    cat > "$ext_ent" <<PLIST_EXT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.application-groups</key>
	<array>
		<string>${APP_GROUP}</string>
	</array>
</dict>
</plist>
PLIST_EXT
  done
fi

# 5. Configure optional libnx18_ios_core.a, libnx18_ios_host.a (+ libzt.a), and Milestone 5 offline shader libs
NX18_FAST_DIR="$SCRIPT_DIR/../../dm/tools/nx18_fast"
if [[ -f "$SCRIPT_DIR/../../dm/tools/build_ios_core.sh" && -f "$NX18_FAST_DIR/Cargo.toml" ]]; then
  core_needs_build=0
  if [[ ! -f "$CORE_LIB" ]]; then
    core_needs_build=1
  elif [[ -n "$(find "$NX18_FAST_DIR/src" "$NX18_FAST_DIR/Cargo.toml" "$NX18_FAST_DIR/Cargo.lock" "$NX18_FAST_DIR/build.rs" -maxdepth 4 -type f -newer "$CORE_LIB" 2>/dev/null | head -n 1)" ]]; then
    core_needs_build=1
  fi
  if [[ "$core_needs_build" == "1" ]]; then
    echo "==> Refreshing Rust iOS core archive ($CORE_LIB)..."
    bash "$SCRIPT_DIR/../../dm/tools/build_ios_core.sh"
  fi
fi

EXTRA_BUILD_ARGS=("NX18_APP_GROUP=$APP_GROUP")
if [[ -n "${NX18_TEAM_ID:-}" ]]; then
  EXTRA_BUILD_ARGS+=("NX18_TEAM_ID=$NX18_TEAM_ID")
fi
if [[ -f "$CORE_LIB" ]]; then
  echo "==> Linking Rust static library: $CORE_LIB"
  EXTRA_BUILD_ARGS+=("NX18_IOS_CORE_LDFLAGS=-force_load $CORE_LIB")
else
  echo "==> $CORE_LIB not present; building cleanly with HostBridgeWeak.c fallbacks"
fi
if [[ -n "$HOST_LIB" && -f "$HOST_LIB" ]]; then
  HOST_LDFLAGS="-force_load $HOST_LIB"
  if [[ -f "$LIBZT_IOS" ]]; then
    echo "==> Linking universal dynamic host library + ZeroTier libzt: $HOST_LIB + $LIBZT_IOS"
    HOST_LDFLAGS="$HOST_LDFLAGS $LIBZT_IOS -lc++"
  else
    echo "==> Linking universal dynamic host library: $HOST_LIB"
  fi
  EXTRA_BUILD_ARGS+=("NX18_IOS_HOST_LDFLAGS=$HOST_LDFLAGS")
fi

CAPSTONE_LIB="/Volumes/LaCie/tools/capstone-ios/iphoneos/libcapstone_ios.a"
CAPSTONE_INC_DIR="/Volumes/LaCie/tools/capstone-ios/include"
if [[ ! -f "$CAPSTONE_LIB" && -f "$SCRIPT_DIR/../../dm/tools/build_ios_capstone.sh" ]]; then
  echo "==> Building ARM64 Capstone 5.0.9 static library..."
  bash "$SCRIPT_DIR/../../dm/tools/build_ios_capstone.sh"
fi

SPVC_LIB="/Volumes/LaCie/tools/spirv-cross-ios/iphoneos/libspirv_cross_ios.a"
XLATE_LIB="/Volumes/LaCie/tools/dmsh-xlate-ios/iphoneos/libdmsh_xlate_ios.a"
XLATE_LDFLAGS_FILE="/Volumes/LaCie/tools/dmsh-xlate-ios/iphoneos/ldflags.txt"
PY_LIB="/Volumes/LaCie/tools/python-ios/iphoneos/libpython3.13.a"
PY_LDFLAGS_FILE="/Volumes/LaCie/tools/python-ios/iphoneos/ldflags.txt"
PY_INC_DIR="/Volumes/LaCie/tools/python-ios/include/python3.13"

if [[ -f "$SPVC_LIB" && -f "$XLATE_LIB" && -f "$XLATE_LDFLAGS_FILE" && -f "$PY_LIB" && -f "$PY_LDFLAGS_FILE" && -d "$PY_INC_DIR" && -f "$CAPSTONE_LIB" && -d "$CAPSTONE_INC_DIR" ]]; then
  XLATE_FLAGS="$(tr '\n' ' ' < "$XLATE_LDFLAGS_FILE")"
  PY_FLAGS="$(tr '\n' ' ' < "$PY_LDFLAGS_FILE")"
  OFFLINE_LDFLAGS="$SPVC_LIB $XLATE_FLAGS $PY_FLAGS $CAPSTONE_LIB"
  OFFLINE_CFLAGS="-DNX18_HAS_OFFLINE_SHADERS=1 -I$PY_INC_DIR -I$CAPSTONE_INC_DIR"
  echo "==> Linking Milestone 5 offline iOS shader + canonical prep libs (SPIRV-Cross + NativeAOT dmsh_xlate + CPython 3.13 + Capstone 5.0.9)"
  EXTRA_BUILD_ARGS+=("NX18_IOS_OFFLINE_SHADER_CFLAGS=$OFFLINE_CFLAGS")
  EXTRA_BUILD_ARGS+=("NX18_IOS_OFFLINE_SHADER_LDFLAGS=$OFFLINE_LDFLAGS")
else
  echo "==> Milestone 5 offline shader libs not all present; building cleanly without offline shader engine"
fi

# 6. Build unsigned Release iOS bundle + embedded extensions
echo "==> Building NX18BeamIOS (generic/platform=iOS)..."
xcodebuild \
  -project "$SCRIPT_DIR/NX18BeamIOS.xcodeproj" \
  -scheme NX18BeamIOS \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  "${EXTRA_BUILD_ARGS[@]+"${EXTRA_BUILD_ARGS[@]}"}" \
  build

# 7. Verify output app and embedded extensions
PRODUCTS_DIR="$DERIVED_DATA/Build/Products/Release-iphoneos"
APP_BUNDLE="$PRODUCTS_DIR/NX 18 Beam.app"
WIDGET_EXT="$APP_BUNDLE/PlugIns/NX18IOSWidget.appex"
ACTIVITY_EXT="$APP_BUNDLE/PlugIns/NX18BuildActivity.appex"

for path in "$APP_BUNDLE" "$WIDGET_EXT" "$ACTIVITY_EXT"; do
  if [[ ! -d "$path" ]]; then
    echo "ERROR: Expected build product missing: $path" >&2
    exit 1
  fi
done

# 8. Package unsigned .ipa atomically (carry ad-hoc entitlements when multicast, CloudKit, or App Group is enabled)
if [[ -n "$APP_GROUP" ]]; then
  if [[ -f "$SCRIPT_DIR/Gen/NX18IOSWidget.entitlements" ]]; then
    echo "==> Embedding App Group entitlements in NX18IOSWidget.appex ad-hoc signature..."
    codesign --force --sign - --entitlements "$SCRIPT_DIR/Gen/NX18IOSWidget.entitlements" "$WIDGET_EXT"
  fi
  if [[ -f "$SCRIPT_DIR/Gen/NX18BuildActivity.entitlements" ]]; then
    echo "==> Embedding App Group entitlements in NX18BuildActivity.appex ad-hoc signature..."
    codesign --force --sign - --entitlements "$SCRIPT_DIR/Gen/NX18BuildActivity.entitlements" "$ACTIVITY_EXT"
  fi
fi
if [[ ( "$MULTICAST_ON" == "1" || "$CLOUDKIT_ON" == "1" || "$NFC_ON" == "1" || -n "$APP_GROUP" ) && -f "$SCRIPT_DIR/Gen/NX18BeamIOS.entitlements" ]]; then
  echo "==> Embedding entitlements in unsigned executable ad-hoc signature..."
  codesign --force --sign - --entitlements "$SCRIPT_DIR/Gen/NX18BeamIOS.entitlements" "$APP_BUNDLE/NX 18 Beam"
fi
IPA_OUT="$DERIVED_DATA/NX18BeamIOS-unsigned.ipa"
IPA_STAGE="$DERIVED_DATA/.ipa-stage"
rm -rf "$IPA_STAGE" "$IPA_OUT.tmp"
mkdir -p "$IPA_STAGE/Payload"
ditto "$APP_BUNDLE" "$IPA_STAGE/Payload/$(basename "$APP_BUNDLE")"
ditto -c -k --sequesterRsrc --keepParent "$IPA_STAGE/Payload" "$IPA_OUT.tmp"
mv -f "$IPA_OUT.tmp" "$IPA_OUT"
rm -rf "$IPA_STAGE"

echo "==> Verified build artifacts:"
echo "    App:           $APP_BUNDLE"
echo "    Widget:        $WIDGET_EXT"
echo "    Live Activity: $ACTIVITY_EXT"
echo "    IPA:           $IPA_OUT"
