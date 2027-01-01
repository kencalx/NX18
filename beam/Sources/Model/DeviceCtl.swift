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
                    onStdoutChunk: (@Sendable (Data) -> Void)? = nil,
                    usePTYForProgress: Bool = false,
                    onSpawn: (@Sendable (pid_t) -> Void)? = nil) async throws -> Result {
        let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
        if let directory { p.currentDirectoryURL = directory }
        if let environment { p.environment = environment }
        p.qualityOfService = .userInitiated

        let e = Pipe()
        p.standardError = e
        p.standardInput = FileHandle.nullDevice
        let errHandle = e.fileHandleForReading

        var ptyMasterFD: Int32 = -1
        var ptySlaveHandle: FileHandle? = nil
        var outPipe: Pipe? = nil
        let outHandle: FileHandle

        if usePTYForProgress, onStdoutChunk != nil {
            var master: Int32 = -1
            var slave: Int32 = -1
            var ws = winsize(ws_row: 24, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
            if Darwin.openpty(&master, &slave, nil, nil, &ws) == 0 {
                var tio = termios()
                if tcgetattr(slave, &tio) == 0 {
                    tio.c_lflag &= ~tcflag_t(ECHO | ECHONL | ICANON)
                    tio.c_oflag &= ~tcflag_t(OPOST)
                    _ = tcsetattr(slave, TCSANOW, &tio)
                }
                ptyMasterFD = master
                let slaveH = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
                ptySlaveHandle = slaveH
                p.standardOutput = slaveH
                outHandle = FileHandle(fileDescriptor: master, closeOnDealloc: true)
            } else {
                let o = Pipe()
                outPipe = o
                p.standardOutput = o
                outHandle = o.fileHandleForReading
            }
        } else {
            let o = Pipe()
            outPipe = o
            p.standardOutput = o
            outHandle = o.fileHandleForReading
        }

        let outTask = Task.detached { () -> Data in
            guard let onStdoutChunk else { return outHandle.readDataToEndOfFile() }
            var acc = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            let fd = outHandle.fileDescriptor
            let isPTY = (ptyMasterFD >= 0)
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
                } else if isPTY && errno == EIO {
                    // On macOS, reading a PTY master returns EIO once the slave exits.
                    break
                } else {
                    break
                }
            }
            return withExtendedLifetime(outHandle) { acc }
        }
        let errTask = Task.detached { () -> Data in
            guard let onStdoutChunk else { return errHandle.readDataToEndOfFile() }
            var acc = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            let fd = errHandle.fileDescriptor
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
            return withExtendedLifetime(errHandle) { acc }
        }
        let box = ProcessBox(p)
        let code: Int32
        do {
            code = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { c in
                    p.terminationHandler = { BuildPriority.running.remove($0.processIdentifier); c.resume(returning: $0.terminationStatus) }
                    do {
                        if try box.start() {
                            try? ptySlaveHandle?.close()
                            ptySlaveHandle = nil
                            let pid = p.processIdentifier
                            BuildPriority.started(pid)
                            onSpawn?(pid)
                            return
                        }
                        throw CancellationError()   // cancelled before it started: it never runs
                    } catch {
                        p.terminationHandler = nil
                        try? ptySlaveHandle?.close()
                        ptySlaveHandle = nil
                        try? outPipe?.fileHandleForWriting.close()
                        try? e.fileHandleForWriting.close()
                        c.resume(throwing: error)
                    }
                }
            } onCancel: { box.terminate() }
        } catch {
            try? ptySlaveHandle?.close()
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

/// Incremental byte-level parser for CoreDevice `devicectl` stdout/stderr progress tokens
/// (`"1%... 2%... Complete!\n"`, ANSI-styled `"42%"`, or decimal `"42.5%"`).
/// Strips ANSI CSI escapes and keeps rolling tail state so tokens split across arbitrary `read(2)` boundaries reassemble cleanly.
struct DeviceCtlProgressParser: Sendable {
    private(set) var lastFraction: Double = -1
    var lastPercent: Int {
        lastFraction < 0 ? -1 : Int((lastFraction * 100.0).rounded())
    }
    private var rawTail: [UInt8] = []
    private var hasSentinel = false
    private var inEscape = false
    private var inCSI = false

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

    private mutating func stripANSI(_ chunk: Data) -> [UInt8] {
        var clean: [UInt8] = []
        clean.reserveCapacity(chunk.count)
        for b in chunk {
            if inCSI {
                // CSI final byte is in 0x40...0x7E
                if b >= 0x40 && b <= 0x7E { inCSI = false }
                continue
            }
            if inEscape {
                if b == 0x5B { // '['
                    inEscape = false
                    inCSI = true
                } else {
                    inEscape = false
                }
                continue
            }
            if b == 0x1B { // ESC
                inEscape = true
                continue
            }
            clean.append(b)
        }
        return clean
    }

    mutating func consume(_ chunk: Data) -> [Double] {
        guard !chunk.isEmpty else { return [] }
        let stripped = stripANSI(chunk)
        guard !stripped.isEmpty else { return [] }
        var buf = rawTail
        buf.append(contentsOf: stripped)
        let startOffset = hasSentinel ? 1 : 0
        var out: [Double] = []
        var i = startOffset
        var keepFrom: Int? = nil

        while i < buf.count {
            let b = buf[i]
            if Self.isDigit(b), (i == 0 || !Self.isDigit(buf[i - 1])) {
                var j = i
                while j < buf.count && Self.isDigit(buf[j]) { j += 1 }
                let intDigits = j - i
                if intDigits > 3 {
                    i = j
                    continue
                }
                var fracEnd = j
                var hasDot = false
                if j < buf.count && buf[j] == 0x2E { // '.'
                    var k = j + 1
                    while k < buf.count && Self.isDigit(buf[k]) { k += 1 }
                    if k > j + 1 && (k - (j + 1)) <= 2 {
                        hasDot = true
                        fracEnd = k
                    } else if k == buf.count && (k - (j + 1)) <= 2 {
                        keepFrom = i
                        break
                    }
                }
                if fracEnd == buf.count {
                    keepFrom = i
                    break
                }
                if buf[fracEnd] == 0x25 { // '%'
                    let numBytes = buf[i..<fracEnd]
                    let numStr = String(decoding: numBytes, as: UTF8.self)
                    if let parsed = Double(numStr), parsed >= 0, parsed <= 100.0 || (!hasDot && parsed <= 100.0) {
                        let frac = min(max(parsed / 100.0, 0.0), 1.0)
                        if frac > lastFraction + 1e-6 {
                            lastFraction = frac
                            out.append(frac)
                        }
                    }
                    // Skip optional trailing "..." after '%'
                    var next = fracEnd + 1
                    if next + 2 < buf.count && buf[next] == 0x2E && buf[next + 1] == 0x2E && buf[next + 2] == 0x2E {
                        next += 3
                    }
                    i = next
                    continue
                }
                i = hasDot ? fracEnd : j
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
                    if 1.0 > lastFraction + 1e-6 {
                        lastFraction = 1.0
                        out.append(1.0)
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
        var s = raw.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?<!\d)\d{1,3}(?:\.\d{1,2})?%(?:\.\.\.)?[ \t]*"#, with: "", options: .regularExpression)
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
    /// When `progress` is provided, omits `--quiet` so `devicectl` streams progress tokens on stdout/stderr while writing JSON to `out`.
    static func json(_ args: [String],
                     progress: (@Sendable (Double) -> Void)? = nil,
                     usePTYForProgress: Bool = false,
                     onSpawn: (@Sendable (pid_t) -> Void)? = nil) async throws -> [String: Any] {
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
        let r = try await Tool.run(
            inv.executable,
            fullArgs,
            onStdoutChunk: onChunk,
            usePTYForProgress: usePTYForProgress,
            onSpawn: onSpawn
        )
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
    private final class CopyProgressState: @unchecked Sendable {
        let lock = NSLock()
        var maxReportedFraction: Double = 0
        var lastOutputTick: Date = .distantPast
        var lastAdvanceTick: Date = .now
        var childPID: pid_t = 0
        var remotePollInFlight: Bool = false
        var lastRemotePoll: Date = .distantPast
        var stopped: Bool = false
    }

    /// Tier 1 local byte-offset probe via `libproc`: inspects open vnode FDs of `pid` and its direct children
    /// matching either target path and returns the greatest current read offset.
    private static func probeLocalReadOffset(pid: pid_t, targetPaths: Set<String>) -> Int64? {
        guard pid > 0, !targetPaths.isEmpty else { return nil }
        var pids: [pid_t] = [pid]
        var childBuf = [pid_t](repeating: 0, count: 64)
        let childBytes = proc_listchildpids(pid, &childBuf, Int32(childBuf.count * MemoryLayout<pid_t>.stride))
        if childBytes > 0 {
            let count = Int(childBytes) / MemoryLayout<pid_t>.stride
            for i in 0..<min(count, childBuf.count) where childBuf[i] > 0 {
                pids.append(childBuf[i])
            }
        }
        var bestOffset: Int64? = nil
        for p in pids {
            let listSize = proc_pidinfo(p, PROC_PIDLISTFDS, 0, nil, 0)
            guard listSize > 0 else { continue }
            let cap = max(Int(listSize) / MemoryLayout<proc_fdinfo>.stride + 16, 32)
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: cap)
            let got = fds.withUnsafeMutableBytes { ptr in
                proc_pidinfo(p, PROC_PIDLISTFDS, 0, ptr.baseAddress, Int32(ptr.count))
            }
            guard got > 0 else { continue }
            let fdCount = Int(got) / MemoryLayout<proc_fdinfo>.stride
            for i in 0..<min(fdCount, fds.count) {
                guard fds[i].proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { continue }
                var info = vnode_fdinfowithpath()
                let n = withUnsafeMutablePointer(to: &info) { ptr in
                    proc_pidfdinfo(p, fds[i].proc_fd, PROC_PIDFDVNODEPATHINFO, ptr, Int32(MemoryLayout<vnode_fdinfowithpath>.stride))
                }
                guard n == MemoryLayout<vnode_fdinfowithpath>.stride else { continue }
                let path = withUnsafeBytes(of: &info.pvip.vip_path) { raw -> String in
                    let bytes = raw.prefix(while: { $0 != 0 })
                    return String(decoding: bytes, as: UTF8.self)
                }
                guard targetPaths.contains(path) else { continue }
                let offset = Int64(info.pfi.fi_offset)
                if offset > 0 {
                    bestOffset = max(bestOffset ?? 0, offset)
                }
            }
        }
        return bestOffset
    }

    /// A file copied into the app's Documents folder (My files: Documents/Companion/<name>, or RomFS parts)
    static func copyFile(_ file: URL, of bundleID: String, on device: String, to destination: String, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard let progress else {
            _ = try await json(["device", "copy", "to", "--device", device, "--domain-type", "appDataContainer", "--domain-identifier", bundleID,
                                "--source", file.path, "--destination", destination])
            return
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
        let isDir = (attrs?[.type] as? FileAttributeType) == .typeDirectory
        let totalBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let shouldPoll = !isDir && totalBytes >= 1_048_576

        let state = CopyProgressState()
        let emitMonotonic: @Sendable (Double, Bool) -> Void = { frac, fromToolOutput in
            let clamped = min(max(frac, 0), 0.99)
            let shouldEmit = state.lock.withLock { () -> Bool in
                if state.stopped { return false }
                let now = Date()
                if fromToolOutput { state.lastOutputTick = now }
                guard clamped > state.maxReportedFraction + 1e-4 else { return false }
                state.maxReportedFraction = clamped
                state.lastAdvanceTick = now
                return true
            }
            if shouldEmit { progress(clamped) }
        }

        let targetPaths: Set<String> = [file.standardizedFileURL.path, file.resolvingSymlinksInPath().path]
        let destURL = URL(fileURLWithPath: destination)
        let destFilename = destURL.lastPathComponent
        let destParentDir = destination.contains("/") ? (destination as NSString).deletingLastPathComponent : ""
        let destExt = destURL.pathExtension.lowercased()

        var pollTimer: DispatchSourceTimer? = nil
        if shouldPoll {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(100))
            timer.setEventHandler {
                let snapshot = state.lock.withLock {
                    (stopped: state.stopped, lastOutput: state.lastOutputTick, lastAdvance: state.lastAdvanceTick,
                     pid: state.childPID, remoteInFlight: state.remotePollInFlight, lastRemote: state.lastRemotePoll)
                }
                guard !snapshot.stopped else { return }
                let now = Date()
                if now.timeIntervalSince(snapshot.lastOutput) < 1.2 { return }

                // Tier 1: local open FD read offset (zero device traffic)
                if let offset = probeLocalReadOffset(pid: snapshot.pid, targetPaths: targetPaths), offset > 0, offset <= totalBytes {
                    emitMonotonic(min(0.99, Double(offset) / Double(totalBytes)), false)
                    return
                }

                // Tier 2: remote destination size poll for CoreDevice XPC transfers
                if now.timeIntervalSince(snapshot.lastAdvance) >= 2.0,
                   !snapshot.remoteInFlight,
                   now.timeIntervalSince(snapshot.lastRemote) >= 2.5,
                   !destParentDir.isEmpty {
                    state.lock.withLock {
                        state.remotePollInFlight = true
                        state.lastRemotePoll = now
                    }
                    Task.detached(priority: .utility) {
                        defer { state.lock.withLock { state.remotePollInFlight = false } }
                        guard let files = try? await DeviceCtl.listFiles(of: bundleID, on: device, subdirectory: destParentDir) else { return }
                        var remoteBytes: Int64 = files[destFilename] ?? 0
                        if remoteBytes == 0 {
                            for (name, sz) in files where sz > 0 && sz <= totalBytes {
                                if name.contains(destFilename) || (!destExt.isEmpty && name.lowercased().hasSuffix(".\(destExt)")) {
                                    remoteBytes = max(remoteBytes, sz)
                                }
                            }
                        }
                        if remoteBytes > 0 {
                            emitMonotonic(min(0.99, Double(remoteBytes) / Double(totalBytes)), false)
                        }
                    }
                }
            }
            timer.resume()
            pollTimer = timer
        }
        defer {
            state.lock.withLock { state.stopped = true }
            pollTimer?.cancel()
        }

        _ = try await json(
            ["device", "copy", "to", "--device", device, "--domain-type", "appDataContainer", "--domain-identifier", bundleID,
             "--source", file.path, "--destination", destination],
            progress: { f in emitMonotonic(f, true) },
            usePTYForProgress: true,
            onSpawn: { pid in state.lock.withLock { state.childPID = pid } }
        )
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
