#!/usr/bin/env bash
# Build script for NX18 Ray for Apple TV (tvOS 27.2+).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

RES_DIR="$SCRIPT_DIR/Resources"
ASSETS_DIR="$RES_DIR/Assets.xcassets"
BRAND_DIR="$ASSETS_DIR/AppIcon.brandassets"
DERIVED_DATA="${DERIVED_DATA:-/Volumes/LaCie/tools/dd-beam-tvos}"
OUT_IPA="$DERIVED_DATA/NX18BeamTV-unsigned.ipa"
RAY_LOGO_SRC="$SCRIPT_DIR/../../ray/assets/nx18-ray-logo.png"

rm -rf "$ASSETS_DIR"
mkdir -p "$ASSETS_DIR" "$ASSETS_DIR/RayEmblem.imageset" "$ASSETS_DIR/RayTitleLogo.imageset"

# 1. Generate valid tvOS AppIcon.brandassets & NX18 Ray brand assets (RayEmblem + RayTitleLogo).
cat > "$ASSETS_DIR/Contents.json" <<'JSON'
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON

cat > "$ASSETS_DIR/RayEmblem.imageset/Contents.json" <<'JSON'
{
  "images" : [
    {
      "filename" : "RayEmblem.png",
      "idiom" : "universal"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON

cat > "$ASSETS_DIR/RayTitleLogo.imageset/Contents.json" <<'JSON'
{
  "images" : [
    {
      "filename" : "RayTitleLogo.png",
      "idiom" : "universal"
    }
  ],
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

echo "==> Generating tvOS NX18 Ray AppIcon, Top Shelf, RayEmblem, and RayTitleLogo assets..."
python3 - "$BRAND_DIR" "$ASSETS_DIR" "$RAY_LOGO_SRC" <<'PY'
import collections, math, os, struct, sys, zlib

brand_dir = sys.argv[1]
assets_dir = sys.argv[2]
ray_logo_src = sys.argv[3]

def write_png(path, w, h, rgb_rows, alpha=False):
    color_type = 6 if alpha else 2
    ihdr = struct.pack(">IIBBBBB", w, h, 8, color_type, 0, 0, 0)
    raw = b"".join(b"\x00" + row for row in rgb_rows)
    idat = zlib.compress(raw, level=6)
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b""))

def write_png_flat(path, w, h, px, alpha=True):
    bpp = 4 if alpha else 3
    stride = w * bpp
    rows = [bytes(px[y * stride : (y + 1) * stride]) for y in range(h)]
    write_png(path, w, h, rows, alpha=alpha)

def decode_png_rgba(path):
    data = open(path, "rb").read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    pos = 8
    idat = bytearray()
    w = h = bd = ct = 0
    while pos < len(data):
        length = struct.unpack_from(">I", data, pos)[0]
        ctype = data[pos + 4 : pos + 8]
        chunk = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, bd, ct = struct.unpack_from(">IIBB", chunk, 0)
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    if bd != 8 or ct not in (2, 6):
        return None
    bpp = 4 if ct == 6 else 3
    raw = zlib.decompress(bytes(idat))
    stride = w * bpp
    out = bytearray(h * w * 4)
    prev = bytes(stride)
    for y in range(h):
        ft = raw[y * (stride + 1)]
        row = raw[y * (stride + 1) + 1 : (y + 1) * (stride + 1)]
        cur = bytearray(stride)
        for i in range(stride):
            a = cur[i - bpp] if i >= bpp else 0
            b = prev[i]
            c = prev[i - bpp] if i >= bpp else 0
            if ft == 0:
                val = row[i]
            elif ft == 1:
                val = (row[i] + a) & 0xFF
            elif ft == 2:
                val = (row[i] + b) & 0xFF
            elif ft == 3:
                val = (row[i] + ((a + b) >> 1)) & 0xFF
            elif ft == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                val = (row[i] + pr) & 0xFF
            else:
                return None
            cur[i] = val
        prev = bytes(cur)
        dst_off = y * w * 4
        if bpp == 4:
            out[dst_off : dst_off + w * 4] = cur
        else:
            for x in range(w):
                out[dst_off + x * 4 : dst_off + x * 4 + 4] = bytes((cur[x * 3], cur[x * 3 + 1], cur[x * 3 + 2], 255))
    return w, h, out

def dematte_exterior_white(w, h, px):
    corners = (0, w - 1, (h - 1) * w, h * w - 1)
    if all(px[idx * 4 + 3] < 16 for idx in corners):
        return bytearray(px)
    ext = bytearray(w * h)
    q = collections.deque()
    def is_white(idx):
        p = idx * 4
        r, g, b, a = px[p], px[p + 1], px[p + 2], px[p + 3]
        if a < 16:
            return True
        return r > 232 and g > 232 and b > 232 and (max(r, g, b) - min(r, g, b)) < 26
    def seed(x, y):
        i = y * w + x
        if not ext[i] and is_white(i):
            ext[i] = 1
            q.append((x, y))
    for x in range(w):
        seed(x, 0); seed(x, h - 1)
    for y in range(h):
        seed(0, y); seed(w - 1, y)
    ray_y0 = (h * 78) // 100
    for y in range(ray_y0, h):
        row = y * w
        for x in range(w):
            p = (row + x) * 4
            if px[p] > 246 and px[p + 1] > 246 and px[p + 2] > 246 and px[p + 3] > 200:
                seed(x, y)
    while q:
        x, y = q.popleft()
        if x > 0: seed(x - 1, y)
        if x + 1 < w: seed(x + 1, y)
        if y > 0: seed(x, y - 1)
        if y + 1 < h: seed(x, y + 1)
    out = bytearray(px)
    for y in range(h):
        for x in range(w):
            i = y * w + x
            p = i * 4
            if ext[i]:
                out[p : p + 4] = b"\x00\x00\x00\x00"
                continue
            near = False
            for ny in range(max(0, y - 2), min(h, y + 3)):
                nrow = ny * w
                for nx in range(max(0, x - 2), min(w, x + 3)):
                    if ext[nrow + nx]:
                        near = True
                        break
                if near:
                    break
            if near:
                r, g, b = out[p], out[p + 1], out[p + 2]
                mc = min(r, g, b)
                if mc > 140:
                    alpha = max(0.0, min(1.0, (255.0 - mc) / 185.0))
                    if alpha <= 0.02:
                        out[p : p + 4] = b"\x00\x00\x00\x00"
                    else:
                        out[p] = max(0, min(255, int((r - 255.0 * (1.0 - alpha)) / alpha)))
                        out[p + 1] = max(0, min(255, int((g - 255.0 * (1.0 - alpha)) / alpha)))
                        out[p + 2] = max(0, min(255, int((b - 255.0 * (1.0 - alpha)) / alpha)))
                        out[p + 3] = int(alpha * 255.0)
    return out

def crop_rgba(w, h, px, x0, y0, x1, y1):
    cw, ch = x1 - x0, y1 - y0
    out = bytearray(cw * ch * 4)
    for y in range(ch):
        s = ((y0 + y) * w + x0) * 4
        d = y * cw * 4
        out[d : d + cw * 4] = px[s : s + cw * 4]
    return cw, ch, out

def resize_bilinear_rgba(sw, sh, src, dw, dh):
    out = bytearray(dw * dh * 4)
    rx = sw / dw
    ry = sh / dh
    for dy in range(dh):
        sy = (dy + 0.5) * ry - 0.5
        y0 = max(0, min(sh - 1, int(math.floor(sy))))
        y1 = max(0, min(sh - 1, y0 + 1))
        fy = max(0.0, min(1.0, sy - y0))
        for dx in range(dw):
            sx = (dx + 0.5) * rx - 0.5
            x0 = max(0, min(sw - 1, int(math.floor(sx))))
            x1 = max(0, min(sw - 1, x0 + 1))
            fx = max(0.0, min(1.0, sx - x0))
            p00 = (y0 * sw + x0) * 4
            p10 = (y0 * sw + x1) * 4
            p01 = (y1 * sw + x0) * 4
            p11 = (y1 * sw + x1) * 4
            w00 = (1.0 - fx) * (1.0 - fy)
            w10 = fx * (1.0 - fy)
            w01 = (1.0 - fx) * fy
            w11 = fx * fy
            a00, a10, a01, a11 = src[p00 + 3], src[p10 + 3], src[p01 + 3], src[p11 + 3]
            wa00, wa10, wa01, wa11 = w00 * a00, w10 * a10, w01 * a01, w11 * a11
            a_sum = wa00 + wa10 + wa01 + wa11
            d = (dy * dw + dx) * 4
            if a_sum > 1e-4:
                out[d] = min(255, int(round((src[p00] * wa00 + src[p10] * wa10 + src[p01] * wa01 + src[p11] * wa11) / a_sum)))
                out[d + 1] = min(255, int(round((src[p00 + 1] * wa00 + src[p10 + 1] * wa10 + src[p01 + 1] * wa01 + src[p11 + 1] * wa11) / a_sum)))
                out[d + 2] = min(255, int(round((src[p00 + 2] * wa00 + src[p10 + 2] * wa10 + src[p01 + 2] * wa01 + src[p11 + 2] * wa11) / a_sum)))
                out[d + 3] = min(255, int(round(a_sum)))
    return out

def fit_canvas_rgba(sw, sh, src, cw, ch, mw, mh):
    scale = min(mw / sw, mh / sh)
    nw = max(1, int(round(sw * scale)))
    nh = max(1, int(round(sh * scale)))
    rs = resize_bilinear_rgba(sw, sh, src, nw, nh)
    canvas = bytearray(cw * ch * 4)
    ox = (cw - nw) // 2
    oy = (ch - nh) // 2
    for y in range(nh):
        s = y * nw * 4
        d = ((oy + y) * cw + ox) * 4
        canvas[d : d + nw * 4] = rs[s : s + nw * 4]
    return canvas

ray_emblem_crop = None
ray_full_crop = None
if os.path.isfile(ray_logo_src):
    dec = decode_png_rgba(ray_logo_src)
    if dec:
        w, h, raw = dec
        dematted = dematte_exterior_white(w, h, raw)
        ew, eh, ecrop = crop_rgba(w, h, dematted, (w * 26) // 100, (h * 7) // 100, (w * 77) // 100, (h * 56) // 100)
        tw, th, tcrop = crop_rgba(w, h, dematted, (w * 19) // 100, (h * 59) // 100, (w * 81) // 100, (h * 93) // 100)
        fw, fh, fcrop = crop_rgba(w, h, dematted, (w * 18) // 100, (h * 7) // 100, (w * 82) // 100, (h * 95) // 100)
        ray_emblem_crop = (ew, eh, ecrop)
        ray_full_crop = (fw, fh, fcrop)

        emblem_256 = fit_canvas_rgba(ew, eh, ecrop, 256, 256, 232, 232)
        write_png_flat(os.path.join(assets_dir, "RayEmblem.imageset/RayEmblem.png"), 256, 256, emblem_256, alpha=True)

        title_664 = fit_canvas_rgba(tw, th, tcrop, 664, 360, 648, 344)
        write_png_flat(os.path.join(assets_dir, "RayTitleLogo.imageset/RayTitleLogo.png"), 664, 360, title_664, alpha=True)

def make_obsidian_bg(path, w, h, overlay_rgba=None, max_h_frac=0.56):
    # Rich twilight obsidian gradient (opaque RGB for tvOS Back layer & Top Shelf) with optional centered RGBA logo.
    rows = []
    for y in range(h):
        ty = y / max(1, h - 1)
        r = int(11 + 8 * (1.0 - ty))
        g = int(16 + 10 * (1.0 - ty))
        b = int(30 + 16 * (1.0 - ty))
        rows.append(bytearray(bytes((r, g, b)) * w))
    if overlay_rgba is not None:
        sw, sh, src = overlay_rgba
        mh = max(1, int(round(h * max_h_frac)))
        mw = max(1, int(round(w * 0.72)))
        scale = min(mw / sw, mh / sh)
        nw = max(1, int(round(sw * scale)))
        nh = max(1, int(round(sh * scale)))
        rs = resize_bilinear_rgba(sw, sh, src, nw, nh)
        ox = (w - nw) // 2
        oy = (h - nh) // 2
        for ly in range(nh):
            row = rows[oy + ly]
            srow = ly * nw * 4
            for lx in range(nw):
                s = srow + lx * 4
                a = rs[s + 3]
                if a == 0:
                    continue
                d = (ox + lx) * 3
                if a == 255:
                    row[d] = rs[s]
                    row[d + 1] = rs[s + 1]
                    row[d + 2] = rs[s + 2]
                else:
                    sa = a / 255.0
                    ia = 1.0 - sa
                    row[d] = min(255, int(round(row[d] * ia + rs[s] * sa)))
                    row[d + 1] = min(255, int(round(row[d + 1] * ia + rs[s + 1] * sa)))
                    row[d + 2] = min(255, int(round(row[d + 2] * ia + rs[s + 2] * sa)))
    write_png(path, w, h, [bytes(r) for r in rows], alpha=False)

def make_middle_glow(path, w, h):
    # Subtle horizontal cyan/coral aurora band on transparent canvas (RGBA).
    rows = []
    cy = h * 0.50
    for y in range(h):
        dy = abs(y - cy) / max(1.0, h * 0.45)
        falloff = max(0.0, 1.0 - dy * dy)
        a = int(95 * falloff * falloff)
        if a == 0:
            rows.append(b"\x00" * (w * 4))
        else:
            left_px = bytes((0, 200, 255, a))
            right_px = bytes((255, 75, 99, a))
            half = w // 2
            rows.append(left_px * half + right_px * (w - half))
    write_png(path, w, h, rows, alpha=True)

def make_front_layer(path, w, h):
    # Fallback geometric emblem (RGBA) if ray/assets/nx18-ray-logo.png is absent.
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
                        t = (x - (cx - box_w * 0.5)) / max(1.0, box_w)
                        row[idx] = int(0 + 255 * t)
                        row[idx + 1] = int(200 + (75 - 200) * t)
                        row[idx + 2] = int(255 + (99 - 255) * t)
                        row[idx + 3] = 255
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
    front_path = os.path.join(stack_dir, f"Front.imagestacklayer/Content.imageset/Front-{suffix}.png")
    if ray_full_crop is not None:
        fw, fh, fcrop = ray_full_crop
        mh = int(round(h * 0.78))
        mw = int(round(w * 0.72))
        canvas = fit_canvas_rgba(fw, fh, fcrop, w, h, mw, mh)
        write_png_flat(front_path, w, h, canvas, alpha=True)
    else:
        make_front_layer(front_path, w, h)

# App Icon (400x240 @1x, 800x480 @2x)
write_stack_layers(os.path.join(brand_dir, "App Icon.imagestack"), 400, 240, "1x")
write_stack_layers(os.path.join(brand_dir, "App Icon.imagestack"), 800, 480, "2x")

# App Icon - App Store (1280x768 @1x)
write_stack_layers(os.path.join(brand_dir, "App Icon - App Store.imagestack"), 1280, 768, "1x")

# Top Shelf Images (opaque RGB with centered NX18 Ray full lockup)
make_obsidian_bg(os.path.join(brand_dir, "Top Shelf Image.imageset/TopShelf-1920x720.png"), 1920, 720, ray_full_crop, 0.56)
make_obsidian_bg(os.path.join(brand_dir, "Top Shelf Image.imageset/TopShelf-3840x1440.png"), 3840, 1440, ray_full_crop, 0.56)
make_obsidian_bg(os.path.join(brand_dir, "Top Shelf Image Wide.imageset/TopShelfWide-2320x720.png"), 2320, 720, ray_full_crop, 0.56)
make_obsidian_bg(os.path.join(brand_dir, "Top Shelf Image Wide.imageset/TopShelfWide-4640x1440.png"), 4640, 1440, ray_full_crop, 0.56)

if ray_emblem_crop is not None:
    print(f"    source Ray logo detected: {ray_logo_src}")
print("    tvOS NX18 Ray AppIcon.brandassets, RayEmblem, and RayTitleLogo generated.")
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
