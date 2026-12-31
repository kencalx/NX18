// Zero-dependency Cloudflare Worker relay for NX 18 Beam cross-team sideloaded Friends, Presence, Chat & Invites,
// plus hibernatable Durable Object zero-trust encrypted WebSocket bridge for Beam Link Double-NAT / CGNAT traversal.
// All message & Beam Link payloads remain opaque E2EE blobs (X25519 + HKDF-SHA256 + ChaChaPoly); writes require Ed25519 auth.
// Bindings required: NX18_SOCIAL_KV, BEAMLINK_BRIDGE (SQLite Durable Object: BeamLinkBridgeRoom)
import { DurableObject } from "cloudflare:workers";

const MAX_BODY_BYTES = 64 * 1024;
const MAX_INBOX_ITEMS = 200;
const INBOX_PAGE_LIMIT = 30;
const MAX_ACK_BATCH = 20;
const TIMESTAMP_SKEW_S = 300;
const ACK_TTL_S = TIMESTAMP_SKEW_S * 2 + 60;
const PROFILE_TTL_S = 30 * 24 * 3600;
const PROFILE_REFRESH_WINDOW_S = 12 * 3600;
const INBOX_TTL_S = 7 * 24 * 3600;
const ID_RE = /^[0-9A-Za-z_-]{8,80}$/;
const HOST_ID_RE = /^[0-9A-Za-z_-]{16,80}$/;
const MAX_BRIDGE_CLIENTS_PER_HOST = 16;
const MAX_BRIDGE_CLIENTS_PER_IP = 4;

const MUX_OP_OPEN = 0x01;
const MUX_OP_DATA = 0x02;
const MUX_OP_CLOSE = 0x03;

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

async function verifyHostUpgradeAuth(request, hostId) {
  const keyB64 = (request.headers.get("X-NX18-Host-Key") || "").trim();
  const tsStr = (request.headers.get("X-NX18-Timestamp") || "").trim();
  const sigB64 = (request.headers.get("X-NX18-Sig") || "").trim();
  if (!keyB64 || !tsStr || !sigB64) {
    return { ok: false, error: "Missing host auth headers" };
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
    return { ok: false, error: "Invalid base64 host auth header" };
  }
  if (pubBytes.length !== 32 || sigBytes.length !== 64) {
    return { ok: false, error: "Invalid Ed25519 key or signature length" };
  }
  const canonical = new TextEncoder().encode(`BEAMLINK-HOST\n${hostId}\n${tsStr}`);
  try {
    const key = await crypto.subtle.importKey("raw", pubBytes, { name: "Ed25519" }, false, ["verify"]);
    const valid = await crypto.subtle.verify({ name: "Ed25519" }, key, sigBytes, canonical);
    return valid ? { ok: true, keyB64 } : { ok: false, error: "Invalid host signature" };
  } catch {
    return { ok: false, error: "Ed25519 verification error" };
  }
}

function encodeMuxControl(op, connId) {
  const frame = new Uint8Array(5);
  frame[0] = op;
  frame[1] = (connId >>> 24) & 0xff;
  frame[2] = (connId >>> 16) & 0xff;
  frame[3] = (connId >>> 8) & 0xff;
  frame[4] = connId & 0xff;
  return frame;
}

function encodeMuxData(connId, payloadBytes) {
  const frame = new Uint8Array(5 + payloadBytes.byteLength);
  frame[0] = MUX_OP_DATA;
  frame[1] = (connId >>> 24) & 0xff;
  frame[2] = (connId >>> 16) & 0xff;
  frame[3] = (connId >>> 8) & 0xff;
  frame[4] = connId & 0xff;
  frame.set(payloadBytes, 5);
  return frame;
}

function toUint8Array(message) {
  if (message instanceof ArrayBuffer) return new Uint8Array(message);
  if (ArrayBuffer.isView(message)) return new Uint8Array(message.buffer, message.byteOffset, message.byteLength);
  return null;
}

export class BeamLinkBridgeRoom extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    ctx.blockConcurrencyWhile(async () => {
      this.ctx.storage.sql.exec(`
        CREATE TABLE IF NOT EXISTS host_owner (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          pubkey TEXT NOT NULL,
          created_at INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS host_seen_sigs (
          sig TEXT PRIMARY KEY,
          seen_at INTEGER NOT NULL
        );
      `);
    });
    this.ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  async fetch(request) {
    const url = new URL(request.url);
    const path = url.pathname;
    const hostId = url.searchParams.get("host_id") || "";
    if (!HOST_ID_RE.test(hostId)) {
      return json({ error: "Invalid host_id" }, 400);
    }
    if ((request.headers.get("Upgrade") || "").toLowerCase() !== "websocket") {
      return new Response("Expected WebSocket upgrade", { status: 426, headers: CORS_HEADERS });
    }

    if (path === "/v1/beamlink/host") {
      const auth = await verifyHostUpgradeAuth(request, hostId);
      if (!auth.ok) return json({ error: auth.error }, 401);

      const rows = this.ctx.storage.sql.exec("SELECT pubkey FROM host_owner WHERE id = 1").toArray();
      if (rows.length > 0) {
        if (rows[0].pubkey !== auth.keyB64) {
          return json({ error: "Host ID owned by another key" }, 403);
        }
      } else {
        this.ctx.storage.sql.exec(
          "INSERT INTO host_owner (id, pubkey, created_at) VALUES (1, ?, ?)",
          auth.keyB64,
          Math.floor(Date.now() / 1000)
        );
      }

      const nowSec = Math.floor(Date.now() / 1000);
      const sigHeader = (request.headers.get("X-NX18-Sig") || "").trim();
      this.ctx.storage.sql.exec("DELETE FROM host_seen_sigs WHERE seen_at < ?", nowSec - TIMESTAMP_SKEW_S * 2);
      if (sigHeader) {
        const seen = this.ctx.storage.sql.exec("SELECT 1 FROM host_seen_sigs WHERE sig = ?", sigHeader).toArray();
        if (seen.length > 0) {
          return json({ error: "Replayed host auth signature" }, 401);
        }
        this.ctx.storage.sql.exec("INSERT INTO host_seen_sigs (sig, seen_at) VALUES (?, ?)", sigHeader, nowSec);
      }

      for (const oldHost of this.ctx.getWebSockets("host")) {
        try {
          oldHost.close(1012, "Superseded");
        } catch {}
      }
      for (const oldClient of this.ctx.getWebSockets("client")) {
        try {
          oldClient.close(1012, "Host reconnected");
        } catch {}
      }

      const pair = new WebSocketPair();
      const [client, server] = Object.values(pair);
      server.serializeAttachment({ role: "host", hostId });
      this.ctx.acceptWebSocket(server, ["host"]);
      return new Response(null, { status: 101, webSocket: client });
    }

    if (path === "/v1/beamlink/client") {
      const hosts = this.ctx.getWebSockets("host");
      if (hosts.length === 0) {
        return json({ error: "Mac Beam Link host is offline" }, 503);
      }
      const activeClients = this.ctx.getWebSockets("client");
      if (activeClients.length >= MAX_BRIDGE_CLIENTS_PER_HOST) {
        return json({ error: "Too many concurrent connections" }, 429);
      }
      const clientIp = (request.headers.get("CF-Connecting-IP") || request.headers.get("X-Forwarded-For") || "unknown").split(",")[0].trim();
      let ipCount = 0;
      for (const ws of activeClients) {
        const att = ws.deserializeAttachment();
        if (att && att.clientIp === clientIp) ipCount++;
      }
      if (ipCount >= MAX_BRIDGE_CLIENTS_PER_IP) {
        return json({ error: "Too many concurrent connections from this client" }, 429);
      }

      let connId = 0;
      let connHex = "";
      const rand = new Uint32Array(1);
      for (let attempt = 0; attempt < 16; attempt++) {
        crypto.getRandomValues(rand);
        const candidate = rand[0] >>> 0;
        if (candidate === 0) continue;
        const hex = candidate.toString(16).padStart(8, "0");
        if (this.ctx.getWebSockets("c:" + hex).length === 0) {
          connId = candidate;
          connHex = hex;
          break;
        }
      }
      if (connId === 0) {
        return json({ error: "Could not allocate stream id" }, 503);
      }

      const pair = new WebSocketPair();
      const [client, server] = Object.values(pair);
      server.serializeAttachment({ role: "client", connId, connHex, clientIp });
      this.ctx.acceptWebSocket(server, ["client", "c:" + connHex]);

      try {
        hosts[0].send(encodeMuxControl(MUX_OP_OPEN, connId));
      } catch {
        try {
          server.close(1012, "Host unreachable");
        } catch {}
        return json({ error: "Mac Beam Link host is offline" }, 503);
      }
      return new Response(null, { status: 101, webSocket: client });
    }

    return json({ error: "Not found" }, 404);
  }

  async webSocketMessage(ws, message) {
    if (typeof message === "string") return;
    const bytes = toUint8Array(message);
    if (!bytes) return;
    const att = ws.deserializeAttachment();
    if (!att) return;

    if (att.role === "client") {
      const hosts = this.ctx.getWebSockets("host");
      if (hosts.length === 0) {
        try {
          ws.close(1012, "Host offline");
        } catch {}
        return;
      }
      try {
        hosts[0].send(encodeMuxData(att.connId, bytes));
      } catch {
        try {
          ws.close(1011, "Host write failed");
        } catch {}
      }
      return;
    }

    if (att.role === "host") {
      if (bytes.byteLength < 5) return;
      const op = bytes[0];
      const connId =
        ((bytes[1] << 24) | (bytes[2] << 16) | (bytes[3] << 8) | bytes[4]) >>> 0;
      const connHex = connId.toString(16).padStart(8, "0");
      const targets = this.ctx.getWebSockets("c:" + connHex);
      if (targets.length === 0) return;
      const target = targets[0];
      if (op === MUX_OP_DATA) {
        try {
          target.send(bytes.slice(5));
        } catch {
          try {
            target.close(1011, "Client write failed");
          } catch {}
        }
      } else if (op === MUX_OP_CLOSE) {
        try {
          target.close(1000, "EOF");
        } catch {}
      }
    }
  }

  async webSocketClose(ws, code, reason) {
    this._handleDisconnect(ws);
    if (code >= 1000 && code < 5000 && code !== 1004 && code !== 1005 && code !== 1006 && code !== 1015) {
      try {
        ws.close(code, reason || "");
      } catch {}
    }
  }

  async webSocketError(ws) {
    this._handleDisconnect(ws);
    try {
      ws.close(1011, "WebSocket error");
    } catch {}
  }

  _handleDisconnect(ws) {
    const att = ws.deserializeAttachment();
    if (!att) return;
    if (att.role === "client") {
      const hosts = this.ctx.getWebSockets("host");
      if (hosts.length > 0) {
        try {
          hosts[0].send(encodeMuxControl(MUX_OP_CLOSE, att.connId));
        } catch {}
      }
    } else if (att.role === "host") {
      const remainingHosts = this.ctx.getWebSockets("host").filter((h) => h !== ws);
      if (remainingHosts.length === 0) {
        for (const clientWs of this.ctx.getWebSockets("client")) {
          try {
            clientWs.close(1012, "Host disconnected");
          } catch {}
        }
      }
    }
  }
}

export default {
  async fetch(request, env) {
    if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS_HEADERS });

    const url = new URL(request.url);
    const path = url.pathname;

    if (request.method === "GET" && path === "/v1/health") {
      return json({ ok: true, service: "nx18-social-relay", version: 2, beamlinkBridge: true });
    }

    if (request.method === "GET" && (path === "/v1/beamlink/host" || path === "/v1/beamlink/client")) {
      const hostId = url.searchParams.get("host_id") || "";
      if (!HOST_ID_RE.test(hostId)) {
        return json({ error: "Invalid host_id" }, 400);
      }
      if ((request.headers.get("Upgrade") || "").toLowerCase() !== "websocket") {
        return new Response("Expected WebSocket upgrade", { status: 426, headers: CORS_HEADERS });
      }
      if (!env.BEAMLINK_BRIDGE) {
        return json({ error: "Beam Link bridge binding unavailable" }, 503);
      }
      const stub = env.BEAMLINK_BRIDGE.getByName(hostId);
      return stub.fetch(request);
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
      let listCalls = 0;
      do {
        const listed = await env.NX18_SOCIAL_KV.list(
          cursor ? { prefix: `item:${target}:`, cursor } : { prefix: `item:${target}:` }
        );
        listCalls++;
        if (Array.isArray(listed.keys)) allKeys.push(...listed.keys);
        cursor = listed.list_complete ? undefined : listed.cursor;
      } while (cursor && listCalls < 2 && allKeys.length < MAX_INBOX_ITEMS);

      allKeys.sort((a, b) => Number(a.metadata?.serverTsMs ?? 0) - Number(b.metadata?.serverTsMs ?? 0));
      let excessDeletes = [];
      if (allKeys.length > MAX_INBOX_ITEMS) {
        const excess = allKeys.splice(0, Math.min(8, allKeys.length - MAX_INBOX_ITEMS));
        excessDeletes = excess.map((k) => env.NX18_SOCIAL_KV.delete(k.name));
      }

      const eligibleKeys = sinceMs > 0
        ? allKeys.filter((k) => Number(k.metadata?.serverTsMs ?? 0) >= sinceMs)
        : allKeys;
      const pageKeys = eligibleKeys.slice(0, INBOX_PAGE_LIMIT);
      const hasMore = eligibleKeys.length > pageKeys.length || Boolean(cursor);

      const [values, legacyRaw] = await Promise.all([
        Promise.all(pageKeys.map((k) => env.NX18_SOCIAL_KV.get(k.name))),
        env.NX18_SOCIAL_KV.get(`inbox:${target}`),
        ...excessDeletes,
      ]);

      const byId = new Map();
      const ordered = [];
      for (let i = 0; i < pageKeys.length; i++) {
        const raw = values[i];
        if (!raw) continue;
        try {
          const obj = JSON.parse(raw);
          if (obj && typeof obj === "object" && typeof obj.id === "string" && !byId.has(obj.id)) {
            const serverTsMs = Number(pageKeys[i].metadata?.serverTsMs ?? 0);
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
            const candidates = legacyArr
              .filter((e) => e && typeof e === "object" && typeof e.id === "string" && ID_RE.test(e.id) && !byId.has(e.id))
              .slice(0, 8);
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
      return json({ envelopes: filtered.map((entry) => entry.obj), hasMore });
    }

    if (request.method === "POST" && path === "/v1/ack") {
      const parsed = safeJsonObject(rawBodyBytes);
      if (!parsed.ok) return json({ error: "Invalid JSON body" }, 400);
      const body = parsed.value;
      if ((body.code || "").toUpperCase() !== auth.code) return json({ error: "Forbidden" }, 403);
      const rawIds = Array.isArray(body.ids) ? body.ids : [];
      const allIds = Array.from(new Set(rawIds.filter((id) => typeof id === "string" && ID_RE.test(id))));
      if (allIds.length === 0) return json({ ok: true, removed: 0, remaining: 0 });
      const ids = allIds.slice(0, MAX_ACK_BATCH);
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
      return json({ ok: true, removed: ids.length, remaining: allIds.length - ids.length });
    }

    return json({ error: "Not found" }, 404);
  },
};
