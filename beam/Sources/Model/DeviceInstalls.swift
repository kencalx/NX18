// Installing a game on the player's iPhone or iPad from Beam (beam-design §3.4 Route A): the build prepares the game's Xcode project, Xcode signs it with the player's
// own account, devicectl installs it. On a free account Beam keeps within the 3 slots, swapping out the game played least recently after copying its save off,
// and offers Renew within 2 days of the 7-day expiry. Route B (another tool) gets the IPA: Show in Finder or AirDrop
import AppKit
import Foundation
import UserNotifications

/// Where the expiry reminders go: the Mac's notifications in Beam, a list in tests
@MainActor protocol ExpiryScheduler: AnyObject {
    func schedule(_ r: ExpiryReminders.Reminder)
    func cancel(_ ids: [String])
}

/// The same notification centre as Beam's build notifications (Library.notify), with a date
@MainActor final class SystemExpiryScheduler: ExpiryScheduler {
    static func askToNotify() { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
    func schedule(_ r: ExpiryReminders.Reminder) {
        Self.askToNotify()
        let c = UNMutableNotificationContent()
        c.title = r.title; c.body = r.body; c.sound = .default
        let when = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: r.fireDate)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: r.id, content: c, trigger: UNCalendarNotificationTrigger(dateMatching: when, repeats: false)))
    }
    func cancel(_ ids: [String]) { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids) }
}

/// Who signs an install: Xcode with the player's Apple account, or Beam with the player's own certificate and profile
enum Signer: Sendable {
    case xcode(XcodeTeam)
    case certificate(SigningIdentity, Profile)
    var team: XcodeTeam {
        switch self {
        case .xcode(let t): t
        case .certificate(_, let p): XcodeTeam(id: p.teamID, name: p.name, free: false)   // its bundle IDs take the profile's team's tag
        }
    }
}

/// Optimistic update to a device's app list right after an install or swap succeeds, before background reconciliation finishes.
enum DeviceAppsOptimistic {
    static func apply(existing: [DeviceApp], installedBundleID: String, installedName: String?, removedBundleID: String? = nil) -> [DeviceApp] {
        var out = existing.filter { app in
            if let removedBundleID, app.bundleID == removedBundleID { return false }
            return true
        }
        if let idx = out.firstIndex(where: { $0.bundleID == installedBundleID }) {
            out[idx] = DeviceApp(bundleID: installedBundleID, name: installedName ?? out[idx].name, version: out[idx].version, byDeveloper: true)
        } else {
            out.append(DeviceApp(bundleID: installedBundleID, name: installedName, version: nil, byDeveloper: true))
        }
        return out
    }
}

extension Library {
    /// Loads the identities in Beam's keychain and the profiles the player added
    func loadSigning() async {
        identities = await BeamKeychain.identities()
        var found: [Profile] = []
        let dir = BeamKeychain.folder.appending(path: "Profiles")
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "mobileprovision" {
            if let p = await Profile.read(f) { found.append(p) }
        }
        profiles = found.sorted { $0.name < $1.name }
    }
    /// Adds a profile: read, then kept as a copy in Beam's Signing/Profiles (the player's file stays where it was)
    func addProfile(_ file: URL) async {
        guard let p = await Profile.read(file) else { lastError = "That file is not a provisioning profile (.mobileprovision)."; return }
        let dir = BeamKeychain.folder.appending(path: "Profiles")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appending(path: "\(p.id).mobileprovision")
        try? FileManager.default.removeItem(at: dst)
        do { try FileManager.default.copyItem(at: file, to: dst) } catch { lastError = error.localizedDescription; return }
        if !p.memory { lastError = "Added, but the profile \"\(p.name)\" does not grant the Increased Memory Limit and Extended Virtual Addressing, so Beam will not sign with it. Turn both on for its App ID in your developer account and download it again." }
        await loadSigning()
    }
    func addCertificate(_ p12: URL) async {
        do { try await BeamKeychain.importP12(p12) } catch { lastError = error.localizedDescription }
        await loadSigning()
    }
    /// The certificate and profile chosen in Settings (Sign with), when both are still there
    func certificateSigner() -> (identity: SigningIdentity, profile: Profile)? {
        guard let choice = settings.signWith, choice.hasPrefix("cert:") else { return nil }
        let parts = choice.dropFirst(5).split(separator: "|").map(String.init)
        guard parts.count == 2, let i = identities.first(where: { $0.id == parts[0] }), let p = profiles.first(where: { $0.id == parts[1] }) else { return nil }
        return (i, p)
    }

    func saveInstalls() {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(at: installsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? e.encode(installs).write(to: installsFile, options: .atomic)
    }

    func setDeviceApps(_ apps: [DeviceApp], on deviceID: String) {
        deviceAppsRevision[deviceID, default: 0] &+= 1
        deviceApps[deviceID] = apps
    }

    func applyOptimisticDeviceApps(on deviceID: String, installedBundleID: String, installedName: String?, removedBundleID: String? = nil) {
        let updated = DeviceAppsOptimistic.apply(existing: deviceApps[deviceID] ?? [], installedBundleID: installedBundleID, installedName: installedName, removedBundleID: removedBundleID)
        setDeviceApps(updated, on: deviceID)
    }

    /// Single-flight, revision-gated background refresh of a device's installed app list.
    /// Cancels any earlier in-flight reconcile for `deviceID` and discards the fetched result if a newer write bumped `deviceAppsRevision[deviceID]`.
    func reconcileDeviceApps(on deviceID: String, fetch: @escaping @Sendable (String) async throws -> [DeviceApp] = { try await DeviceCtl.apps(on: $0) }) {
        reconcileTasks[deviceID]?.cancel()
        let capturedRevision = deviceAppsRevision[deviceID, default: 0]
        let token = UUID()
        reconcileTokens[deviceID] = token
        reconcileTasks[deviceID] = Task { @MainActor [weak self] in
            defer {
                if let self, self.reconcileTokens[deviceID] == token {
                    self.reconcileTasks[deviceID] = nil
                    self.reconcileTokens[deviceID] = nil
                }
            }
            guard let apps = try? await fetch(deviceID) else { return }
            guard let self, !Task.isCancelled, self.deviceAppsRevision[deviceID, default: 0] == capturedRevision else { return }
            self.setDeviceApps(apps, on: deviceID)
        }
    }

    func markDeviceConnected(_ deviceID: String, connected: Bool) {
        guard let idx = devices.firstIndex(where: { $0.id == deviceID }) else { return }
        var changed = false
        if devices[idx].connected != connected {
            devices[idx].connected = connected
            changed = true
        }
        if !connected && devices[idx].tunnelConnected {
            devices[idx].tunnelConnected = false
            changed = true
        }
        if changed { bumpStatusRevision() }
    }

    /// Quiet, single-flight device reachability refresh (`list devices` only).
    /// Coalesces concurrent calls, throttles non-forced calls within `minAge`, and leaves `lastError` untouched on transient failures.
    func refreshDevicePresence(
        force: Bool = false,
        minAge: TimeInterval = 5,
        fetchDevices: @escaping @Sendable () async throws -> [DeviceInfo] = { try await DeviceCtl.devices() },
        fetchApps: (@Sendable (String) async throws -> [DeviceApp])? = { try await DeviceCtl.apps(on: $0) }
    ) async {
        if let inFlight = devicePresenceTask {
            await inFlight.value
            if !force { return }
        }
        if !force, let last = lastDeviceRefreshAt, Date.now.timeIntervalSince(last) < minAge {
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.refreshingDevices = true
            defer {
                self.refreshingDevices = false
                self.devicePresenceTask = nil
            }
            guard let fetched = try? await fetchDevices() else { return }
            let devicesChanged = self.devices != fetched
            self.devices = fetched
            self.lastDeviceRefreshAt = .now
            if devicesChanged {
                self.bumpStatusRevision()
            }
            guard let fetchApps else { return }
            let freeTeam = self.certificateSigner() == nil && self.settings.team?.free == true
            for d in fetched where d.connected && (d.tunnelConnected || d.transport == "wired") {
                if self.deviceApps[d.id] == nil || freeTeam {
                    self.reconcileDeviceApps(on: d.id, fetch: fetchApps)
                }
            }
        }
        devicePresenceTask = task
        await task.value
    }

    func checkoutStampChanged() -> Bool {
        let checkout = settings.checkout
        guard checkout.isValid else { return false }
        let current = CheckoutQuickStamp.capture(checkout.folder)
        guard let last = lastCheckoutQuickStamp else {
            lastCheckoutQuickStamp = current
            return true
        }
        if current != last {
            lastCheckoutQuickStamp = current
            return true
        }
        return false
    }

    func refreshLiveStatuses(forceDevices: Bool = false) async {
        await refreshDevicePresence(force: forceDevices)
        await loadSigning()
        refreshIOSBuildCache()
        if checkoutStampChanged() {
            bumpStatusRevision()
            await checkRebuilds(force: true)
        } else {
            await checkRebuilds()
        }
    }

    func heartbeatTick() async {
        statusClock = .now
        if !jobs.values.contains(where: \.isActive) {
            await refreshDevicePresence(force: false, minAge: 10)
        }
        if checkoutStampChanged() {
            bumpStatusRevision()
            await checkRebuilds(force: true)
        }
    }

    func refreshDevices(fetchDevices: @Sendable () async throws -> [DeviceInfo] = { try await DeviceCtl.devices() },
                        fetchApps: @Sendable (String) async throws -> [DeviceApp] = { try await DeviceCtl.apps(on: $0) }) async {
        refreshingDevices = true
        defer { refreshingDevices = false }
        let fetched: [DeviceInfo]
        do { fetched = try await fetchDevices() } catch { lastError = error.localizedDescription; return }
        let devicesChanged = devices != fetched
        devices = fetched
        lastDeviceRefreshAt = .now
        if devicesChanged {
            bumpStatusRevision()
        }
        for d in devices where d.connected {
            let capturedRevision = deviceAppsRevision[d.id, default: 0]
            if let apps = try? await fetchApps(d.id), deviceAppsRevision[d.id, default: 0] == capturedRevision {
                setDeviceApps(apps, on: d.id)
            }
        }
    }

    /// The game's installs that are still on a device
    func installs(of game: UUID) -> [InstallRecord] { installs.filter { $0.gameID == game && !$0.removed } }

    /// Prepare, sign and install a game on a device. `swap`: the player agreed to remove the game Beam suggested (a free account's 4th game).
    /// `forceSign`: always re-sign even if the existing signed `.app` still covers this device/profile (used by explicit Renew).
    /// `reconcileAfterFinish`: kicks off single-flight background `DeviceCtl.apps` reconciliation after optimistic finish (`renewAll` passes `false` and coalesces once per device).
    func install(_ id: UUID, on device: DeviceInfo, swap: Bool = false, forceSign: Bool = false, reconcileAfterFinish: Bool = true) {
        guard !(jobs[id]?.isActive ?? false), let g = games.first(where: { $0.id == id }), let ident = g.identity else { return }
        let signer: Signer
        if let c = certificateSigner() { signer = .certificate(c.identity, c.profile) }
        else {
            guard let team = settings.team else { lastError = DeviceError.noTeam.errorDescription; return }
            if team.free { lastError = MemoryEntitlements.freeTeamText; return }   // the memory entitlements are mandatory, and a Personal Team cannot have them
            signer = .xcode(team)
        }
        let team = signer.team
        if device.developerMode == false { lastError = DeviceError.developerModeOff(device.name).errorDescription; return }
        let checkout = settings.checkout
        guard let py = checkout.python() else { lastError = "No Python with NX 18's build modules. Run NX 18's setup (scripts/release/nx18-setup.sh)."; return }
        if ident.needsKeys && settings.keys == nil { lastError = "This game's NSP files need your console's keys. Choose prod.keys in Settings."; return }
        let target = BuildRequest.Target.forDevice(device)   // an M3-or-later iPad gets the iPad build (the iPhone build's A20 code stops an M3 or M4 iPad); an iPhone and the iPad mini 8 the A20 build
        if target == .iPad && !checkout.knows("--device") { lastError = "This copy of NX 18 cannot build for iPad yet. Update NX 18, then install again."; return }
        let job = BuildJob(gameID: id, target: target)
        job.device = device.name
        jobs[id] = job
        job.task = Task {
            defer {
                updateDock()
                noteJobFinished()
            }
            await BuildActivity.withActivity("Installing \(g.title) on \(device.name)") {
                job.state = .checking; job.stageName = "Looking at \(device.name)"; updateDock()
                let apps: [DeviceApp]
                do { apps = try await DeviceCtl.apps(on: device.id); setDeviceApps(apps, on: device.id); markDeviceConnected(device.id, connected: true) }
                catch {
                    if !Task.isCancelled { Task { await self.refreshDevicePresence(force: true) } }
                    job.state = Task.isCancelled ? .cancelled : .failed(DeviceError.notConnected(device.name).errorDescription! + " (\(error.localizedDescription))"); return
                }
                if Task.isCancelled { job.state = .cancelled; return }   // a Cancel while devicectl listed the apps: none of what follows starts
                let known = installs.first { $0.gameID == id && $0.deviceID == device.id }?.bundleID
                var bundleID = known ?? XcodeSigning.bundleID(titleID: ident.titleId, team: team, onDevice: apps)
                if case .certificate(let identity, let profile) = signer {   // the profile decides: its own App ID, or the game's under a wildcard
                    bundleID = profile.bundleID(forGame: bundleID)
                    if let why = profile.problem(identity: identity, deviceUDID: device.udid, bundleID: bundleID) { job.state = .failed(why); return }
                }
                var victim: InstallRecord?
                switch Slots.plan(installing: bundleID, freeTeam: team.free, onDevice: apps, records: installs) {
                case .fits: break
                case .full:
                    job.state = .failed("This device already has 3 apps from a free account, none of them installed by Beam. Remove one on the device, then install again."); return
                case .replaces(let b):
                    guard swap else {
                        let title = installs.first { $0.bundleID == b }.flatMap { r in games.first { $0.id == r.gameID }?.title } ?? b
                        job.state = .cancelled; jobs[id] = nil
                        swapQuestion = SwapQuestion(gameID: id, device: device, victim: b, victimTitle: title); return
                    }
                    victim = installs.first { $0.bundleID == b && $0.deviceID == device.id && !$0.removed }
                }
                if team.free && known == nil && Slots.appIDsThisWeek(installs) >= Slots.weeklyAppIDs {
                    job.state = .failed("This Apple account registered 10 new App IDs this week, the most a free account may. Reinstall a game you already have, or wait a few days."); return
                }
                // 1. the build: the game's Xcode project (Xcode signing), direct staged `.app` (certificate with --out-app), or IPA (older checkout)
                let work = BuildRequest.defaultWorkDir(source: g.source, titleId: ident.titleId, buildSpace: settings.buildSpace)
                job.workDir = work
                var req = BuildRequest(source: g.source, target: target, keys: ident.needsKeys ? settings.keys : nil, package: nil, titleId: nil, workDir: work)
                dress(&req, g, ident)
                if req.languages != nil && !checkout.knows("--languages") { req.languages = nil }
                req.romfsSeparate = effectiveSeparateGameFiles(for: g, identity: ident, checkout: checkout)
                let isCert: Bool
                if case .certificate = signer { isCert = true } else { isCert = false }
                let knowsOutApp = checkout.knows("--out-app")
                if !isCert { req.xcode = .init(bundleID: bundleID, teamID: team.id, workspace: work.appending(path: "Beam.xcworkspace")) }
                if target == .iPad, let gpu = IPadGPU.gpu(for: device) {   // this iPad's GPU alone (an unknown iPad: the full list). The script's pso_offline.py then keeps only its archive
                    req.gpu = gpu
                    if req.xcode == nil && !knowsOutApp {   // the certificate route's IPA (legacy checkout): its own name in the build folder
                        req.output = IPadGPU.installIPA(work: work, gpu: gpu)
                        for f in IPadGPU.otherInstallIPAs(work: work, gpu: gpu) { try? FileManager.default.removeItem(at: f) }
                    }
                }
                if isCert && knowsOutApp {
                    req.outApp = Resigner.stagedApp(work: work, target: target, gpu: req.gpu)
                    req.output = nil
                    for f in Resigner.otherStagedApps(work: work, target: target, keeping: req.gpu) { try? FileManager.default.removeItem(at: f) }
                }
                let checkoutFolder = checkout.folder
                let reqSnapshot = req
                let bundleIDSnapshot = bundleID
                let fingerprint = await Task.detached(priority: .utility) {
                    let stamp = NX18Git.stamp(of: checkoutFolder)
                    return InstallBuildFingerprint.capture(req: reqSnapshot, bundleID: bundleIDSnapshot, nx18: stamp)
                }.value
                let existingRecord = installs.first { $0.gameID == id && $0.deviceID == device.id }
                let fastArtifact = (rebuilds[id] == nil) ? FastRenew.reusableArtifact(existing: existingRecord, current: fingerprint, isCertificate: isCert, work: work, checkoutKnowsOutApp: knowsOutApp) : nil
                if fastArtifact == nil {
                    Resigner.discard(Resigner.signedApp(work: work, target: target, gpu: req.gpu))
                    await runScript(job, req, py: py, checkout: checkout, keepRunningOnSuccess: true)
                    guard job.state == .running else {
                        await Task.detached(priority: .utility) { BuildCleanup.cleanTempFiles(in: work) }.value
                        return
                    }
                }
                job.state = .running
                job.enterDevicePhase("Preparing to sign"); updateDock()
                // Materialize the three seed folders concurrently: Profile, global controls, and per-game touch/controller layout
                async let seedTask = ProfileSetup.seed()
                async let controlsTask = BeamControls.seed()
                async let gameControlsTask = BeamGameControls.seed(titleID: ident.titleId)
                let seed = await seedTask
                defer { if let seed { try? FileManager.default.removeItem(at: seed.deletingLastPathComponent()) } }
                let controls = await controlsTask
                defer { if let controls { try? FileManager.default.removeItem(at: controls.deletingLastPathComponent()) } }
                let gameControls = await gameControlsTask
                defer { if let gameControls { try? FileManager.default.removeItem(at: gameControls.deletingLastPathComponent()) } }
                let currentSeedsDigest = InstallSeeds.digest(profile: seed, controls: controls, gameControls: gameControls)
                let currentSignerKey: String
                switch signer {
                case .xcode(let t): currentSignerKey = "xcode:\(t.id)"
                case .certificate(let identity, let profile): currentSignerKey = "cert:\(identity.id)|\(profile.id)"
                }
                let canReuseSigned = fastArtifact != nil && !forceSign
                    && existingRecord?.seedsDigest == currentSeedsDigest
                    && existingRecord?.signerKey == currentSignerKey
                var unpacked: URL?   // the certificate route's copy of the app (resign/), gone after the install, on success or failure
                do {
                    defer { if let unpacked { Resigner.discard(unpacked) } }
                    try Task.checkCancellation()   // a Cancel between the build and signing, or between the stages below, stops at the next one (each tool also stops on it)
                    // 2. signed: by Xcode with the player's account, or by Beam with the player's certificate and profile; both memory entitlements or no install
                    let app: URL, prov: ProvisioningInfo?
                    var entitlementsVerified = false
                    switch signer {
                    case .xcode(let t):
                        if canReuseSigned, let hit = await XcodeSigning.reusableSignedApp(work: work, target: target, bundleID: bundleID, separateRomFS: req.romfsSeparate, teamID: t.id, deviceUDID: device.udid) {
                            job.enterDevicePhase("Using signed app", step: t.label); updateDock()
                            app = hit.app; prov = hit.prov; entitlementsVerified = true
                        } else {
                            job.enterDevicePhase("Signing with your Apple account", step: t.label); updateDock()
                            app = try await XcodeSigning.sign(work: work, titleID: ident.titleId, device: device, team: t, target: target, profileSeed: seed, controlsSeed: controls, gameControlsSeed: gameControls)   // the project's resource phase copies them
                            async let provTask = ProvisioningInfo.of(app: app)
                            async let entTask = MemoryEntitlements.signed(app)
                            prov = await provTask
                            entitlementsVerified = await entTask
                        }
                    case .certificate(let identity, let profile):
                        if canReuseSigned, let hit = await Resigner.reusableSignedApp(work: work, target: target, gpu: req.gpu, bundleID: bundleID, separateRomFS: req.romfsSeparate, identity: identity, profile: profile, deviceUDID: device.udid) {
                            job.enterDevicePhase("Using signed app", step: identity.shownName); updateDock()
                            app = hit.app; prov = hit.prov; entitlementsVerified = true
                        } else {
                            job.enterDevicePhase("Signing with your certificate", step: identity.shownName); updateDock()
                            let resign = work.appending(path: "resign")
                            unpacked = resign
                            let stagedApp: URL
                            if let staged = fastArtifact ?? req.outApp, FileManager.default.fileExists(atPath: staged.appending(path: "Info.plist").path) {
                                stagedApp = try await Resigner.stage(app: staged, into: resign)
                            } else {
                                guard let ipa = job.game?.out.map(URL.init(fileURLWithPath:)), FileManager.default.fileExists(atPath: ipa.path) else { throw DeviceError.noApp }
                                stagedApp = try await Resigner.unpack(ipa: ipa, into: resign)
                            }
                            if let seed { ProfileSetup.writeSeed(from: seed, to: stagedApp.appending(path: NX18Profile.seedFolder)) }   // into the unpacked app, sealed by the signature below
                            if let controls { BeamControls.writeSeed(from: controls, to: stagedApp.appending(path: NX18Controls.seedFolder)) }
                            if let gameControls { BeamGameControls.copySeed(gameControls, into: stagedApp) }
                            try await Resigner.sign(app: stagedApp, identity: identity, profile: profile, bundleID: bundleID)
                            let dst = Resigner.signedApp(work: work, target: target, gpu: req.gpu)
                            app = Resigner.retainSignedApp(stagedApp, at: dst, work: work, target: target, gpu: req.gpu, allowRetention: Resigner.supportsClones(at: work))
                            prov = ProvisioningInfo(expires: profile.expires, increasedMemoryLimit: profile.memory, extendedVirtualAddressing: profile.memory)
                            entitlementsVerified = true
                        }
                    }
                    guard entitlementsVerified, prov?.grantsMemory == true else { throw DeviceError.signing(MemoryEntitlements.missingText) }
                    try Task.checkCancellation()
                    // 3. a swap: the save off the device first, then the old game removed
                    if let v = victim {
                        job.enterDevicePhase("Making room", step: "Copying the save of \(games.first { $0.id == v.gameID }?.title ?? v.bundleID) to this Mac"); updateDock()
                        let copy = Library.defaultFolder.appending(path: "Saves/\(v.bundleID)/\(Int(Date.now.timeIntervalSince1970))")
                        try await DeviceCtl.copySave(of: v.bundleID, on: device.id, to: copy)
                        try await DeviceCtl.uninstall(v.bundleID, on: device.id)
                        if let i = installs.firstIndex(of: v) { installs[i].removed = true; installs[i].savedCopy = copy }
                    }
                    // 4. installed; a save Beam copied off at an earlier swap goes back
                    try Task.checkCancellation()
                    job.enterDevicePhase("Installing on \(device.name)"); updateDock()
                    let installStream = AsyncStream<Double>.makeStream()
                    let installTask = Task {
                        defer { installStream.continuation.finish() }
                        try await DeviceCtl.install(app, on: device.id) { f in
                            installStream.continuation.yield(f)
                        }
                    }
                    try await withTaskCancellationHandler {
                        for await f in installStream.stream {
                            job.fraction = f
                            job.step = "\(Int((f * 100).rounded()))%"
                            self.updateDock()
                        }
                        try await installTask.value
                    } onCancel: {
                        installTask.cancel()
                    }
                    let earlier = installs.firstIndex { $0.bundleID == bundleID && $0.deviceID == device.id }
                    if let e = earlier, installs[e].removed, let copy = installs[e].savedCopy {
                        job.enterDevicePhase("Putting the save back"); updateDock()
                        let inner = copy.appending(path: "save")   // devicectl copies the folder itself into the destination
                        try await DeviceCtl.restoreSave(FileManager.default.fileExists(atPath: inner.path) ? inner : copy, of: bundleID, on: device.id)
                    }
                    let currentRomfsIdentity = req.romfsSeparate
                        ? RomFSPusher.parseIdentity((try? String(contentsOf: app.appending(path: "romfs.id"), encoding: .utf8)) ?? "")?.rawLine
                        : nil
                    let preserveSynced = req.romfsSeparate && existingRecord?.romfsSynced == true && (
                        (currentRomfsIdentity != nil && existingRecord?.romfsIdentity == currentRomfsIdentity)
                        || (existingRecord?.romfsIdentity == nil && fastArtifact != nil)
                    )
                    var rec = InstallRecord(deviceID: device.id, deviceName: device.name, gameID: id, bundleID: bundleID, titleID: ident.titleId,
                                            installed: earlier.map { installs[$0].installed } ?? .now, expires: prov?.expires, freeTeam: team.free,
                                            increasedMemoryLimit: prov?.increasedMemoryLimit ?? false, lastPlayed: earlier.flatMap { installs[$0].lastPlayed },
                                            appManual: fastArtifact != nil ? existingRecord?.appManual : .of(job.art), buildFingerprint: fingerprint,
                                            seedsDigest: currentSeedsDigest, signerKey: currentSignerKey,
                                            romfsSynced: req.romfsSeparate ? preserveSynced : nil,
                                            romfsIdentity: req.romfsSeparate && preserveSynced ? currentRomfsIdentity : nil)
                    if let e = earlier { installs[e] = rec } else { installs.append(rec) }
                    if req.romfsSeparate {
                        try Task.checkCancellation()
                        job.enterDevicePhase("Copying game files to \(device.name)", step: "Checking device"); updateDock()
                        try await RomFSPusher.sync(app: app, work: work, bundleID: bundleID, device: device, onInvalidateRemote: {
                            if let e = self.installs.firstIndex(where: { $0.bundleID == bundleID && $0.deviceID == device.id }) {
                                self.installs[e].romfsSynced = false
                                self.installs[e].romfsIdentity = nil
                            }
                        }) { step, frac in
                            job.step = step; job.fraction = frac; self.updateDock()
                        }
                        rec.romfsSynced = true
                        rec.romfsIdentity = currentRomfsIdentity
                        if let e = installs.firstIndex(where: { $0.bundleID == bundleID && $0.deviceID == device.id }) {
                            installs[e].romfsSynced = true
                            installs[e].romfsIdentity = currentRomfsIdentity
                        }
                    }
                    markDeviceConnected(device.id, connected: true)
                    applyOptimisticDeviceApps(on: device.id, installedBundleID: bundleID, installedName: g.title, removedBundleID: victim?.bundleID)
                    job.state = .done
                    if settings.cleanAfterBuild {
                        if let gi = games.firstIndex(where: { $0.id == id }) {
                            let movedBuilt = BuildCleanup.preserveIconIfInsidePurgedArea(iconPath: games[gi].builtIcon, work: work)
                            let movedLast = BuildCleanup.preserveIconIfInsidePurgedArea(iconPath: games[gi].lastBuild?.icon, work: work)
                            if movedBuilt != games[gi].builtIcon || movedLast != games[gi].lastBuild?.icon {
                                games[gi].builtIcon = movedBuilt
                                games[gi].lastBuild?.icon = movedLast
                                save()
                            }
                        }
                        await Task.detached(priority: .utility) { BuildCleanup.purgeHeavyBuildArtifacts(in: work) }.value
                    }
                    updateDock()
                    notify(g.title, ok: true, target: target, game: id, installedOn: device.name)
                    if reconcileAfterFinish { reconcileDeviceApps(on: device.id) }
                } catch {
                    if !Task.isCancelled { Task { await self.refreshDevicePresence(force: true) } }
                    job.state = Task.isCancelled ? .cancelled : .failed(error.localizedDescription)   // a stopped tool fails with its own message: the Cancel is why
                }
                await Task.detached(priority: .utility) { BuildCleanup.cleanTempFiles(in: work) }.value
            }
        }
    }

    /// Resumes an interrupted Separate-mode game-file transfer without rebuilding, re-signing, or re-installing the app.
    func resumeRomFS(_ r: InstallRecord) {
        guard !(jobs[r.gameID]?.isActive ?? false),
              let d = devices.first(where: { $0.id == r.deviceID }) else {
            if devices.first(where: { $0.id == r.deviceID }) == nil {
                lastError = DeviceError.notConnected(r.deviceName).errorDescription
            }
            return
        }
        guard let g = games.first(where: { $0.id == r.gameID }), let ident = g.identity else { return }
        let target = r.buildFingerprint?.target ?? BuildRequest.Target.forDevice(d)
        let gpu = r.buildFingerprint?.gpu ?? (target == .iPad ? IPadGPU.gpu(for: d) : nil)
        let work = BuildRequest.defaultWorkDir(source: g.source, titleId: ident.titleId, buildSpace: settings.buildSpace)
        let fm = FileManager.default
        var candidateApp: URL?
        for c in [Resigner.signedApp(work: work, target: target, gpu: gpu), Resigner.stagedApp(work: work, target: target, gpu: gpu)] {
            if fm.fileExists(atPath: c.appending(path: "romfs.id").path) { candidateApp = c; break }
        }
        if candidateApp == nil {
            let products = XcodeSigning.paths(work: work, target: target).derived.appending(path: "Build/Products/Release-iphoneos")
            candidateApp = (try? fm.contentsOfDirectory(at: products, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))?
                .first { $0.pathExtension == "app" && !$0.lastPathComponent.hasPrefix(".") && fm.fileExists(atPath: $0.appending(path: "romfs.id").path) }
        }
        guard let app = candidateApp else {
            lastError = "The signed app for \(g.title) was not found in \(work.path). Choose Install to rebuild it."
            return
        }
        let job = BuildJob(gameID: r.gameID, target: target)
        job.device = d.name
        job.workDir = work
        jobs[r.gameID] = job
        job.task = Task {
            defer {
                updateDock()
                noteJobFinished()
            }
            await BuildActivity.withActivity("Copying game files for \(g.title) to \(d.name)") {
                job.state = .running
                job.enterDevicePhase("Copying game files to \(d.name)", step: "Checking device"); updateDock()
                do {
                    let currentRomfsIdentity = RomFSPusher.parseIdentity((try? String(contentsOf: app.appending(path: "romfs.id"), encoding: .utf8)) ?? "")?.rawLine
                    try await RomFSPusher.sync(app: app, work: work, bundleID: r.bundleID, device: d, onInvalidateRemote: {
                        if let idx = self.installs.firstIndex(where: { $0.id == r.id }) {
                            self.installs[idx].romfsSynced = false
                            self.installs[idx].romfsIdentity = nil
                        }
                    }) { step, frac in
                        job.step = step; job.fraction = frac; self.updateDock()
                    }
                    if let idx = installs.firstIndex(where: { $0.id == r.id }) {
                        installs[idx].romfsSynced = true
                        installs[idx].romfsIdentity = currentRomfsIdentity
                    }
                    markDeviceConnected(d.id, connected: true)
                    job.state = .done
                    if settings.cleanAfterBuild {
                        if let gi = games.firstIndex(where: { $0.id == r.gameID }) {
                            let movedBuilt = BuildCleanup.preserveIconIfInsidePurgedArea(iconPath: games[gi].builtIcon, work: work)
                            let movedLast = BuildCleanup.preserveIconIfInsidePurgedArea(iconPath: games[gi].lastBuild?.icon, work: work)
                            if movedBuilt != games[gi].builtIcon || movedLast != games[gi].lastBuild?.icon {
                                games[gi].builtIcon = movedBuilt
                                games[gi].lastBuild?.icon = movedLast
                                save()
                            }
                        }
                        await Task.detached(priority: .utility) { BuildCleanup.purgeHeavyBuildArtifacts(in: work) }.value
                    }
                    updateDock()
                    notify(g.title, ok: true, target: target, game: r.gameID, installedOn: d.name)
                    reconcileDeviceApps(on: d.id)
                } catch {
                    if !Task.isCancelled { Task { await self.refreshDevicePresence(force: true) } }
                    job.state = Task.isCancelled ? .cancelled : .failed(error.localizedDescription)
                }
                await Task.detached(priority: .utility) { BuildCleanup.cleanTempFiles(in: work) }.value
            }
        }
    }

    /// Renew: the same build signed and installed again (fast: CoreDevice sends only what changed), with the Profile as it is now
    func renew(_ r: InstallRecord, reconcileAfterFinish: Bool = true) {
        guard let d = devices.first(where: { $0.id == r.deviceID }) else { lastError = DeviceError.notConnected(r.deviceName).errorDescription; return }
        install(r.gameID, on: d, forceSign: true, reconcileAfterFinish: reconcileAfterFinish)
    }

    /// Renew All (Home's X, the library's toolbar): refreshes the devices, renews each due install on a connected one, one after the other, then says how it went
    func renewAll() {
        guard !renewingAll else { return }
        renewingAll = true
        Task {
            defer { renewingAll = false }
            await BuildActivity.withActivity("Renewing games on connected devices") {
                await refreshDevices()
                let plan = RenewAll.plan(installs: installs, devices: devices)
                var renewed = 0, failed = 0
                var touchedDevices: Set<String> = []
                for r in plan.renew {
                    let before = jobs[r.gameID]
                    renew(r, reconcileAfterFinish: false)
                    guard let job = jobs[r.gameID], job !== before else { failed += 1; continue }   // not started: the reason is in Beam's alert
                    touchedDevices.insert(r.deviceID)
                    await job.task?.value
                    if job.state == .done { renewed += 1 } else { failed += 1 }
                }
                for devID in touchedDevices { reconcileDeviceApps(on: devID) }
                renewNote = RenewAll.summary(renewed: renewed, failed: failed, notConnected: plan.notConnected)
            }
        }
    }
    /// Any install within 2 days of its expiry, or past it (Renew All shows then)
    func renewDue(now: Date = .now) -> Bool { installs.contains { !$0.removed && $0.renewDue(now: now) } }
    func expiryBadge(_ game: UUID, now: Date = .now) -> ExpiryBadge? { ExpiryBadge.make(installs(of: game), now: now) }

    /// The reminders follow the installs: one per install, replaced when it is renewed, withdrawn when it goes (Library.installs' didSet)
    func syncReminders(from old: [InstallRecord]) {
        let c = ExpiryReminders.changes(old: old, new: installs, title: { id in self.games.first { $0.id == id }?.title ?? "A game" })
        if !c.cancel.isEmpty { reminders.cancel(c.cancel) }
        for r in c.schedule { reminders.schedule(r) }
    }

    func launch(_ r: InstallRecord) {
        Task {
            do {
                try await DeviceCtl.launch(r.bundleID, on: r.deviceID)
                markDeviceConnected(r.deviceID, connected: true)
                if let i = installs.firstIndex(of: r) { installs[i].lastPlayed = .now }
            } catch {
                Task { await self.refreshDevicePresence(force: true) }
                lastError = error.localizedDescription
            }
        }
    }

    // Route B: the IPA for another sideloading tool
    func ipa(_ id: UUID) -> URL? {
        guard let b = games.first(where: { $0.id == id })?.lastBuild, b.ok, b.target.isIOS, let out = b.output, out.hasSuffix(".ipa"),
              FileManager.default.fileExists(atPath: out) else { return nil }
        return URL(fileURLWithPath: out)
    }
    func airDrop(_ url: URL) { NSSharingService(named: .sendViaAirDrop)?.perform(withItems: [url]) }
}
