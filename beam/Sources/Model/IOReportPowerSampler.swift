// Sudoless Apple Silicon Energy Model telemetry for Mac Beam via /usr/lib/libIOReport.dylib.
// Uses dynamic dlsym resolution so it compiles cleanly without private SDK headers or sudo.
import Darwin
import Foundation
import Observation

struct IOReportPowerSnapshot: Equatable, Sendable {
    var available: Bool = false
    var cpuWatts: Double = 0
    var gpuWatts: Double = 0
    var aneWatts: Double = 0
    var dramWatts: Double = 0

    var totalWatts: Double { cpuWatts + gpuWatts + aneWatts + dramWatts }

    var summaryLine: String {
        guard available else { return "Unavailable" }
        return String(
            format: "CPU %.1f W · GPU %.1f W · ANE %.1f W · Total %.1f W",
            cpuWatts, gpuWatts, aneWatts, totalWatts
        )
    }
}

@Observable
@MainActor
final class IOReportPowerSampler {
    static let shared = IOReportPowerSampler()

    var snapshot = IOReportPowerSnapshot()

    private typealias CopyGroupFn = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFDictionary>?
    private typealias CreateSubFn = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>?, UInt64, CFTypeRef?) -> UnsafeMutableRawPointer?
    private typealias CreateSamplesFn = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias CreateDeltaFn = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias IterateFn = @convention(c) (CFDictionary, @convention(block) (CFDictionary) -> Int32) -> Void
    private typealias GetStrFn = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias GetSimpleFn = @convention(c) (CFDictionary, Int32) -> Int64

    @ObservationIgnored nonisolated(unsafe) private var dlHandle: UnsafeMutableRawPointer?
    @ObservationIgnored nonisolated(unsafe) private var subscription: UnsafeMutableRawPointer?
    @ObservationIgnored private var subChannels: CFMutableDictionary?
    @ObservationIgnored private var prevSample: CFDictionary?
    @ObservationIgnored private var prevTime: CFAbsoluteTime = 0
    @ObservationIgnored nonisolated(unsafe) private var timer: Timer?
    @ObservationIgnored private var createSamplesFn: CreateSamplesFn?
    @ObservationIgnored private var createDeltaFn: CreateDeltaFn?
    @ObservationIgnored private var iterateFn: IterateFn?
    @ObservationIgnored private var getNameFn: GetStrFn?
    @ObservationIgnored private var getUnitFn: GetStrFn?
    @ObservationIgnored private var getSimpleFn: GetSimpleFn?

    private init() {}

    deinit {
        timer?.invalidate()
        timer = nil
        if let sub = subscription {
            Unmanaged<AnyObject>.fromOpaque(sub).release()
            subscription = nil
        }
        if let dl = dlHandle {
            dlclose(dl)
            dlHandle = nil
        }
    }

    static func energyToWatts(rawValue: Int64, unit: String, dtSec: Double) -> Double {
        guard rawValue > 0, dtSec > 0 else { return 0 }
        let joules: Double = switch unit {
        case "nJ": Double(rawValue) * 1e-9
        case "uJ", "\u{00B5}J": Double(rawValue) * 1e-6
        case "mJ": Double(rawValue) * 1e-3
        case "J": Double(rawValue)
        default: 0
        }
        return joules / dtSec
    }

    func start(interval: TimeInterval = 1.0) {
        guard timer == nil else { return }
        if subscription == nil {
            guard setupSubscription() else { return }
        }
        sampleOnce()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sampleOnce()
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        prevSample = nil
        prevTime = 0
    }

    private func setupSubscription() -> Bool {
        guard let dl = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY | RTLD_LOCAL) else {
            return false
        }
        guard let pCopy = dlsym(dl, "IOReportCopyChannelsInGroup"),
              let pSub = dlsym(dl, "IOReportCreateSubscription"),
              let pSamp = dlsym(dl, "IOReportCreateSamples"),
              let pDelta = dlsym(dl, "IOReportCreateSamplesDelta"),
              let pIter = dlsym(dl, "IOReportIterate"),
              let pName = dlsym(dl, "IOReportChannelGetChannelName"),
              let pUnit = dlsym(dl, "IOReportChannelGetUnitLabel"),
              let pSimple = dlsym(dl, "IOReportSimpleGetIntegerValue") else {
            dlclose(dl)
            return false
        }
        let copyGroup = unsafeBitCast(pCopy, to: CopyGroupFn.self)
        let createSub = unsafeBitCast(pSub, to: CreateSubFn.self)
        createSamplesFn = unsafeBitCast(pSamp, to: CreateSamplesFn.self)
        createDeltaFn = unsafeBitCast(pDelta, to: CreateDeltaFn.self)
        iterateFn = unsafeBitCast(pIter, to: IterateFn.self)
        getNameFn = unsafeBitCast(pName, to: GetStrFn.self)
        getUnitFn = unsafeBitCast(pUnit, to: GetStrFn.self)
        getSimpleFn = unsafeBitCast(pSimple, to: GetSimpleFn.self)

        guard let energyRef = copyGroup("Energy Model" as CFString, nil, 0, 0, 0) else {
            dlclose(dl)
            return false
        }
        let energyDict = energyRef.takeRetainedValue()
        guard let mutable = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, energyDict) else {
            dlclose(dl)
            return false
        }
        var outSubCh: Unmanaged<CFMutableDictionary>?
        guard let sub = createSub(nil, mutable, &outSubCh, 0, nil) else {
            dlclose(dl)
            return false
        }
        guard let subCh = outSubCh?.takeRetainedValue() else {
            Unmanaged<AnyObject>.fromOpaque(sub).release()
            dlclose(dl)
            return false
        }
        dlHandle = dl
        subscription = sub
        subChannels = subCh
        return true
    }

    func sampleOnce() {
        guard let sub = subscription,
              let subCh = subChannels,
              let createSamplesFn,
              let createDeltaFn,
              let iterateFn,
              let getNameFn,
              let getUnitFn,
              let getSimpleFn else { return }

        guard let curRef = createSamplesFn(sub, subCh, nil) else { return }
        let cur = curRef.takeRetainedValue()
        let now = CFAbsoluteTimeGetCurrent()

        if let prev = prevSample, now - prevTime >= 0.05 {
            let dt = now - prevTime
            if let deltaRef = createDeltaFn(prev, cur, nil) {
                let delta = deltaRef.takeRetainedValue()
                var cpuW = 0.0
                var gpuW = 0.0
                var aneW = 0.0
                var dramW = 0.0
                iterateFn(delta) { ch in
                    guard let nRef = getNameFn(ch), let uRef = getUnitFn(ch) else { return 0 }
                    let name = nRef.takeUnretainedValue() as String
                    let unit = uRef.takeUnretainedValue() as String
                    let val = getSimpleFn(ch, 0)
                    let w = Self.energyToWatts(rawValue: val, unit: unit, dtSec: dt)
                    if name == "CPU Energy" { cpuW += w }
                    else if name == "GPU Energy" { gpuW += w }
                    else if name.contains("ANE") { aneW += w }
                    else if name.contains("DRAM") { dramW += w }
                    return 0
                }
                snapshot = IOReportPowerSnapshot(
                    available: true,
                    cpuWatts: cpuW,
                    gpuWatts: gpuW,
                    aneWatts: aneW,
                    dramWatts: dramW
                )
            }
        }
        prevSample = cur
        prevTime = now
    }
}
