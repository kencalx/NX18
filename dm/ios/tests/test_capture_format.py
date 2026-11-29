"""Screenshots as HEIC (front_capture.h front_capture_ext, nvn_mtl.m capture_encode and capture_thumb): DM_CAPTURE_FORMAT=png keeps PNG; the writer, compiled on its own from
the source, makes a HEIC that decodes to the frame within a PSNR threshold for a .heic name and a lossless PNG for a .png one, and the notice's small picture from the frame;
everything that lists captures takes both .heic and .png (old captures stay readable)."""
from pathlib import Path
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]


def read(p):
    return (REPO / p).read_text(encoding='utf-8')


def body(src, header):
    """The text of the function whose definition starts with header, through its closing brace"""
    i = src.index(header); j = src.index('{', i); depth = 0
    for k in range(j, len(src)):
        depth += {'{': 1, '}': -1}.get(src[k], 0)
        if not depth: return src[i:k + 1]
    raise AssertionError(header)


def build(tmp, name, source):
    m = tmp / f'{name}.m'; exe = tmp / name
    m.write_text(source)
    r = subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-O1', '-o', str(exe), str(m), '-framework', 'Foundation', '-framework', 'ImageIO', '-framework', 'CoreGraphics',
                        '-framework', 'UniformTypeIdentifiers'], capture_output=True, text=True, timeout=180)
    if r.returncode: raise AssertionError(r.stderr)
    return exe


HEAD = ('#import <Foundation/Foundation.h>\n#import <ImageIO/ImageIO.h>\n#import <CoreGraphics/CoreGraphics.h>\n#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>\n'
        '#include <stdlib.h>\n#include <strings.h>\n#include <math.h>\n#define LOG(...) fprintf(stderr, __VA_ARGS__)\n')

# A frame as a game draws one, 1920 x 1080 BGRA8 sRGB as grab_present_to makes it: a sky's gradient, shapes with hard edges, thin lines and a little grain
WRITER_MAIN = r'''
static CGImageRef frame(size_t w, size_t h) {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
    CGFloat stops[] = {0.25, 0.45, 0.85, 1, 0.95, 0.75, 0.55, 1}; CGGradientRef g = CGGradientCreateWithColorComponents(cs, stops, NULL, 2);
    CGContextDrawLinearGradient(c, g, CGPointMake(0, h), CGPointMake(0, 0), 0); CGGradientRelease(g);
    srand(7);
    for (int i = 0; i < 40; i++) {
        CGContextSetRGBFillColor(c, (rand() % 256) / 255.0, (rand() % 256) / 255.0, (rand() % 256) / 255.0, 1);
        CGRect r = CGRectMake(rand() % w, rand() % h, 40 + rand() % 300, 40 + rand() % 200);
        if (i & 1) CGContextFillEllipseInRect(c, r); else CGContextFillRect(c, r);
    }
    CGContextSetRGBStrokeColor(c, 1, 1, 1, 1); CGContextSetLineWidth(c, 2);
    for (int i = 0; i < 30; i++) { CGContextMoveToPoint(c, rand() % w, rand() % h); CGContextAddLineToPoint(c, rand() % w, rand() % h); }
    CGContextStrokePath(c);
    uint8_t *p = CGBitmapContextGetData(c);
    for (size_t i = 0; i < w * h * 4; i++) if ((i & 3) != 3) { int v = p[i] + rand() % 5 - 2; p[i] = v < 0 ? 0 : v > 255 ? 255 : v; }
    CGImageRef img = CGBitmapContextCreateImage(c); CGContextRelease(c); CGColorSpaceRelease(cs); return img;
}
static uint8_t *rgba(CGImageRef img, size_t w, size_t h) {
    uint8_t *p = calloc(w * h, 4); CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(p, w, h, 8, w * 4, cs, kCGImageAlphaNoneSkipLast); CGContextDrawImage(c, CGRectMake(0, 0, w, h), img);
    CGContextRelease(c); CGColorSpaceRelease(cs); return p;
}
static double psnr(CGImageRef a, CGImageRef b) {
    size_t w = CGImageGetWidth(a), h = CGImageGetHeight(a);
    if (CGImageGetWidth(b) != w || CGImageGetHeight(b) != h) return -1;
    uint8_t *x = rgba(a, w, h), *y = rgba(b, w, h); double se = 0;
    for (size_t i = 0; i < w * h * 4; i++) if ((i & 3) != 3) { double d = (double)x[i] - y[i]; se += d * d; }
    free(x); free(y); return se == 0 ? 99 : 10 * log10(65025.0 / (se / (w * h * 3.0)));
}
int main(int argc, char **argv) { @autoreleasepool {
    NSString *dir = @(argv[1]); CGImageRef img = frame(1920, 1080);
    for (NSString *ext in @[@"heic", @"png"]) {
        NSString *path = [dir stringByAppendingPathComponent:[@"2026-11-29 10.00.00" stringByAppendingPathExtension:ext]], *part = [path stringByAppendingString:@".part"];
        int ok = capture_encode(img, path, part);
        CGImageSourceRef s = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:part], NULL); CGImageRef d = s ? CGImageSourceCreateImageAtIndex(s, 0, NULL) : NULL;
        unsigned long long size = [[NSFileManager.defaultManager attributesOfItemAtPath:part error:nil] fileSize];
        printf("%s ok %d type %s psnr %.1f bytes %llu\n", ext.UTF8String, ok, s ? [(__bridge NSString *)CGImageSourceGetType(s) UTF8String] : "none", d ? psnr(img, d) : -1.0, size);
        CGImageRelease(d); if (s) CFRelease(s);
    }
    CGImageRef t = capture_thumb(img); printf("thumb %zux%zu\n", t ? CGImageGetWidth(t) : 0, t ? CGImageGetHeight(t) : 0); CGImageRelease(t);
    CGImageRelease(img);
} return 0; }
'''


class CaptureFormat(unittest.TestCase):
    def test_wiring(self):
        front = read('dm/host/front_capture.h')
        self.assertIn('front_capture_name(front_capture_dir(), front_capture_ext(), NSDate.date)', body(front, 'static inline BOOL front_capture_screenshot('))
        nvn = read('dm/gfx/nvn/nvn_mtl.m')
        shot = body(nvn, 'static void capture_present(')
        self.assertIn('capture_encode(img, path, part)', shot); self.assertIn('capture_thumb(img)', shot)
        self.assertNotIn('UTTypePNG', shot)   # the format is capture_encode's, by the name
        enc = body(nvn, 'static int capture_encode(')
        self.assertIn('UTTypeHEIC', enc); self.assertIn('kCGImageDestinationLossyCompressionQuality: @0.9', enc)
        cap = read('dm/ios/Sources/DmCapture.m')
        shot = body(cap, 'void dm_capture_screenshot(UIView *over)')
        self.assertIn('made ?: [[UIImage imageWithContentsOfFile:path]', shot)   # the frame's thumbnail first; the file's (HEIC or PNG) only when there is none

    def test_readers_take_both(self):
        for src, name in (('dm/ios/Sources/GameDocuments.swift', 'pictures'), ('beam/Sources/Model/Album.swift', 'pictures')):
            m = re.search(r'static let ' + name + r': Set<String> = \[([^\]]*)\]', read(src))
            exts = set(re.findall(r'"(\w+)"', m.group(1)))
            self.assertTrue({'heic', 'png'} <= exts, src)
        row = next((l for l in read('docs/env_switches.tsv').splitlines() if l.startswith('DM_CAPTURE_FORMAT\t')), '')
        self.assertIn('png', row)

    @unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs the macOS toolchain')
    def test_switch(self):
        fn = body(read('dm/host/front_capture.h'), 'static inline NSString *front_capture_ext(void)')
        with tempfile.TemporaryDirectory() as tmp:
            exe = build(Path(tmp), 'ext', HEAD + fn + '\nint main(void) { @autoreleasepool { puts(front_capture_ext().UTF8String); } return 0; }\n')
            env = {k: v for k, v in os.environ.items() if k != 'DM_CAPTURE_FORMAT'}
            run = lambda e: subprocess.run([str(exe)], capture_output=True, text=True, env=e, timeout=60).stdout.strip()
            self.assertEqual(run(env), 'heic')   # every Mac and iPhone NX 18 runs on has the HEIC encoder
            self.assertEqual(run({**env, 'DM_CAPTURE_FORMAT': 'png'}), 'png')
            self.assertEqual(run({**env, 'DM_CAPTURE_FORMAT': 'PNG'}), 'png')
            self.assertEqual(run({**env, 'DM_CAPTURE_FORMAT': 'heic'}), 'heic')

    @unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs the macOS toolchain')
    def test_writer(self):
        nvn = read('dm/gfx/nvn/nvn_mtl.m')
        src = HEAD + body(nvn, 'static int capture_encode(') + '\n' + body(nvn, 'static CGImageRef capture_thumb(') + '\n' + WRITER_MAIN
        with tempfile.TemporaryDirectory() as tmp:
            exe = build(Path(tmp), 'writer', src)
            out = subprocess.run([str(exe), tmp], capture_output=True, text=True, timeout=120).stdout
        lines = {l.split()[0]: l.split() for l in out.splitlines() if l}
        heic, png = lines['heic'], lines['png']
        self.assertEqual(heic[2], '1'); self.assertEqual(heic[4], 'public.heic')
        # the frame: 35 dB here, its random saturated shapes and grain harder than a game's (41-45 dB on rendered and photographic pictures); a wrong colour space, a flip
        # or a black picture would be far under 20
        self.assertGreaterEqual(float(heic[6]), 33.0, out)
        self.assertEqual(png[2], '1'); self.assertEqual(png[4], 'public.png'); self.assertEqual(float(png[6]), 99.0)   # DM_CAPTURE_FORMAT=png: lossless, as before
        self.assertLess(int(heic[8]), int(png[8]) // 2, out)   # and much smaller
        w, h = map(int, lines['thumb'][1].split('x'))
        self.assertTrue(0 < w <= 208 and 0 < h <= 120 and abs(w / h - 1920 / 1080) < 0.05, out)


if __name__ == '__main__':
    unittest.main()
