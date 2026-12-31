# NX 18 Beam Social Relay (Optional Cloudflare Worker)

TypeScript + **ArkType** (`jitless` Workers CSP-safe runtime schema validation) relay for friends sideloading NX 18 Beam under **different Apple Developer Teams / free SideStore Apple IDs** who want internet presence, 1-to-1 chat, and game invites outside a local LAN or ZeroTier network.

- **Zero-trust E2EE:** Messages, game invite URLs, and Beam Link Double-NAT bridge traffic are encrypted client-side with `X25519` + `HKDF-SHA256` + `ChaChaPoly`. The worker only sees opaque ciphertext.
- **No accounts or passwords:** Social writes/reads and Beam Link host registration (`BEAMLINK_BRIDGE` SQLite Durable Object with hibernatable WebSockets) are verified with `Ed25519` signatures and a ±5 minute replay window.
- **Strict schema validation:** `POST /v1/profile`, `POST /v1/send`, and `POST /v1/ack` payloads are validated at the edge with ArkType (`src/schemas.ts`) in `jitless` mode (`src/arkConfig.ts`).

## 5-Minute Deploy

```bash
cd tools/nx18-social-relay
npm install
npm test
npm run typecheck
npx wrangler kv namespace create NX18_SOCIAL_KV
# Paste the returned namespace id into wrangler.toml
npx wrangler deploy
```

Copy the deployed `https://nx18-social-relay.<your-subdomain>.workers.dev` URL into **NX 18 Beam → Friends → Relay Settings** on Mac and iOS, and tap **Test Connection**.
