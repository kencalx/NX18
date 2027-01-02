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
    var socTempC: Double? = nil

    var totalWatts: Double { cpuWatts + gpuWatts + aneWatts + dramWatts }

    var summaryLine: String {
        guard available else { return "Unavailable" }
        let base = String(
            format: "CPU %.1f W · GPU %.1f W · ANE %.1f W · Total %.1f W",
            cpuWatts, gpuWatts, aneWatts, totalWatts
        )
        if let temp = socTempC {
            return String(format: "%@ · %.1f °C", base, temp)
        }
        return base
    }
}

/// Off-MainActor cached Apple Silicon IOHID SoC die-temperature reader (resolved dynamically via dlsym).
private final class DieTempReader: @unchecked Sendable {
    private typealias HidCreateFn = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
    private typealias HidSetMatchFn = @convention(c) (UnsafeMutableRawPointer, CFDictionary) -> Void
    private typealias HidCopySvcsFn = @convention(c) (UnsafeMutableRawPointer) -> Unmanaged<CFArray>?
    private typealias HidSvcPropFn = @convention(c) (UnsafeMutableRawPointer, CFString) -> Unmanaged<CFTypeRef>?
    private typealias HidSvcEventFn = @convention(c) (UnsafeMutableRawPointer, Int64, UnsafeRawPointer?, Int64) -> UnsafeMutableRawPointer?
    private typealias HidEvFloatFn = @convention(c) (UnsafeMutableRawPointer, Int32) -> Double

    private let lock = NSLock()
    private var iokitHandle: UnsafeMutableRawPointer?
    private var hidClient: UnsafeMutableRawPointer?
    private var svcEventFn: HidSvcEventFn?
    private var evFloatFn: HidEvFloatFn?
    private var tempSvcs: [UnsafeMutableRawPointer] = []
    private var initialized = false

    deinit {
        for svc in tempSvcs {
            Unmanaged<AnyObject>.fromOpaque(svc).release()
        }
        tempSvcs.removeAll()
        if let c = hidClient {
            Unmanaged<AnyObject>.fromOpaque(c).release()
            hidClient = nil
        }
        if let dl = iokitHandle {
            dlclose(dl)
            iokitHandle = nil
        }
    }

    private static func isSocDieSensor(_ prod: String) -> Bool {
        prod.contains("tdie")
            || prod.contains("SOC MTR Temp Sensor")
            || prod.contains("pACC MTR Temp Sensor")
            || prod.contains("eACC MTR Temp Sensor")
            || prod.contains("GPU MTR Temp Sensor")
            || prod.contains("ANE MTR Temp Sensor")
    }

    private func ensureInitLocked() {
        guard !initialized else { return }
        initialized = true
        guard let dl = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_LOCAL) else {
            return
        }
        guard let pCreate = dlsym(dl, "IOHIDEventSystemClientCreate"),
              let pMatch = dlsym(dl, "IOHIDEventSystemClientSetMatching"),
              let pSvcs = dlsym(dl, "IOHIDEventSystemClientCopyServices"),
              let pProp = dlsym(dl, "IOHIDServiceClientCopyProperty"),
              let pEvent = dlsym(dl, "IOHIDServiceClientCopyEvent"),
              let pFloat = dlsym(dl, "IOHIDEventGetFloatValue") else {
            dlclose(dl)
            return
        }
        let fCreate = unsafeBitCast(pCreate, to: HidCreateFn.self)
        let fMatch = unsafeBitCast(pMatch, to: HidSetMatchFn.self)
        let fSvcs = unsafeBitCast(pSvcs, to: HidCopySvcsFn.self)
        let fProp = unsafeBitCast(pProp, to: HidSvcPropFn.self)
        let fEvent = unsafeBitCast(pEvent, to: HidSvcEventFn.self)
        let fFloat = unsafeBitCast(pFloat, to: HidEvFloatFn.self)

        guard let client = fCreate(kCFAllocatorDefault) else {
            dlclose(dl)
            return
        }
        let matchDict: CFDictionary = [
            "PrimaryUsagePage": 0xFF00,
            "PrimaryUsage": 5
        ] as CFDictionary
        fMatch(client, matchDict)

        guard let svcsRef = fSvcs(client) else {
            Unmanaged<AnyObject>.fromOpaque(client).release()
            dlclose(dl)
            return
        }
        let svcs = svcsRef.takeRetainedValue()
        let count = CFArrayGetCount(svcs)
        var kept: [UnsafeMutableRawPointer] = []
        for idx in 0..<count where kept.count < 32 {
            guard let raw = CFArrayGetValueAtIndex(svcs, idx) else { continue }
            let svc = UnsafeMutableRawPointer(mutating: raw)
            if let propRef = fProp(svc, "Product" as CFString) {
                let prop = propRef.takeRetainedValue()
                if let name = prop as? String, Self.isSocDieSensor(name) {
                    _ = Unmanaged<AnyObject>.fromOpaque(svc).retain()
                    kept.append(svc)
                }
            }
        }
        if kept.isEmpty {
            Unmanaged<AnyObject>.fromOpaque(client).release()
            dlclose(dl)
            return
        }
        iokitHandle = dl
        hidClient = client
        svcEventFn = fEvent
        evFloatFn = fFloat
        tempSvcs = kept
    }

    func readMeanCelsius() -> Double? {
        lock.lock()
        defer { lock.unlock() }
        ensureInitLocked()
        guard let fEvent = svcEventFn, let fFloat = evFloatFn, !tempSvcs.isEmpty else {
            return nil
        }
        var sum = 0.0
        var cnt = 0
        for svc in tempSvcs {
            guard let ev = fEvent(svc, 15, nil, 0) else { continue }
            let t = fFloat(ev, 15 << 16)
            Unmanaged<AnyObject>.fromOpaque(ev).release()
            if t > 10.0 && t < 130.0 {
                sum += t
                cnt += 1
            }
        }
        return cnt > 0 ? sum / Double(cnt) : nil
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
    @ObservationIgnored nonisolated(unsafe) private var subChannels: CFMutableDictionary?
    @ObservationIgnored nonisolated(unsafe) private var prevSample: CFDictionary?
    @ObservationIgnored private var prevUptimeNs: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var timer: Timer?
    @ObservationIgnored private var createSamplesFn: CreateSamplesFn?
    @ObservationIgnored private var createDeltaFn: CreateDeltaFn?
    @ObservationIgnored private var iterateFn: IterateFn?
    @ObservationIgnored private var getNameFn: GetStrFn?
    @ObservationIgnored private var getUnitFn: GetStrFn?
    @ObservationIgnored private var getSimpleFn: GetSimpleFn?
    @ObservationIgnored private let dieTempReader = DieTempReader()
    @ObservationIgnored private var latestSocTempC: Double? = nil
    @ObservationIgnored private var pollGeneration: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var tempPollTask: Task<Void, Never>?

    private init() {}

    deinit {
        timer?.invalidate()
        timer = nil
        tempPollTask?.cancel()
        tempPollTask = nil
        prevSample = nil
        subChannels = nil
        if let sub = subscription {
            Unmanaged<AnyObject>.fromOpaque(sub).release()
            subscription = nil
        }
        if let dl = dlHandle {
            dlclose(dl)
            dlHandle = nil
        }
    }

    nonisolated static func energyToWatts(rawValue: Int64, unit: String, dtSec: Double) -> Double {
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
        pollGeneration &+= 1
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sampleOnce()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        sampleOnce()
    }

    func stop() {
        pollGeneration &+= 1
        timer?.invalidate()
        timer = nil
        tempPollTask?.cancel()
        tempPollTask = nil
        prevSample = nil
        prevUptimeNs = 0
        latestSocTempC = nil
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
        let fSamples = unsafeBitCast(pSamp, to: CreateSamplesFn.self)
        let fDelta = unsafeBitCast(pDelta, to: CreateDeltaFn.self)
        let fIterate = unsafeBitCast(pIter, to: IterateFn.self)
        let fName = unsafeBitCast(pName, to: GetStrFn.self)
        let fUnit = unsafeBitCast(pUnit, to: GetStrFn.self)
        let fSimple = unsafeBitCast(pSimple, to: GetSimpleFn.self)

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
        createSamplesFn = fSamples
        createDeltaFn = fDelta
        iterateFn = fIterate
        getNameFn = fName
        getUnitFn = fUnit
        getSimpleFn = fSimple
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
        let nowNs = DispatchTime.now().uptimeNanoseconds

        if let prev = prevSample, prevUptimeNs > 0, nowNs > prevUptimeNs {
            let dt = Double(nowNs - prevUptimeNs) * 1e-9
            if dt >= 0.05, let deltaRef = createDeltaFn(prev, cur, nil) {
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
                    dramWatts: dramW,
                    socTempC: latestSocTempC
                )
            }
        }
        prevSample = cur
        prevUptimeNs = nowNs

        if tempPollTask == nil {
            let reader = dieTempReader
            let gen = pollGeneration
            tempPollTask = Task.detached(priority: .utility) { [weak self] in
                let temp = reader.readMeanCelsius()
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.pollGeneration == gen else { return }
                    self.tempPollTask = nil
                    guard self.timer != nil else { return }
                    self.latestSocTempC = temp
                    if self.snapshot.available {
                        self.snapshot.socTempC = temp
                    }
                }
            }
        }
    }
}
