// ZeroFG 1.4 (ReallyZero, Apache-2.0) color-only x2 and x4 Multi C.O.M.B.O. frame generation
// for NX 18 Beam iOS/iPadOS streaming. Uses Metal 4.1 MSL compute shaders via portable Metal 3
// MTLCommandBuffer/MTLComputeCommandEncoder APIs. Works on both SDR (NV12 -> RGB10A2Unorm) and HDR10 (P010 -> RGBA16Float).
import CoreVideo
import Foundation
import Metal
import simd

@MainActor
final class BeamZeroFGContext {
    private struct ZfgPush {
        var a: SIMD4<Int32>
        var b: SIMD4<Int32>
        var c: SIMD4<Int32>
        var p: SIMD4<Float>

        init(
            a: SIMD4<Int32> = .zero,
            b: SIMD4<Int32> = .zero,
            c: SIMD4<Int32> = .zero,
            p: SIMD4<Float> = .zero
        ) {
            self.a = a
            self.b = b
            self.c = c
            self.p = p
        }
    }

    private struct BeamZfgYuvParams {
        var size: SIMD2<UInt32>
        var matrixMode: Int32
        var fullRange: Int32
        var isHDR: Int32
        var isP010: Int32
    }

    private struct Level {
        var w: Int
        var h: Int
        var nx: Int = 1
        var ny: Int = 1
        var flow0: Int32 = 0
        var flow1: Int32 = 0
    }

    struct EncodedPair {
        let outs: [MTLTexture]
        let realCurr: MTLTexture
        let retainedCV: [CVMetalTexture]
    }

    private static let patchSize = 8
    private static let strideSize = 4
    private static let flowMaxW = 400
    private static let camShifts = 25 * 25
    private static let hdrBytes = 64

    private let device: MTLDevice
    private let sampler: MTLSamplerState
    private let psDown: MTLComputePipelineState
    private let psDownB: MTLComputePipelineState
    private let psCam: MTLComputePipelineState
    private let psPatch0: MTLComputePipelineState
    private let psPatch1: MTLComputePipelineState
    private let psDense0: MTLComputePipelineState
    private let psDense1: MTLComputePipelineState
    private let psFine0: MTLComputePipelineState
    private let psFine1: MTLComputePipelineState
    private let psCut: MTLComputePipelineState
    private let psFill: MTLComputePipelineState
    private let psVote: MTLComputePipelineState
    private let psEnds: MTLComputePipelineState
    private let psFinal: MTLComputePipelineState
    private let psFinalAll3: MTLComputePipelineState
    private let psCList: MTLComputePipelineState
    private let psClean: MTLComputePipelineState
    private let psYuvToRgb: MTLComputePipelineState

    private var width: Int = 0
    private var height: Int = 0
    private var allocHDR: Bool = false
    private var allocPics: Int = 0
    private var levels: [Level] = []
    private var finest: Int = 1
    private var flowVectors: Int = 0
    private var maxPatches: Int = 1

    private var flowBuf: MTLBuffer?
    private var patchBuf: MTLBuffer?
    private var cleanBuf: MTLBuffer?
    private var ruleBuf: MTLBuffer?
    private var dummyBuf: MTLBuffer?
    private var pyrA: [MTLTexture] = []
    private var pyrB: [MTLTexture] = []
    private var flowImg: [MTLTexture] = []
    private var fillImg: [MTLTexture] = []
    private var middleImg: [MTLTexture] = []
    private var outImg: [MTLTexture] = []
    private var realTex: [MTLTexture] = []

    private var pyramidA: Int = 0
    private var currRealSlot: Int = 0
    private var hudPair: UInt32 = 0
    private var haveLast: Bool = false
    private var repairedLast: Bool = false
    private var pyrValid: Bool = false
    private var realValid: Bool = false
    private var rulesDirty: Bool = true

    init?(device: MTLDevice, library: MTLLibrary? = nil) {
        self.device = device
        guard device.readWriteTextureSupport == .tier2 else { return nil }
        guard let lib = library ?? device.makeDefaultLibrary() else { return nil }

        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        sd.normalizedCoordinates = true
        guard let samp = device.makeSamplerState(descriptor: sd) else { return nil }
        self.sampler = samp

        func makePSO(
            _ name: String,
            dir: Int32? = nil,
            opts: Int32? = nil,
            times: [Float] = []
        ) -> MTLComputePipelineState? {
            do {
                let fn: MTLFunction
                if dir != nil || opts != nil || !times.isEmpty {
                    let fcv = MTLFunctionConstantValues()
                    if var d = dir {
                        fcv.setConstantValue(&d, type: .int, index: 0)
                    }
                    if var o = opts {
                        fcv.setConstantValue(&o, type: .int, index: 1)
                    }
                    for (i, t) in times.enumerated() {
                        var tv = t
                        fcv.setConstantValue(&tv, type: .float, index: 3 + i)
                    }
                    fn = try lib.makeFunction(name: name, constantValues: fcv)
                } else {
                    guard let f = lib.makeFunction(name: name) else { return nil }
                    fn = f
                }
                let desc = MTLComputePipelineDescriptor()
                desc.computeFunction = fn
                desc.threadGroupSizeIsMultipleOfThreadExecutionWidth = true
                return try device.makeComputePipelineState(descriptor: desc, options: [], reflection: nil)
            } catch {
                return nil
            }
        }

        let finOpts: Int32 = 1 | 2 | 64 | 1024 | 2048 | 4096 | 8192
        guard let down = makePSO("zfg_down", opts: 4),
              let downB = makePSO("zfg_down", opts: 6),
              let cam = makePSO("zfg_cam_r"),
              let patch0 = makePSO("zfg_patch_r", dir: 0),
              let patch1 = makePSO("zfg_patch_r", dir: 1),
              let dense0 = makePSO("zfg_dense_r", dir: 0, opts: 1),
              let dense1 = makePSO("zfg_dense_r", dir: 1, opts: 1),
              let fine0 = makePSO("zfg_fine_apple32", dir: 0),
              let fine1 = makePSO("zfg_fine_apple32", dir: 1),
              let cut = makePSO("zfg_cut"),
              let fill = makePSO("zfg_fill"),
              let vote = makePSO("zfg_vote"),
              let ends = makePSO("zfg_ends"),
              let final = makePSO("zfg_final_r", opts: finOpts),
              let finalAll3 = makePSO("zfg_final_all_r", dir: 3, opts: finOpts, times: [0.25, 0.50, 0.75]),
              let clist = makePSO("zfg_clist_r", opts: 0),
              let clean = makePSO("zfg_clean_r", opts: 1),
              let yuv = makePSO("zfg_yuv_to_rgb") else {
            return nil
        }

        guard fine0.threadExecutionWidth == 32,
              fine1.threadExecutionWidth == 32,
              clean.maxTotalThreadsPerThreadgroup >= 256,
              [down, downB, cam, patch0, patch1, dense0, dense1, fine0, fine1, cut, fill, vote, ends, final, finalAll3, clist, yuv].allSatisfy({
                  $0.maxTotalThreadsPerThreadgroup >= 64
              }) else {
            return nil
        }

        self.psDown = down
        self.psDownB = downB
        self.psCam = cam
        self.psPatch0 = patch0
        self.psPatch1 = patch1
        self.psDense0 = dense0
        self.psDense1 = dense1
        self.psFine0 = fine0
        self.psFine1 = fine1
        self.psCut = cut
        self.psFill = fill
        self.psVote = vote
        self.psEnds = ends
        self.psFinal = final
        self.psFinalAll3 = finalAll3
        self.psCList = clist
        self.psClean = clean
        self.psYuvToRgb = yuv
    }

    func resetTemporal() {
        pyramidA = 0
        currRealSlot = 0
        hudPair = 0
        haveLast = false
        repairedLast = false
        pyrValid = false
        realValid = false
        rulesDirty = true
    }

    func releaseResources() {
        width = 0
        height = 0
        allocHDR = false
        allocPics = 0
        levels.removeAll()
        finest = 1
        flowVectors = 0
        maxPatches = 1
        flowBuf = nil
        patchBuf = nil
        cleanBuf = nil
        ruleBuf = nil
        dummyBuf = nil
        pyrA.removeAll()
        pyrB.removeAll()
        flowImg.removeAll()
        fillImg.removeAll()
        middleImg.removeAll()
        outImg.removeAll()
        realTex.removeAll()
        resetTemporal()
    }

    private static func groups(_ n: Int, _ g: Int) -> Int {
        (n + g - 1) / g
    }

    private static func tileFlagBytes(_ w: Int, _ h: Int) -> Int {
        groups(w, 16) * groups(h, 16) * 4
    }

    private static func tileWords(_ w: Int, _ h: Int) -> Int {
        let t = groups(w, 16) * groups(h, 16)
        return 4 * (groups(t, 4) + t)
    }

    private static func pictureBytes(_ w: Int, _ h: Int) -> Int {
        (hdrBytes + tileWords(w, h) * 4 + 255) & ~255
    }

    private static func hudBlendWord(_ w: Int, _ h: Int) -> Int32 {
        Int32(bitPattern: UInt32(groups(w, 4)) | (UInt32(groups(h, 4)) << 12) | (1 << 24))
    }

    private func makeTex(format: MTLPixelFormat, w: Int, h: Int, usage: MTLTextureUsage) -> MTLTexture? {
        let td = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: max(1, w),
            height: max(1, h),
            mipmapped: false
        )
        td.storageMode = .private
        td.usage = usage
        return device.makeTexture(descriptor: td)
    }

    private func ensureResources(width w: Int, height h: Int, isHDR10: Bool, pictures: Int) -> Bool {
        guard w >= 64, h >= 64, pictures == 1 || pictures == 3 else { return false }
        if self.width == w && self.height == h && self.allocHDR == isHDR10 && self.allocPics >= pictures && flowBuf != nil {
            return true
        }

        // PlanLevels (exact mirror of ZeroFG 1.4 df_context.cc)
        var lvls: [Level] = [Level(w: w, h: h)]
        while min(lvls[lvls.count - 1].w, lvls[lvls.count - 1].h) > (2 * Self.patchSize + 8) && lvls.count < 16 {
            let pw = lvls[lvls.count - 1].w
            let ph = lvls[lvls.count - 1].h
            lvls.append(Level(w: (pw + 1) / 2, h: (ph + 1) / 2))
        }
        var fin = 1
        while fin < 3 && (w >> fin) > Self.flowMaxW {
            fin += 1
        }
        if fin >= lvls.count {
            fin = lvls.count - 1
        }

        var flowOff: Int32 = 0
        var maxP = 1
        for i in 1..<lvls.count {
            let lw = lvls[i].w
            let lh = lvls[i].h
            lvls[i].nx = lw >= Self.patchSize ? (lw - Self.patchSize + Self.strideSize - 1) / Self.strideSize + 1 : 1
            lvls[i].ny = lh >= Self.patchSize ? (lh - Self.patchSize + Self.strideSize - 1) / Self.strideSize + 1 : 1
            if i >= fin {
                lvls[i].flow0 = flowOff
                lvls[i].flow1 = flowOff + Int32(lw * lh)
                flowOff += Int32(2 * lw * lh)
                maxP = max(maxP, lvls[i].nx * lvls[i].ny)
            }
        }

        let F = lvls[fin]
        let picBytes = Self.pictureBytes(w, h)
        let rgbFormat: MTLPixelFormat = isHDR10 ? .rgba16Float : .rgb10a2Unorm
        let rw: MTLTextureUsage = [.shaderRead, .shaderWrite]

        guard let fBuf = device.makeBuffer(length: (Int(flowOff) + F.w * F.h) * 8, options: .storageModePrivate),
              let pBuf = device.makeBuffer(length: maxP * 32, options: .storageModePrivate),
              let cBuf = device.makeBuffer(length: picBytes * 3, options: .storageModePrivate),
              let rBuf = device.makeBuffer(length: F.w * F.h * 4, options: .storageModePrivate),
              let dBuf = device.makeBuffer(length: 256, options: .storageModePrivate) else {
            return false
        }

        var newPyrA: [MTLTexture] = []
        var newPyrB: [MTLTexture] = []
        newPyrA.reserveCapacity(lvls.count)
        newPyrB.reserveCapacity(lvls.count)
        for l in 0..<lvls.count {
            let lw = (l == 0) ? 1 : lvls[l].w
            let lh = (l == 0) ? 1 : lvls[l].h
            guard let ta = makeTex(format: .r16Float, w: lw, h: lh, usage: rw),
                  let tb = makeTex(format: .r16Float, w: lw, h: lh, usage: rw) else {
                return false
            }
            newPyrA.append(ta)
            newPyrB.append(tb)
        }

        guard let fi0 = makeTex(format: .rgba16Float, w: F.w, h: F.h, usage: rw),
              let fi1 = makeTex(format: .rgba16Float, w: F.w, h: F.h, usage: rw),
              let fl0 = makeTex(format: .rgba16Float, w: F.w, h: F.h, usage: rw),
              let fl1 = makeTex(format: .rgba16Float, w: F.w, h: F.h, usage: rw),
              let r0 = makeTex(format: rgbFormat, w: w, h: h, usage: rw),
              let r1 = makeTex(format: rgbFormat, w: w, h: h, usage: rw) else {
            return false
        }

        var newMid: [MTLTexture] = []
        var newOut: [MTLTexture] = []
        for _ in 0..<pictures {
            guard let mt = makeTex(format: rgbFormat, w: w, h: h, usage: rw),
                  let ot = makeTex(format: rgbFormat, w: w, h: h, usage: rw) else {
                return false
            }
            newMid.append(mt)
            newOut.append(ot)
        }

        self.width = w
        self.height = h
        self.allocHDR = isHDR10
        self.allocPics = pictures
        self.levels = lvls
        self.finest = fin
        self.flowVectors = Int(flowOff)
        self.maxPatches = maxP
        self.flowBuf = fBuf
        self.patchBuf = pBuf
        self.cleanBuf = cBuf
        self.ruleBuf = rBuf
        self.dummyBuf = dBuf
        self.pyrA = newPyrA
        self.pyrB = newPyrB
        self.flowImg = [fi0, fi1]
        self.fillImg = [fl0, fl1]
        self.middleImg = newMid
        self.outImg = newOut
        self.realTex = [r0, r1]
        resetTemporal()
        return true
    }

    private struct PreparedYUV {
        let yCV: CVMetalTexture
        let uvCV: CVMetalTexture
        let yTex: MTLTexture
        let uvTex: MTLTexture
        let width: Int
        let height: Int
        let isP010: Bool
    }

    private func prepareYUV(cache: CVMetalTextureCache, pb: CVPixelBuffer) -> PreparedYUV? {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let isNV12 = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                     fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let isP010 = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                     fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        guard isNV12 || isP010 else { return nil }

        let vw = CVPixelBufferGetWidth(pb)
        let vh = CVPixelBufferGetHeight(pb)
        let uvW = CVPixelBufferGetWidthOfPlane(pb, 1)
        let uvH = CVPixelBufferGetHeightOfPlane(pb, 1)
        let yFmt: MTLPixelFormat = isP010 ? .r16Unorm : .r8Unorm
        let uvFmt: MTLPixelFormat = isP010 ? .rg16Unorm : .rg8Unorm

        var yCV: CVMetalTexture?
        var uvCV: CVMetalTexture?
        let s1 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, yFmt, vw, vh, 0, &yCV)
        let s2 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, uvFmt, uvW, uvH, 1, &uvCV)
        guard s1 == kCVReturnSuccess, s2 == kCVReturnSuccess,
              let yCV, let uvCV,
              let yTex = CVMetalTextureGetTexture(yCV),
              let uvTex = CVMetalTextureGetTexture(uvCV) else {
            return nil
        }
        return PreparedYUV(yCV: yCV, uvCV: uvCV, yTex: yTex, uvTex: uvTex, width: vw, height: vh, isP010: isP010)
    }

    private func encodeYUVToRGB(
        ce: MTLComputeCommandEncoder,
        src: PreparedYUV,
        dstRGB: MTLTexture,
        isHDR10: Bool,
        matrixMode: Int32,
        fullRange: Int32
    ) {
        var params = BeamZfgYuvParams(
            size: SIMD2<UInt32>(UInt32(src.width), UInt32(src.height)),
            matrixMode: matrixMode,
            fullRange: fullRange,
            isHDR: isHDR10 ? 1 : 0,
            isP010: src.isP010 ? 1 : 0
        )
        ce.setComputePipelineState(psYuvToRgb)
        ce.setTexture(src.yTex, index: 0)
        ce.setTexture(src.uvTex, index: 1)
        ce.setTexture(dstRGB, index: 2)
        ce.setBytes(&params, length: MemoryLayout<BeamZfgYuvParams>.stride, index: 0)
        ce.dispatchThreadgroups(
            MTLSize(width: Self.groups(src.width, 8), height: Self.groups(src.height, 8), depth: 1),
            threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
        )
    }

    func encodePair(
        commandBuffer: MTLCommandBuffer,
        cache: CVMetalTextureCache,
        prevPB: CVPixelBuffer,
        currPB: CVPixelBuffer,
        pictures: Int,
        consecutive: Bool,
        isHDR10: Bool,
        matrixMode: Int32,
        fullRange: Int32
    ) -> EncodedPair? {
        let w = CVPixelBufferGetWidth(currPB)
        let h = CVPixelBufferGetHeight(currPB)
        guard w == CVPixelBufferGetWidth(prevPB),
              h == CVPixelBufferGetHeight(prevPB),
              ensureResources(width: w, height: h, isHDR10: isHDR10, pictures: pictures) else {
            return nil
        }

        let reuseReal = consecutive && realValid
        let prevPrepared: PreparedYUV?
        if !reuseReal {
            guard let p = prepareYUV(cache: cache, pb: prevPB) else { return nil }
            prevPrepared = p
        } else {
            prevPrepared = nil
        }
        guard let currPrepared = prepareYUV(cache: cache, pb: currPB) else { return nil }

        let realA: MTLTexture
        let realB: MTLTexture
        let nextSlot: Int
        if reuseReal {
            realA = realTex[currRealSlot]
            nextSlot = 1 - currRealSlot
            realB = realTex[nextSlot]
        } else {
            realA = realTex[0]
            realB = realTex[1]
            nextSlot = 1
        }

        // Clear cleanBuf headers/flags (and ruleBuf on first use) before compute
        guard let cBuf = cleanBuf, let rBuf = ruleBuf else { return nil }
        let picBytes = Self.pictureBytes(w, h)
        let clrBytes = Self.hdrBytes + Self.tileFlagBytes(w, h)
        let clearedRules = rulesDirty
        guard let blit = commandBuffer.makeBlitCommandEncoder() else { return nil }
        for k in 0..<pictures {
            blit.fill(buffer: cBuf, range: (k * picBytes)..<(k * picBytes + clrBytes), value: 0)
        }
        if clearedRules {
            blit.fill(buffer: rBuf, range: 0..<rBuf.length, value: 0)
        }
        blit.endEncoding()

        guard let ce = commandBuffer.makeComputeCommandEncoder() else { return nil }
        var retainedCV: [CVMetalTexture] = []
        if let prevPrepared {
            encodeYUVToRGB(
                ce: ce, src: prevPrepared, dstRGB: realA,
                isHDR10: isHDR10, matrixMode: matrixMode, fullRange: fullRange
            )
            retainedCV.append(prevPrepared.yCV)
            retainedCV.append(prevPrepared.uvCV)
        }
        encodeYUVToRGB(
            ce: ce, src: currPrepared, dstRGB: realB,
            isHDR10: isHDR10, matrixMode: matrixMode, fullRange: fullRange
        )
        retainedCV.append(currPrepared.yCV)
        retainedCV.append(currPrepared.uvCV)

        guard let nextState = encodeStages(
            ce: ce, realA: realA, realB: realB, pictures: pictures, consecutive: consecutive
        ) else {
            ce.endEncoding()
            return nil
        }
        ce.endEncoding()

        // Mutate temporal and dirty flags only after all blit + compute encoding succeeded.
        if clearedRules {
            rulesDirty = false
        }
        pyramidA = nextState.pyramidA
        hudPair = nextState.hudPair
        haveLast = true
        repairedLast = true
        pyrValid = true
        currRealSlot = nextSlot
        realValid = true
        return EncodedPair(
            outs: Array(outImg.prefix(pictures)),
            realCurr: realB,
            retainedCV: retainedCV
        )
    }

    /// Internal test-harness RGB-texture entrypoint (used by `dm/tools/tests/test_w70_zerofg_integration.py`).
    internal func encodePairTextures(
        commandBuffer: MTLCommandBuffer,
        realA: MTLTexture,
        realB: MTLTexture,
        pictures: Int,
        consecutive: Bool,
        isHDR10: Bool
    ) -> [MTLTexture]? {
        let w = realB.width
        let h = realB.height
        guard realA.width == w, realA.height == h,
              ensureResources(width: w, height: h, isHDR10: isHDR10, pictures: pictures),
              let cBuf = cleanBuf, let rBuf = ruleBuf else {
            return nil
        }

        let picBytes = Self.pictureBytes(w, h)
        let clrBytes = Self.hdrBytes + Self.tileFlagBytes(w, h)
        let clearedRules = rulesDirty
        guard let blit = commandBuffer.makeBlitCommandEncoder() else { return nil }
        for k in 0..<pictures {
            blit.fill(buffer: cBuf, range: (k * picBytes)..<(k * picBytes + clrBytes), value: 0)
        }
        if clearedRules {
            blit.fill(buffer: rBuf, range: 0..<rBuf.length, value: 0)
        }
        blit.endEncoding()

        guard let ce = commandBuffer.makeComputeCommandEncoder() else { return nil }
        guard let nextState = encodeStages(
            ce: ce, realA: realA, realB: realB, pictures: pictures, consecutive: consecutive
        ) else {
            ce.endEncoding()
            return nil
        }
        ce.endEncoding()

        if clearedRules {
            rulesDirty = false
        }
        pyramidA = nextState.pyramidA
        hudPair = nextState.hudPair
        haveLast = true
        repairedLast = true
        pyrValid = true
        return Array(outImg.prefix(pictures))
    }

    private struct EncodedStageState {
        let pyramidA: Int
        let hudPair: UInt32
    }

    private func encodeStages(
        ce: MTLComputeCommandEncoder,
        realA: MTLTexture,
        realB: MTLTexture,
        pictures: Int,
        consecutive: Bool
    ) -> EncodedStageState? {
        guard let fBuf = flowBuf,
              let pBuf = patchBuf,
              let cBuf = cleanBuf,
              let rBuf = ruleBuf,
              let dBuf = dummyBuf else {
            return nil
        }

        let reuse = consecutive && pyrValid
        let nextPyramidA = reuse ? (1 - pyramidA) : 0
        let bankA = nextPyramidA
        let bankB = 1 - nextPyramidA
        let useRepairedLast = repairedLast && haveLast

        func bankTex(_ bank: Int, _ level: Int) -> MTLTexture {
            bank == 0 ? pyrA[level] : pyrB[level]
        }

        for si in 0..<6 {
            ce.setSamplerState(sampler, index: si)
        }

        let pushLen = MemoryLayout<ZfgPush>.stride
        let picBytes = Self.pictureBytes(width, height)
        let nlevels = levels.count
        let top = nlevels - 1
        let F = levels[finest]

        // Stage 0: Luma Pyramid Down (B-only on consecutive pairs)
        ce.setComputePipelineState(reuse ? psDownB : psDown)
        ce.setBuffer(dBuf, offset: 0, index: 0)
        ce.setBuffer(dBuf, offset: 0, index: 2)
        ce.setTexture(realB, index: 2)
        ce.setTexture(realA, index: 3)
        for l in 1..<nlevels {
            let c = levels[l]
            let f = levels[l - 1]
            var q = ZfgPush(
                a: SIMD4<Int32>(Int32(c.w), Int32(c.h), 0, 0),
                b: SIMD4<Int32>(Int32(f.w), Int32(f.h), 0, 0),
                c: SIMD4<Int32>((l == 1) ? 2 : 1, 0, 0, 0)
            )
            ce.setBytes(&q, length: pushLen, index: 1)
            ce.setTexture(bankTex(bankB, l - 1), index: 0)
            ce.setTexture(bankTex(bankA, l - 1), index: 1)
            ce.setTexture(bankTex(bankA, l), index: 4)
            ce.setTexture(bankTex(bankB, l), index: 5)
            ce.dispatchThreadgroups(
                MTLSize(width: Self.groups(c.w, 8), height: Self.groups(c.h, 8), depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
            )
        }

        // Stage 1: Global Camera Pan Search (zfg_cam_r)
        do {
            var cam = ZfgPush(
                a: SIMD4<Int32>(Int32(levels[top].w), Int32(levels[top].h), 0, Int32(1 << top))
            )
            ce.setComputePipelineState(psCam)
            ce.setBytes(&cam, length: pushLen, index: 0)
            ce.setBuffer(cBuf, offset: 0, index: 1)
            ce.setTexture(bankTex(bankA, top), index: 0)
            ce.setTexture(bankTex(bankB, top), index: 1)
            ce.dispatchThreadgroups(
                MTLSize(width: Self.camShifts, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1)
            )
        }

        // Stage 2: Coarse-to-Fine Motion R.A.N.G.E. 2.0 (PatchR + DenseR)
        for l in stride(from: top, through: finest, by: -1) {
            let L = levels[l]
            var patch = ZfgPush()
            patch.a = SIMD4<Int32>(Int32(L.w), Int32(L.h), 0, Int32(1 << l))
            patch.b = SIMD4<Int32>(Int32(L.nx), Int32(L.ny), (l < top) ? levels[l + 1].flow0 : -1, Int32(Self.patchSize))
            patch.c = SIMD4<Int32>(Int32(Self.strideSize), 4, 1, (l > finest + 2) ? Int32(levels[top].w) : 0)
            patch.p = SIMD4<Float>(
                (l <= finest + 3) ? 1.0 : 0.0,
                (l <= finest + 3 && haveLast) ? 1.0 : 0.0,
                Float(L.w) / Float(F.w),
                0.8
            )
            ce.setBuffer(fBuf, offset: 0, index: 0)
            ce.setBytes(&patch, length: pushLen, index: 1)
            ce.setBuffer(pBuf, offset: 0, index: 2)
            ce.setBuffer(cBuf, offset: 0, index: 3)
            ce.setTexture(bankTex(bankB, l), index: 0)
            ce.setTexture(bankTex(bankA, l), index: 1)
            ce.setTexture(flowImg[1], index: 2)
            let pgrid = MTLSize(width: (L.nx * L.ny + 7) / 8, height: 1, depth: 1)
            ce.setComputePipelineState(psPatch0)
            ce.dispatchThreadgroups(pgrid, threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            ce.setComputePipelineState(psPatch1)
            ce.dispatchThreadgroups(pgrid, threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))

            var dense = ZfgPush(
                a: SIMD4<Int32>(Int32(L.w), Int32(L.h), 0, 0),
                b: SIMD4<Int32>(Int32(L.nx), Int32(L.ny), L.flow0, Int32(Self.patchSize)),
                c: SIMD4<Int32>(Int32(Self.strideSize), (l == finest) ? 1 : 0, 1, 0)
            )
            ce.setBytes(&dense, length: pushLen, index: 0)
            ce.setBuffer(pBuf, offset: 0, index: 1)
            ce.setBuffer(fBuf, offset: 0, index: 2)
            ce.setTexture(bankTex(bankB, l), index: 0)
            ce.setTexture(bankTex(bankA, l), index: 1)
            ce.setTexture(flowImg[1], index: 2)
            ce.setTexture(flowImg[0], index: 3)
            let dgrid = MTLSize(width: Self.groups(L.w, 8), height: Self.groups(L.h, 8), depth: 1)
            ce.setComputePipelineState(psDense0)
            ce.dispatchThreadgroups(dgrid, threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            ce.setComputePipelineState(psDense1)
            ce.dispatchThreadgroups(dgrid, threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        }

        // Stage 3: Fine L.E.N.S. Apple-32 SIMD
        if finest > 1 {
            let halfL = levels[finest - 1]
            var fine = ZfgPush(
                a: SIMD4<Int32>(Int32(halfL.w), Int32(halfL.h), 0, 0),
                b: SIMD4<Int32>(Int32(F.nx), Int32(F.ny), Int32(Self.groups(F.w, 4)), Int32(Self.groups(F.h, 4))),
                c: SIMD4<Int32>(0, 0, useRepairedLast ? 1 : 0, 0)
            )
            let waves = Self.groups(F.w, 16) * Self.groups(F.h, 8)
            ce.setBytes(&fine, length: pushLen, index: 0)
            ce.setBuffer(pBuf, offset: 0, index: 1)
            ce.setTexture(fillImg[1], index: 0)
            ce.setTexture(bankTex(bankB, finest - 1), index: 1)
            ce.setTexture(bankTex(bankA, finest - 1), index: 2)
            ce.setTexture(flowImg[0], index: 3)
            ce.setTexture(flowImg[1], index: 4)
            ce.setComputePipelineState(psFine0)
            ce.dispatchThreadgroups(MTLSize(width: waves, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            ce.setComputePipelineState(psFine1)
            ce.dispatchThreadgroups(MTLSize(width: waves, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        }

        var cutLv = nlevels - 1
        for k in 1..<nlevels {
            if levels[k].w <= 128 {
                cutLv = k
                break
            }
        }
        let rx = Self.groups(F.w, 8)
        let ry = Self.groups(F.h, 8)
        let hudWord = Self.hudBlendWord(width, height)

        // Stage 4: Scene C.U.T. pass 0 + Flow M.E.D.I.C. Fill
        do {
            var cut = ZfgPush(
                a: SIMD4<Int32>(Int32(levels[cutLv].w), Int32(levels[cutLv].h), 0, 0),
                b: SIMD4<Int32>(0, Int32(F.w), 0, 0)
            )
            ce.setComputePipelineState(psCut)
            ce.setBytes(&cut, length: pushLen, index: 0)
            ce.setBuffer(cBuf, offset: 0, index: 1)
            ce.setTexture(bankTex(bankB, cutLv), index: 0)
            ce.setTexture(bankTex(bankA, cutLv), index: 1)
            ce.setTexture(flowImg[0], index: 2)
            ce.setTexture(flowImg[1], index: 3)
            ce.dispatchThreadgroups(
                MTLSize(width: Self.groups(levels[cutLv].w, 8), height: Self.groups(levels[cutLv].h, 8), depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
            )

            var rep = ZfgPush(
                a: SIMD4<Int32>(Int32(F.w), Int32(F.h), Int32(1 << finest), 0),
                c: SIMD4<Int32>(Int32(nextPyramidA), 0, useRepairedLast ? 1 : 0, hudWord)
            )
            ce.setComputePipelineState(psFill)
            ce.setBytes(&rep, length: pushLen, index: 0)
            ce.setTexture(flowImg[0], index: 0)
            ce.setTexture(flowImg[1], index: 1)
            ce.setTexture(fillImg[1], index: 2)
            ce.setTexture(fillImg[0], index: 3)
            ce.dispatchThreadgroups(
                MTLSize(width: rx, height: ry, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
            )
        }

        // Stage 5: Scene C.U.T. finalize + HUD S.H.I.E.L.D. 2.0 Vote
        do {
            var cut = ZfgPush(
                a: SIMD4<Int32>(Int32(levels[cutLv].w), Int32(levels[cutLv].h), 1, 0),
                b: SIMD4<Int32>(0, Int32(F.w), 0, 0)
            )
            ce.setComputePipelineState(psCut)
            ce.setBytes(&cut, length: pushLen, index: 0)
            ce.setBuffer(cBuf, offset: 0, index: 1)
            ce.setTexture(bankTex(bankB, cutLv), index: 0)
            ce.setTexture(bankTex(bankA, cutLv), index: 1)
            ce.setTexture(flowImg[0], index: 2)
            ce.setTexture(flowImg[1], index: 3)
            ce.dispatchThreadgroups(
                MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
            )

            var rep = ZfgPush(
                a: SIMD4<Int32>(Int32(F.w), Int32(F.h), Int32(1 << finest), 0),
                c: SIMD4<Int32>(Int32(nextPyramidA), 0, useRepairedLast ? 1 : 0, hudWord)
            )
            ce.setComputePipelineState(psVote)
            ce.setBytes(&rep, length: pushLen, index: 0)
            ce.setBuffer(rBuf, offset: 0, index: 1)
            ce.setTexture(pyrA[1], index: 0)
            ce.setTexture(pyrB[1], index: 1)
            ce.setTexture(fillImg[0], index: 2)
            ce.setTexture(fillImg[1], index: 3)
            ce.setTexture(flowImg[0], index: 4)
            ce.setTexture(flowImg[1], index: 5)
            ce.dispatchThreadgroups(
                MTLSize(width: rx, height: ry, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
            )
        }

        // Stage 6: Edge S.E.A.M. (zfg_ends)
        do {
            var rep = ZfgPush(
                a: SIMD4<Int32>(Int32(F.w), Int32(F.h), Int32(1 << finest), 0),
                b: SIMD4<Int32>(Int32(flowVectors), 0, 0, 0)
            )
            ce.setComputePipelineState(psEnds)
            ce.setBytes(&rep, length: pushLen, index: 0)
            ce.setBuffer(fBuf, offset: 0, index: 1)
            ce.setTexture(flowImg[0], index: 0)
            ce.setTexture(flowImg[1], index: 1)
            ce.dispatchThreadgroups(
                MTLSize(width: rx, height: ry, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
            )
        }

        // Stage 7: Final Synthesis (x2 single or x4 Multi C.O.M.B.O.)
        let nextHudPair = hudPair &+ 1
        do {
            var fin = ZfgPush(
                a: SIMD4<Int32>(
                    Int32(width),
                    Int32(height),
                    (pictures > 1) ? Int32(picBytes / 4) : 1,
                    Int32(1 << finest)
                ),
                b: SIMD4<Int32>(Int32(F.w), Int32(F.h), Int32(flowVectors), F.flow1),
                c: SIMD4<Int32>(
                    Int32(nextPyramidA) | (1 << 1),
                    20,
                    Int32(bitPattern: (nextHudPair << 1) | 1),
                    hudWord
                ),
                p: SIMD4<Float>(0.0, 35.0, 1.5 * Float(width) / 640.0, 1.0)
            )
            if pictures == 3 {
                fin.p.w = 0.25
                fin.p.x = 0.50
                fin.c.y = Int32(bitPattern: Float(0.75).bitPattern)
                ce.setComputePipelineState(psFinalAll3)
                ce.setBytes(&fin, length: pushLen, index: 0)
                ce.setBuffer(cBuf, offset: 0, index: 1)
                ce.setBuffer(fBuf, offset: 0, index: 2)
                ce.setTexture(realA, index: 0)
                ce.setTexture(realB, index: 1)
                ce.setTexture(flowImg[0], index: 2)
                ce.setTexture(flowImg[1], index: 3)
                ce.setTexture(pyrA[1], index: 4)
                ce.setTexture(pyrB[1], index: 5)
                ce.setTexture(middleImg[0], index: 6)
                ce.setTexture(middleImg[1], index: 7)
                ce.setTexture(middleImg[2], index: 8)
                ce.setTexture(outImg[0], index: 9)
                ce.setTexture(outImg[1], index: 10)
                ce.setTexture(outImg[2], index: 11)
            } else {
                ce.setComputePipelineState(psFinal)
                ce.setBytes(&fin, length: pushLen, index: 0)
                ce.setBuffer(cBuf, offset: 0, index: 1)
                ce.setBuffer(fBuf, offset: 0, index: 2)
                ce.setTexture(realA, index: 0)
                ce.setTexture(realB, index: 1)
                ce.setTexture(outImg[0], index: 2)
                ce.setTexture(flowImg[0], index: 3)
                ce.setTexture(flowImg[1], index: 4)
                ce.setTexture(pyrA[1], index: 5)
                ce.setTexture(pyrB[1], index: 6)
                ce.setTexture(middleImg[0], index: 7)
            }
            ce.dispatchThreadgroups(
                MTLSize(width: Self.groups(width, 8), height: Self.groups(height, 8), depth: 1),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
            )
        }

        // Stage 8: Clean S.C.O.U.T. 2.0 Tile List + Indirect Disocclusion Cleanup
        do {
            var tiles = ZfgPush(
                a: SIMD4<Int32>(Int32(width), Int32(height), Int32(picBytes / 4), 0),
                p: SIMD4<Float>(0.30, 0, 0, 0)
            )
            ce.setComputePipelineState(psCList)
            ce.setBytes(&tiles, length: pushLen, index: 0)
            ce.setBuffer(cBuf, offset: 0, index: 1)
            ce.dispatchThreadgroups(
                MTLSize(
                    width: Self.groups(Self.groups(width, 16), 8),
                    height: Self.groups(Self.groups(height, 16), 8),
                    depth: pictures
                ),
                threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1)
            )

            var clean = ZfgPush(
                a: SIMD4<Int32>(Int32(width), Int32(height), 1, 0),
                b: SIMD4<Int32>(Int32(1 << finest), 500, Int32(F.w), Int32(F.h)),
                c: SIMD4<Int32>(hudWord, 0, 0, 0),
                p: SIMD4<Float>(0.30, 0.70, 0, 0)
            )
            ce.setComputePipelineState(psClean)
            for k in 0..<pictures {
                let ph: Float = (pictures == 1) ? 0.5 : Float(k + 1) / Float(pictures + 1)
                clean.b.y = Int32((1000.0 * ph).rounded())
                ce.setBytes(&clean, length: pushLen, index: 0)
                ce.setBuffer(cBuf, offset: k * picBytes, index: 1)
                ce.setTexture(middleImg[k], index: 0)
                ce.setTexture(flowImg[0], index: 1)
                ce.setTexture(realA, index: 2)
                ce.setTexture(realB, index: 3)
                ce.setTexture(outImg[k], index: 4)
                ce.dispatchThreadgroups(
                    indirectBuffer: cBuf,
                    indirectBufferOffset: k * picBytes,
                    threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 4)
                )
            }
        }

        return EncodedStageState(pyramidA: nextPyramidA, hudPair: nextHudPair)
    }
}
