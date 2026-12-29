# NX 18 Beam Social Relay (Optional Cloudflare Worker)

Zero-dependency relay for friends sideloading NX 18 Beam under **different Apple Developer Teams / free SideStore Apple IDs** who want internet presence, 1-to-1 chat, and game invites outside a local LAN or ZeroTier network.

- **Zero-trust E2EE:** Messages and game invite URLs are encrypted client-side with `X25519` + `HKDF-SHA256` + `ChaChaPoly`. The worker only sees opaque base64 ciphertext.
- **No accounts or passwords:** Every write (`POST /v1/profile`, `POST /v1/send`, `POST /v1/ack`) and inbox read (`GET /v1/inbox/:code`) is verified with the sender's `Ed25519` public key and a ±5 minute replay window.

## 5-Minute Deploy

```bash
cd tools/nx18-social-relay
npx wrangler kv namespace create NX18_SOCIAL_KV
# Paste the returned namespace id into wrangler.toml
npx wrangler deploy
```

Copy the deployed `https://nx18-social-relay.<your-subdomain>.workers.dev` URL into **NX 18 Beam → Friends → Relay Settings** on Mac and iOS, and tap **Test Connection**.
