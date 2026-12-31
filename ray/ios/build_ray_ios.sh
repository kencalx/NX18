#!/usr/bin/env bash
# Build script for NX18 Ray for iOS & iPadOS (Companion app for non-A20 iPhones & iPads, iOS 18.0+).
set -euo pipefail

export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
cd "$SCRIPT_DIR"

RES_DIR="$SCRIPT_DIR/Resources"
ASSETS_DIR="$RES_DIR/Assets.xcassets"
DERIVED_DATA="${DERIVED_DATA:-/Volumes/LaCie/tools/dd-ray-ios}"
OUT_IPA="$DERIVED_DATA/NX18RayIOS-unsigned.ipa"
CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-/Volumes/LaCie/tools/cargo-target/nx18_ray_ios}"
export CARGO_TARGET_DIR
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-18.0}"

LOGO_SRC="$REPO_ROOT/ray/assets/nx18-ray-logo.png"

# 1. Generate clean Assets.xcassets (1024x1024 AppIcon, transparent RayEmblem, transparent RayTitleLogo)
rm -rf "$ASSETS_DIR"
mkdir -p "$ASSETS_DIR/AppIcon.appiconset" "$ASSETS_DIR/RayEmblem.imageset" "$ASSETS_DIR/RayTitleLogo.imageset"

cat > "$ASSETS_DIR/Contents.json" <<'JSON'
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON

cat > "$ASSETS_DIR/AppIcon.appiconset/Contents.json" <<'JSON'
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

echo "==> Generating NX18 Ray iOS AppIcon, RayEmblem, and RayTitleLogo from nx18-ray-logo.png..."
python3 - "$LOGO_SRC" "$ASSETS_DIR" <<'PY'
import collections, math, os, struct, sys, zlib

logo_src, assets_dir = sys.argv[1], sys.argv[2]

def decode_png_rgba(path):
    data = open(path, "rb").read()
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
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
    assert bd == 8 and ct in (2, 6), (bd, ct)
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
                raise ValueError(ft)
            cur[i] = val
        prev = bytes(cur)
        dst = y * w * 4
        if bpp == 4:
            out[dst : dst + w * 4] = cur
        else:
            for x in range(w):
                out[dst + x * 4 : dst + x * 4 + 4] = bytes((cur[x * 3], cur[x * 3 + 1], cur[x * 3 + 2], 255))
    return w, h, out

def encode_png(path, w, h, px, alpha=True):
    bpp = 4 if alpha else 3
    stride = w * bpp
    raw = bytearray(h * (stride + 1))
    for y in range(h):
        raw[y * (stride + 1)] = 0
        raw[y * (stride + 1) + 1 : (y + 1) * (stride + 1)] = px[y * stride : (y + 1) * stride]
    comp = zlib.compress(bytes(raw), level=6)
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6 if alpha else 2, 0, 0, 0)
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", comp) + chunk(b"IEND", b""))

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

def resize_bilinear(sw, sh, src, dw, dh):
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

def fit_canvas(sw, sh, src, cw, ch, mw, mh):
    scale = min(mw / sw, mh / sh)
    nw = max(1, int(round(sw * scale)))
    nh = max(1, int(round(sh * scale)))
    rs = resize_bilinear(sw, sh, src, nw, nh)
    canvas = bytearray(cw * ch * 4)
    ox = (cw - nw) // 2
    oy = (ch - nh) // 2
    for y in range(nh):
        s = y * nw * 4
        d = ((oy + y) * cw + ox) * 4
        canvas[d : d + nw * 4] = rs[s : s + nw * 4]
    return canvas

w, h, raw = decode_png_rgba(logo_src)
dematted = dematte_exterior_white(w, h, raw)

# 1. Transparent RayEmblem (256x256)
ew, eh, ecrop = crop_rgba(w, h, dematted, (w * 26) // 100, (h * 7) // 100, (w * 77) // 100, (h * 56) // 100)
emblem_256 = fit_canvas(ew, eh, ecrop, 256, 256, 232, 232)
encode_png(os.path.join(assets_dir, "RayEmblem.imageset/RayEmblem.png"), 256, 256, emblem_256, alpha=True)

# 2. Transparent RayTitleLogo (332x180)
tw, th, tcrop = crop_rgba(w, h, dematted, (w * 19) // 100, (h * 59) // 100, (w * 81) // 100, (h * 93) // 100)
title_332 = fit_canvas(tw, th, tcrop, 332, 180, 324, 172)
encode_png(os.path.join(assets_dir, "RayTitleLogo.imageset/RayTitleLogo.png"), 332, 180, title_332, alpha=True)

# 3. Opaque 1024x1024 iOS AppIcon (rich twilight obsidian gradient + subtle aurora glows + full NX18 RAY icon)
fw, fh, fcrop = crop_rgba(w, h, dematted, (w * 18) // 100, (h * 7) // 100, (w * 82) // 100, (h * 95) // 100)
full_icon_840 = fit_canvas(fw, fh, fcrop, 1024, 1024, 840, 840)
icon_rgb = bytearray(1024 * 1024 * 3)
for y in range(1024):
    ty = y / 1023.0
    for x in range(1024):
        tx = x / 1023.0
        # Twilight base + soft cyan bottom-left and coral top-right radial glows
        br = 13.0 + 6.0 * (1.0 - ty)
        bg = 19.0 + 8.0 * (1.0 - ty)
        bb = 34.0 + 12.0 * (1.0 - ty)
        d1 = math.hypot(tx - 0.18, ty - 0.80)
        g1 = max(0.0, 1.0 - d1 / 0.72) ** 2 * 0.24
        d2 = math.hypot(tx - 0.84, ty - 0.18)
        g2 = max(0.0, 1.0 - d2 / 0.68) ** 2 * 0.22
        br = br * (1.0 - g1 - g2) + 0.0 * g1 + 255.0 * g2
        bg = bg * (1.0 - g1 - g2) + 200.0 * g1 + 75.0 * g2
        bb = bb * (1.0 - g1 - g2) + 255.0 * g1 + 99.0 * g2
        s = (y * 1024 + x) * 4
        sa = full_icon_840[s + 3] / 255.0
        r = br * (1.0 - sa) + full_icon_840[s] * sa
        g = bg * (1.0 - sa) + full_icon_840[s + 1] * sa
        b = bb * (1.0 - sa) + full_icon_840[s + 2] * sa
        d = (y * 1024 + x) * 3
        icon_rgb[d] = min(255, max(0, int(round(r))))
        icon_rgb[d + 1] = min(255, max(0, int(round(g))))
        icon_rgb[d + 2] = min(255, max(0, int(round(b))))
encode_png(os.path.join(assets_dir, "AppIcon.appiconset/AppIcon-1024.png"), 1024, 1024, icon_rgb, alpha=False)
print("    Generated Ray iOS assets cleanly.")
PY

# 2. Stage minimal libzstd decoder (required by nx18-fast on iOS)
ZSTD_STAGE="$SCRIPT_DIR/Sources/Zstd"
rm -rf "$ZSTD_STAGE"
mkdir -p "$ZSTD_STAGE"
cp "$REPO_ROOT/dm/third_party/zstd/zstddeclib.c" \
   "$REPO_ROOT/dm/third_party/zstd/zstd.h" \
   "$REPO_ROOT/dm/third_party/zstd/zstd_errors.h" \
   "$ZSTD_STAGE/"

# 3. Build libnx18_ray_ffi.a for aarch64-apple-ios (iOS 18.0+)
echo "==> Building libnx18_ray_ffi.a for aarch64-apple-ios (IPHONEOS_DEPLOYMENT_TARGET=$IPHONEOS_DEPLOYMENT_TARGET)..."
if command -v rustup >/dev/null 2>&1; then
  if ! rustup target list --installed | grep -qx "aarch64-apple-ios"; then
    rustup target add aarch64-apple-ios
  fi
fi
cargo build --release --manifest-path "$REPO_ROOT/ray/Cargo.toml" -p nx18-ray-ffi --target aarch64-apple-ios
FFI_LIB="$CARGO_TARGET_DIR/aarch64-apple-ios/release/libnx18_ray_ffi.a"
if [[ ! -f "$FFI_LIB" ]]; then
  echo "ERROR: Expected staticlib not found: $FFI_LIB" >&2
  exit 1
fi

# 4. Generate Xcode project via XcodeGen
echo "==> Generating NX18RayIOS.xcodeproj via xcodegen..."
xcodegen generate --spec "$SCRIPT_DIR/project.yml"

# 5. Build unsigned Release iOS app
echo "==> Building NX18RayIOS (Release, generic/platform=iOS)..."
mkdir -p "$DERIVED_DATA"
xcodebuild \
  -project "$SCRIPT_DIR/NX18RayIOS.xcodeproj" \
  -scheme NX18RayIOS \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  "NX18_RAY_FFI_LDFLAGS=$FFI_LIB" \
  build

# 6. Package unsigned IPA atomically
APP_PATH="$DERIVED_DATA/Build/Products/Release-iphoneos/NX18 Ray.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "ERROR: Built app not found at $APP_PATH" >&2
  exit 1
fi

STAGE_DIR="$(mktemp -d "${DERIVED_DATA}/.ipa-stage.XXXXXX")"
TMP_IPA="${DERIVED_DATA}/.NX18RayIOS-unsigned.ipa.tmp.$$"
cleanup() {
  rm -rf "$STAGE_DIR" "$TMP_IPA"
}
trap cleanup EXIT

mkdir -p "$STAGE_DIR/Payload"
ditto "$APP_PATH" "$STAGE_DIR/Payload/NX18 Ray.app"
ditto -c -k --sequesterRsrc --keepParent "$STAGE_DIR/Payload" "$TMP_IPA"
mv -f "$TMP_IPA" "$OUT_IPA"

SIZE_HUMAN="$(du -h "$OUT_IPA" | awk '{print $1}')"
echo "==> Packaged unsigned iOS NX18 Ray IPA: $OUT_IPA ($SIZE_HUMAN)"
