// Lightweight GCController focus driver for outer iOS Beam chrome (All Games Grid, Album, TV Docked mode).
// Uses a handler stack so only the topmost active overlay consumes input, and pauses automatically
// when Gameplay Mode starts or when LauncherView handles its own controller input on the Game Page.
import Foundation
import GameController
import Observation
import SwiftUI

enum BeamPadAction: Sendable, Equatable {
    case up
    case down
    case left
    case right
    case confirm       // A / Cross
    case cancel        // B / Circle
    case shoulderLeft  // L1
    case shoulderRight // R1
    case actionX       // X / Square
    case actionY       // Y / Triangle
    case optionsMinus  // - / Options
    case menu          // + / Menu
}

@Observable
@MainActor
final class BeamConsoleGamepad {
    static let shared = BeamConsoleGamepad()

    private(set) var connectedCount: Int = 0
    private(set) var isPausedForGameplay: Bool = false
    private(set) var isPausedForStream: Bool = false
    var hasConnectedController: Bool { connectedCount > 0 }
    private var isPaused: Bool { isPausedForGameplay || isPausedForStream }

    @ObservationIgnored private var handlerStack: [(token: UUID, handler: @MainActor (BeamPadAction) -> Void)] = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var attachedControllers: Set<ObjectIdentifier> = []
    @ObservationIgnored private var heldDirection: BeamPadAction?
    @ObservationIgnored private var repeatTask: Task<Void, Never>?

    private init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshConnectedCount()
                if !self.handlerStack.isEmpty && !self.isPaused {
                    self.attachAll(forceRebind: false)
                }
            }
        })
        observers.append(nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.clearRepeat()
                let live = Set(GCController.controllers().map { ObjectIdentifier($0) })
                self.attachedControllers.formIntersection(live)
                self.refreshConnectedCount()
            }
        })
        observers.append(nc.addObserver(forName: Notification.Name("NX18BeamWillEnterGameplay"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isPausedForGameplay = true
                self?.clearRepeat()
                self?.detachAll()
            }
        })
        refreshConnectedCount()
    }

    func resumeForConsole() {
        isPausedForGameplay = false
        refreshConnectedCount()
        if !handlerStack.isEmpty && !isPaused {
            attachAll(forceRebind: true)
        }
    }

    func pauseForStream() {
        isPausedForStream = true
        clearRepeat()
        detachAll()
    }

    func resumeFromStream() {
        isPausedForStream = false
        refreshConnectedCount()
        if !handlerStack.isEmpty && !isPaused {
            attachAll(forceRebind: true)
        }
    }

    func stopForGameplay() {
        isPausedForGameplay = true
        isPausedForStream = false
        clearRepeat()
        handlerStack.removeAll()
        detachAll()
    }

    @discardableResult
    func pushHandler(_ handler: @escaping @MainActor (BeamPadAction) -> Void) -> UUID {
        let token = UUID()
        handlerStack.append((token, handler))
        clearRepeat()
        if !isPaused {
            attachAll(forceRebind: true)
        }
        return token
    }

    func popHandler(_ token: UUID) {
        handlerStack.removeAll { $0.token == token }
        clearRepeat()
        if handlerStack.isEmpty {
            detachAll()
        } else if !isPaused {
            attachAll(forceRebind: true)
        }
    }

    private func detachAll() {
        for ctrl in GCController.controllers() {
            if let pad = ctrl.extendedGamepad {
                pad.dpad.valueChangedHandler = nil
                pad.leftThumbstick.valueChangedHandler = nil
                pad.buttonA.pressedChangedHandler = nil
                pad.buttonB.pressedChangedHandler = nil
                pad.buttonX.pressedChangedHandler = nil
                pad.buttonY.pressedChangedHandler = nil
                pad.buttonOptions?.pressedChangedHandler = nil
                pad.leftShoulder.pressedChangedHandler = nil
                pad.rightShoulder.pressedChangedHandler = nil
                pad.buttonMenu.pressedChangedHandler = nil
            } else if let micro = ctrl.microGamepad {
                micro.dpad.valueChangedHandler = nil
                micro.buttonA.pressedChangedHandler = nil
                micro.buttonX.pressedChangedHandler = nil
            }
        }
        attachedControllers.removeAll()
    }

    private func emit(_ action: BeamPadAction) {
        guard !isPaused, let top = handlerStack.last else { return }
        top.handler(action)
    }

    private func refreshConnectedCount() {
        connectedCount = GCController.controllers().count
    }

    private func attachAll(forceRebind: Bool = false) {
        let ctrls = GCController.controllers()
        connectedCount = ctrls.count
        let live = Set(ctrls.map { ObjectIdentifier($0) })
        attachedControllers.formIntersection(live)
        for ctrl in ctrls {
            let oid = ObjectIdentifier(ctrl)
            if !forceRebind && attachedControllers.contains(oid) { continue }
            attachedControllers.insert(oid)
            ctrl.handlerQueue = .main

            if let pad = ctrl.extendedGamepad {
                pad.dpad.valueChangedHandler = { [weak self] _, x, y in
                    MainActor.assumeIsolated {
                        self?.handleDirection(x: x, y: y)
                    }
                }
                pad.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in
                    MainActor.assumeIsolated {
                        self?.handleDirection(x: x, y: y)
                    }
                }
                pad.buttonA.pressedChangedHandler = { [weak self] _, _, pressed in
                    if pressed { MainActor.assumeIsolated { self?.emit(.confirm) } }
                }
                pad.buttonB.pressedChangedHandler = { [weak self] _, _, pressed in
                    if pressed { MainActor.assumeIsolated { self?.emit(.cancel) } }
                }
                pad.buttonX.pressedChangedHandler = { [weak self] _, _, pressed in
                    if pressed { MainActor.assumeIsolated { self?.emit(.actionX) } }
                }
                pad.buttonY.pressedChangedHandler = { [weak self] _, _, pressed in
                    if pressed { MainActor.assumeIsolated { self?.emit(.actionY) } }
                }
                pad.buttonOptions?.pressedChangedHandler = { [weak self] _, _, pressed in
                    if pressed { MainActor.assumeIsolated { self?.emit(.optionsMinus) } }
                }
                pad.leftShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
                    if pressed { MainActor.assumeIsolated { self?.emit(.shoulderLeft) } }
                }
                pad.rightShoulder.pressedChangedHandler = { [weak self] _, _, pressed in
                    if pressed { MainActor.assumeIsolated { self?.emit(.shoulderRight) } }
                }
                pad.buttonMenu.pressedChangedHandler = { [weak self] _, _, pressed in
                    if pressed { MainActor.assumeIsolated { self?.emit(.menu) } }
                }
            } else if let micro = ctrl.microGamepad {
                micro.dpad.valueChangedHandler = { [weak self] _, x, y in
                    MainActor.assumeIsolated {
                        self?.handleDirection(x: x, y: y)
                    }
                }
                micro.buttonA.pressedChangedHandler = { [weak self] _, _, pressed in
                    if pressed { MainActor.assumeIsolated { self?.emit(.confirm) } }
                }
                micro.buttonX.pressedChangedHandler = { [weak self] _, _, pressed in
                    if pressed { MainActor.assumeIsolated { self?.emit(.actionX) } }
                }
            }
        }
    }

    private func handleDirection(x: Float, y: Float) {
        let dead: Float = 0.55
        let next: BeamPadAction?
        if abs(x) >= abs(y) {
            next = x > dead ? .right : (x < -dead ? .left : nil)
        } else {
            next = y > dead ? .up : (y < -dead ? .down : nil)
        }
        guard next != heldDirection else { return }
        clearRepeat()
        heldDirection = next
        guard let dir = next else { return }
        emit(dir)
        repeatTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            while !Task.isCancelled, let self, self.heldDirection == dir {
                self.emit(dir)
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    private func clearRepeat() {
        heldDirection = nil
        repeatTask?.cancel()
        repeatTask = nil
    }
}

extension View {
    func beamControllerFocus(_ focused: Bool, cornerRadius: CGFloat = 14, lineWidth: CGFloat = 2.5) -> some View {
        overlay {
            if focused {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: lineWidth)
            }
        }
    }

    func beamControllerCapsuleFocus(_ focused: Bool, lineWidth: CGFloat = 2.5) -> some View {
        overlay {
            if focused {
                Capsule()
                    .strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: lineWidth)
            }
        }
    }

    func beamControllerCircleFocus(_ focused: Bool, lineWidth: CGFloat = 2.5) -> some View {
        overlay {
            if focused {
                Circle()
                    .strokeBorder(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center), lineWidth: lineWidth)
            }
        }
    }
}
