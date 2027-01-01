// Background execution keep-alive (idle timer + UIBackgroundTask + iOS 26/27 BGContinuedProcessingTask),
// locked-screen file protection, and out-of-process URLSessionConfiguration.background download coordinator
// so remote transfers and builds never stop when the screen turns off or the app enters the background.
import BackgroundTasks
import Darwin
import Foundation
import UIKit

// MARK: - Locked-Device File Protection

enum BeamFileProtection {
    /// Marks a file or directory `completeUntilFirstUserAuthentication` so background transfers and
    /// cartridge unpacking continue uninterrupted even after the user locks the screen.
    nonisolated static func ensureAccessibleWhileLocked(_ url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        try? fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }
}

// MARK: - Foreground Keep-Awake + Background Continuation Guard

@MainActor
final class BeamBackgroundKeepAlive {
    static let shared = BeamBackgroundKeepAlive()

    private struct Entry {
        var title: String
        var subtitle: String
        var fraction: Double
    }

    /// Confined exclusively to `bgQueue` so `BGTaskScheduler` never touches `@MainActor` state.
    private final class ContinuedState: @unchecked Sendable {
        var desiredActive: Bool = false
        var pendingTaskID: String?
        var activeTask: BGContinuedProcessingTask?
        var latestTitle: String = "NX 18 Beam Transfer"
        var latestSubtitle: String = "Working..."
        var latestUnits: Int64 = 1
        var lastTitleUpdate: CFAbsoluteTime = 0
    }

    private var entries: [UUID: Entry] = [:]
    private var entryOrder: [UUID] = []
    private var uiBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private let bgQueue = DispatchQueue(label: "org.nx18.beam.ios.bgtask", qos: .userInitiated)
    private let continuedState = ContinuedState()
    private var observers: [NSObjectProtocol] = []

    private init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.ensureUIBackgroundTaskIfNeeded()
            }
        })
        observers.append(nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.notifyDidEnterBackground()
            }
        })
        observers.append(nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleDidBecomeActive()
            }
        })
        observers.append(nc.addObserver(
            forName: Notification.Name("NX18BeamWillEnterGameplay"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.releaseAll()
            }
        })
    }

    @discardableResult
    func acquire(title: String, subtitle: String, fraction: Double = 0.01) -> UUID {
        let token = UUID()
        entries[token] = Entry(title: title, subtitle: subtitle, fraction: clampedFraction(fraction))
        entryOrder.append(token)
        syncIdleTimer()
        ensureUIBackgroundTaskIfNeeded()
        syncContinuedProcessingTask(allowSubmit: UIApplication.shared.applicationState != .background)
        return token
    }

    func update(token: UUID, title: String? = nil, subtitle: String, fraction: Double) {
        guard var existing = entries[token] else { return }
        if let title, !title.isEmpty {
            existing.title = title
        }
        existing.subtitle = subtitle
        existing.fraction = clampedFraction(fraction)
        entries[token] = existing
        syncIdleTimer()
        ensureUIBackgroundTaskIfNeeded()
        syncContinuedProcessingTask(allowSubmit: UIApplication.shared.applicationState != .background)
    }

    func release(token: UUID) {
        entries.removeValue(forKey: token)
        entryOrder.removeAll { $0 == token }
        syncIdleTimer()
        if entries.isEmpty {
            endUIBackgroundTask()
            completeContinuedProcessingTask(success: true)
        } else {
            syncContinuedProcessingTask(allowSubmit: false)
        }
    }

    func releaseAll() {
        entries.removeAll()
        entryOrder.removeAll()
        syncIdleTimer()
        endUIBackgroundTask()
        completeContinuedProcessingTask(success: true)
    }

    func notifyDidEnterBackground() {
        guard !entries.isEmpty else { return }
        ensureUIBackgroundTaskIfNeeded()
    }

    func syncIdleTimer() {
        guard beam_ios_is_gameplay_mode() == 0 else { return }
        UIApplication.shared.isIdleTimerDisabled = !entries.isEmpty
    }

    private func handleDidBecomeActive() {
        syncIdleTimer()
        if !entries.isEmpty {
            // Renew background assertion so a subsequent background transition gets a fresh window.
            endUIBackgroundTask()
            ensureUIBackgroundTaskIfNeeded()
            syncContinuedProcessingTask(allowSubmit: true)
        } else {
            endUIBackgroundTask()
        }
    }

    private func ensureUIBackgroundTaskIfNeeded() {
        guard !entries.isEmpty, uiBackgroundTaskID == .invalid else { return }
        uiBackgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "NX18BeamConsoleTransfer") { [weak self] in
            Task { @MainActor [weak self] in
                // End the UIKit assertion cleanly without cancelling nsurlsessiond downloads.
                self?.endUIBackgroundTask()
            }
        }
    }

    private func endUIBackgroundTask() {
        guard uiBackgroundTaskID != .invalid else { return }
        let id = uiBackgroundTaskID
        uiBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    private func primaryEntry() -> Entry? {
        while let last = entryOrder.last, entries[last] == nil {
            entryOrder.removeLast()
        }
        return entryOrder.last.flatMap { entries[$0] } ?? entries.values.first
    }

    private func clampedFraction(_ fraction: Double) -> Double {
        fraction.isFinite ? min(max(fraction, 0.0), 1.0) : 0.0
    }

    /// Resolves a matching `<bundleID>.*` wildcard pattern from `BGTaskSchedulerPermittedIdentifiers`.
    /// Returns nil when a sideloader rewrote `CFBundleIdentifier` without rewriting `BGTaskSchedulerPermittedIdentifiers`.
    private nonisolated static func permittedWildcardPrefix() -> String? {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else { return nil }
        guard let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] else {
            return nil
        }
        let requiredPrefix = bundleID + "."
        for pattern in permitted {
            if pattern.hasPrefix(requiredPrefix) && pattern.hasSuffix(".*") {
                return String(pattern.dropLast()) // keeps trailing "."
            }
        }
        return nil
    }

    private func syncContinuedProcessingTask(allowSubmit: Bool) {
        guard let entry = primaryEntry() else { return }
        let title = entry.title
        let subtitle = entry.subtitle
        let units = max(Int64(1), min(Int64(999), Int64((entry.fraction * 1000.0).rounded())))
        let prefix = Self.permittedWildcardPrefix()
        let state = continuedState
        let queue = bgQueue

        queue.async {
            state.desiredActive = true
            state.latestTitle = title
            state.latestSubtitle = subtitle
            state.latestUnits = units

            if let active = state.activeTask {
                active.progress.totalUnitCount = 1000
                active.progress.completedUnitCount = units
                let now = CFAbsoluteTimeGetCurrent()
                if now - state.lastTitleUpdate >= 0.50 {
                    state.lastTitleUpdate = now
                    active.updateTitle(title, subtitle: subtitle)
                }
                return
            }

            guard allowSubmit, state.pendingTaskID == nil, let prefix else { return }
            let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)
            let taskID = "\(prefix)\(suffix)"
            state.pendingTaskID = taskID

            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: queue) { task in
                guard let cpTask = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                if state.pendingTaskID == taskID {
                    state.pendingTaskID = nil
                }
                guard state.desiredActive else {
                    cpTask.setTaskCompleted(success: true)
                    return
                }
                state.activeTask = cpTask
                state.lastTitleUpdate = CFAbsoluteTimeGetCurrent()
                cpTask.progress.totalUnitCount = 1000
                cpTask.progress.completedUnitCount = state.latestUnits
                cpTask.updateTitle(state.latestTitle, subtitle: state.latestSubtitle)
                cpTask.expirationHandler = {
                    // Complete promptly so iOS never kills the process; nsurlsessiond continues in the background.
                    if state.activeTask === cpTask {
                        state.activeTask = nil
                    }
                    cpTask.setTaskCompleted(success: false)
                }
            }

            guard registered else {
                if state.pendingTaskID == taskID {
                    state.pendingTaskID = nil
                }
                return
            }

            let req = BGContinuedProcessingTaskRequest(
                identifier: taskID,
                title: title,
                subtitle: subtitle
            )
            req.strategy = .queue
            req.requiredResources = []

            BGTaskScheduler.shared.submitTaskRequest(req) { error in
                if error != nil {
                    queue.async {
                        if state.pendingTaskID == taskID {
                            state.pendingTaskID = nil
                        }
                    }
                }
            }
        }
    }

    private func completeContinuedProcessingTask(success: Bool) {
        let state = continuedState
        bgQueue.async {
            state.desiredActive = false
            if let pendingID = state.pendingTaskID {
                state.pendingTaskID = nil
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: pendingID)
            }
            if let active = state.activeTask {
                state.activeTask = nil
                active.progress.totalUnitCount = 1000
                if success {
                    active.progress.completedUnitCount = 1000
                }
                active.setTaskCompleted(success: success)
            }
        }
    }
}

// MARK: - Out-of-Process Background URLSession Download Coordinator (nsurlsessiond)

final class BeamBackgroundDownloadCoordinator: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = BeamBackgroundDownloadCoordinator()

    static var sessionIdentifier: String {
        "\(Bundle.main.bundleIdentifier ?? "org.nx18.beam.ios").beamlink.downloads"
    }

    struct ProgressSnapshot: Sendable {
        let received: Int64
        let total: Int64
        let mbPerSec: Double
        let etaSec: Int
    }

    enum Outcome: Sendable {
        case completed(Int64, String?)
        case rangeUnsatisfiable
        case httpError(Int, String)
        case failed(String, isTransient: Bool)
        case cancelled
    }

    struct TaskDescriptor: Codable, Sendable {
        let jobID: String
        let titleID: String
        let gameTitle: String
        let version: String
        let isSwitch2: Bool
        let kind: String            // "nx", "cartridge", "ipa"
        let partPath: String
        let finalPath: String
        let etagPath: String
        let resumeDataPath: String
        let existingBytes: Int64
        let fallbackExpectedBytes: Int64
        let usedResumeData: Bool
    }

    struct CompletedBackgroundTransfer: Codable, Sendable, Equatable {
        let titleID: String
        let gameTitle: String
        let version: String
        let isSwitch2: Bool
        let kind: String            // "nx", "cartridge", "ipa"
        let finalPath: String
        let receivedBytes: Int64
    }

    private final class ActiveDownload {
        let descriptor: TaskDescriptor
        let onProgress: @Sendable (ProgressSnapshot) -> Void
        var continuation: CheckedContinuation<Outcome, Never>?
        weak var task: URLSessionDownloadTask?
        var cancelledByUser: Bool = false
        var finishOutcome: Outcome?
        var startTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        var sessionBaseBytes: Int64 = 0
        var hasCapturedSessionBase: Bool = false
        var lastReportTime: CFAbsoluteTime = 0
        var lastReportedReceived: Int64 = 0
        var progressHeartbeat: DispatchSourceTimer?

        init(
            descriptor: TaskDescriptor,
            continuation: CheckedContinuation<Outcome, Never>,
            onProgress: @escaping @Sendable (ProgressSnapshot) -> Void
        ) {
            self.descriptor = descriptor
            self.continuation = continuation
            self.onProgress = onProgress
        }

        func cancelHeartbeat() {
            progressHeartbeat?.cancel()
            progressHeartbeat = nil
        }
    }

    private let lock = NSLock()
    private let delegateQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "org.nx18.beam.ios.bg-downloads"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()

    private var _session: URLSession?
    private var activeDownloads: [Int: ActiveDownload] = [:]
    private var pendingSystemCompletionHandlers: [String: @Sendable () -> Void] = [:]

    private override init() {
        super.init()
    }

    /// Single persistent background `URLSession` for the lifetime of the process.
    var urlSession: URLSession {
        lock.withLock {
            if let existing = _session {
                return existing
            }
            let cfg = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
            cfg.isDiscretionary = false
            cfg.sessionSendsLaunchEvents = true
            cfg.allowsExpensiveNetworkAccess = true
            cfg.allowsConstrainedNetworkAccess = true
            cfg.timeoutIntervalForRequest = 600
            cfg.timeoutIntervalForResource = 86_400
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            let created = URLSession(configuration: cfg, delegate: self, delegateQueue: delegateQueue)
            _session = created
            return created
        }
    }

    /// Called from `BeamIOSAppDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping @Sendable () -> Void) {
        guard identifier == Self.sessionIdentifier else {
            completionHandler()
            return
        }
        lock.withLock {
            pendingSystemCompletionHandlers[identifier] = completionHandler
        }
        // Accessing `urlSession` attaches our delegate so nsurlsessiond delivers pending completion events.
        _ = urlSession
    }

    func download(
        request: URLRequest,
        descriptor: TaskDescriptor,
        resumeData: Data?,
        onProgress: @escaping @Sendable (ProgressSnapshot) -> Void
    ) async -> Outcome {
        let session = urlSession
        let descJSON: String? = (try? JSONEncoder().encode(descriptor)).flatMap { String(data: $0, encoding: .utf8) }
        let taskIDBox = LockedTaskID()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let task: URLSessionDownloadTask
                if let resumeData, !resumeData.isEmpty {
                    task = session.downloadTask(withResumeData: resumeData)
                } else {
                    task = session.downloadTask(with: request)
                }
                task.taskDescription = descJSON
                task.priority = URLSessionTask.highPriority

                let active = ActiveDownload(
                    descriptor: descriptor,
                    continuation: cont,
                    onProgress: onProgress
                )
                active.task = task

                let tid = task.taskIdentifier
                let alreadyCancelled = lock.withLock { () -> Bool in
                    if taskIDBox.cancelled {
                        return true
                    }
                    taskIDBox.taskID = tid
                    activeDownloads[tid] = active
                    return false
                }

                if alreadyCancelled {
                    task.cancel()
                    cont.resume(returning: .cancelled)
                    return
                }
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(100))
                timer.setEventHandler { [weak self, weak active] in
                    guard let self, let active else { return }
                    self.pollProgressHeartbeat(active: active)
                }
                active.progressHeartbeat = timer
                task.resume()
                timer.resume()
            }
        } onCancel: { [weak self] in
            self?.cancelDownload(taskIDBox: taskIDBox)
        }
    }

    private final class LockedTaskID: @unchecked Sendable {
        var taskID: Int?
        var cancelled: Bool = false
    }

    private func cancelDownload(taskIDBox: LockedTaskID) {
        let target: (URLSessionDownloadTask?, String?, ActiveDownload?) = lock.withLock {
            taskIDBox.cancelled = true
            guard let tid = taskIDBox.taskID, let active = activeDownloads[tid] else {
                return (nil, nil, nil)
            }
            active.cancelledByUser = true
            return (active.task, active.descriptor.resumeDataPath, active)
        }
        target.2?.cancelHeartbeat()
        guard let task = target.0 else { return }
        let resumePath = target.1
        task.cancel { data in
            if let data, !data.isEmpty, let resumePath, !resumePath.isEmpty {
                let url = URL(fileURLWithPath: resumePath)
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
                BeamFileProtection.ensureAccessibleWhileLocked(url)
            }
        }
    }

    // MARK: - Completed Relaunch Records Persistence

    private static var completedRecordsURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appending(path: "Downloads/completed_bg_transfers.json")
    }

    func consumeCompletedBackgroundTransfers() -> [CompletedBackgroundTransfer] {
        lock.withLock {
            let url = Self.completedRecordsURL
            guard let data = try? Data(contentsOf: url),
                  let records = try? JSONDecoder().decode([CompletedBackgroundTransfer].self, from: data) else {
                return []
            }
            try? FileManager.default.removeItem(at: url)
            return records
        }
    }

    private func recordCompletedBackgroundTransfer(_ record: CompletedBackgroundTransfer) {
        lock.withLock {
            let url = Self.completedRecordsURL
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            BeamFileProtection.ensureAccessibleWhileLocked(dir)

            var records: [CompletedBackgroundTransfer] = (try? Data(contentsOf: url))
                .flatMap { try? JSONDecoder().decode([CompletedBackgroundTransfer].self, from: $0) } ?? []
            records.removeAll { $0.titleID.uppercased() == record.titleID.uppercased() && $0.kind == record.kind }
            records.append(record)
            if let encoded = try? JSONEncoder().encode(records) {
                try? encoded.write(to: url, options: .atomic)
                BeamFileProtection.ensureAccessibleWhileLocked(url)
            }
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name("NX18BackgroundTransferDidComplete"), object: nil)
        }
    }

    private func emitProgress(active: ActiveDownload, received: Int64, expected: Int64, bytesWrittenDelta: Int64, force: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        let snapshot: ProgressSnapshot? = lock.withLock {
            if !active.hasCapturedSessionBase && received > 0 {
                active.hasCapturedSessionBase = true
                active.startTime = now
                active.sessionBaseBytes = max(received - bytesWrittenDelta, 0)
            }
            let isFirstNonZero = (active.lastReportedReceived == 0 && received > 0)
            guard force || isFirstNonZero || (now - active.lastReportTime >= 0.25 && received > active.lastReportedReceived) else {
                return nil
            }
            active.lastReportTime = now
            active.lastReportedReceived = max(active.lastReportedReceived, received)
            let elapsed = max(now - active.startTime, 0.05)
            let bytesDelta = max(received - active.sessionBaseBytes, 0)
            let bytesPerSec = Double(bytesDelta) / elapsed
            let mbPerSec = bytesPerSec / (1024.0 * 1024.0)
            let remaining = max(expected - received, 0)
            let etaSec = bytesPerSec > 1024.0 ? Int(Double(remaining) / bytesPerSec) : 0
            return ProgressSnapshot(
                received: received,
                total: max(expected, 1),
                mbPerSec: mbPerSec,
                etaSec: etaSec
            )
        }
        if let snapshot {
            active.onProgress(snapshot)
        }
    }

    private func pollProgressHeartbeat(active: ActiveDownload) {
        guard let task = active.task else { return }
        let desc = active.descriptor
        let baseOffset: Int64 = desc.usedResumeData ? 0 : desc.existingBytes
        let taskBytes = max(task.countOfBytesReceived, task.progress.completedUnitCount)
        let received = baseOffset + taskBytes
        let expected: Int64
        if task.countOfBytesExpectedToReceive > 0 {
            expected = baseOffset + task.countOfBytesExpectedToReceive
        } else {
            expected = max(desc.fallbackExpectedBytes, received + 1)
        }
        guard received > 0 else { return }
        emitProgress(active: active, received: received, expected: expected, bytesWrittenDelta: 0, force: false)
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let active = lock.withLock({ activeDownloads[downloadTask.taskIdentifier] }) else { return }
        let desc = active.descriptor
        let baseOffset: Int64 = desc.usedResumeData ? 0 : desc.existingBytes
        let received = baseOffset + totalBytesWritten
        let expected: Int64
        if totalBytesExpectedToWrite > 0 {
            expected = baseOffset + totalBytesExpectedToWrite
        } else {
            expected = max(desc.fallbackExpectedBytes, received + 1)
        }
        emitProgress(active: active, received: received, expected: expected, bytesWrittenDelta: bytesWritten, force: false)
    }

    /// Synchronously moves/appends/reads `location` BEFORE returning because URLSession deletes `location` immediately on return.
    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let active = lock.withLock { activeDownloads[downloadTask.taskIdentifier] }
        let descriptor: TaskDescriptor? = active?.descriptor ?? Self.decodeDescriptor(from: downloadTask.taskDescription)

        guard let desc = descriptor else {
            return
        }

        let http = downloadTask.response as? HTTPURLResponse
        let statusCode = http?.statusCode ?? 0
        let etag = http?.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)

        let outcome = Self.processDownloadedLocation(
            location: location,
            statusCode: statusCode,
            http: http,
            etag: etag,
            descriptor: desc
        )

        if let active {
            active.finishOutcome = outcome
        } else if case .completed(let totalBytes, let resolvedETag) = outcome {
            // App was terminated by iOS while suspended and relaunched by nsurlsessiond on completion:
            // finalize the file into `finalPath` and queue post-processing for Console startup.
            let fm = FileManager.default
            let partURL = URL(fileURLWithPath: desc.partPath)
            let finalURL = URL(fileURLWithPath: desc.finalPath)
            let etagURL = URL(fileURLWithPath: desc.etagPath)
            do {
                try fm.createDirectory(at: finalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                BeamFileProtection.ensureAccessibleWhileLocked(finalURL.deletingLastPathComponent())
                try? fm.removeItem(at: finalURL)
                try fm.moveItem(at: partURL, to: finalURL)
                BeamFileProtection.ensureAccessibleWhileLocked(finalURL)
                if let resolvedETag, !resolvedETag.isEmpty {
                    try? Data(resolvedETag.utf8).write(to: etagURL, options: .atomic)
                    BeamFileProtection.ensureAccessibleWhileLocked(etagURL)
                } else {
                    try? fm.removeItem(at: etagURL)
                }
                recordCompletedBackgroundTransfer(CompletedBackgroundTransfer(
                    titleID: desc.titleID,
                    gameTitle: desc.gameTitle,
                    version: desc.version,
                    isSwitch2: desc.isSwitch2,
                    kind: desc.kind,
                    finalPath: desc.finalPath,
                    receivedBytes: totalBytes
                ))
            } catch {
                // Keep `partURL` intact so the user can resume cleanly next open.
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let active = lock.withLock { activeDownloads.removeValue(forKey: task.taskIdentifier) }
        active?.cancelHeartbeat()
        let descriptor: TaskDescriptor? = active?.descriptor ?? Self.decodeDescriptor(from: task.taskDescription)

        if let nsErr = error as NSError?,
           let resumeData = nsErr.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
           !resumeData.isEmpty,
           let resumePath = descriptor?.resumeDataPath,
           !resumePath.isEmpty {
            let resumeURL = URL(fileURLWithPath: resumePath)
            try? FileManager.default.createDirectory(at: resumeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? resumeData.write(to: resumeURL, options: .atomic)
            BeamFileProtection.ensureAccessibleWhileLocked(resumeURL)
        }

        guard let active, let cont = active.continuation else { return }
        active.continuation = nil

        if let recorded = active.finishOutcome {
            cont.resume(returning: recorded)
            return
        }
        if active.cancelledByUser || (error as? URLError)?.code == .cancelled {
            cont.resume(returning: .cancelled)
            return
        }
        if let error {
            cont.resume(returning: .failed(error.localizedDescription, isTransient: Self.isTransientNetworkError(error)))
            return
        }
        cont.resume(returning: .failed("Transfer ended unexpectedly without a downloaded file.", isTransient: true))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let identifier = session.configuration.identifier else { return }
        let handler = lock.withLock { pendingSystemCompletionHandlers.removeValue(forKey: identifier) }
        guard let handler else { return }
        Task { @MainActor in
            // Acquire a brief UIKit background task BEFORE invoking the system completion handler so
            // post-download file finalization / .nxcart unpacking finishes before iOS re-suspends the app.
            var postTaskID: UIBackgroundTaskIdentifier = .invalid
            let endPostTask: @MainActor () -> Void = {
                guard postTaskID != .invalid else { return }
                let id = postTaskID
                postTaskID = .invalid
                UIApplication.shared.endBackgroundTask(id)
            }
            postTaskID = UIApplication.shared.beginBackgroundTask(withName: "NX18PostDownloadFinish") {
                Task { @MainActor in endPostTask() }
            }
            handler()
            // Keep the brief assertion alive for post-processing, then release automatically.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(25))
                endPostTask()
            }
        }
    }

    // MARK: - Helpers

    private static func decodeDescriptor(from raw: String?) -> TaskDescriptor? {
        guard let raw, let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(TaskDescriptor.self, from: data)
    }

    private static func processDownloadedLocation(
        location: URL,
        statusCode: Int,
        http: HTTPURLResponse?,
        etag: String?,
        descriptor desc: TaskDescriptor
    ) -> Outcome {
        let fm = FileManager.default
        let partURL = URL(fileURLWithPath: desc.partPath)
        let resumeURL = URL(fileURLWithPath: desc.resumeDataPath)

        switch statusCode {
        case 200:
            do {
                let parent = partURL.deletingLastPathComponent()
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                BeamFileProtection.ensureAccessibleWhileLocked(parent)
                try? fm.removeItem(at: partURL)
                try fm.moveItem(at: location, to: partURL)
                BeamFileProtection.ensureAccessibleWhileLocked(partURL)
                try? fm.removeItem(at: resumeURL)
                let size = (try? fm.attributesOfItem(atPath: partURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                return .completed(size, etag)
            } catch {
                return .failed("Could not save downloaded file: \(error.localizedDescription)", isTransient: false)
            }

        case 206:
            // When `downloadTask(withResumeData:)` was used, nsurlsessiond appended the 206 tail onto
            // its own temp file from offset 0, so `location` IS the complete assembled file!
            if desc.usedResumeData || desc.existingBytes == 0 {
                do {
                    let parent = partURL.deletingLastPathComponent()
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    BeamFileProtection.ensureAccessibleWhileLocked(parent)
                    try? fm.removeItem(at: partURL)
                    try fm.moveItem(at: location, to: partURL)
                    BeamFileProtection.ensureAccessibleWhileLocked(partURL)
                    try? fm.removeItem(at: resumeURL)
                    let size = (try? fm.attributesOfItem(atPath: partURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                    return .completed(size, etag)
                } catch {
                    return .failed("Could not finalize resumed download: \(error.localizedDescription)", isTransient: false)
                }
            }

            // Manual `Range: bytes=<existingBytes>-` resume against our existing `partURL`:
            // validate Content-Range start matches `existingBytes`, then stream-append `location` onto `partURL`.
            guard let cr = http?.value(forHTTPHeaderField: "Content-Range"),
                  let rangeStart = parseContentRangeStart(cr),
                  rangeStart == desc.existingBytes else {
                return .rangeUnsatisfiable
            }
            do {
                try appendFile(from: location, onto: partURL)
                BeamFileProtection.ensureAccessibleWhileLocked(partURL)
                try? fm.removeItem(at: resumeURL)
                let size = (try? fm.attributesOfItem(atPath: partURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                return .completed(size, etag)
            } catch {
                return .failed("Could not append resumed download chunk: \(error.localizedDescription)", isTransient: false)
            }

        case 416:
            return .rangeUnsatisfiable

        default:
            var snippet = Data()
            if let fh = try? FileHandle(forReadingFrom: location) {
                snippet = (try? fh.read(upToCount: 1024)) ?? Data()
                try? fh.close()
            }
            let detail = (try? JSONDecoder().decode([String: String].self, from: snippet))?["error"]
                ?? String(data: snippet, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? ""
            return .httpError(statusCode, detail)
        }
    }

    private static func appendFile(from srcURL: URL, onto dstURL: URL) throws {
        let srcFD = Darwin.open(srcURL.path, O_RDONLY)
        guard srcFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(srcFD) }

        let dstFD = Darwin.open(dstURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard dstFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(dstFD) }

        let chunkSize = 4 * 1024 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let readCount: Int = buffer.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let n = Darwin.read(srcFD, base, chunkSize)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            if readCount == 0 { break }
            if readCount < 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            let writeOK: Bool = buffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return false }
                var written = 0
                while written < readCount {
                    let n = Darwin.write(dstFD, base.advanced(by: written), readCount - written)
                    if n > 0 {
                        written += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        return false
                    }
                }
                return true
            }
            if !writeOK {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
    }

    private static func parseContentRangeStart(_ header: String) -> Int64? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let rest = trimmed.dropFirst(6)
        guard let dash = rest.firstIndex(of: "-") else { return nil }
        return Int64(rest[..<dash].trimmingCharacters(in: .whitespaces))
    }

    static func isTransientNetworkError(_ error: Error) -> Bool {
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain {
            switch URLError.Code(rawValue: nsErr.code) {
            case .networkConnectionLost,
                 .timedOut,
                 .notConnectedToInternet,
                 .cannotConnectToHost,
                 .cannotFindHost,
                 .dnsLookupFailed,
                 .dataNotAllowed,
                 .internationalRoamingOff,
                 .callIsActive,
                 .backgroundSessionWasDisconnected:
                return true
            default:
                break
            }
        }
        if nsErr.domain == NSPOSIXErrorDomain {
            switch Int32(nsErr.code) {
            case ECONNABORTED, ECONNRESET, ENETDOWN, ENETUNREACH, ENOTCONN, ETIMEDOUT, EPIPE:
                return true
            default:
                break
            }
        }
        if let underlying = nsErr.userInfo[NSUnderlyingErrorKey] as? Error {
            return isTransientNetworkError(underlying)
        }
        return false
    }
}

// MARK: - Opt-In Charging Background Metal 4 PSO Pre-Warming (BGProcessingTask)

@MainActor
final class BeamBackgroundPSOPrewarm {
    static let shared = BeamBackgroundPSOPrewarm()
    static let enabledDefaultsKey = "nx18.pso.backgroundPrewarmEnabled"

    private let bgQueue = DispatchQueue(label: "org.nx18.beam.ios.psoprewarm", qos: .utility)
    private var registered = false

    private init() {}

    var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.enabledDefaultsKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: Self.enabledDefaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledDefaultsKey)
            if newValue {
                scheduleIfNeeded()
            } else if let id = permittedTaskIdentifier() {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
            }
        }
    }

    private func permittedTaskIdentifier() -> String? {
        guard let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String],
              let bundleID = Bundle.main.bundleIdentifier,
              !bundleID.isEmpty else {
            return nil
        }
        let exact = "\(bundleID).pso.prewarm"
        return permitted.contains(exact) ? exact : nil
    }

    func registerIfPermitted() {
        guard !registered, let taskID = permittedTaskIdentifier() else { return }
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: bgQueue) { task in
            guard let procTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Self.runPrewarm(task: procTask)
        }
    }

    func scheduleIfNeeded() {
        guard registered, isEnabled, let taskID = permittedTaskIdentifier() else { return }
        let req = BGProcessingTaskRequest(identifier: taskID)
        req.requiresExternalPower = true
        req.requiresNetworkConnectivity = false
        try? BGTaskScheduler.shared.submit(req)
    }

    nonisolated private static func runPrewarm(task: BGProcessingTask) {
        final class AtomicCancelFlag: @unchecked Sendable {
            let ptr: UnsafeMutablePointer<Int32>
            init() {
                ptr = .allocate(capacity: 1)
                ptr.initialize(to: 0)
            }
            deinit {
                ptr.deinitialize(count: 1)
                ptr.deallocate()
            }
            func cancel() {
                OSAtomicCompareAndSwap32Barrier(0, 1, ptr)
            }
            var isCancelled: Bool {
                OSAtomicAdd32Barrier(0, ptr) != 0
            }
        }
        let flag = AtomicCancelFlag()
        task.expirationHandler = {
            flag.cancel()
        }
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
        let gamesRoot = docs?.appending(path: "\(NX18_GAMES_REL_DIR)", directoryHint: .isDirectory)
        guard let gamesRoot,
              let dirs = try? fm.contentsOfDirectory(at: gamesRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            task.setTaskCompleted(success: true)
            return
        }
        var ok = true
        let chain = String(cString: DMSH_CHAIN)
        for dir in dirs {
            if flag.isCancelled {
                ok = false
                break
            }
            let tid = dir.lastPathComponent.uppercased()
            guard tid.count == 16, tid.allSatisfy(\.isHexDigit) else { continue }
            let mtl4a = dir.appending(path: "pso_archive/pb00000_offline.mtl4a")
            if fm.fileExists(atPath: mtl4a.path) { continue }
            let pairs = dir.appending(path: "dm/shader_pairs.tsv")
            let mslImg = dir.appending(path: "msl/b-\(chain).img")
            guard fm.fileExists(atPath: pairs.path), fm.fileExists(atPath: mslImg.path) else { continue }

            // First try pulling a matching pre-baked archive from iCloud Drive before burning GPU time.
            if BeamPSOCloudSync.pullIfMissing(titleID: tid, gameDir: dir) { continue }

            let rc = nx18_ios_prebake_mtl4_for_game(dir.path, flag.ptr, nil, nil)
            if flag.isCancelled {
                ok = false
                break
            }
            if rc == 0 {
                _ = BeamPSOCloudSync.pushIfPresent(titleID: tid, gameDir: dir)
            }
        }
        task.setTaskCompleted(success: ok)
    }
}
