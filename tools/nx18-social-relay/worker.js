// Zero-dependency Cloudflare Worker relay for NX 18 Beam cross-team sideloaded Friends, Presence, Chat & Invites.
// All message payloads remain opaque E2EE blobs (X25519 + HKDF-SHA256 + ChaChaPoly); writes require Ed25519 auth.
// KV Binding required: NX18_SOCIAL_KV

const MAX_BODY_BYTES = 64 * 1024;
const MAX_INBOX_ITEMS = 200;
const TIMESTAMP_SKEW_S = 300;
const ACK_TTL_S = TIMESTAMP_SKEW_S * 2 + 60;
const PROFILE_TTL_S = 30 * 24 * 3600;
const PROFILE_REFRESH_WINDOW_S = 12 * 3600;
const INBOX_TTL_S = 7 * 24 * 3600;
const ID_RE = /^[0-9A-Za-z_-]{8,80}$/;

function safeJsonObject(rawBodyBytes) {
  try {
    const value = JSON.parse(new TextDecoder().decode(rawBodyBytes));
    if (value && typeof value === "object" && !Array.isArray(value)) {
      return { ok: true, value };
    }
  } catch {}
  return { ok: false, value: null };
}

function profileContentKey(p) {
  return JSON.stringify([
    (p.friendCode || "").toUpperCase(),
    p.displayName || "",
    p.signingPublicKeyBase64 || "",
    p.agreementPublicKeyBase64 || "",
    p.presence || "",
    p.currentTitleID || "",
    p.currentGameName || "",
    p.playActivity ? JSON.stringify(p.playActivity) : "",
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
      const parsed = safeJsonObject(rawBodyBytes);
      if (!parsed.ok) return json({ error: "Invalid JSON body" }, 400);
      const profile = parsed.value;
      if ((profile.friendCode || "").toUpperCase() !== auth.code) return json({ error: "Code mismatch" }, 403);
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
      await env.NX18_SOCIAL_KV.put(key, JSON.stringify({ ...profile, friendCode: auth.code, _storedAt: now }), { expirationTtl: PROFILE_TTL_S });
      return json({ ok: true });
    }

    if (request.method === "POST" && path === "/v1/send") {
      const parsed = safeJsonObject(rawBodyBytes);
      if (!parsed.ok) return json({ error: "Invalid JSON body" }, 400);
      const envObj = parsed.value;
      if ((envObj.senderCode || "").toUpperCase() !== auth.code) return json({ error: "Sender mismatch" }, 403);
      const recipient = (envObj.recipientCode || "").toUpperCase();
      if (!/^NX-\d{4}-\d{4}-\d{4}$/.test(recipient)) return json({ error: "Invalid recipient" }, 400);
      if (typeof envObj.id !== "string" || !ID_RE.test(envObj.id)) return json({ error: "Invalid envelope id" }, 400);

      const acked = await env.NX18_SOCIAL_KV.get(`ack:${recipient}:${envObj.id}`);
      if (acked) return json({ ok: true, deduped: true });

      const itemKey = `item:${recipient}:${envObj.id}`;
      await env.NX18_SOCIAL_KV.put(itemKey, JSON.stringify(envObj), {
        expirationTtl: INBOX_TTL_S,
        metadata: { serverTsMs: Date.now(), id: envObj.id },
      });
      return json({ ok: true });
    }

    if (request.method === "GET" && path.startsWith("/v1/inbox/")) {
      const target = path.slice("/v1/inbox/".length).toUpperCase();
      if (target !== auth.code) return json({ error: "Forbidden" }, 403);
      const rawSince = Number(url.searchParams.get("since") || "0");
      const sinceMs = Number.isFinite(rawSince) && rawSince > 0 ? rawSince : 0;

      const allKeys = [];
      let cursor = undefined;
      do {
        const listed = await env.NX18_SOCIAL_KV.list(
          cursor ? { prefix: `item:${target}:`, cursor } : { prefix: `item:${target}:` }
        );
        if (Array.isArray(listed.keys)) allKeys.push(...listed.keys);
        cursor = listed.list_complete ? undefined : listed.cursor;
      } while (cursor);

      allKeys.sort((a, b) => Number(a.metadata?.serverTsMs ?? 0) - Number(b.metadata?.serverTsMs ?? 0));
      let excessDeletes = [];
      if (allKeys.length > MAX_INBOX_ITEMS) {
        const excess = allKeys.splice(0, allKeys.length - MAX_INBOX_ITEMS);
        excessDeletes = excess.map((k) => env.NX18_SOCIAL_KV.delete(k.name));
      }

      const [values, legacyRaw] = await Promise.all([
        Promise.all(allKeys.map((k) => env.NX18_SOCIAL_KV.get(k.name))),
        env.NX18_SOCIAL_KV.get(`inbox:${target}`),
        ...excessDeletes,
      ]);

      const byId = new Map();
      const ordered = [];
      for (let i = 0; i < allKeys.length; i++) {
        const raw = values[i];
        if (!raw) continue;
        try {
          const obj = JSON.parse(raw);
          if (obj && typeof obj === "object" && typeof obj.id === "string" && !byId.has(obj.id)) {
            const serverTsMs = Number(allKeys[i].metadata?.serverTsMs ?? 0);
            const entry = { obj, serverTsMs };
            byId.set(obj.id, entry);
            ordered.push(entry);
          }
        } catch {}
      }

      if (legacyRaw) {
        try {
          const legacyArr = JSON.parse(legacyRaw);
          if (Array.isArray(legacyArr)) {
            const candidates = legacyArr.filter(
              (e) => e && typeof e === "object" && typeof e.id === "string" && ID_RE.test(e.id) && !byId.has(e.id)
            );
            const ackChecks = await Promise.all(
              candidates.map((e) => env.NX18_SOCIAL_KV.get(`ack:${target}:${e.id}`))
            );
            for (let i = 0; i < candidates.length; i++) {
              if (!ackChecks[i]) {
                const entry = { obj: candidates[i], serverTsMs: 0 };
                byId.set(candidates[i].id, entry);
                ordered.push(entry);
              }
            }
          }
        } catch {}
      }

      const filtered = sinceMs > 0
        ? ordered.filter((entry) => entry.serverTsMs >= sinceMs)
        : ordered;
      return json({ envelopes: filtered.map((entry) => entry.obj) });
    }

    if (request.method === "POST" && path === "/v1/ack") {
      const parsed = safeJsonObject(rawBodyBytes);
      if (!parsed.ok) return json({ error: "Invalid JSON body" }, 400);
      const body = parsed.value;
      if ((body.code || "").toUpperCase() !== auth.code) return json({ error: "Forbidden" }, 403);
      const rawIds = Array.isArray(body.ids) ? body.ids : [];
      const ids = Array.from(new Set(rawIds.filter((id) => typeof id === "string" && ID_RE.test(id))));
      if (ids.length === 0) return json({ ok: true, removed: 0 });
      const ackSet = new Set(ids);

      const ops = [];
      for (const id of ids) {
        ops.push(env.NX18_SOCIAL_KV.put(`ack:${auth.code}:${id}`, "1", { expirationTtl: ACK_TTL_S }));
        ops.push(env.NX18_SOCIAL_KV.delete(`item:${auth.code}:${id}`));
      }

      const legacyKey = `inbox:${auth.code}`;
      const legacyOp = env.NX18_SOCIAL_KV.get(legacyKey).then(async (legacyRaw) => {
        if (!legacyRaw) return;
        try {
          const existing = JSON.parse(legacyRaw);
          if (!Array.isArray(existing)) {
            await env.NX18_SOCIAL_KV.delete(legacyKey);
            return;
          }
          const remaining = existing.filter((e) => !e || !ackSet.has(e.id));
          if (remaining.length === 0) {
            await env.NX18_SOCIAL_KV.delete(legacyKey);
          } else if (remaining.length !== existing.length) {
            await env.NX18_SOCIAL_KV.put(legacyKey, JSON.stringify(remaining), { expirationTtl: INBOX_TTL_S });
          }
        } catch {
          await env.NX18_SOCIAL_KV.delete(legacyKey);
        }
      });
      ops.push(legacyOp);

      await Promise.all(ops);
      return json({ ok: true, removed: ids.length });
    }

    return json({ error: "Not found" }, 404);
  },
};
