// Bridge between Objective-C dual-mode boot (BeamIOSMain.m) and SwiftUI Console Mode.
// Only instantiated when Documents/active_cartridge.json is absent.
import Foundation
import Observation
import SwiftUI
import UIKit

enum BeamConsoleTab: Hashable, Sendable {
    case home
    case buildImport
    case album
    case settings
}

enum ConsoleDeepLinkAction: Equatable, Sendable {
    case playCartridge(titleID: String, skipGate: Bool)
    case joinMultiplayer(titleID: String, mode: String, networkID: String?, peerHint: String?)
    case addFriend(url: URL)
    case openFriends(friendCode: String?)
    case relaySeparateApp(titleID: String, directPlay: Bool)
    case openGameSheet(titleID: String)
    case openTab(BeamConsoleTab)
    case openNXVirtualCart(url: URL)
    case pairBeamLink(host: String, port: UInt16, code: String)
}

@Observable
@MainActor
final class ConsoleRouter {
    static let shared = ConsoleRouter()

    var selectedTab: BeamConsoleTab = .home
    var pendingAction: ConsoleDeepLinkAction?
    var pendingActivationGame: ConsoleGameItem?
    var pendingActivationSkipGate: Bool = true
    var alertTitle: String?
    var alertMessage: String?

    func presentAlert(title: String, message: String) {
        alertTitle = title
        alertMessage = message
    }

    func handleIncomingURL(_ url: URL) {
        if url.isFileURL && url.pathExtension.lowercased() == "nx" {
            selectedTab = .buildImport
            pendingAction = .openNXVirtualCart(url: url)
            return
        }
        guard let scheme = url.scheme?.lowercased() else { return }
        let action = url.host?.lowercased() ?? ""
        let pathParts = url.pathComponents.filter { $0 != "/" }
        let rawTarget = pathParts.first?.uppercased() ?? ""
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let openGate = queryItems.first(where: { $0.name == "gate" })?.value == "1"

        if scheme.hasPrefix("nx18-"), scheme.count == 21 {
            let tid = String(scheme.dropFirst(5)).uppercased()
            if Self.isValidTitleID(tid) {
                pendingAction = .playCartridge(titleID: tid, skipGate: !openGate)
            }
            return
        }

        guard scheme == "nx18beam" || scheme == "nx18hub" else {
            return
        }

        if scheme == "nx18hub" {
            if Self.isValidTitleID(rawTarget) {
                pendingAction = .relaySeparateApp(titleID: rawTarget, directPlay: action == "play")
            }
            return
        }

        switch action {
        case "pair":
            if let host = queryItems.first(where: { $0.name == "host" })?.value,
               !host.isEmpty,
               let portStr = queryItems.first(where: { $0.name == "port" })?.value,
               let port = UInt16(portStr),
               port > 0,
               let code = queryItems.first(where: { $0.name == "code" })?.value,
               !code.isEmpty {
                selectedTab = .buildImport
                pendingAction = .pairBeamLink(host: host, port: port, code: code)
            }
        case "friends":
            let code = ConsoleSocialCrypto.normalizeFriendCode(rawTarget)
            selectedTab = .home
            pendingAction = .openFriends(friendCode: code)
        case "friend":
            if ConsoleSocialFriendLink.parse(url) != nil {
                selectedTab = .home
                pendingAction = .addFriend(url: url)
            }
        case "join":
            if let rawTID = queryItems.first(where: { $0.name.lowercased() == "title" })?.value?.uppercased(),
               Self.isValidTitleID(rawTID) {
                let rawMode = (queryItems.first(where: { $0.name.lowercased() == "mode" })?.value ?? "lan").lowercased()
                let normalizedMode: String? = switch rawMode {
                case "lan", "wifi", "local": "lan"
                case "awdl", "p2p": "awdl"
                case "zt", "zerotier": "zerotier"
                default: nil
                }
                if let mode = normalizedMode {
                    let net = ConsoleMultiplayerInvite.sanitizeHex16(queryItems.first(where: { $0.name.lowercased() == "net" })?.value)
                    let peer = ConsoleMultiplayerInvite.sanitizePeerCSV(queryItems.first(where: { $0.name.lowercased() == "peer" })?.value)
                    if mode == "zerotier" && net == nil {
                        break
                    }
                    pendingAction = .joinMultiplayer(titleID: rawTID, mode: mode, networkID: net, peerHint: peer)
                }
            }
        case "play":
            if Self.isValidTitleID(rawTarget) {
                pendingAction = .playCartridge(titleID: rawTarget, skipGate: !openGate)
            }
        case "relay":
            if Self.isValidTitleID(rawTarget) {
                pendingAction = .relaySeparateApp(titleID: rawTarget, directPlay: true)
            }
        case "open":
            if rawTarget == "BUILD" {
                selectedTab = .buildImport
                pendingAction = .openTab(.buildImport)
            } else if rawTarget == "ALBUM" {
                selectedTab = .album
                pendingAction = .openTab(.album)
            } else if rawTarget == "FRIENDS" {
                selectedTab = .home
                pendingAction = .openFriends(friendCode: nil)
            } else if rawTarget == "SETTINGS" {
                selectedTab = .settings
                pendingAction = .openTab(.settings)
            } else if Self.isValidTitleID(rawTarget) {
                selectedTab = .home
                pendingAction = .openGameSheet(titleID: rawTarget)
            }
        default:
            if Self.isValidTitleID(rawTarget) {
                pendingAction = .playCartridge(titleID: rawTarget, skipGate: true)
            }
        }
    }

    nonisolated static func isValidTitleID(_ value: String) -> Bool {
        value.count == 16 && value.allSatisfy(\.isHexDigit)
    }
}

@objc(BeamIOSConsoleHosting)
@MainActor
final class BeamIOSConsoleHosting: NSObject {
    @objc nonisolated static func applyBundledUserSeedIfNeeded() {
        _ = BeamUserSeedHydrator.applyIfNeeded()
    }

    @objc static func registerBackgroundTasks() {
        BeamBackgroundPSOPrewarm.shared.registerIfPermitted()
    }

    @objc static func makeRootViewController() -> UIViewController {
        BeamConsoleGamepad.shared.resumeForConsole()
        let root = BeamIOSConsoleRootView()
        let hosting = DmHostingController(rootView: root)
        hosting.followAppearance()
        hosting.view.backgroundColor = UIColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1.0)
        return hosting
    }

    @objc static func handleOpenURL(_ url: URL) {
        ConsoleRouter.shared.handleIncomingURL(url)
    }

    @objc static func handleBackgroundURLSession(
        withIdentifier identifier: String,
        completionHandler: @escaping @Sendable () -> Void
    ) {
        BeamBackgroundDownloadCoordinator.shared.handleBackgroundSessionEvents(
            identifier: identifier,
            completionHandler: completionHandler
        )
    }
}
