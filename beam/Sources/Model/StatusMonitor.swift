// Event-driven live status monitoring for Beam: zero-subprocess checkout fingerprint, USB hotplug watcher,
// app activation / wake triggers, and a foreground-only 15 s heartbeat (skipped inside the XCTest host).
import AppKit
import Foundation
import IOKit
import SwiftUI

struct CheckoutQuickStamp: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        var exists: Bool
        var size: UInt64
        var mtimeSec: Int64
        var mtimeNsec: Int64
    }

    var entries: [Entry]

    static func capture(_ folder: URL) -> CheckoutQuickStamp {
        let paths = [
            "scripts/build_ipa_from_nsp.py",
            ".git/HEAD",
            ".git/index",
            ".git/logs/HEAD",
            "dm/gfx/nvn/dmsh_chain.h",
        ]
        return CheckoutQuickStamp(entries: paths.map { rel in
            var st = stat()
            let p = folder.appending(path: rel).path
            guard stat(p, &st) == 0 else {
                return Entry(exists: false, size: 0, mtimeSec: 0, mtimeNsec: 0)
            }
            return Entry(
                exists: true,
                size: UInt64(max(st.st_size, 0)),
                mtimeSec: Int64(st.st_mtimespec.tv_sec),
                mtimeNsec: Int64(st.st_mtimespec.tv_nsec)
            )
        })
    }
}

@MainActor final class USBDeviceWatcher {
    private final class CallbackBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable () -> Void)?
        init(_ handler: @escaping @Sendable () -> Void) { self.handler = handler }
        func fire() {
            let fn = lock.withLock { handler }
            fn?()
        }
        func clear() { lock.withLock { handler = nil } }
    }

    private final class PortHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var notifyPort: IONotificationPortRef?
        private var addedIter: io_iterator_t = 0
        private var removedIter: io_iterator_t = 0
        private var box: CallbackBox?

        var isRunning: Bool { lock.withLock { notifyPort != nil } }

        func start(onEvent: @escaping @Sendable () -> Void) {
            lock.withLock {
                guard notifyPort == nil else { return }
                guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
                let box = CallbackBox(onEvent)
                notifyPort = port
                self.box = box
                IONotificationPortSetDispatchQueue(port, .main)
                let ctx = Unmanaged.passUnretained(box).toOpaque()
                let callback: IOServiceMatchingCallback = { refcon, iterator in
                    USBDeviceWatcher.drain(iterator)
                    guard let refcon else { return }
                    let box = Unmanaged<CallbackBox>.fromOpaque(refcon).takeUnretainedValue()
                    box.fire()
                }
                if let matchAdd = IOServiceMatching("IOUSBHostDevice"),
                   IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, matchAdd, callback, ctx, &addedIter) == KERN_SUCCESS {
                    USBDeviceWatcher.drain(addedIter)
                }
                if let matchRem = IOServiceMatching("IOUSBHostDevice"),
                   IOServiceAddMatchingNotification(port, kIOTerminatedNotification, matchRem, callback, ctx, &removedIter) == KERN_SUCCESS {
                    USBDeviceWatcher.drain(removedIter)
                }
            }
        }

        func stop() {
            let oldBox: CallbackBox? = lock.withLock {
                box?.clear()
                if addedIter != 0 { IOObjectRelease(addedIter); addedIter = 0 }
                if removedIter != 0 { IOObjectRelease(removedIter); removedIter = 0 }
                if let port = notifyPort { IONotificationPortDestroy(port); notifyPort = nil }
                let b = box
                box = nil
                return b
            }
            if let oldBox {
                // Keep CallbackBox alive until any already-queued main-queue IOKit callback drains.
                DispatchQueue.main.async { _ = oldBox }
            }
        }

        deinit { stop() }
    }

    private let handle = PortHandle()
    private var debounceTask: Task<Void, Never>?
    private var onChange: (() -> Void)?

    func start(onChange: @escaping () -> Void) {
        guard !handle.isRunning else { return }
        self.onChange = onChange
        handle.start { [weak self] in
            Task { @MainActor [weak self] in self?.scheduleFire() }
        }
    }

    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        handle.stop()
        onChange = nil
    }

    private func scheduleFire() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.onChange?()
        }
    }

    private nonisolated static func drain(_ iter: io_iterator_t) {
        while case let svc = IOIteratorNext(iter), svc != 0 {
            IOObjectRelease(svc)
        }
    }
}

private struct StatusMonitorModifier: ViewModifier {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    @State private var active = NSApp.isActive
    @State private var usbWatcher = USBDeviceWatcher()

    private struct HeartbeatKey: Equatable {
        let welcomed: Bool
        let active: Bool
        let playing: Bool
    }

    private static var isRunningTests: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCInjectBundleInto"] != nil
    }

    func body(content: Content) -> some View {
        if Self.isRunningTests {
            content
        } else {
            content
                .onAppear {
                    usbWatcher.start {
                        guard settings.welcomed else { return }
                        Task { await library.refreshDevicePresence(force: true) }
                    }
                }
                .onDisappear {
                    usbWatcher.stop()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    active = true
                    guard settings.welcomed else { return }
                    Task { await library.refreshLiveStatuses(forceDevices: false) }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                    active = false
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                    guard settings.welcomed else { return }
                    Task { await library.refreshLiveStatuses(forceDevices: true) }
                }
                .task(id: HeartbeatKey(welcomed: settings.welcomed, active: active, playing: library.playing != nil)) {
                    guard settings.welcomed, active, library.playing == nil else { return }
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(15), tolerance: .seconds(3))
                        guard !Task.isCancelled, settings.welcomed, active, library.playing == nil else { break }
                        await library.heartbeatTick()
                    }
                }
        }
    }
}

extension View {
    func beamStatusMonitoring() -> some View {
        modifier(StatusMonitorModifier())
    }
}
