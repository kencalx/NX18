# Multiplayer, Friends & Beam Stream

NX 18 System X3.0 brings a unified social, local/online multiplayer, and remote streaming stack to both **Mac Beam** and **iOS/iPadOS Beam**.

## Friends, E2EE Chat & Game Invites

Open **Friends** from the top bar on iPhone/iPad (swapped into the primary slot next to **`+`**), from the sidebar/Quick Jump (`⌘K`) on Mac, or directly from the **Friends Widget**.

- **Friend Codes & QR Pairing:** every player gets a unique Friend Code and scannable QR card. Add friends in person by scanning their QR code or by entering their code.
- **End-to-End Encrypted Chat:** send direct messages to friends with client-side encryption.
- **Game Invites:** tap **Invite** right on any game page (Mac Beam, iOS Console Deck, or in-game menu bridge) to send a playable session invite with the game title and room details.
- **GameChat Voice Parties:** start encrypted peer-to-peer voice parties with accepted friends.
- **In-Game Friends Bridge:** games that query `nn::friends` or user presence see your live NX 18 friends list and online status via the host bridge (`hle_friends.c`).

### Social Transports

Configure transports under **Settings › Multiplayer & LAN**:

| Transport | How it works | When to use |
| --- | --- | --- |
| **CloudKit (`iCloud.org.nx18.beam`)** | Encrypted sync via your signed Apple Developer team's iCloud container | Automatic friend discovery, requests, invites, and chat across signed Mac & iOS devices |
| **P2P (LAN / AWDL)** | Direct Bonjour (`_nx18soc._tcp`) & Apple Peer-to-Peer Wi-Fi | Same room or nearby Apple devices, even with no internet |
| **Cross-Team Relay** | Optional Cloudflare Worker URL (`https://...workers.dev`) | Connecting friends signed under different Apple Developer Teams or sideloading setups |

Use **Test Connection** inside **Settings › Multiplayer & LAN** to verify CloudKit entitlement status, P2P readiness, and Relay reachability in real time.

## Local Wireless, LAN & ZeroTier Multiplayer

Games that support Switch Local Wireless (`nn::ldn`) or LAN Play (`nn::socket`) work across Macs, iPhones, and iPads:

- **LAN / AWDL (Apple Peer-to-Peer):** automatic discovery over `_nx18ldn._tcp` on your local Wi-Fi or direct peer-to-peer Wi-Fi between Apple devices. No router configuration required.
- **ZeroTier Virtual LAN (`libzt`):** built directly into both the Mac host and iOS host (`hle_zt.c`) so friends across the internet join a shared virtual LAN subnet with no port forwarding.
- **Multiplayer Radar:** view active nearby rooms, connected players, and transport health right from **Settings › Multiplayer & LAN**.

> **Note on iOS `LAN multicast`:** Apple restricts `com.apple.developer.networking.multicast` to approved accounts. Bonjour, AWDL, CloudKit, Relay, ZeroTier, and Beam Sync all work without it.

## Beam Link & Beam Sync (Wi-Fi & Cellular)

**Beam Link** pairs your iPhone/iPad with your Mac over **Wi-Fi**, **ZeroTier**, or **Tailscale** so the two stay in sync anywhere:

1. Open **Settings › Multiplayer & LAN** on Mac Beam and display your pairing QR code (or copy the host/port).
2. On iPhone/iPad, tap **Scan QR** (or enter the Mac's IP / Tailscale hostname and port `41818`).
3. Toggle **Beam Sync** on and tap **Test Connection**.

**Remote access on cellular:** if your home ISP uses Carrier/Double NAT, install **Tailscale** or **ZeroTier** on both your Mac and iPhone. Beam automatically detects and fails over between your local LAN IP and Tailscale/ZeroTier address — the connection icon next to the clock reflects your live route.

What Beam Sync transfers:
- `.nx` Virtual Carts & library metadata
- Mii Studio database (`GET/POST /api/v1/miis`)
- Optional 3D `MiiModel` system archive (`GET /api/v1/miis/model-archive`)

## Beam Stream (Remote Play from Mac)

**Beam Stream** lets you run a demanding game on your Apple silicon Mac and play it live on your iPhone or iPad. On iOS, **Beam Stream** sits as its own dedicated top-level button (moved out of the **`+`** menu).

- **Low-latency video & audio:** live screen capture encoded via VideoToolbox (H.264/HEVC) and audio streamed over the paired link (`dm_stream.m`).
- **Controller & touch input:** physical controllers or on-screen touch controls forward straight to the Mac game with rumble/haptic feedback.
- **Works locally and remotely:** pair once over Wi-Fi; play over Tailscale/ZeroTier when away from home.
- **Headless option:** Mac host supports `DM_STREAM_HEADLESS=1` for dedicated remote sessions.
