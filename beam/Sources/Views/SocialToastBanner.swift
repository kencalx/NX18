// Switch 2 Liquid Glass X3 toast banner (top-leading) and floating GameChat speaking pill (top-trailing).
import SwiftUI

struct SocialToastBannerView: View {
    @Environment(Library.self) private var library
    @Environment(BeamSettings.self) private var settings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var social: SocialManager { SocialManager.shared }

    var body: some View {
        Group {
            if let toast = social.activeToast {
                HStack(spacing: 10) {
                    Image(systemName: toast.symbol)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(GateColor.line)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(GateColor.well))
                        .overlay(Circle().strokeBorder(GateColor.hairline, lineWidth: 1))

                    VStack(alignment: .leading, spacing: 1) {
                        Text(toast.title)
                            .nxFont(.callout, weight: .bold)
                            .foregroundStyle(HomeColor.text)
                            .lineLimit(1)
                        if !toast.subtitle.isEmpty {
                            Text(toast.subtitle)
                                .nxFont(.caption)
                                .foregroundStyle(HomeColor.muted)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 6)

                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            social.dismissToast()
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(HomeColor.muted)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(GateColor.well.opacity(0.75)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss notification")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: 340, alignment: .leading)
                .homeSurface(Capsule(), interactive: true)
                .contentShape(Capsule())
                .onTapGesture {
                    handleTap(toast)
                }
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: social.activeToast?.id)
        .nxTextRoot()
    }

    private func handleTap(_ toast: SocialToastEvent) {
        social.dismissToast()
        if let roomStr = toast.roomURL,
           let url = URL(string: roomStr),
           let invite = BeamMultiplayerInvite.parse(url) {
            if invite.mode == .zerotier, let net = invite.zeroTierNetworkID, !settings.isZeroTierNetworkIDValid {
                settings.zeroTierNetworkID = net
            }
            if let match = library.games.first(where: { $0.identity?.titleId.uppercased() == invite.titleID }) {
                library.openPage(match.id)
                if library.macApp(match.id) != nil {
                    library.play(match.id, multiplayerOverride: invite.launchOverride)
                }
                return
            }
        }
        openWindow(id: "friends")
    }
}

struct GameChatFloatingPill: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var voice: VoicePartyManager { VoicePartyManager.shared }

    var body: some View {
        Group {
            if voice.isActive {
                let speaking = voice.isLocalSpeaking || voice.isPeerSpeaking
                HStack(spacing: 8) {
                    Circle()
                        .fill(speaking ? Color.green : (voice.isMuted ? NX18Palette.coral : GateColor.line))
                        .frame(width: 8, height: 8)
                        .scaleEffect(speaking && !reduceMotion ? 1.28 : 1.0)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: speaking)

                    VStack(alignment: .leading, spacing: 0) {
                        Text(voice.peerName ?? "GameChat")
                            .nxFont(.caption, weight: .bold)
                            .foregroundStyle(HomeColor.text)
                            .lineLimit(1)
                        Text(voice.isMuted ? "Muted" : voice.statusText)
                            .nxFont(.caption2)
                            .foregroundStyle(HomeColor.muted)
                            .lineLimit(1)
                    }

                    Button {
                        voice.isMuted.toggle()
                    } label: {
                        Image(systemName: voice.isMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(voice.isMuted ? .white : HomeColor.text)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(voice.isMuted ? NX18Palette.coral : GateColor.well))
                    }
                    .buttonStyle(NX18PressStyle())
                    .help(voice.isMuted ? "Unmute Microphone" : "Mute Microphone")

                    Button {
                        voice.leaveCall()
                    } label: {
                        Image(systemName: "phone.down.fill")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(NX18Palette.coral))
                    }
                    .buttonStyle(NX18PressStyle())
                    .help("Leave GameChat")
                }
                .padding(.leading, 12)
                .padding(.trailing, 8)
                .padding(.vertical, 6)
                .homeSurface(Capsule(), interactive: true)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: voice.isActive)
        .nxTextRoot()
    }
}
