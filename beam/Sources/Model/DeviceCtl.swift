// iPhones and iPads through Xcode's devicectl (beam-design §4.4): the paired devices, the apps on one, install, remove, launch, and a save copied off or back.
// Every command's result is read from its --json-output file; the fields read are the stable ones (identifier, deviceProperties, hardwareProperties, connectionProperties)
import Foundation

/// A command-line tool's run: its exit code and output (a small helper for xcrun, xcodebuild, security)
enum Tool {
    struct Result: Sendable { var code: Int32; var out: String; var err: String }
    /// `log`: the output is written there, through `logFilter` when one is given (the player's signing details out of xcodebuild.log, XcodeSigning.redacted).
    /// While a game plays from Beam the tool runs at background priority, and one already running moves there when a game starts (BuildPriority): an Install's
    /// xcodebuild signing, codesign and devicectl leave the game the performance cores, as a build does (code check 2026-11-28 #31)
    static func run(_ exe: String, _ args: [String], directory: URL? = nil, environment: [String: String]? = nil,
                    log: URL? = nil, logFilter: (@Sendable (String) -> String)? = nil,
                    onStdoutChunk: (@Sendable (Data) -> Void)? = nil) async throws -> Result {
        let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
        if let directory { p.currentDirectoryURL = directory }
        if let environment { p.environment = environment }
        p.qualityOfService = .userInitiated
        let o = Pipe(), e = Pipe(); p.standardOutput = o; p.standardError = e; p.standardInput = FileHandle.nullDevice
        let outHandle = o.fileHandleForReading
        let errHandle = e.fileHandleForReading
        let outTask = Task.detached { () -> Data in
            guard let onStdoutChunk else { return outHandle.readDataToEndOfFile() }
            var acc = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            let fd = outHandle.fileDescriptor
            while true {
                let n = buf.withUnsafeMutableBytes { ptr -> Int in
                    guard let base = ptr.baseAddress else { return 0 }
                    return Darwin.read(fd, base, ptr.count)
                }
                if n > 0 {
                    let chunk = Data(buf[0..<n])
                    acc.append(chunk)
                    onStdoutChunk(chunk)
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            return withExtendedLifetime(outHandle) { acc }
        }
        let errTask = Task.detached { errHandle.readDataToEndOfFile() }
        let box = ProcessBox(p)
        let code: Int32
        do {
            code = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { c in
                    p.terminationHandler = { BuildPriority.running.remove($0.processIdentifier); c.resume(returning: $0.terminationStatus) }
                    do { if try box.start() { BuildPriority.started(p.processIdentifier); return }; throw CancellationError() }   // cancelled before it started: it never runs
                    catch { p.terminationHandler = nil; try? o.fileHandleForWriting.close(); try? e.fileHandleForWriting.close(); c.resume(throwing: error) }
                }
            } onCancel: { box.terminate() }
        } catch {
            _ = await outTask.value
            _ = await errTask.value
            throw error
        }
        let out = String(decoding: await outTask.value, as: UTF8.self), err = String(decoding: await errTask.value, as: UTF8.self)
        if let log { try? (logFilter ?? { $0 })(out + err).write(to: log, atomically: true, encoding: .utf8) }
        return Result(code: code, out: out, err: err)
    }

    /// A short tool run with `input` on its standard input (a password, which then is never on a command line), in a session of its own: with no controlling
    /// terminal, a tool that asks for a password reads it from its standard input, never from a terminal Beam was started from (posix_spawn, POSIX_SPAWN_SETSID)
    static func run(_ exe: String, _ args: [String], input: Data) async throws -> Result {
        try await Task.detached(priority: .utility) { () throws -> Result in
            var i: [Int32] = [-1, -1], o: [Int32] = [-1, -1], e: [Int32] = [-1, -1]
            guard pipe(&i) == 0, pipe(&o) == 0, pipe(&e) == 0 else { for f in i + o + e where f >= 0 { close(f) }; throw POSIXError(.EMFILE) }
            var fa: posix_spawn_file_actions_t? = nil, attr: posix_spawnattr_t? = nil
            posix_spawn_file_actions_init(&fa); posix_spawnattr_init(&attr)
            defer { posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&attr) }
            posix_spawn_file_actions_adddup2(&fa, i[0], 0); posix_spawn_file_actions_adddup2(&fa, o[1], 1); posix_spawn_file_actions_adddup2(&fa, e[1], 2)
            posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))   // a new session; no other descriptor of Beam's goes to the tool
            let argv: [UnsafeMutablePointer<CChar>?] = ([exe] + args).map { strdup($0) } + [nil]
            defer { for a in argv { free(a) } }
            var pid: pid_t = 0
            let st = posix_spawn(&pid, exe, &fa, &attr, argv, environ)
            close(i[0]); close(o[1]); close(e[1])
            guard st == 0 else { close(i[1]); close(o[0]); close(e[0]); throw POSIXError(POSIXErrorCode(rawValue: st) ?? .EIO) }
            let out = FileHandle(fileDescriptor: o[0], closeOnDealloc: true), err = FileHandle(fileDescriptor: e[0], closeOnDealloc: true)
            let errTask = Task.detached { err.readDataToEndOfFile() }
            _ = fcntl(i[1], F_SETNOSIGPIPE, 1)   // a tool that exits before reading all of it: an error from write, never a SIGPIPE to Beam
            let w = FileHandle(fileDescriptor: i[1], closeOnDealloc: true)
            try? w.write(contentsOf: input); try? w.close()
            let outData = out.readDataToEndOfFile()
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            let code = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
            return Result(code: code, out: String(decoding: outData, as: UTF8.self), err: String(decoding: await errTask.value, as: UTF8.self))
        }.value
    }
}

/// Prevents macOS App Nap and background I/O throttling while Beam drives builds, signing, or device transfers.
enum BuildActivity {
    static func withActivity<T>(_ reason: String, isolation: isolated (any Actor)? = #isolation, operation: () async throws -> T) async rethrows -> T {
        let token = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: reason)
        defer { ProcessInfo.processInfo.endActivity(token) }
        return try await operation()
    }
}

struct DeviceInfo: Identifiable, Sendable, Equatable, Hashable, Codable {
    var id: String                 // devicectl's identifier (CoreDevice UUID)
    var name: String
    var model: String              // "iPhone 18 Pro Max"
    var platform: String           // "iOS"
    var osVersion: String?
    var udid: String?
    var paired: Bool
    var connected: Bool            // reachable for on-demand installs: tunnel up, or paired with active transport and not unavailable
    var developerMode: Bool?
    var physical: Bool
    var productType: String? = nil // the model identifier, "iPad16,3" (hardwareProperties.productType): which GPU an iPad has (IPadGPU)
    var transport: String? = nil   // "wired" or "localNetwork" (connectionProperties.transportType)
    var tunnelConnected: Bool = false // true only when connectionProperties.tunnelState == "connected"
    var isIPad: Bool { model.hasPrefix("iPad") }

    init(id: String, name: String, model: String, platform: String, osVersion: String? = nil, udid: String? = nil,
         paired: Bool, connected: Bool, developerMode: Bool? = nil, physical: Bool, productType: String? = nil,
         transport: String? = nil, tunnelConnected: Bool = false) {
        self.id = id; self.name = name; self.model = model; self.platform = platform; self.osVersion = osVersion
        self.udid = udid; self.paired = paired; self.connected = connected; self.developerMode = developerMode
        self.physical = physical; self.productType = productType; self.transport = transport; self.tunnelConnected = tunnelConnected
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        model = try c.decode(String.self, forKey: .model)
        platform = try c.decode(String.self, forKey: .platform)
        osVersion = try c.decodeIfPresent(String.self, forKey: .osVersion)
        udid = try c.decodeIfPresent(String.self, forKey: .udid)
        paired = try c.decode(Bool.self, forKey: .paired)
        connected = try c.decode(Bool.self, forKey: .connected)
        developerMode = try c.decodeIfPresent(Bool.self, forKey: .developerMode)
        physical = try c.decode(Bool.self, forKey: .physical)
        productType = try c.decodeIfPresent(String.self, forKey: .productType)
        transport = try c.decodeIfPresent(String.self, forKey: .transport)
        tunnelConnected = try c.decodeIfPresent(Bool.self, forKey: .tunnelConnected) ?? false
    }
}

struct DeviceApp: Sendable, Equatable, Codable {
    var bundleID: String
    var name: String?
    var version: String?
    var byDeveloper: Bool          // signed for development (a sideloaded app: it counts against a free account's 3)
    /// The title ID an NX 18 or NX Play app carries in its bundle ID (16 hex digits as one component: org.nx18.<title ID>, org.nx18.<team>.<title ID>)
    var titleID: String? {
        bundleID.split(separator: ".").last(where: { $0.count == 16 && $0.allSatisfy(\.isHexDigit) }).map { $0.uppercased() }
    }
}

/// Incremental byte-level parser for CoreDevice `devicectl` stdout progress tokens (`"1%... 2%... Complete!\n"`).
/// Keeps at most 9 bytes of rolling tail state so tokens split across arbitrary `read(2)` boundaries reassemble cleanly in O(1) memory.
struct DeviceCtlProgressParser: Sendable {
    private(set) var lastPercent: Int = -1
    private var rawTail: [UInt8] = []
    private var hasSentinel = false

    private static let percentDots: [UInt8] = [0x25, 0x2E, 0x2E, 0x2E]   // "%..."
    private static let completeToken: [UInt8] = Array("Complete!".utf8)  // 9 bytes

    init() {}

    private static func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
    private static func isWord(_ b: UInt8) -> Bool {
        isDigit(b) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F
    }
    private static func sentinel(for b: UInt8) -> UInt8 {
        if isDigit(b) { return 0x30 }   // '0'
        if isWord(b) { return 0x61 }    // 'a'
        return 0x20                     // ' '
    }

    mutating func consume(_ chunk: Data) -> [Double] {
        guard !chunk.isEmpty else { return [] }
        var buf = rawTail
        buf.append(contentsOf: chunk)
        let startOffset = hasSentinel ? 1 : 0
        var out: [Double] = []
        var i = startOffset
        var keepFrom: Int? = nil

        while i < buf.count {
            let b = buf[i]
            if Self.isDigit(b), (i == 0 || !Self.isDigit(buf[i - 1])) {
                var j = i
                while j < buf.count && Self.isDigit(buf[j]) { j += 1 }
                let digitCount = j - i
                if digitCount > 3 {
                    i = j
                    continue
                }
                let avail = buf.count - j
                if avail < 4 {
                    if avail == 0 || Array(buf[j..<buf.count]) == Array(Self.percentDots[0..<avail]) {
                        keepFrom = i
                        break
                    }
                    i = j
                    continue
                }
                if buf[j] == 0x25 && buf[j + 1] == 0x2E && buf[j + 2] == 0x2E && buf[j + 3] == 0x2E {
                    var val = 0
                    for k in i..<j { val = val * 10 + Int(buf[k] - 0x30) }
                    let clamped = min(max(val, 0), 99)
                    if clamped > lastPercent {
                        lastPercent = clamped
                        out.append(Double(clamped) / 100.0)
                    }
                    i = j + 4
                    continue
                }
                i = j
                continue
            }

            if b == 0x43, (i == 0 || !Self.isWord(buf[i - 1])) {   // 'C'
                let avail = buf.count - i
                if avail < Self.completeToken.count {
                    if Array(buf[i..<buf.count]) == Array(Self.completeToken[0..<avail]) {
                        keepFrom = i
                        break
                    }
                } else if Array(buf[i..<(i + Self.completeToken.count)]) == Self.completeToken {
                    if 99 > lastPercent {
                        lastPercent = 99
                        out.append(0.99)
                    }
                    i += Self.completeToken.count
                    continue
                }
            }
            i += 1
        }

        if let k = keepFrom {
            if k == 0 {
                rawTail = buf
                hasSentinel = false
            } else {
                rawTail = [Self.sentinel(for: buf[k - 1])] + Array(buf[k..<buf.count])
                hasSentinel = true
            }
        } else if let last = buf.last {
            rawTail = [Self.sentinel(for: last)]
            hasSentinel = true
        }
        return out
    }

    static func stripProgressText(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: #"(?<!\d)\d{1,3}%\.\.\.[ \t]*"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\bComplete![ \t]*"#, with: "", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum DeviceCtl {
    static let xcrun = "/usr/bin/xcrun"

    struct Invocation: Sendable, Equatable {
        var executable: String
        var prefixArgs: [String]
        static let xcrunFallback = Invocation(executable: DeviceCtl.xcrun, prefixArgs: ["devicectl"])
    }

    private static func runXcodeSelectPrintPath() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        p.arguments = ["-p"]
        let o = Pipe()
        p.standardOutput = o
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = o.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    /// Resolves CoreDevice's native `devicectl` binary directly when its `CFBundleVersion` matches the active Xcode wrapper's `EXPECTED_VERSION`;
    /// falls back to `/usr/bin/xcrun devicectl` on any mismatch, unreadable metadata, or missing binary.
    static func resolveInvocation(environment: [String: String] = ProcessInfo.processInfo.environment,
                                  xcodeSelectLink: String = "/var/db/xcode_select_link",
                                  coreDeviceDir: String = "/Library/Developer/PrivateFrameworks/CoreDevice.framework/Versions/A",
                                  fileManager: FileManager = .default,
                                  fallbackDeveloperDir: (() -> String?)? = nil) -> Invocation {
        let devDir: String?
        if let envDir = environment["DEVELOPER_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envDir.isEmpty {
            devDir = envDir
        } else if let target = try? fileManager.destinationOfSymbolicLink(atPath: xcodeSelectLink), !target.isEmpty {
            if target.hasPrefix("/") {
                devDir = target
            } else {
                devDir = URL(fileURLWithPath: xcodeSelectLink).deletingLastPathComponent().appending(path: target).standardizedFileURL.path
            }
        } else {
            devDir = fallbackDeveloperDir?()
        }
        guard let devDir, !devDir.isEmpty else { return .xcrunFallback }
        let wrapperPath = URL(fileURLWithPath: devDir).appending(path: "usr/bin/devicectl").path
        guard let wrapper = try? String(contentsOfFile: wrapperPath, encoding: .utf8),
              let range = wrapper.range(of: #"EXPECTED_VERSION="([^"]+)""#, options: .regularExpression) else {
            return .xcrunFallback
        }
        let expected = String(wrapper[range]).replacingOccurrences(of: "EXPECTED_VERSION=\"", with: "").dropLast()
        let plistPath = URL(fileURLWithPath: coreDeviceDir).appending(path: "Resources/Info.plist").path
        guard let plistData = try? Data(contentsOf: URL(fileURLWithPath: plistPath)),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let actual = plist["CFBundleVersion"] as? String,
              actual == String(expected) else {
            return .xcrunFallback
        }
        let binPath = URL(fileURLWithPath: coreDeviceDir).appending(path: "Resources/bin/devicectl").path
        guard fileManager.isExecutableFile(atPath: binPath) else { return .xcrunFallback }
        return Invocation(executable: binPath, prefixArgs: [])
    }

    private static let invocationLock = NSLock()
    private nonisolated(unsafe) static var cachedInvocationState: (devDir: String?, checkedAt: Date, invocation: Invocation)?

    private static func currentInvocation() -> Invocation {
        let devDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
        let now = Date()
        if let cached = invocationLock.withLock({ cachedInvocationState }),
           cached.devDir == devDir,
           now.timeIntervalSince(cached.checkedAt) < 60,
           FileManager.default.isExecutableFile(atPath: cached.invocation.executable) {
            return cached.invocation
        }
        let resolved = resolveInvocation(fallbackDeveloperDir: { runXcodeSelectPrintPath() })
        invocationLock.withLock { cachedInvocationState = (devDir, now, resolved) }
        return resolved
    }

    static func failureMessage(jsonObject: [String: Any], stdout: String, stderr: String) -> String {
        if let m = message(jsonObject)?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty { return m }
        let errClean = DeviceCtlProgressParser.stripProgressText(stderr)
        if !errClean.isEmpty { return errClean }
        return DeviceCtlProgressParser.stripProgressText(stdout)
    }

    /// devicectl's --json-output of one command: (its result object, the run). Throws when the command fails, with devicectl's own message.
    /// When `progress` is provided, omits `--quiet` so `devicectl` streams `N%... ` progress tokens on stdout while writing JSON to `out`.
    static func json(_ args: [String], progress: (@Sendable (Double) -> Void)? = nil) async throws -> [String: Any] {
        let out = FileManager.default.temporaryDirectory.appending(path: "beam-devicectl-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: out) }
        let inv = currentInvocation()
        var fullArgs = inv.prefixArgs + args + ["--json-output", out.path]
        let onChunk: (@Sendable (Data) -> Void)?
        if let progress {
            let parserBox = LockedValue(DeviceCtlProgressParser())
            onChunk = { chunk in
                let updates = parserBox.withValue { $0.consume(chunk) }
                for f in updates { progress(f) }
            }
        } else {
            fullArgs.append("--quiet")
            onChunk = nil
        }
        let r = try await Tool.run(inv.executable, fullArgs, onStdoutChunk: onChunk)
        let obj = (try? JSONSerialization.jsonObject(with: Data(contentsOf: out))) as? [String: Any] ?? [:]
        if r.code != 0 { throw DeviceError.failed(failureMessage(jsonObject: obj, stdout: r.out, stderr: r.err)) }
        return obj["result"] as? [String: Any] ?? [:]
    }
    private static func message(_ obj: [String: Any]) -> String? {
        let e = (obj["error"] as? [String: Any]) ?? ((obj["info"] as? [String: Any])?["error"] as? [String: Any])
        return (e?["userInfo"] as? [String: Any]).flatMap { ($0["NSLocalizedDescription"] as? [String: Any])?["string"] as? String } ?? e?["localizedDescription"] as? String
    }

    static func parseDevices(_ result: [String: Any]) -> [DeviceInfo] {
        (result["devices"] as? [[String: Any]] ?? []).compactMap { d in
            let hw = d["hardwareProperties"] as? [String: Any] ?? [:], dp = d["deviceProperties"] as? [String: Any] ?? [:], cp = d["connectionProperties"] as? [String: Any] ?? [:]
            guard let id = d["identifier"] as? String, (hw["platform"] as? String) == "iOS" else { return nil }   // iPhone and iPad (iPadOS reports iOS)
            let paired = (cp["pairingState"] as? String) == "paired"
            let tunnelState = cp["tunnelState"] as? String
            let tunnelConnected = tunnelState == "connected"
            let transport = (cp["transportType"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let connected = tunnelConnected || (paired && transport != nil && tunnelState != "unavailable")
            return DeviceInfo(id: id, name: dp["name"] as? String ?? hw["marketingName"] as? String ?? "Device", model: hw["marketingName"] as? String ?? hw["deviceType"] as? String ?? "",
                              platform: "iOS", osVersion: dp["osVersionNumber"] as? String, udid: hw["udid"] as? String,
                              paired: paired, connected: connected,
                              developerMode: (dp["developerModeStatus"] as? String).map { $0 == "enabled" }, physical: (hw["reality"] as? String) == "physical",
                              productType: hw["productType"] as? String, transport: transport, tunnelConnected: tunnelConnected)
        }
    }
    static func parseApps(_ result: [String: Any]) -> [DeviceApp] {
        (result["apps"] as? [[String: Any]] ?? []).compactMap { a in
            guard let id = a["bundleIdentifier"] as? String else { return nil }
            return DeviceApp(bundleID: id, name: a["name"] as? String, version: a["version"] as? String, byDeveloper: a["builtByDeveloper"] as? Bool ?? false)
        }
    }
    /// Parses `devicectl device info files` JSON output into `[basename: byteSize]`, skipping directories.
    static func parseFileSizes(_ result: [String: Any]) -> [String: Int64] {
        var out: [String: Int64] = [:]
        for f in result["files"] as? [[String: Any]] ?? [] {
            let res = f["resources"] as? [String: Any]
            let isDir = (f["isDirectory"] as? Bool) ?? (res?["isDirectory"] as? Bool) ?? false
            if isDir { continue }
            let rawName = (f["name"] as? String) ?? (f["relativePath"] as? String)
            guard let rawName, !rawName.isEmpty else { continue }
            let name = URL(fileURLWithPath: rawName).lastPathComponent
            let sizeVal = f["size"] ?? f["fileSize"] ?? res?["size"] ?? res?["fileSize"]
            guard let num = sizeVal as? NSNumber else { continue }
            out[name] = num.int64Value
        }
        return out
    }

    /// The paired iPhones and iPads (simulators left out: they cannot run a game's code)
    static func devices() async throws -> [DeviceInfo] { parseDevices(try await json(["list", "devices"])).filter(\.physical) }
    static func apps(on device: String) async throws -> [DeviceApp] {
        parseApps(try await json(["device", "info", "apps", "--device", device, "--include-removable-apps", "--no-include-default-apps"]))
    }
    /// Returns true only when a `devicectl device info files` error reports a missing directory/path rather than a missing device, app, domain, or transport error.
    static func isMissingDirectoryError(_ msg: String) -> Bool {
        let lower = msg.lowercased()
        let connectivity = ["not connected", "offline", "tunnel", "timed out", "locked", "unpaired", "unreachable"]
        if connectivity.contains(where: { lower.contains($0) }) { return false }
        if lower.range(of: #"\b(device|application|bundle)\b"#, options: .regularExpression) != nil { return false }
        if lower.range(of: #"\bdomain=nscocoaerrordomain\b"#, options: .regularExpression) != nil,
           lower.range(of: #"\bcode=(4|260)\b"#, options: .regularExpression) != nil {
            return true
        }
        if lower.range(of: #"\bdomain\b"#, options: .regularExpression) != nil { return false }
        if ["does not exist", "no such file", "doesn't exist", "could not find subdirectory"].contains(where: { lower.contains($0) }) {
            return true
        }
        return lower.range(of: #"\bcode=(4|260)\b"#, options: .regularExpression) != nil
    }
    /// Lists direct children (name -> byte size) inside an app container subdirectory; returns `[:]` if the directory does not exist yet.
    static func listFiles(of bundleID: String, on device: String, subdirectory: String) async throws -> [String: Int64] {
        do {
            return parseFileSizes(try await json(["device", "info", "files", "--device", device, "--domain-type", "appDataContainer",
                                                  "--domain-identifier", bundleID, "--subdirectory", subdirectory, "--no-recurse"]))
        } catch DeviceError.failed(let msg) {
            if isMissingDirectoryError(msg) { return [:] }
            throw DeviceError.failed(msg)
        }
    }
    static func copyFromContainer(of bundleID: String, on device: String, source: String, to destination: URL) async throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try await json(["device", "copy", "from", "--device", device, "--domain-type", "appDataContainer", "--domain-identifier", bundleID,
                            "--source", source, "--destination", destination.path])
    }
    static func install(_ app: URL, on device: String, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        _ = try await json(["device", "install", "app", "--device", device, app.path], progress: progress)
    }
    static func uninstall(_ bundleID: String, on device: String) async throws { _ = try await json(["device", "uninstall", "app", "--device", device, bundleID]) }
    static func launch(_ bundleID: String, on device: String) async throws { _ = try await json(["device", "process", "launch", "--device", device, "--terminate-existing", bundleID]) }

    /// The app's save folder (Documents/save) copied off the device into `folder` (a development-signed app's data container only)
    static func copySave(of bundleID: String, on device: String, to folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try await json(["device", "copy", "from", "--device", device, "--domain-type", "appDataContainer", "--domain-identifier", bundleID,
                            "--source", "Documents/save", "--destination", folder.path])
    }
    /// A file copied into the app's Documents folder (My files: Documents/Companion/<name>, or RomFS parts)
    static func copyFile(_ file: URL, of bundleID: String, on device: String, to destination: String, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        _ = try await json(["device", "copy", "to", "--device", device, "--domain-type", "appDataContainer", "--domain-identifier", bundleID,
                            "--source", file.path, "--destination", destination], progress: progress)
    }
    /// A save folder copied back into the app's Documents/save, merging into what is there (never --remove-existing-content: it empties the whole container, docs/reference/packing.md)
    static func restoreSave(_ folder: URL, of bundleID: String, on device: String) async throws {
        _ = try await json(["device", "copy", "to", "--device", device, "--domain-type", "appDataContainer", "--domain-identifier", bundleID,
                            "--source", folder.path, "--destination", "Documents/save"])
    }
}

enum DeviceError: LocalizedError, Equatable {
    case failed(String), developerModeOff(String), notConnected(String), noTeam, signing(String), noApp
    var errorDescription: String? {
        switch self {
        case .failed(let m): m.isEmpty ? "The device did not answer." : m
        case .developerModeOff(let n): "Developer Mode is off on \(n). Turn it on in Settings > Privacy & Security > Developer Mode, then restart the device."
        case .notConnected(let n): "\(n) is not reachable. Connect it with a cable, or unlock it on the same network as this Mac."
        case .noTeam: "No Apple account in Xcode. Add one in Xcode > Settings > Apple Accounts. Beam never asks for your password."
        case .signing(let m): m
        case .noApp: "The signed app was not found after the build."
        }
    }
}
