"""Wave 70 (W70) ZeroFG 1.4 Metal 4.1 Integration Verification Suite:
  1. Licensing & Attribution Hygiene:
     - `dm/third_party/zerofg/LICENSE` (Apache-2.0) and `README.md`
     - `dm/tools/third_party_notices.py` + `dm/ios/Resources/ThirdPartyNotices.txt` include ZeroFG 1.4.0
     - Zero CR (`\\r`) bytes across all new/modified `dm/` files
  2. Native `dm/gfx` ZeroFG Integration (`zerofg.metal`, `nvn_framegen_zerofg.inc`, `nvn_framegen.inc`, `nvn_framegen.h`, `nvn_mtl.m`, `settings.tsv`):
     - `DM_LINE(_Atomic int, g_fg_mode_zfg);` cache-line isolation
     - `DM_FRAMEGEN_MODE` options `zerofg` (x2) and `zerofg4x` (x4, greyed on `hz<120`), presets unchanged
     - `fg_in.mult4x` + `fg_why` x4 gating and `link_sync()` 120 Hz promotion for `fps30_4x`
  3. Beam iOS/iPadOS ZeroFG Integration (`BeamZeroFG.metal`, `BeamZeroFGContext.swift`, `BeamStreamClient.swift`, `BeamStreamView.swift`):
     - `streamFXMode == 0` defaults to `"ZeroFG"` with 5-mode cycle (`ZeroFG`, `SGSR`, `Crisp`, `VT-LL`, `Std`)
     - `BeamStreamView` wires `client.displayTargetFPS` to both Duo and fullscreen surfaces
     - Preserves W69 VideoToolbox guardrails (`spatialScaleFactor: 1`, `<= 720`)
  4. Darwin arm64 Native Metal 4.1 & Swift 6 Hardware Verification (`MTL_DEBUG_LAYER=1`):
     - Compiles `dm/gfx/msl/zerofg.metal` and `beam/ios/Sources/Console/BeamZeroFG.metal` with `-std=metal4.1 -Wall -Wextra -Werror`
     - Compiles and executes `BeamZeroFGContext.swift` in Swift 6 on real Apple Silicon GPU:
       * NV12 SDR x2 (`RGB10A2Unorm`) motion tracking (ball shift +12 px -> mid +6 px)
       * NV12 SDR x4 Multi C.O.M.B.O. (`0.25`, `0.50`, `0.75` monotonic centroid progression)
       * P010 HDR10 (`RGBA16Float`) + EDR (`> 1.0`) preservation
       * Hard scene-cut rejection (no 50/50 ghosting)
"""

from __future__ import annotations

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
DM_DIR = REPO_ROOT / "dm"
NVN_DIR = DM_DIR / "gfx" / "nvn"
MSL_DIR = DM_DIR / "gfx" / "msl"
GFX_TESTS_DIR = DM_DIR / "gfx" / "tests"
ZFG_TP_DIR = DM_DIR / "third_party" / "zerofg"
BEAM_IOS_DIR = REPO_ROOT / "beam" / "ios" / "Sources" / "Console"

TOUCHED_DM_FILES = (
    ZFG_TP_DIR / "LICENSE",
    ZFG_TP_DIR / "README.md",
    DM_DIR / "third_party" / "README.md",
    DM_DIR / "tools" / "third_party_notices.py",
    DM_DIR / "ios" / "Resources" / "ThirdPartyNotices.txt",
    MSL_DIR / "zerofg.metal",
    NVN_DIR / "nvn_framegen.h",
    NVN_DIR / "nvn_framegen.inc",
    NVN_DIR / "nvn_framegen_zerofg.inc",
    NVN_DIR / "nvn_mtl.m",
    DM_DIR / "games" / "settings.tsv",
    GFX_TESTS_DIR / "Makefile",
    GFX_TESTS_DIR / "t_framegen.c",
    GFX_TESTS_DIR / "t_w70_zerofg.m",
    DM_DIR / "tools" / "tests" / "test_launcher_settings.py",
    Path(__file__).resolve(),
)


SWIFT_HARNESS_SRC = r"""
import CoreVideo
import Foundation
import Metal
import simd

@MainActor
private func makeNV12Buffer(width: Int, height: Int, ballX: Float, ballY: Float, radius: Float, invertBg: Bool = false) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [
        kCVPixelBufferMetalCompatibilityKey: true,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    let st = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        attrs as CFDictionary,
        &pb
    )
    guard st == kCVReturnSuccess, let pb else { fatalError("NV12 alloc failed") }
    CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }

    let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
    let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)

    for y in 0..<height {
        let row = yBase.advanced(by: y * yStride)
        for x in 0..<width {
            let dx = Float(x) - ballX
            let dy = Float(y) - ballY
            let inside = (dx * dx + dy * dy) <= (radius * radius)
            let bg: UInt8 = invertBg ? 220 : 28
            let fg: UInt8 = invertBg ? 30 : 240
            row[x] = inside ? fg : bg
        }
    }
    for y in 0..<(height / 2) {
        let row = uvBase.advanced(by: y * uvStride)
        for x in 0..<(width / 2) {
            row[x * 2] = 128
            row[x * 2 + 1] = 128
        }
    }
    return pb
}

@MainActor
private func makeP010Buffer(width: Int, height: Int, luma10: UInt16, videoRange: Bool = false) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [
        kCVPixelBufferMetalCompatibilityKey: true,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    let pixFmt = videoRange
        ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        : kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
    let st = CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        pixFmt,
        attrs as CFDictionary,
        &pb
    )
    guard st == kCVReturnSuccess, let pb else { fatalError("P010 alloc failed") }
    CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }

    let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt16.self)
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
    let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt16.self)
    let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / 2

    let yVal: UInt16 = luma10 << 6
    let cVal: UInt16 = 512 << 6
    for y in 0..<height {
        let row = yBase.advanced(by: y * yStride)
        for x in 0..<width { row[x] = yVal }
    }
    for y in 0..<(height / 2) {
        let row = uvBase.advanced(by: y * uvStride)
        for x in 0..<(width / 2) {
            row[x * 2] = cVal
            row[x * 2 + 1] = cVal
        }
    }
    return pb
}

@MainActor
private func readbackRGB10A2CentroidX(device: MTLDevice, queue: MTLCommandQueue, tex: MTLTexture) -> Float {
    let w = tex.width, h = tex.height
    let rowBytes = w * 4
    let buf = device.makeBuffer(length: rowBytes * h, options: .storageModeShared)!
    let cb = queue.makeCommandBuffer()!
    let bl = cb.makeBlitCommandEncoder()!
    bl.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: w, height: h, depth: 1),
            to: buf, destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * h)
    bl.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()

    let ptr = buf.contents().assumingMemoryBound(to: UInt32.self)
    var sumX: Double = 0
    var sumW: Double = 0
    for y in 0..<h {
        for x in 0..<w {
            let v = ptr[y * w + x]
            let r = Float(v & 0x3FF) / 1023.0
            let g = Float((v >> 10) & 0x3FF) / 1023.0
            let b = Float((v >> 20) & 0x3FF) / 1023.0
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            if luma > 0.55 {
                let weight = Double(luma - 0.55)
                sumX += Double(x) * weight
                sumW += weight
            }
        }
    }
    return sumW > 0 ? Float(sumX / sumW) : -1.0
}

@MainActor
private func readbackRGBA16FCenter(device: MTLDevice, queue: MTLCommandQueue, tex: MTLTexture) -> SIMD4<Float> {
    let buf = device.makeBuffer(length: 8, options: .storageModeShared)!
    let cb = queue.makeCommandBuffer()!
    let bl = cb.makeBlitCommandEncoder()!
    bl.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: tex.width / 2, y: tex.height / 2, z: 0),
            sourceSize: MTLSize(width: 1, height: 1, depth: 1),
            to: buf, destinationOffset: 0, destinationBytesPerRow: 8, destinationBytesPerImage: 8)
    bl.endEncoding()
    cb.commit()
    cb.waitUntilCompleted()
    let p = buf.contents().assumingMemoryBound(to: Float16.self)
    return SIMD4<Float>(Float(p[0]), Float(p[1]), Float(p[2]), Float(p[3]))
}

@MainActor
private func runSuite() {
    let args = CommandLine.arguments
    guard args.count >= 2 else { fatalError("Usage: harness BeamZeroFG.metallib") }
    guard let dev = MTLCreateSystemDefaultDevice(), let queue = dev.makeCommandQueue() else {
        fatalError("No Metal device")
    }
    let libURL = URL(fileURLWithPath: args[1])
    guard let lib = try? dev.makeLibrary(URL: libURL) else {
        fatalError("Failed loading metallib at \(args[1])")
    }
    var cacheOpt: CVMetalTextureCache?
    guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cacheOpt) == kCVReturnSuccess,
          let cache = cacheOpt else {
        fatalError("CVMetalTextureCacheCreate failed")
    }
    guard let zfg = BeamZeroFGContext(device: dev, library: lib) else {
        fatalError("BeamZeroFGContext init failed")
    }

    let W = 320, H = 180

    // 1. NV12 SDR x2 motion tracking (ball x: 100 -> 112 => mid ~ 106)
    do {
        let pbA = makeNV12Buffer(width: W, height: H, ballX: 100, ballY: 90, radius: 18)
        let pbB = makeNV12Buffer(width: W, height: H, ballX: 112, ballY: 90, radius: 18)
        let cb = queue.makeCommandBuffer()!
        guard let res = zfg.encodePair(
            commandBuffer: cb, cache: cache, prevPB: pbA, currPB: pbB,
            pictures: 1, consecutive: false, isHDR10: false, matrixMode: 0, fullRange: 1
        ) else { fatalError("NV12 x2 encodePair failed") }
        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error { fatalError("NV12 x2 GPU error: \(err)") }
        guard res.outs.count == 1, res.outs[0].pixelFormat == .rgb10a2Unorm else {
            fatalError("Expected 1 RGB10A2Unorm output")
        }
        let cx = readbackRGB10A2CentroidX(device: dev, queue: queue, tex: res.outs[0])
        if abs(cx - 106.0) > 4.0 {
            fatalError("NV12 x2 motion centroid mismatch: got \(cx), expected ~106.0")
        }
        print("OK beam_zfg_nv12_x2 centroidX=\(cx)")
    }

    // 2. NV12 SDR x4 Multi C.O.M.B.O. (ball x: 112 -> 124 => 115, 118, 121)
    do {
        let pbA = makeNV12Buffer(width: W, height: H, ballX: 112, ballY: 90, radius: 18)
        let pbB = makeNV12Buffer(width: W, height: H, ballX: 124, ballY: 90, radius: 18)
        let cb = queue.makeCommandBuffer()!
        guard let res = zfg.encodePair(
            commandBuffer: cb, cache: cache, prevPB: pbA, currPB: pbB,
            pictures: 3, consecutive: false, isHDR10: false, matrixMode: 0, fullRange: 1
        ) else { fatalError("NV12 x4 encodePair failed") }
        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error { fatalError("NV12 x4 GPU error: \(err)") }
        guard res.outs.count == 3 else { fatalError("Expected 3 x4 outputs") }
        let c0 = readbackRGB10A2CentroidX(device: dev, queue: queue, tex: res.outs[0])
        let c1 = readbackRGB10A2CentroidX(device: dev, queue: queue, tex: res.outs[1])
        let c2 = readbackRGB10A2CentroidX(device: dev, queue: queue, tex: res.outs[2])
        if !(c0 > 112.0 && c1 > c0 + 1.0 && c2 > c1 + 1.0 && c2 < 124.5) {
            fatalError("NV12 x4 centroids not strictly monotonic: \(c0), \(c1), \(c2)")
        }
        print("OK beam_zfg_nv12_x4 centroids=(\(c0), \(c1), \(c2))")
    }

    // 3. P010 HDR10 (RGBA16Float) + EDR (> 1.0) preservation
    do {
        let pbA = makeP010Buffer(width: W, height: H, luma10: 768)
        let pbB = makeP010Buffer(width: W, height: H, luma10: 768)
        let cb = queue.makeCommandBuffer()!
        guard let res = zfg.encodePair(
            commandBuffer: cb, cache: cache, prevPB: pbA, currPB: pbB,
            pictures: 1, consecutive: false, isHDR10: true, matrixMode: 2, fullRange: 1
        ) else { fatalError("P010 HDR10 encodePair failed") }
        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error { fatalError("P010 HDR10 GPU error: \(err)") }
        guard res.outs[0].pixelFormat == .rgba16Float else { fatalError("Expected RGBA16Float for HDR10") }
        let c = readbackRGBA16FCenter(device: dev, queue: queue, tex: res.outs[0])
        if abs(c.x - 0.75) > 0.03 {
            fatalError("P010 HDR10 value mismatch: \(c)")
        }
        print("OK beam_zfg_p010_hdr10 rgb=(\(c.x), \(c.y), \(c.z))")

        // 3b. Video-range P010 (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, fullRange: 0)
        // Verify exact 10-bit neutral gray (Y=502, Cb=Cr=512 -> 0.5) and peak white (Y=940, Cb=Cr=512 -> 1.0)
        zfg.resetTemporal()
        let pbGrayA = makeP010Buffer(width: W, height: H, luma10: 502, videoRange: true)
        let pbGrayB = makeP010Buffer(width: W, height: H, luma10: 502, videoRange: true)
        let cbGray = queue.makeCommandBuffer()!
        guard let resGray = zfg.encodePair(
            commandBuffer: cbGray, cache: cache, prevPB: pbGrayA, currPB: pbGrayB,
            pictures: 1, consecutive: false, isHDR10: true, matrixMode: 2, fullRange: 0
        ) else { fatalError("P010 video-range gray encodePair failed") }
        cbGray.commit()
        cbGray.waitUntilCompleted()
        if let err = cbGray.error { fatalError("P010 video-range gray GPU error: \(err)") }
        let grayReal = readbackRGBA16FCenter(device: dev, queue: queue, tex: resGray.realCurr)
        let grayOut = readbackRGBA16FCenter(device: dev, queue: queue, tex: resGray.outs[0])
        for (label, v) in [("realCurr", grayReal), ("out0", grayOut)] {
            if abs(v.x - 0.5) > 0.002 || abs(v.y - 0.5) > 0.002 || abs(v.z - 0.5) > 0.002 ||
               abs(v.x - v.y) > 0.001 || abs(v.y - v.z) > 0.001 {
                fatalError("P010 video-range neutral gray mismatch (\(label)): got \(v), expected (0.5, 0.5, 0.5)")
            }
        }
        print("OK beam_zfg_p010_video_range_gray rgb=(\(grayReal.x), \(grayReal.y), \(grayReal.z))")

        zfg.resetTemporal()
        let pbWhiteA = makeP010Buffer(width: W, height: H, luma10: 940, videoRange: true)
        let pbWhiteB = makeP010Buffer(width: W, height: H, luma10: 940, videoRange: true)
        let cbWhite = queue.makeCommandBuffer()!
        guard let resWhite = zfg.encodePair(
            commandBuffer: cbWhite, cache: cache, prevPB: pbWhiteA, currPB: pbWhiteB,
            pictures: 1, consecutive: false, isHDR10: true, matrixMode: 2, fullRange: 0
        ) else { fatalError("P010 video-range white encodePair failed") }
        cbWhite.commit()
        cbWhite.waitUntilCompleted()
        if let err = cbWhite.error { fatalError("P010 video-range white GPU error: \(err)") }
        let whiteReal = readbackRGBA16FCenter(device: dev, queue: queue, tex: resWhite.realCurr)
        let whiteOut = readbackRGBA16FCenter(device: dev, queue: queue, tex: resWhite.outs[0])
        for (label, v) in [("realCurr", whiteReal), ("out0", whiteOut)] {
            if abs(v.x - 1.0) > 0.002 || abs(v.y - 1.0) > 0.002 || abs(v.z - 1.0) > 0.002 ||
               abs(v.x - v.y) > 0.001 || abs(v.y - v.z) > 0.001 {
                fatalError("P010 video-range peak white mismatch (\(label)): got \(v), expected (1.0, 1.0, 1.0)")
            }
        }
        print("OK beam_zfg_p010_video_range_white rgb=(\(whiteReal.x), \(whiteReal.y), \(whiteReal.z))")

        // Verify EDR values > 1.0 survive RGBA16Float synthesis unclamped
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: W, height: H, mipmapped: false)
        td.storageMode = .shared
        td.usage = [.shaderRead]
        let tA = dev.makeTexture(descriptor: td)!
        let tB = dev.makeTexture(descriptor: td)!
        var px = [Float16](repeating: Float16(2.5), count: W * H * 4)
        px.withUnsafeBytes { raw in
            tA.replace(region: MTLRegionMake2D(0, 0, W, H), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: W * 8)
            tB.replace(region: MTLRegionMake2D(0, 0, W, H), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: W * 8)
        }
        let cb2 = queue.makeCommandBuffer()!
        guard let outs2 = zfg.encodePairTextures(commandBuffer: cb2, realA: tA, realB: tB, pictures: 1, consecutive: false, isHDR10: true) else {
            fatalError("EDR encodePairTextures failed")
        }
        cb2.commit()
        cb2.waitUntilCompleted()
        let edr = readbackRGBA16FCenter(device: dev, queue: queue, tex: outs2[0])
        if edr.x < 2.2 || edr.y < 2.2 || edr.z < 2.2 {
            fatalError("EDR headroom clamped! got \(edr), expected ~2.5")
        }
        print("OK beam_zfg_edr_unclamped rgb=(\(edr.x), \(edr.y), \(edr.z))")
    }

    // 4. Hard scene-cut rejection (dark frame -> bright frame must not 50/50 ghost)
    do {
        zfg.resetTemporal()
        let pbDark = makeNV12Buffer(width: W, height: H, ballX: 40, ballY: 40, radius: 10, invertBg: false)
        let pbBright = makeNV12Buffer(width: W, height: H, ballX: 280, ballY: 140, radius: 10, invertBg: true)
        let cb = queue.makeCommandBuffer()!
        guard let res = zfg.encodePair(
            commandBuffer: cb, cache: cache, prevPB: pbDark, currPB: pbBright,
            pictures: 1, consecutive: false, isHDR10: false, matrixMode: 0, fullRange: 1
        ) else { fatalError("Scene-cut encodePair failed") }
        cb.commit()
        cb.waitUntilCompleted()
        let buf = dev.makeBuffer(length: 4, options: .storageModeShared)!
        let cb2 = queue.makeCommandBuffer()!
        let bl = cb2.makeBlitCommandEncoder()!
        bl.copy(from: res.outs[0], sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: W / 2, y: H / 2, z: 0),
                sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                to: buf, destinationOffset: 0, destinationBytesPerRow: 4, destinationBytesPerImage: 4)
        bl.endEncoding()
        cb2.commit()
        cb2.waitUntilCompleted()
        let v = buf.contents().assumingMemoryBound(to: UInt32.self)[0]
        let g = Float((v >> 10) & 0x3FF) / 1023.0
        // Hard cut should snap near dark (~0.11) or bright (~0.86), NOT a 50/50 ghost (~0.48)
        if g > 0.25 && g < 0.72 {
            fatalError("Scene cut ghosted at center luma=\(g)")
        }
        print("OK beam_zfg_scene_cut centerG=\(g)")
    }

    print("ALL_BEAM_ZFG_PASSED")
}

@main
struct HarnessMain {
    @MainActor
    static func main() {
        runSuite()
    }
}
"""


class TestW70ZeroFGIntegration(unittest.TestCase):
    def test_zero_cr_bytes_in_touched_dm_files(self) -> None:
        bad = []
        for path in TOUCHED_DM_FILES:
            self.assertTrue(path.is_file(), f"Missing expected file: {path}")
            if b"\r" in path.read_bytes():
                bad.append(str(path.relative_to(REPO_ROOT)))
        self.assertEqual(bad, [], f"CRLF found in dm/ files: {bad}")

    def test_apache_license_and_third_party_notices(self) -> None:
        lic = (ZFG_TP_DIR / "LICENSE").read_text(encoding="utf-8")
        self.assertIn("Apache License", lic)
        self.assertIn("Version 2.0", lic)

        notices = (DM_DIR / "ios" / "Resources" / "ThirdPartyNotices.txt").read_text(encoding="utf-8")
        self.assertIn("ZeroFG", notices)
        self.assertIn("1.4.0", notices)
        self.assertIn("Apache-2.0", notices)

        zfg_msl = (MSL_DIR / "zerofg.metal").read_text(encoding="utf-8")
        self.assertIn("SPDX-License-Identifier: Apache-2.0", zfg_msl)
        for fn in (
            "zfg_down",
            "zfg_cam_r",
            "zfg_patch_r",
            "zfg_dense_r",
            "zfg_fine_apple32",
            "zfg_cut",
            "zfg_fill",
            "zfg_vote",
            "zfg_ends",
            "zfg_final_r",
            "zfg_final_all_r",
            "zfg_clist_r",
            "zfg_clean_r",
        ):
            self.assertIn(f"kernel void {fn}(", zfg_msl, f"Missing kernel {fn} in zerofg.metal")

    def test_dm_gfx_zerofg_wiring_and_guardrails(self) -> None:
        fg_inc = (NVN_DIR / "nvn_framegen.inc").read_text(encoding="utf-8")
        self.assertIn("DM_LINE(_Atomic int, g_fg_mode_zfg);", fg_inc)
        self.assertIn('#include "nvn_framegen_zerofg.inc"', fg_inc)
        self.assertIn('!strcmp(m, "zerofg4x")', fg_inc)
        self.assertIn('!strcmp(m, "zerofg")', fg_inc)
        self.assertIn("fg_present_zfg_cached_slot", fg_inc)

        fg_h = (NVN_DIR / "nvn_framegen.h").read_text(encoding="utf-8")
        self.assertIn("int mult4x;", fg_h)

        mtl_m = (NVN_DIR / "nvn_mtl.m").read_text(encoding="utf-8")
        self.assertIn("fps30_4x", mtl_m)
        self.assertIn("fg_clear_multi_pending_locked()", mtl_m)

        tsv = (DM_DIR / "games" / "settings.tsv").read_text(encoding="utf-8")
        self.assertIn("zerofg=ZeroFG (30 to 60),zerofg4x=ZeroFG 4x (30 to 120)", tsv)
        self.assertIn("zerofg4x:hz<120", tsv)
        self.assertIn("battery:eco,quality:60,performance:120", tsv)

    def test_beam_ios_zerofg_wiring_and_w69_preservation(self) -> None:
        beam_msl = (BEAM_IOS_DIR / "BeamZeroFG.metal").read_text(encoding="utf-8")
        self.assertIn("SPDX-License-Identifier: Apache-2.0", beam_msl)
        self.assertIn('#include "../../../../dm/gfx/msl/zerofg.metal"', beam_msl)
        self.assertIn('#include "zerofg_shared.h"', beam_msl)
        self.assertIn("kernel void zfg_yuv_to_rgb(", beam_msl)

        zfg_msl = (MSL_DIR / "zerofg.metal").read_text(encoding="utf-8")
        self.assertIn("kernel void zfg_final_all_r(", zfg_msl)

        ctx_swift = (BEAM_IOS_DIR / "BeamZeroFGContext.swift").read_text(encoding="utf-8")
        self.assertIn("final class BeamZeroFGContext", ctx_swift)
        self.assertIn("encodePair(", ctx_swift)
        self.assertIn(".rgba16Float : .rgb10a2Unorm", ctx_swift)

        client_swift = (BEAM_IOS_DIR / "BeamStreamClient.swift").read_text(encoding="utf-8")
        self.assertIn("case 0:", client_swift)
        self.assertIn('return "ZeroFG"', client_swift)
        self.assertIn('"ZeroFG 2x"', client_swift)
        self.assertIn('"ZeroFG 4x"', client_swift)
        self.assertIn('"ZeroFG (Warm)"', client_swift)
        self.assertIn("var displayTargetFPS: Int", client_swift)
        self.assertIn("consumeNextRealFramePaced", client_swift)
        self.assertIn("renderZeroFGPair(", client_swift)
        self.assertTrue(
            "numberOfInterpolatedFrames: 1" in client_swift or "spatialScaleFactor: 1" in client_swift
        )
        self.assertNotIn("spatialScaleFactor: 2", client_swift)
        self.assertIn("<= 720", client_swift)

        view_swift = (BEAM_IOS_DIR / "BeamStreamView.swift").read_text(encoding="utf-8")
        self.assertEqual(view_swift.count("targetFPS: client.displayTargetFPS"), 2)

    @unittest.skipUnless(sys.platform == "darwin", "Metal 4.1 compiler and GPU checks require macOS")
    def test_darwin_metal41_shaders_and_beam_swift_gpu(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w70_zfg_") as td:
            tmp = Path(td)
            dm_air = tmp / "zerofg.air"
            beam_air = tmp / "BeamZeroFG.air"
            beam_lib = tmp / "BeamZeroFG.metallib"

            # 1. Compile dm/gfx/msl/zerofg.metal with -std=metal4.1 -Wall -Wextra -Werror
            r1 = subprocess.run(
                [
                    "xcrun", "-sdk", "macosx", "metal",
                    "-mmacosx-version-min=27.0", "-std=metal4.1",
                    "-Wall", "-Wextra", "-Werror", "-c",
                    str(MSL_DIR / "zerofg.metal"), "-o", str(dm_air),
                ],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r1.returncode, 0, f"zerofg.metal compile failed:\n{r1.stderr}")

            # 2. Compile beam/ios/Sources/Console/BeamZeroFG.metal -> BeamZeroFG.metallib (macosx + iphoneos)
            r2 = subprocess.run(
                [
                    "xcrun", "-sdk", "macosx", "metal",
                    "-mmacosx-version-min=27.0", "-std=metal4.1",
                    "-Wall", "-Wextra", "-Werror", "-c",
                    str(BEAM_IOS_DIR / "BeamZeroFG.metal"), "-o", str(beam_air),
                ],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r2.returncode, 0, f"BeamZeroFG.metal (macosx) compile failed:\n{r2.stderr}")

            beam_ios_air = tmp / "BeamZeroFG_ios.air"
            r2_ios = subprocess.run(
                [
                    "xcrun", "-sdk", "iphoneos", "metal",
                    "-mios-version-min=27.2", "-std=metal4.1",
                    "-Wall", "-Wextra", "-Werror", "-c",
                    str(BEAM_IOS_DIR / "BeamZeroFG.metal"), "-o", str(beam_ios_air),
                ],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r2_ios.returncode, 0, f"BeamZeroFG.metal (iphoneos) compile failed:\n{r2_ios.stderr}")

            # 2b. Verify out-of-tree staged IOSWidgetBuild layout (zerofg_shared.h beside BeamZeroFG.metal)
            staged_console = tmp / "IOSWidgetBuild" / "Sources" / "Console"
            staged_console.mkdir(parents=True, exist_ok=True)
            staged_metal = staged_console / "BeamZeroFG.metal"
            staged_metal.write_bytes((BEAM_IOS_DIR / "BeamZeroFG.metal").read_bytes())
            (staged_console / "zerofg_shared.h").write_bytes((MSL_DIR / "zerofg.metal").read_bytes())
            staged_ios_air = tmp / "BeamZeroFG_staged_ios.air"
            r2_staged = subprocess.run(
                [
                    "xcrun", "-sdk", "iphoneos", "metal",
                    "-mios-version-min=27.2", "-std=metal4.1",
                    "-Wall", "-Wextra", "-Werror", "-c",
                    str(staged_metal), "-o", str(staged_ios_air),
                ],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r2_staged.returncode, 0, f"Staged BeamZeroFG.metal (iphoneos) compile failed:\n{r2_staged.stderr}")

            r3 = subprocess.run(
                ["xcrun", "-sdk", "macosx", "metallib", str(beam_air), "-o", str(beam_lib)],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r3.returncode, 0, f"BeamZeroFG.metallib link failed:\n{r3.stderr}")

            # 3. Compile & run BeamZeroFGContext.swift in Swift 6 under MTL_DEBUG_LAYER=1
            harness_swift = tmp / "main.swift"
            harness_swift.write_text(SWIFT_HARNESS_SRC, encoding="utf-8", newline="\n")
            harness_bin = tmp / "beam_zfg_test"
            r4 = subprocess.run(
                [
                    "xcrun", "-sdk", "macosx", "swiftc",
                    "-swift-version", "6", "-O", "-parse-as-library",
                    str(BEAM_IOS_DIR / "BeamZeroFGContext.swift"),
                    str(harness_swift),
                    "-framework", "Metal",
                    "-framework", "CoreVideo",
                    "-framework", "Foundation",
                    "-o", str(harness_bin),
                ],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(r4.returncode, 0, f"BeamZeroFGContext.swift Swift 6 build failed:\n{r4.stderr}")

            env = os.environ.copy()
            env["MTL_DEBUG_LAYER"] = "1"
            r5 = subprocess.run(
                [str(harness_bin), str(beam_lib)],
                capture_output=True, text=True, env=env, check=False,
            )
            self.assertEqual(
                r5.returncode, 0,
                f"BeamZeroFGContext GPU harness failed:\nSTDOUT:\n{r5.stdout}\nSTDERR:\n{r5.stderr}",
            )
            self.assertIn("ALL_BEAM_ZFG_PASSED", r5.stdout)


if __name__ == "__main__":
    unittest.main()
