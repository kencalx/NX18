// Switch 2 Liquid Glass X3 Floating Social Toast Banner & GameChat Voice Pill for iOS Beam.
import SwiftUI

struct ConsoleSocialToastBannerView: View {
    let event: ConsoleSocialToastEvent
    var onAction: (() -> Void)?
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(GateColor.chosen.opacity(0.22))
                    .frame(width: 34, height: 34)
                Image(systemName: event.symbol)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(GateColor.line)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(event.title)
                    .font(IOSWidgetFont.font(13, weight: .bold))
                    .foregroundStyle(GateColor.text)
                    .lineLimit(1)
                Text(event.subtitle)
                    .font(IOSWidgetFont.font(11.5))
                    .foregroundStyle(GateColor.muted)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if let onAction {
                Button(action: {
                    onAction()
                    onDismiss()
                }) {
                    Text(event.inviteURL != nil ? "Join" : "View")
                        .font(IOSWidgetFont.font(11.5, weight: .bold))
                        .foregroundStyle(GateColor.ink)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(GateColor.chosen))
                }
                .buttonStyle(NX18PressStyle())
            }

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(GateColor.muted)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notification")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 440)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.ultraThinMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center),
                    lineWidth: 1.4
                )
        )
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
        .gesture(
            DragGesture(minimumDistance: 12)
                .onEnded { value in
                    if value.translation.height < -18 {
                        onDismiss()
                    }
                }
        )
    }
}

struct ConsoleGameChatPill: View {
    private var voice: ConsoleVoicePartyManager { ConsoleVoicePartyManager.shared }
    private var social: ConsoleSocialManager { ConsoleSocialManager.shared }

    var body: some View {
        let isSpeaking = voice.isSelfSpeaking || !voice.speakingPeers.isEmpty
        let labelText: String = {
            if let activeSpeaker = voice.speakingPeers.first,
               let name = social.friends.first(where: { $0.friendCode == activeSpeaker })?.displayName {
                return name
            }
            let count = voice.participants.count
            return count == 1 ? "GameChat · 1" : "GameChat · \(count)"
        }()

        HStack(spacing: 8) {
            Image(systemName: voice.isMuted ? "mic.slash.fill" : (isSpeaking ? "waveform" : "waveform.circle.fill"))
                .font(.system(size: 13.5, weight: .bold))
                .foregroundStyle(voice.isMuted ? NX18Palette.coral : (isSpeaking ? Color.green : GateColor.line))
                .symbolEffect(.pulse, isActive: isSpeaking && !voice.isMuted)

            Text(labelText)
                .font(IOSWidgetFont.font(12, weight: .bold))
                .foregroundStyle(GateColor.text)
                .lineLimit(1)

            Button {
                voice.toggleMute()
            } label: {
                Image(systemName: voice.isMuted ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(voice.isMuted ? .white : GateColor.text)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(voice.isMuted ? NX18Palette.coral : GateColor.well))
            }
            .buttonStyle(NX18PressStyle())
            .accessibilityLabel(voice.isMuted ? "Unmute microphone" : "Mute microphone")

            Button {
                voice.leaveParty()
            } label: {
                Image(systemName: "phone.down.fill")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(NX18Palette.coral))
            }
            .buttonStyle(NX18PressStyle())
            .accessibilityLabel("Leave GameChat")
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 7)
        .background(Capsule().fill(.ultraThinMaterial))
        .overlay(
            Capsule().strokeBorder(
                isSpeaking && !voice.isMuted
                    ? AnyShapeStyle(AngularGradient(gradient: Gradient(colors: GateColor.ringGradient), center: .center))
                    : AnyShapeStyle(GateColor.hairline),
                lineWidth: 1.5
            )
        )
        .shadow(color: .black.opacity(0.32), radius: 12, y: 4)
    }
}
