// Rebuild only what changed, in Beam's library (Virtual-Cart-Only):
// inspects playable .nx Virtual Carts, skips Data-Only carts, and rebuilds stale playable .nx carts in place
// (auto-chaining Mac .app reload when mounted).
import Foundation

extension Library {
    /// The playable Virtual Cart games Rebuild Updated Games would rebuild now: marked, `.nx`, read, not busy, and not playing.
    var rebuildCandidates: [UUID] {
        games.filter {
            rebuilds[$0.id] != nil
                && $0.isVirtualCart
                && $0.identity != nil
                && !(jobs[$0.id]?.isActive ?? false)
                && !(VirtualCartManager.shared.jobs[$0.id]?.isActive ?? false)
                && playing != $0.id
        }.map(\.id)
    }

    /// Marks playable `.nx` Virtual Carts whose NX 18 shaders or host/profile changed.
    /// Raw unconverted sources and Data-Only `.nx` carts (no embedded `nx18/manifest.json`) are skipped.
    func checkRebuilds(force: Bool = false) async {
        if !force, let last = lastRebuildCheck, Date.now.timeIntervalSince(last) < 5 { return }
        guard settings.checkout.isValid else { if !rebuilds.isEmpty { rebuilds = [:] }; return }
        guard rebuildCheck.begin(force: force) else { return }   // one runs: a forced check (after a build) makes it go round once more, with that build in it
        repeat { await checkRebuildsOnce() } while rebuildCheck.next()
        lastRebuildCheck = .now
    }

    private func checkRebuildsOnce() async {
        let checkout = settings.checkout
        guard checkout.isValid else { if !rebuilds.isEmpty { rebuilds = [:] }; return }
        let folder = checkout.folder
        let vcManager = VirtualCartManager.shared
        let currentChain = VirtualCartManager.currentDMSHChain(checkout: checkout)

        let nxGames = games.filter(\.isVirtualCart)
        let legacy = nxGames.compactMap { g in g.lastBuild.flatMap { $0.ok && $0.nx18 == nil ? (g.id, $0.date) : nil } }
        if !legacy.isEmpty {
            let found = await Task.detached(priority: .utility) { legacy.compactMap { id, date in NX18Git.stamp(at: date, of: folder).map { (id, $0) } } }.value
            for (id, s) in found { if let i = games.firstIndex(where: { $0.id == id }) { games[i].lastBuild?.nx18 = s } }
            if !found.isEmpty { save() }
        }

        var shaderStale: [UUID: RebuildRule.Reason] = [:]
        var built: [RebuildRule.Built] = []

        for g in nxGames {
            let inspection: NXCartInspection?
            if let cached = vcManager.inspections[g.id] {
                inspection = cached
            } else {
                inspection = await vcManager.inspect(game: g, checkout: checkout, verifyIntegrity: false)
            }
            // Skip Data-Only carts (no embedded nx18/manifest.json).
            guard let payload = inspection?.playablePayload else { continue }

            if let currentChain, !currentChain.isEmpty, !payload.isCurrent(for: currentChain) {
                shaderStale[g.id] = .shaders
                continue
            }
            if let b = g.macBuildRecord ?? g.lastBuild, b.ok {
                built.append(RebuildRule.Built(id: g.id, from: b.nx18, titles: RebuildRule.titles(of: g.identity)))
            } else if g.lastBuild == nil {
                // Playable .nx cart added/converted without a prior Mac build still tracks checkout/chain updates.
                built.append(RebuildRule.Built(id: g.id, from: nil, titles: RebuildRule.titles(of: g.identity)))
            }
        }

        var r = await Task.detached(priority: .utility) { RebuildRule.check(built, folder: folder) }.value
        for (id, reason) in shaderStale {
            r[id] = reason
        }
        if r != rebuilds { rebuilds = r }
        lastCheckoutQuickStamp = CheckoutQuickStamp.capture(folder)
    }

    /// Rebuild Updated Games: rebuilds stale playable `.nx` Virtual Carts in place (auto-chaining Mac `.app` reload
    /// when mounted), in a sliding window of up to three active builds; the Mac stays awake while it runs.
    func rebuildUpdated(whenCharging: Bool = false) {
        guard rebuildTask == nil else { return }
        let ids = rebuildCandidates
        guard !ids.isEmpty else { return }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Rebuilding updated Virtual Carts")
        rebuildProgress = (0, ids.count)
        let folder = settings.checkout.folder
        let slotLimit = min(3, ids.count)
        fputs("beam: rebuilding \(ids.count) updated Virtual Carts (sliding window, up to \(slotLimit) active)\n", stderr)
        rebuildTask = Task {
            let batchStamp = await Task.detached(priority: .utility) { NX18Git.stamp(of: folder) }.value
            await RebuildScheduler.run(items: ids, limit: slotLimit) { id in
                guard !Task.isCancelled else { return }
                if whenCharging {
                    while Preflight.onBattery {
                        try? await Task.sleep(for: .seconds(30), tolerance: .seconds(5))
                        if Task.isCancelled { return }
                    }
                }
                guard !Task.isCancelled,
                      self.playing != id,
                      let game = self.games.first(where: { $0.id == id }),
                      game.isVirtualCart,
                      let nxURL = VirtualCartManager.resolveVirtualCartURL(for: game) else {
                    self.rebuildProgress?.done += 1
                    return
                }
                let vcManager = VirtualCartManager.shared
                let payload = vcManager.inspections[id]?.playablePayload
                let target: VirtualCartBuildTarget = {
                    guard let payload else { return .universal }
                    if payload.hasMacShaders && payload.hasIosShaders { return .universal }
                    if payload.hasMacShaders && !payload.hasIosShaders { return .mac }
                    if !payload.hasMacShaders && payload.hasIosShaders { return .ios }
                    return .universal
                }()
                let pkg = game.lastBuild?.package ?? payload?.defaultVersion
                vcManager.buildPlayableCart(
                    gameID: id,
                    library: self,
                    outputURL: nxURL,
                    target: target,
                    package: pkg,
                    compressZstd: true,
                    switchSourceWhenDone: false
                )
                await withTaskCancellationHandler {
                    await vcManager.waitForJob(gameID: id)
                } onCancel: {
                    Task { @MainActor in vcManager.cancelJob(gameID: id) }
                }
                if case .completed = vcManager.jobs[id],
                   let idx = self.games.firstIndex(where: { $0.id == id }),
                   self.games[idx].lastBuild != nil {
                    self.games[idx].lastBuild?.nx18 = batchStamp
                    self.save(pushWidgetToDevices: false)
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
            try? await Task.sleep(for: .seconds(max(at.timeIntervalSinceNow, 0)), tolerance: .seconds(30))   // the continuous clock: a Mac woken after 1 AM starts at once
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
