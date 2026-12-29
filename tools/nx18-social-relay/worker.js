// Zero-dependency Cloudflare Worker relay for NX 18 Beam cross-team sideloaded Friends, Presence, Chat & Invites.
// All message payloads remain opaque E2EE blobs (X25519 + HKDF-SHA256 + ChaChaPoly); writes require Ed25519 auth.
// KV Binding required: NX18_SOCIAL_KV

const MAX_BODY_BYTES = 64 * 1024;
const MAX_INBOX_ITEMS = 200;
const TIMESTAMP_SKEW_S = 300;
const PROFILE_TTL_S = 30 * 24 * 3600;
const PROFILE_REFRESH_WINDOW_S = 12 * 3600;
const INBOX_TTL_S = 7 * 24 * 3600;

function profileContentKey(p) {
  return JSON.stringify([
    p.friendCode || "",
    p.displayName || "",
    p.signingPublicKeyBase64 || "",
    p.agreementPublicKeyBase64 || "",
    p.presence || "",
    p.currentTitleID || "",
    p.currentGameName || "",
  ]);
}

const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type, X-NX18-Code, X-NX18-Key, X-NX18-Timestamp, X-NX18-Sig",
};

function json(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", ...CORS_HEADERS },
  });
}

function b64ToBytes(b64) {
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function bytesToHex(buf) {
  return Array.from(new Uint8Array(buf))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

async function sha256Bytes(bytes) {
  return new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
}

async function deriveFriendCode(pubBytes) {
  const digest = await sha256Bytes(pubBytes);
  let v = 0n;
  for (let i = 0; i < 8; i++) v = (v << 8n) | BigInt(digest[i]);
  const digits = (v % 1000000000000n).toString().padStart(12, "0");
  return `NX-${digits.slice(0, 4)}-${digits.slice(4, 8)}-${digits.slice(8, 12)}`;
}

async function verifyRequestAuth(request, path, rawBodyBytes) {
  const code = (request.headers.get("X-NX18-Code") || "").toUpperCase();
  const keyB64 = request.headers.get("X-NX18-Key") || "";
  const tsStr = request.headers.get("X-NX18-Timestamp") || "";
  const sigB64 = request.headers.get("X-NX18-Sig") || "";
  if (!/^NX-\d{4}-\d{4}-\d{4}$/.test(code) || !keyB64 || !tsStr || !sigB64) {
    return { ok: false, error: "Missing auth headers" };
  }
  const ts = Number(tsStr);
  const now = Math.floor(Date.now() / 1000);
  if (!Number.isFinite(ts) || Math.abs(now - ts) > TIMESTAMP_SKEW_S) {
    return { ok: false, error: "Timestamp outside allowed window" };
  }
  let pubBytes, sigBytes;
  try {
    pubBytes = b64ToBytes(keyB64);
    sigBytes = b64ToBytes(sigB64);
  } catch {
    return { ok: false, error: "Invalid base64 header" };
  }
  if (pubBytes.length !== 32 || (await deriveFriendCode(pubBytes)) !== code) {
    return { ok: false, error: "Friend code does not match public key" };
  }
  const bodyHex = bytesToHex(await sha256Bytes(rawBodyBytes));
  const canonical = new TextEncoder().encode(`${request.method.toUpperCase()}\n${path}\n${tsStr}\n${bodyHex}`);
  try {
    const key = await crypto.subtle.importKey("raw", pubBytes, { name: "Ed25519" }, false, ["verify"]);
    const valid = await crypto.subtle.verify({ name: "Ed25519" }, key, sigBytes, canonical);
    return valid ? { ok: true, code } : { ok: false, error: "Invalid signature" };
  } catch {
    return { ok: false, error: "Ed25519 verification error" };
  }
}

export default {
  async fetch(request, env) {
    if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS_HEADERS });

    const url = new URL(request.url);
    const path = url.pathname;

    if (request.method === "GET" && path === "/v1/health") {
      return json({ ok: true, service: "nx18-social-relay", version: 1 });
    }

    if (request.method === "GET" && path.startsWith("/v1/profile/")) {
      const code = path.slice("/v1/profile/".length).toUpperCase();
      if (!/^NX-\d{4}-\d{4}-\d{4}$/.test(code)) return json({ error: "Invalid friend code" }, 400);
      const raw = await env.NX18_SOCIAL_KV.get(`profile:${code}`);
      if (!raw) return json({ error: "Profile not found" }, 404);
      return new Response(raw, { status: 200, headers: { "Content-Type": "application/json", ...CORS_HEADERS } });
    }

    const rawBodyBytes = new Uint8Array(await request.arrayBuffer());
    if (rawBodyBytes.length > MAX_BODY_BYTES) return json({ error: "Payload too large" }, 413);

    const auth = await verifyRequestAuth(request, path, rawBodyBytes);
    if (!auth.ok) return json({ error: auth.error }, 401);

    if (request.method === "POST" && path === "/v1/profile") {
      const profile = JSON.parse(new TextDecoder().decode(rawBodyBytes));
      if (profile.friendCode !== auth.code) return json({ error: "Code mismatch" }, 403);
      const key = `profile:${auth.code}`;
      const now = Math.floor(Date.now() / 1000);
      const existingRaw = await env.NX18_SOCIAL_KV.get(key);
      if (existingRaw) {
        try {
          const existing = JSON.parse(existingRaw);
          const storedAt = Number(existing._storedAt ?? existing.lastSeen ?? 0);
          if (
            profileContentKey(existing) === profileContentKey(profile) &&
            Number.isFinite(storedAt) &&
            now - storedAt < PROFILE_REFRESH_WINDOW_S
          ) {
            return json({ ok: true, unchanged: true });
          }
        } catch {}
      }
      await env.NX18_SOCIAL_KV.put(key, JSON.stringify({ ...profile, _storedAt: now }), { expirationTtl: PROFILE_TTL_S });
      return json({ ok: true });
    }

    if (request.method === "POST" && path === "/v1/send") {
      const envObj = JSON.parse(new TextDecoder().decode(rawBodyBytes));
      if (envObj.senderCode !== auth.code) return json({ error: "Sender mismatch" }, 403);
      const recipient = (envObj.recipientCode || "").toUpperCase();
      if (!/^NX-\d{4}-\d{4}-\d{4}$/.test(recipient)) return json({ error: "Invalid recipient" }, 400);

      const key = `inbox:${recipient}`;
      const existing = JSON.parse((await env.NX18_SOCIAL_KV.get(key)) || "[]");
      if (!existing.some((e) => e.id === envObj.id)) {
        existing.push(envObj);
        if (existing.length > MAX_INBOX_ITEMS) existing.splice(0, existing.length - MAX_INBOX_ITEMS);
        await env.NX18_SOCIAL_KV.put(key, JSON.stringify(existing), { expirationTtl: INBOX_TTL_S });
      }
      return json({ ok: true });
    }

    if (request.method === "GET" && path.startsWith("/v1/inbox/")) {
      const target = path.slice("/v1/inbox/".length).toUpperCase();
      if (target !== auth.code) return json({ error: "Forbidden" }, 403);
      const sinceMs = Number(url.searchParams.get("since") || "0");
      const existing = JSON.parse((await env.NX18_SOCIAL_KV.get(`inbox:${target}`)) || "[]");
      const filtered = sinceMs > 0 ? existing.filter((e) => (e.timestamp || 0) * 1000 >= sinceMs) : existing;
      return json({ envelopes: filtered });
    }

    if (request.method === "POST" && path === "/v1/ack") {
      const body = JSON.parse(new TextDecoder().decode(rawBodyBytes));
      if ((body.code || "").toUpperCase() !== auth.code) return json({ error: "Forbidden" }, 403);
      const ids = Array.isArray(body.ids) ? body.ids : [];
      if (ids.length === 0) return json({ ok: true, removed: 0 });
      const ackSet = new Set(ids);
      const key = `inbox:${auth.code}`;
      const existing = JSON.parse((await env.NX18_SOCIAL_KV.get(key)) || "[]");
      const remaining = existing.filter((e) => !ackSet.has(e.id));
      const removed = existing.length - remaining.length;
      if (removed === 0) return json({ ok: true, removed: 0, remaining: existing.length });
      await env.NX18_SOCIAL_KV.put(key, JSON.stringify(remaining), { expirationTtl: INBOX_TTL_S });
      return json({ ok: true, removed, remaining: remaining.length });
    }

    return json({ error: "Not found" }, 404);
  },
};
