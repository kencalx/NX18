import Foundation
import Testing
@testable import NX_18_Beam

@Suite struct LiveStatusTests {
    @Test func parseDevicesReachabilityMatrix() {
        func makeDevice(id: String, pairing: String, tunnel: String, transport: String?) -> [String: Any] {
            var cp: [String: Any] = ["pairingState": pairing, "tunnelState": tunnel]
            if let transport { cp["transportType"] = transport }
            return [
                "identifier": id,
                "deviceProperties": ["name": id, "developerModeStatus": "enabled"],
                "hardwareProperties": ["platform": "iOS", "reality": "physical", "marketingName": "iPhone"],
                "connectionProperties": cp,
            ]
        }
        let result: [String: Any] = ["devices": [
            makeDevice(id: "wifi-idle", pairing: "paired", tunnel: "disconnected", transport: "localNetwork"),
            makeDevice(id: "usb-idle", pairing: "paired", tunnel: "disconnected", transport: "wired"),
            makeDevice(id: "wifi-up", pairing: "paired", tunnel: "connected", transport: "localNetwork"),
            makeDevice(id: "offline-unavail", pairing: "paired", tunnel: "unavailable", transport: "localNetwork"),
            makeDevice(id: "offline-notransport", pairing: "paired", tunnel: "disconnected", transport: nil),
            makeDevice(id: "unpaired-usb", pairing: "unpaired", tunnel: "disconnected", transport: "wired"),
        ]]
        let byID = Dictionary(uniqueKeysWithValues: DeviceCtl.parseDevices(result).map { ($0.id, $0) })

        #expect(byID["wifi-idle"]?.connected == true)
        #expect(byID["wifi-idle"]?.tunnelConnected == false)
        #expect(byID["wifi-idle"]?.transport == "localNetwork")

        #expect(byID["usb-idle"]?.connected == true)
        #expect(byID["usb-idle"]?.tunnelConnected == false)
        #expect(byID["usb-idle"]?.transport == "wired")

        #expect(byID["wifi-up"]?.connected == true)
        #expect(byID["wifi-up"]?.tunnelConnected == true)
        #expect(byID["wifi-up"]?.transport == "localNetwork")

        #expect(byID["offline-unavail"]?.connected == false)
        #expect(byID["offline-unavail"]?.tunnelConnected == false)

        #expect(byID["offline-notransport"]?.connected == false)
        #expect(byID["offline-notransport"]?.tunnelConnected == false)
        #expect(byID["offline-notransport"]?.transport == nil)

        #expect(byID["unpaired-usb"]?.connected == false)
        #expect(byID["unpaired-usb"]?.tunnelConnected == false)
    }

    @MainActor @Test func refreshDevicePresenceThrottleForceAndSingleFlight() async {
        let dir = FileManager.default.temporaryDirectory.appending(path: "beam-live-\(UUID().uuidString)")
        let suite = "org.nx18.beam.test.live.\(UUID().uuidString)"
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let settings = BeamSettings(defaults: UserDefaults(suiteName: suite)!)
        let lib = Library(settings: settings, folder: dir)

        let phone = DeviceInfo(id: "dev-1", name: "Phone", model: "iPhone", platform: "iOS", osVersion: "27.0",
                               udid: "U1", paired: true, connected: true, developerMode: true, physical: true,
                               transport: "localNetwork", tunnelConnected: false)
        let calls = CounterBox()

        await lib.refreshDevicePresence(force: false, minAge: 60, fetchDevices: {
            calls.increment()
            return [phone]
        }, fetchApps: nil)
        #expect(calls.value == 1)
        #expect(lib.devices == [phone])
        #expect(lib.lastError == nil)

        // Throttled within minAge
        await lib.refreshDevicePresence(force: false, minAge: 60, fetchDevices: {
            calls.increment()
            return []
        }, fetchApps: nil)
        #expect(calls.value == 1)
        #expect(lib.devices == [phone])

        // Force bypasses minAge
        await lib.refreshDevicePresence(force: true, minAge: 60, fetchDevices: {
            calls.increment()
            return [phone]
        }, fetchApps: nil)
        #expect(calls.value == 2)

        // Two concurrent non-forced calls coalesce to 1 fetch
        let beforeCoalesce = calls.value
        let gate = AsyncStream<Void>.makeStream()
        let t1 = Task {
            await lib.refreshDevicePresence(force: true, minAge: 60, fetchDevices: {
                calls.increment()
                for await _ in gate.stream { break }
                return [phone]
            }, fetchApps: nil)
        }
        // Yield so t1 creates devicePresenceTask
        await Task.yield()
        let t2 = Task {
            await lib.refreshDevicePresence(force: false, minAge: 60, fetchDevices: {
                calls.increment()
                return [phone]
            }, fetchApps: nil)
        }
        await Task.yield()
        gate.continuation.yield(())
        gate.continuation.finish()
        await t1.value
        await t2.value
        #expect(calls.value == beforeCoalesce + 1)

        // Quiet failure leaves lastError nil and preserves previous devices
        await lib.refreshDevicePresence(force: true, minAge: 0, fetchDevices: {
            throw DeviceError.failed("transient")
        }, fetchApps: nil)
        #expect(lib.lastError == nil)
        #expect(lib.devices == [phone])
    }

    @MainActor @Test func markDeviceConnectedUpdatesInPlace() {
        let dir = FileManager.default.temporaryDirectory.appending(path: "beam-mark-\(UUID().uuidString)")
        let suite = "org.nx18.beam.test.mark.\(UUID().uuidString)"
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let settings = BeamSettings(defaults: UserDefaults(suiteName: suite)!)
        let lib = Library(settings: settings, folder: dir)

        lib.devices = [DeviceInfo(id: "dev-1", name: "Phone", model: "iPhone", platform: "iOS", osVersion: "27.0",
                                  udid: "U1", paired: true, connected: false, developerMode: true, physical: true,
                                  transport: "localNetwork", tunnelConnected: true)]
        let rev0 = lib.statusRevision
        lib.markDeviceConnected("dev-1", connected: true)
        #expect(lib.devices[0].connected == true)
        #expect(lib.statusRevision > rev0)

        let rev1 = lib.statusRevision
        lib.markDeviceConnected("dev-1", connected: false)
        #expect(lib.devices[0].connected == false)
        #expect(lib.devices[0].tunnelConnected == false)
        #expect(lib.statusRevision > rev1)
    }

    @MainActor @Test func checkoutQuickStampDetectsGitAndChainChanges() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "beam-stamp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appending(path: "scripts"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appending(path: ".git/logs"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appending(path: "dm/gfx/nvn"), withIntermediateDirectories: true)

        try Data("print('ok')\n".utf8).write(to: root.appending(path: "scripts/build_ipa_from_nsp.py"))
        try Data("ref: refs/heads/main\n".utf8).write(to: root.appending(path: ".git/HEAD"))
        try Data("idx".utf8).write(to: root.appending(path: ".git/index"))
        try Data("log".utf8).write(to: root.appending(path: ".git/logs/HEAD"))
        try Data("#define DMSH_CHAIN 1\n".utf8).write(to: root.appending(path: "dm/gfx/nvn/dmsh_chain.h"))

        let s0 = CheckoutQuickStamp.capture(root)
        let s1 = CheckoutQuickStamp.capture(root)
        #expect(s0 == s1)

        try Data("ref: refs/heads/feature-branch\n".utf8).write(to: root.appending(path: ".git/HEAD"))
        let s2 = CheckoutQuickStamp.capture(root)
        #expect(s2 != s1)

        try Data("#define DMSH_CHAIN 200\n".utf8).write(to: root.appending(path: "dm/gfx/nvn/dmsh_chain.h"))
        let s3 = CheckoutQuickStamp.capture(root)
        #expect(s3 != s2)

        let suite = "org.nx18.beam.test.stamp.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let defaults = UserDefaults(suiteName: suite)!
        let settings = BeamSettings(defaults: defaults)
        settings.nx18Folder = root
        let lib = Library(settings: settings, folder: root.appending(path: "lib"))

        #expect(lib.checkoutStampChanged() == true)
        #expect(lib.checkoutStampChanged() == false)

        try Data("ref: refs/heads/other\n".utf8).write(to: root.appending(path: ".git/HEAD"))
        #expect(lib.checkoutStampChanged() == true)
        #expect(lib.checkoutStampChanged() == false)
    }

    @MainActor @Test func statusRevisionAndJobFinishedHooks() {
        let dir = FileManager.default.temporaryDirectory.appending(path: "beam-hooks-\(UUID().uuidString)")
        let suite = "org.nx18.beam.test.hooks.\(UUID().uuidString)"
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let settings = BeamSettings(defaults: UserDefaults(suiteName: suite)!)
        let lib = Library(settings: settings, folder: dir)

        let rev0 = lib.statusRevision
        #expect(lib.lastJobFinishedAt == nil)
        let now = Date(timeIntervalSince1970: 1_800_000_123)
        lib.noteJobFinished(now: now)
        #expect(lib.statusRevision == rev0 &+ 1)
        #expect(lib.statusClock == now)
        #expect(lib.lastJobFinishedAt == now)
    }
}

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int { lock.withLock { _value } }
    func increment() { lock.withLock { _value += 1 } }
}
