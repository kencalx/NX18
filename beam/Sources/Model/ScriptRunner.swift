// Runs NX 18's build script and hands its JSON events over as they come (beam-design §4.2, docs/frontends.md).
// Cancelling the task sends SIGTERM, a front end's cancel: the script stops its tools and kills what is left of them 5 seconds later.
import Foundation

struct ScriptResult: Sendable, Equatable {
    var exit: ScriptExit
    var code: Int32
    var stderr: String          // always kept: an argument error or an unexpected traceback is only here
    var lastError: String?      // the last "[RED] " message, the reason a failed build gives
}

enum ScriptRunner {
    private static let pipeIOQueue = DispatchQueue(
        label: "org.nx18.beam.script-runner.pipe",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Creates a `Pipe` with `FD_CLOEXEC` on both ends so a concurrent `Process.run()` in another
    /// job cannot inherit this job's write descriptor across `exec` and delay EOF until the sibling exits.
    /// `posix_spawn_file_actions_adddup2` clears `FD_CLOEXEC` on the child's stdout/stderr (fds 1/2).
    private static func makeCloexecPipe() -> Pipe {
        let pipe = Pipe()
        for fd in [pipe.fileHandleForReading.fileDescriptor, pipe.fileHandleForWriting.fileDescriptor] where fd >= 0 {
            let flags = fcntl(fd, F_GETFD)
            if flags >= 0 { _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC) }
        }
        return pipe
    }

    private final class PipeDrainResult<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: T?
        private var waiter: CheckedContinuation<T, Never>?

        func finish(_ value: T) {
            let cont: CheckedContinuation<T, Never>? = lock.withLock {
                if result != nil { return nil }
                result = value
                let c = waiter
                waiter = nil
                return c
            }
            cont?.resume(returning: value)
        }

        func value() async -> T {
            await withCheckedContinuation { cont in
                let ready: T? = lock.withLock {
                    if let r = result { return r }
                    waiter = cont
                    return nil
                }
                if let ready { cont.resume(returning: ready) }
            }
        }
    }

    private static func drainLinesSync(_ handle: FileHandle, onLine: (String) -> Void) {
        withExtendedLifetime(handle) {
            let fd = handle.fileDescriptor
            guard fd >= 0 else { return }
            var buf = [UInt8](repeating: 0, count: 16384)
            var pending = Data()
            while true {
                let n = buf.withUnsafeMutableBytes { ptr -> Int in
                    guard let base = ptr.baseAddress else { return 0 }
                    return Darwin.read(fd, base, ptr.count)
                }
                if n > 0 {
                    pending.append(contentsOf: buf[0..<n])
                    while let nl = pending.firstIndex(of: 0x0A) {
                        var end = nl
                        if end > pending.startIndex, pending[pending.index(before: end)] == 0x0D {
                            end = pending.index(before: end)
                        }
                        let line = String(decoding: pending[pending.startIndex..<end], as: UTF8.self)
                        pending.removeSubrange(pending.startIndex...nl)
                        onLine(line)
                    }
                    if pending.isEmpty { pending.removeAll(keepingCapacity: true) }
                } else if n == 0 {
                    if !pending.isEmpty {
                        if pending.last == 0x0D { pending.removeLast() }
                        onLine(String(decoding: pending, as: UTF8.self))
                        pending.removeAll(keepingCapacity: false)
                    }
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    /// Reads lines from `handle` on an independent concurrent GCD queue instead of `FileHandle.bytes`
    /// (which serializes all readers in the app on `com.apple.Foundation.AsyncBytesIOActorQueue`).
    private static func startLineDrain(_ handle: FileHandle, onLine: @escaping @Sendable (String) -> Void) -> PipeDrainResult<Void> {
        let done = PipeDrainResult<Void>()
        pipeIOQueue.async {
            drainLinesSync(handle, onLine: onLine)
            done.finish(())
        }
        return done
    }

    private static func startErrLineDrain(_ handle: FileHandle, onLog: (@Sendable (String) -> Void)?) -> PipeDrainResult<String> {
        let done = PipeDrainResult<String>()
        pipeIOQueue.async {
            var all = ""
            drainLinesSync(handle) { line in
                onLog?(line)
                all += line + "\n"
            }
            done.finish(all)
        }
        return done
    }

    private static func startUTF8Drain(_ handle: FileHandle) -> PipeDrainResult<String> {
        let done = PipeDrainResult<String>()
        pipeIOQueue.async {
            let text: String = withExtendedLifetime(handle) {
                let fd = handle.fileDescriptor
                guard fd >= 0 else { return "" }
                var buf = [UInt8](repeating: 0, count: 16384)
                var data = Data()
                while true {
                    let n = buf.withUnsafeMutableBytes { ptr -> Int in
                        guard let base = ptr.baseAddress else { return 0 }
                        return Darwin.read(fd, base, ptr.count)
                    }
                    if n > 0 {
                        data.append(contentsOf: buf[0..<n])
                    } else if n == 0 {
                        break
                    } else if errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
                return String(decoding: data, as: UTF8.self)
            }
            done.finish(text)
        }
        return done
    }

    /// Runs `executable arguments…`, calling `onEvent` for every event line of stdout (on a background thread, in order). Lines that are not events are ignored.
    /// `background`: the build runs at background priority (PRIO_DARWIN_BG, set by Beam as it starts: BuildPriority.started), for builds while a game plays on the Mac
    /// (beam-design §4.2, Build QoS); so does any script started while a game plays (BuildPriority.gamePlaying: an identify, say)
    /// `onStart`: the script's process ID once it runs (Beam lowers a running build's priority while a game plays: BuildPriority)
    static func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil, directory: URL? = nil, background: Bool = false,
                    onStart: (@Sendable (Int32) -> Void)? = nil, onEvent: @escaping @Sendable (BuildEvent) -> Void) async throws -> ScriptResult {
        let p = Process()
        p.executableURL = executable; p.arguments = arguments
        p.environment = Self.scriptEnvironment(environment ?? ProcessInfo.processInfo.environment)
        if let directory { p.currentDirectoryURL = directory }
        // Not taskpolicy -b nor a background QoS for a build started while a game plays: the script would set either on itself, and Beam could not lift it when the game
        // ends (a process's own darwin background is not the one setpriority from another process clears), so such a build stayed throttled to its end.
        // User-initiated, not utility: the player asked for the build and waits on it, and the shader compiles keep every core busy for minutes, where utility ran an all-core
        // job 2.5-3x slower (16-core M-series, 2026-11-30: 13-14 s against 34-48 s, no thermal warning). BuildPriority's darwin background still overrides it while a game plays.
        // The owner's call (2026-11-30): builds trade power for speed; the efficiency pillar is for the games, and Beam already asks before a build on battery
        p.qualityOfService = .userInitiated
        let out = makeCloexecPipe(), err = makeCloexecPipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        let box = ProcessBox(p)
        let lastRed = LockedValue<String?>(nil)

        // Both pipes drain on independent concurrent GCD readers (never Foundation's shared serial AsyncBytesIOActorQueue).
        let outDrain = startLineDrain(out.fileHandleForReading) { line in
            guard let e = BuildEvent.parse(line) else { return }
            if case .say(let s) = e, s.isError { lastRed.set(s.text) }
            onEvent(e)
        }
        let errDrain = startUTF8Drain(err.fileHandleForReading)

        let exitCode: Int32
        do {
            exitCode = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Int32, any Error>) in
                    p.terminationHandler = { BuildPriority.running.remove($0.processIdentifier); c.resume(returning: $0.terminationStatus) }
                    do {   // a Cancel that came before this point is kept by the box: the script then never starts
                        if try box.start() { BuildPriority.started(p.processIdentifier, background: background); onStart?(p.processIdentifier) }
                        else { p.terminationHandler = nil; c.resume(throwing: CancellationError()) }
                    } catch { p.terminationHandler = nil; c.resume(throwing: error) }
                }
            } onCancel: { box.terminate() }
        } catch {   // it never started: close the write ends so both readers observe EOF and return immediately
            try? out.fileHandleForWriting.close(); try? err.fileHandleForWriting.close()
            await outDrain.value(); _ = await errDrain.value()
            throw error
        }
        await outDrain.value()
        let stderr = await errDrain.value()
        return ScriptResult(exit: ScriptExit(code: exitCode), code: exitCode, stderr: stderr, lastError: lastRed.get())
    }
}

extension ScriptRunner {
    /// The environment a build runs with: never STEAMGRIDDB_KEY, and never DM_ENTITLEMENTS, which would drop the Increased Memory Limit and Extended Virtual Addressing that every NX 18 app
    /// asks for (dm/ios/tools/build_ipa.sh); the bigger games need them, so Beam keeps them whatever the player's environment says
    static func scriptEnvironment(_ env: [String: String]) -> [String: String] {
        var e = env; e.removeValue(forKey: "DM_ENTITLEMENTS")
        e.removeValue(forKey: "STEAMGRIDDB_KEY")   // Beam's key stays in the Keychain: never in a child's environment, a command line or a log (beam-design §3.8)
        return e
    }
}

extension ScriptRunner {
    /// A script whose stdout is lines of its own (the setup script's JSON): each line to onLine as it comes, stderr kept
    static func runLines(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil, directory: URL? = nil,
                         trackBuildPriority: Bool = false, onLog: (@Sendable (String) -> Void)? = nil,
                         onLine: @escaping @Sendable (String) -> Void) async throws -> ScriptResult {
        let p = Process(); p.executableURL = executable; p.arguments = arguments
        p.environment = scriptEnvironment(environment ?? ProcessInfo.processInfo.environment)
        if let directory { p.currentDirectoryURL = directory }
        if trackBuildPriority { p.qualityOfService = .userInitiated }
        let out = makeCloexecPipe(), err = makeCloexecPipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        let box = ProcessBox(p)
        let outDrain = startLineDrain(out.fileHandleForReading, onLine: onLine)
        let errDrain = startErrLineDrain(err.fileHandleForReading, onLog: onLog)
        let code: Int32
        do {
            code = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Int32, any Error>) in
                    p.terminationHandler = {
                        if trackBuildPriority { BuildPriority.running.remove($0.processIdentifier) }
                        c.resume(returning: $0.terminationStatus)
                    }
                    do {
                        if try box.start() {
                            if trackBuildPriority { BuildPriority.started(p.processIdentifier) }
                            return
                        }
                        throw CancellationError()
                    }
                    catch { p.terminationHandler = nil; c.resume(throwing: error) }
                }
            } onCancel: { box.terminate() }
        } catch {
            try? out.fileHandleForWriting.close()
            try? err.fileHandleForWriting.close()
            await outDrain.value()
            _ = await errDrain.value()
            throw error
        }
        await outDrain.value()
        let stderr = await errDrain.value()
        return ScriptResult(exit: ScriptExit(code: code), code: code, stderr: stderr, lastError: nil)
    }
}

/// A Process for a task's cancel handler, which runs on another thread: start() and terminate() (SIGTERM). A cancel that comes before the start is kept,
/// and the process then never starts: a task cancelled just before its tool runs (a Cancel pressed while a build reads the git stamp, say) stops it all the same
final class ProcessBox: @unchecked Sendable {
    private let p: Process
    private let lock = NSLock()
    private var cancelled = false
    init(_ p: Process) { self.p = p }
    /// Runs the process, unless a cancel came first: false then, and it never runs
    func start() throws -> Bool { try lock.withLock { if cancelled { return false }; try p.run(); return true } }
    func terminate() { lock.withLock { cancelled = true; if p.isRunning { p.terminate() } } }
}

final class LockedValue<T: Sendable>: @unchecked Sendable {
    private var v: T
    private let lock = NSLock()
    init(_ v: T) { self.v = v }
    func get() -> T { lock.withLock { v } }
    func set(_ n: T) { lock.withLock { v = n } }
    func withValue<R>(_ body: (inout T) throws -> R) rethrows -> R { try lock.withLock { try body(&v) } }
}

/// A build's place on the Mac's cores: background priority (PRIO_DARWIN_BG) while a game plays from Beam, so the game keeps the performance cores and clocks (beam-design §3.5).
/// The build scripts and the install tools alike (Tool.run: xcodebuild's signing, codesign, ditto, devicectl; code check 2026-11-28 #31): each process Beam starts for them is
/// in `running` while it runs, and one started while a game plays starts at background priority
enum BuildPriority {
    /// A game plays from Beam (Library.play): a script or tool started now starts at background priority
    static let gamePlaying = LockedValue(false)
    /// The scripts' and tools' processes while they run
    static let running = PidSet()

    private static let order = NSLock()   // started and follow one at a time: whichever runs last reads gamePlaying last, so a game that ends as a tool starts leaves it normal
    /// A process Beam just started (before it can start tools of its own: they inherit the setting): kept in `running`, at background priority when asked or while a game plays
    static func started(_ pid: Int32, background: Bool = false) {
        order.withLock {
            running.insert(pid)
            if background || gamePlaying.get() { set(pid: pid, background: true) }
        }
    }
    /// Every running script and tool (and `also`) to the priority gamePlaying asks for now
    static func follow(also: [Int32] = []) {
        order.withLock {
            let background = gamePlaying.get()
            for pid in Set(running.all + also) { set(pid: pid, background: background) }
        }
    }
    /// The process and every process under it (a script's tools: the shader compilers do the work); tools it starts later inherit the setting. In this process
    /// (setpriority, as taskpolicy -b / -B -p does, and proc_listchildpids): no pgrep or taskpolicy run per process, about 20 ms each, before a game could start (#32)
    static func set(pid: Int32, background: Bool) {
        for t in [pid] + descendants(of: pid) { _ = setpriority(PRIO_DARWIN_PROCESS, id_t(t), background ? PRIO_DARWIN_BG : 0) }
    }
    static func descendants(of pid: Int32) -> [Int32] {
        var out: [Int32] = [], todo = [pid]
        while let next = todo.popLast(), out.count < 4096 {
            let kids = children(of: next)
            out += kids; todo += kids
        }
        return out
    }
    /// A process's children now (none for one that is gone)
    static func children(of pid: Int32) -> [Int32] {
        var room = 64
        while true {
            var buf = [pid_t](repeating: 0, count: room)
            let n = Int(proc_listchildpids(pid, &buf, Int32(room * MemoryLayout<pid_t>.size)))
            if n <= 0 { return [] }
            if n < room || room >= 4096 { return Array(buf.prefix(min(n, room))) }
            room *= 2   // filled: there may be more
        }
    }
}

/// Process IDs, for BuildPriority.running. A process can end before Beam records it (its termination handler runs first): that removal is kept, and the late insert
/// then adds nothing, so no ended process's ID stays behind for another process to take
final class PidSet: @unchecked Sendable {
    private var pids: Set<Int32> = [], ended: Set<Int32> = []
    private let lock = NSLock()
    func insert(_ p: Int32) { lock.withLock { if ended.remove(p) == nil { pids.insert(p) } } }
    func remove(_ p: Int32) { lock.withLock { if pids.remove(p) == nil { ended.insert(p) } } }
    var all: [Int32] { lock.withLock { Array(pids) } }
}
