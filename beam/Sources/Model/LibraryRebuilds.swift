// Rebuild only what changed, in Beam's library (the rule in Rebuilds.swift): the marks, Rebuild Updated Games three at a time, and the night run
import Foundation

extension Library {
    /// The games Rebuild Updated Games would build now: marked, read, and not building
    var rebuildCandidates: [UUID] {
        games.filter { rebuilds[$0.id] != nil && $0.identity != nil && !(jobs[$0.id]?.isActive ?? false) }.map(\.id)
    }

    /// Marks the built games whose NX 18 changed (rebuilds). When Beam comes to the front (at most once a minute) and after each build (`force`). A build from before
    /// Beam recorded its checkout gets the commit HEAD was at its time, once, kept in the library
    func checkRebuilds(force: Bool = false) async {
        if !force, let last = lastRebuildCheck, Date.now.timeIntervalSince(last) < 60 { return }
        guard settings.checkout.isValid else { if !rebuilds.isEmpty { rebuilds = [:] }; return }
        guard rebuildCheck.begin(force: force) else { return }   // one runs: a forced check (after a build) makes it go round once more, with that build in it
        repeat { await checkRebuildsOnce() } while rebuildCheck.next()
        lastRebuildCheck = .now
    }
    private func checkRebuildsOnce() async {
        let checkout = settings.checkout
        guard checkout.isValid else { if !rebuilds.isEmpty { rebuilds = [:] }; return }
        let folder = checkout.folder
        let legacy = games.compactMap { g in g.lastBuild.flatMap { $0.ok && $0.nx18 == nil ? (g.id, $0.date) : nil } }
        if !legacy.isEmpty {
            let found = await Task.detached(priority: .utility) { legacy.compactMap { id, date in NX18Git.stamp(at: date, of: folder).map { (id, $0) } } }.value
            for (id, s) in found { if let i = games.firstIndex(where: { $0.id == id }) { games[i].lastBuild?.nx18 = s } }
            if !found.isEmpty { save() }
        }
        // A Mac build whose app is gone (moved to the Trash, its build folder deleted) has nothing to update: no mark. An iPhone or iPad build keeps its mark, as the game stays
        // installed on the device after its IPA goes
        let built = games.compactMap { g in g.lastBuild.flatMap { $0.ok && ($0.target != .mac || macApp(g.id) != nil) ? RebuildRule.Built(id: g.id, from: $0.nx18, titles: RebuildRule.titles(of: g.identity)) : nil } }
        let r = await Task.detached(priority: .utility) { RebuildRule.check(built, folder: folder) }.value
        if r != rebuilds { rebuilds = r }
    }

    /// Rebuild Updated Games: the marked games in a sliding window of up to three active builds (no lockstep barriers),
    /// each for the target and version of its last build; the Mac kept awake while it runs.
    func rebuildUpdated(whenCharging: Bool = false) {
        guard rebuildTask == nil else { return }
        let ids = rebuildCandidates
        guard !ids.isEmpty else { return }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Rebuilding updated games")
        rebuildProgress = (0, ids.count)
        let folder = settings.checkout.folder
        let slotLimit = min(3, ids.count)
        let env = RebuildScheduler.jobEnvironment(activeSlots: slotLimit)
        fputs("beam: rebuilding \(ids.count) updated games (sliding window, up to \(slotLimit) active)\n", stderr)
        rebuildTask = Task {
            let batchStamp = await Task.detached(priority: .utility) { NX18Git.stamp(of: folder) }.value
            await RebuildScheduler.run(items: ids, limit: slotLimit) { id in
                guard !Task.isCancelled, let b = self.games.first(where: { $0.id == id })?.lastBuild else { return }
                self.build(id, target: b.target, package: b.package, now: true, whenCharging: whenCharging,
                           precomputedStamp: batchStamp, skipRebuildCheck: true, extraEnvironment: env)
                if let t = self.jobs[id]?.task {
                    await withTaskCancellationHandler {
                        await t.value
                    } onCancel: { t.cancel() }
                }
                self.rebuildProgress?.done += 1
            }
            ProcessInfo.processInfo.endActivity(activity)
            rebuildTask = nil; rebuildProgress = nil
            await checkRebuilds(force: true)
        }
    }
    func stopRebuilding() { rebuildTask?.cancel() }

    /// Rebuild Updated Games Tonight: once, at 1 AM, whatever is marked then. The Mac does not go to sleep on its own until then (its display does); Cancel undoes it
    func rebuildTonight() {
        tonightTask?.cancel()
        let at = RebuildRule.tonight(after: .now)
        tonight = at
        let activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "Rebuild updated games tonight")
        tonightTask = Task {
            try? await Task.sleep(for: .seconds(max(at.timeIntervalSinceNow, 0)))   // the continuous clock: a Mac woken after 1 AM starts at once
            if !Task.isCancelled {
                await checkRebuilds(force: true)
                rebuildUpdated(whenCharging: Preflight.onBattery)
            }
            ProcessInfo.processInfo.endActivity(activity)
            if tonight == at { tonight = nil; tonightTask = nil }
        }
    }
    func cancelTonight() { tonightTask?.cancel(); tonightTask = nil; tonight = nil }
}

/// One rebuild check at a time. A forced check asked for while one runs is not dropped: the running check goes round once more, since what it read may be from
/// before the build that asked (a build ending during another's check), and the game would keep a stale "Update available" mark until the next one
struct RebuildCheckGate: Sendable, Equatable {
    private(set) var running = false
    private var again = false
    /// Whether the caller runs the check now; false when one runs already (a forced caller's check then runs once more after it)
    mutating func begin(force: Bool) -> Bool {
        if running { if force { again = true }; return false }
        running = true; return true
    }
    /// After a pass: true when another is due, false when the check is over
    mutating func next() -> Bool {
        if again { again = false; return true }
        running = false; return false
    }
}
