#!/usr/bin/env bash
# Build script for NX 18 Beam for Apple TV (tvOS 27.2+).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

RES_DIR="$SCRIPT_DIR/Resources"
ASSETS_DIR="$RES_DIR/Assets.xcassets"
BRAND_DIR="$ASSETS_DIR/AppIcon.brandassets"
DERIVED_DATA="${DERIVED_DATA:-/Volumes/LaCie/tools/dd-beam-tvos}"
OUT_IPA="$DERIVED_DATA/NX18BeamTV-unsigned.ipa"
SRC_ICON="$SCRIPT_DIR/../../docs/images/nx18/nx18-icon-square-1024.png"

mkdir -p "$ASSETS_DIR"

# 1. Generate valid tvOS AppIcon.brandassets (no external Python deps required).
cat > "$ASSETS_DIR/Contents.json" <<'JSON'
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON

rm -rf "$BRAND_DIR"
mkdir -p "$BRAND_DIR"

cat > "$BRAND_DIR/Contents.json" <<'JSON'
{
  "assets" : [
    {
      "filename" : "App Icon - App Store.imagestack",
      "idiom" : "tv",
      "role" : "primary-app-icon",
      "size" : "1280x768"
    },
    {
      "filename" : "App Icon.imagestack",
      "idiom" : "tv",
      "role" : "primary-app-icon",
      "size" : "400x240"
    },
    {
      "filename" : "Top Shelf Image Wide.imageset",
      "idiom" : "tv",
      "role" : "top-shelf-image-wide",
      "size" : "2320x720"
    },
    {
      "filename" : "Top Shelf Image.imageset",
      "idiom" : "tv",
      "role" : "top-shelf-image",
      "size" : "1920x720"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON

write_imagestack_meta() {
  local stack_dir="$1"
  local w="$2"
  local h="$3"
  local scale2="$4" # "yes" or "no"
  mkdir -p "$stack_dir"
  cat > "$stack_dir/Contents.json" <<'JSON'
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  },
  "layers" : [
    { "filename" : "Front.imagestacklayer" },
    { "filename" : "Middle.imagestacklayer" },
    { "filename" : "Back.imagestacklayer" }
  ]
}
JSON
  for layer in Front Middle Back; do
    local ldir="$stack_dir/$layer.imagestacklayer"
    local cdir="$ldir/Content.imageset"
    mkdir -p "$cdir"
    cat > "$ldir/Contents.json" <<'JSON'
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON
    if [[ "$scale2" == "yes" ]]; then
      cat > "$cdir/Contents.json" <<JSON
{
  "images" : [
    {
      "filename" : "${layer}-1x.png",
      "idiom" : "tv",
      "scale" : "1x"
    },
    {
      "filename" : "${layer}-2x.png",
      "idiom" : "tv",
      "scale" : "2x"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON
    else
      cat > "$cdir/Contents.json" <<JSON
{
  "images" : [
    {
      "filename" : "${layer}-1x.png",
      "idiom" : "tv",
      "scale" : "1x"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON
    fi
  done
}

write_imagestack_meta "$BRAND_DIR/App Icon.imagestack" 400 240 yes
write_imagestack_meta "$BRAND_DIR/App Icon - App Store.imagestack" 1280 768 no

mkdir -p "$BRAND_DIR/Top Shelf Image.imageset" "$BRAND_DIR/Top Shelf Image Wide.imageset"

cat > "$BRAND_DIR/Top Shelf Image.imageset/Contents.json" <<'JSON'
{
  "images" : [
    {
      "filename" : "TopShelf-1920x720.png",
      "idiom" : "tv",
      "scale" : "1x"
    },
    {
      "filename" : "TopShelf-3840x1440.png",
      "idiom" : "tv",
      "scale" : "2x"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON

cat > "$BRAND_DIR/Top Shelf Image Wide.imageset/Contents.json" <<'JSON'
{
  "images" : [
    {
      "filename" : "TopShelfWide-2320x720.png",
      "idiom" : "tv",
      "scale" : "1x"
    },
    {
      "filename" : "TopShelfWide-4640x1440.png",
      "idiom" : "tv",
      "scale" : "2x"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON

echo "==> Generating tvOS AppIcon & Top Shelf assets..."
python3 - "$BRAND_DIR" "$SRC_ICON" <<'PY'
import os, struct, subprocess, sys, zlib

brand_dir = sys.argv[1]
src_icon = sys.argv[2]

def write_png(path, w, h, rgb_rows, alpha=False):
    color_type = 6 if alpha else 2
    ihdr = struct.pack(">IIBBBBB", w, h, 8, color_type, 0, 0, 0)
    raw = b"".join(b"\x00" + row for row in rgb_rows)
    idat = zlib.compress(raw, level=6)
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b""))

def make_obsidian_bg(path, w, h):
    # Rich obsidian-to-cyan/coral edge gradient (opaque RGB for tvOS Back layer & Top Shelf).
    rows = []
    for y in range(h):
        ty = y / max(1, h - 1)
        r = int(8 + 10 * ty)
        g = int(14 + 14 * (1.0 - abs(ty - 0.35)))
        b = int(28 + 20 * (1.0 - ty))
        row = bytes((r, g, b)) * w
        rows.append(row)
    write_png(path, w, h, rows, alpha=False)

def make_middle_glow(path, w, h):
    # Subtle horizontal cyan/coral band on transparent canvas (RGBA).
    rows = []
    cy = h * 0.50
    for y in range(h):
        dy = abs(y - cy) / max(1.0, h * 0.45)
        falloff = max(0.0, 1.0 - dy * dy)
        a = int(115 * falloff * falloff)
        if a == 0:
            rows.append(b"\x00" * (w * 4))
        else:
            left_px = bytes((54, 209, 245, a))
            right_px = bytes((255, 107, 91, a))
            half = w // 2
            rows.append(left_px * half + right_px * (w - half))
    write_png(path, w, h, rows, alpha=True)

def make_front_layer(path, w, h):
    # Crisp centered obsidian/cyan/coral geometric emblem (RGBA) with generous safe-area margin.
    rows = []
    cx, cy = w * 0.5, h * 0.5
    box_h = h * 0.44
    box_w = box_h * 1.15
    rad = box_h * 0.22
    stroke = max(4.0, h * 0.045)
    for y in range(h):
        row = bytearray(w * 4)
        dy = abs(y - cy)
        if dy <= box_h * 0.5 + 2:
            for x in range(w):
                dx = abs(x - cx)
                if dx > box_w * 0.5 + 2:
                    continue
                qx = max(dx - (box_w * 0.5 - rad), 0.0)
                qy = max(dy - (box_h * 0.5 - rad), 0.0)
                dist = (qx * qx + qy * qy) ** 0.5 - rad
                if dist <= 0:
                    idx = x * 4
                    if dist >= -stroke:
                        # Cyan-to-coral accent ring
                        t = (x - (cx - box_w * 0.5)) / max(1.0, box_w)
                        row[idx] = int(54 + (255 - 54) * t)
                        row[idx + 1] = int(209 + (107 - 209) * t)
                        row[idx + 2] = int(245 + (91 - 245) * t)
                        row[idx + 3] = 255
                    elif abs(x - cx) < box_w * 0.16 and abs(y - cy) < box_h * 0.20:
                        # Inner play triangle silhouette
                        px = (x - (cx - box_w * 0.12)) / max(1.0, box_w * 0.28)
                        py = abs(y - cy) / max(1.0, box_h * 0.20)
                        if px >= 0.0 and py <= (1.0 - px):
                            row[idx] = 240
                            row[idx + 1] = 248
                            row[idx + 2] = 255
                            row[idx + 3] = 255
                        else:
                            row[idx] = 14
                            row[idx + 1] = 20
                            row[idx + 2] = 34
                            row[idx + 3] = 235
                    else:
                        row[idx] = 14
                        row[idx + 1] = 20
                        row[idx + 2] = 34
                        row[idx + 3] = 235
        rows.append(bytes(row))
    write_png(path, w, h, rows, alpha=True)

def write_stack_layers(stack_dir, w, h, suffix):
    make_obsidian_bg(os.path.join(stack_dir, f"Back.imagestacklayer/Content.imageset/Back-{suffix}.png"), w, h)
    make_middle_glow(os.path.join(stack_dir, f"Middle.imagestacklayer/Content.imageset/Middle-{suffix}.png"), w, h)
    make_front_layer(os.path.join(stack_dir, f"Front.imagestacklayer/Content.imageset/Front-{suffix}.png"), w, h)

# App Icon (400x240 @1x, 800x480 @2x)
write_stack_layers(os.path.join(brand_dir, "App Icon.imagestack"), 400, 240, "1x")
write_stack_layers(os.path.join(brand_dir, "App Icon.imagestack"), 800, 480, "2x")

# App Icon - App Store (1280x768 @1x)
write_stack_layers(os.path.join(brand_dir, "App Icon - App Store.imagestack"), 1280, 768, "1x")

# Top Shelf Images (opaque RGB)
make_obsidian_bg(os.path.join(brand_dir, "Top Shelf Image.imageset/TopShelf-1920x720.png"), 1920, 720)
make_obsidian_bg(os.path.join(brand_dir, "Top Shelf Image.imageset/TopShelf-3840x1440.png"), 3840, 1440)
make_obsidian_bg(os.path.join(brand_dir, "Top Shelf Image Wide.imageset/TopShelfWide-2320x720.png"), 2320, 720)
make_obsidian_bg(os.path.join(brand_dir, "Top Shelf Image Wide.imageset/TopShelfWide-4640x1440.png"), 4640, 1440)

if os.path.isfile(src_icon):
    print(f"    source icon detected: {src_icon}")
print("    tvOS AppIcon.brandassets generated.")
PY

# 2. Generate Xcode project via xcodegen
echo "==> Running xcodegen generate..."
xcodegen generate

# 3. Build unsigned Release tvOS app
echo "==> Building NX18BeamTV (Release, generic/platform=tvOS)..."
mkdir -p "$DERIVED_DATA"
xcodebuild \
  -project NX18BeamTV.xcodeproj \
  -scheme NX18BeamTV \
  -configuration Release \
  -destination "generic/platform=tvOS" \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

# 4. Package unsigned IPA atomically
APP_PATH="$DERIVED_DATA/Build/Products/Release-appletvos/NX 18 Beam.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "ERROR: Built app not found at $APP_PATH" >&2
  exit 1
fi

STAGE_DIR="$(mktemp -d "${DERIVED_DATA}/.ipa-stage.XXXXXX")"
TMP_IPA="${DERIVED_DATA}/.NX18BeamTV-unsigned.ipa.tmp.$$"
cleanup() {
  rm -rf "$STAGE_DIR" "$TMP_IPA"
}
trap cleanup EXIT

mkdir -p "$STAGE_DIR/Payload"
cp -R "$APP_PATH" "$STAGE_DIR/Payload/NX 18 Beam.app"
(cd "$STAGE_DIR" && zip -qry "$TMP_IPA" Payload)
mv -f "$TMP_IPA" "$OUT_IPA"

SIZE_HUMAN="$(du -h "$OUT_IPA" | awk '{print $1}')"
echo "==> Packaged unsigned tvOS IPA: $OUT_IPA ($SIZE_HUMAN)"
