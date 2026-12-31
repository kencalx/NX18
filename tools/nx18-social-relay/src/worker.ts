// TypeScript + ArkType (jitless) Cloudflare Worker relay for NX 18 Beam/Ray cross-team sideloaded
// Friends, Presence, Chat & Invites, plus hibernatable Durable Object zero-trust encrypted WebSocket
// bridge for Beam Link Double-NAT / CGNAT traversal.
// All message & Beam Link payloads remain opaque E2EE blobs (X25519 + HKDF-SHA256 + ChaChaPoly);
// writes require Ed25519 auth.
// Bindings required: NX18_SOCIAL_KV, BEAMLINK_BRIDGE (SQLite Durable Object: BeamLinkBridgeRoom)
import "./arkConfig";
import { DurableObject } from "cloudflare:workers";
import {
  AckRequestSchema,
  ENVELOPE_ID_RE,
  FRIEND_CODE_RE,
  HOST_ID_RE,
  PublicProfileSchema,
  SignedEnvelopeSchema,
  isValidationError,
} from "./schemas";

export interface Env {
  NX18_SOCIAL_KV: KVNamespace;
  BEAMLINK_BRIDGE?: DurableObjectNamespace;
}

interface HostAttachment {
  role: "host";
  hostId: string;
  hostSessionId: string;
  superseded: boolean;
}

interface ClientAttachment {
  role: "client";
  connId: number;
  connHex: string;
  clientIp: string;
  verified: boolean;
  connectedAt: number;
}

type SocketAttachment = HostAttachment | ClientAttachment;

interface InboxItemMetadata {
  serverTsMs?: number;
  id?: string;
  senderCode?: string;
}

const MAX_BODY_BYTES = 64 * 1024;
const MAX_INBOX_ITEMS = 200;
const MAX_INBOX_PER_SENDER = 40;
const INBOX_PAGE_LIMIT = 30;
const MAX_ACK_BATCH = 20;
const SEND_RATE_WINDOW_S = 60;
const MAX_SENDS_PER_WINDOW = 60;
const TIMESTAMP_SKEW_S = 300;
const ACK_TTL_S = TIMESTAMP_SKEW_S * 2 + 60;
const PROFILE_TTL_S = 30 * 24 * 3600;
const PROFILE_REFRESH_WINDOW_S = 12 * 3600;
const INBOX_TTL_S = 7 * 24 * 3600;
const MAX_BRIDGE_CLIENTS_PER_HOST = 16;
const MAX_BRIDGE_CLIENTS_PER_IP = 4;
const MAX_UNVERIFIED_BRIDGE_CLIENTS_PER_HOST = 6;
const MAX_UNVERIFIED_BRIDGE_CLIENTS_PER_IP = 2;
const BRIDGE_HANDSHAKE_TIMEOUT_MS = 10_000;
const BRIDGE_CONNECT_WINDOW_S = 60;
const MAX_BRIDGE_CONNECTS_PER_IP_WINDOW = 16;

const MUX_OP_OPEN = 0x01;
const MUX_OP_DATA = 0x02;
const MUX_OP_CLOSE = 0x03;

function safeJsonObject(rawBodyBytes: Uint8Array): { ok: true; value: Record<string, unknown> } | { ok: false; value: null } {
  try {
    const value: unknown = JSON.parse(new TextDecoder().decode(rawBodyBytes));
    if (value && typeof value === "object" && !Array.isArray(value)) {
      return { ok: true, value: value as Record<string, unknown> };
    }
  } catch {}
  return { ok: false, value: null };
}

function profileContentKey(p: Record<string, unknown>): string {
  return JSON.stringify([
    String(p.friendCode || "").toUpperCase(),
    String(p.displayName || ""),
    String(p.signingPublicKeyBase64 || ""),
    String(p.agreementPublicKeyBase64 || ""),
    String(p.presence || ""),
    String(p.currentTitleID || ""),
    String(p.currentGameName || ""),
    p.playActivity ? JSON.stringify(p.playActivity) : "",
  ]);
}

const CORS_HEADERS: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Access-Control-Allow-Headers":
    "Content-Type, X-NX18-Code, X-NX18-Key, X-NX18-Timestamp, X-NX18-Sig, X-NX18-Bridge-Token",
};

function constantTimeEqualStr(a: string, b: string): boolean {
  if (typeof a !== "string" || typeof b !== "string" || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return diff === 0;
}

async function sha256HexString(str: string): Promise<string> {
  return bytesToHex(await sha256Bytes(new TextEncoder().encode(str)));
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", ...CORS_HEADERS },
  });
}

function b64ToBytes(b64: string): Uint8Array {
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function bytesToHex(buf: Uint8Array | ArrayBuffer): string {
  return Array.from(new Uint8Array(buf))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

async function sha256Bytes(bytes: Uint8Array): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
}

async function deriveFriendCode(pubBytes: Uint8Array): Promise<string> {
  const digest = await sha256Bytes(pubBytes);
  let v = 0n;
  for (let i = 0; i < 8; i++) v = (v << 8n) | BigInt(digest[i]);
  const digits = (v % 1000000000000n).toString().padStart(12, "0");
  return `NX-${digits.slice(0, 4)}-${digits.slice(4, 8)}-${digits.slice(8, 12)}`;
}

async function verifyRequestAuth(
  request: Request,
  path: string,
  rawBodyBytes: Uint8Array
): Promise<{ ok: true; code: string } | { ok: false; error: string }> {
  const code = (request.headers.get("X-NX18-Code") || "").trim().toUpperCase();
  const keyB64 = (request.headers.get("X-NX18-Key") || "").trim();
  const tsStr = (request.headers.get("X-NX18-Timestamp") || "").trim();
  const sigB64 = (request.headers.get("X-NX18-Sig") || "").trim();
  if (!FRIEND_CODE_RE.test(code) || !keyB64 || !tsStr || !sigB64) {
    return { ok: false, error: "Missing auth headers" };
  }
  const ts = Number(tsStr);
  const now = Math.floor(Date.now() / 1000);
  if (!Number.isFinite(ts) || Math.abs(now - ts) > TIMESTAMP_SKEW_S) {
    return { ok: false, error: "Timestamp outside allowed window" };
  }
  let pubBytes: Uint8Array;
  let sigBytes: Uint8Array;
  try {
    pubBytes = b64ToBytes(keyB64);
    sigBytes = b64ToBytes(sigB64);
  } catch {
    return { ok: false, error: "Invalid base64 header" };
  }
  if (pubBytes.length !== 32 || sigBytes.length !== 64) {
    return { ok: false, error: "Invalid Ed25519 key or signature length" };
  }
  if ((await deriveFriendCode(pubBytes)) !== code) {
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

async function verifyHostUpgradeAuth(
  request: Request,
  hostId: string
): Promise<{ ok: true; keyB64: string } | { ok: false; error: string }> {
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
  let pubBytes: Uint8Array;
  let sigBytes: Uint8Array;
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

async function verifyOptionalClientUpgradeAuth(
  request: Request,
  hostId: string
): Promise<{ present: false; ok: false } | { present: true; ok: true; code: string } | { present: true; ok: false; error: string }> {
  const code = (request.headers.get("X-NX18-Code") || "").trim().toUpperCase();
  const keyB64 = (request.headers.get("X-NX18-Key") || "").trim();
  const tsStr = (request.headers.get("X-NX18-Timestamp") || "").trim();
  const sigB64 = (request.headers.get("X-NX18-Sig") || "").trim();
  if (!code && !keyB64 && !tsStr && !sigB64) {
    return { present: false, ok: false };
  }
  if (!FRIEND_CODE_RE.test(code) || !keyB64 || !tsStr || !sigB64) {
    return { present: true, ok: false, error: "Malformed client auth headers" };
  }
  const ts = Number(tsStr);
  const now = Math.floor(Date.now() / 1000);
  if (!Number.isFinite(ts) || Math.abs(now - ts) > TIMESTAMP_SKEW_S) {
    return { present: true, ok: false, error: "Timestamp outside allowed window" };
  }
  let pubBytes: Uint8Array;
  let sigBytes: Uint8Array;
  try {
    pubBytes = b64ToBytes(keyB64);
    sigBytes = b64ToBytes(sigB64);
  } catch {
    return { present: true, ok: false, error: "Invalid base64 client auth header" };
  }
  if (pubBytes.length !== 32 || sigBytes.length !== 64 || (await deriveFriendCode(pubBytes)) !== code) {
    return { present: true, ok: false, error: "Invalid client auth identity" };
  }
  const canonical = new TextEncoder().encode(`BEAMLINK-CLIENT\n${hostId}\n${tsStr}`);
  try {
    const key = await crypto.subtle.importKey("raw", pubBytes, { name: "Ed25519" }, false, ["verify"]);
    const valid = await crypto.subtle.verify({ name: "Ed25519" }, key, sigBytes, canonical);
    return valid ? { present: true, ok: true, code } : { present: true, ok: false, error: "Invalid client signature" };
  } catch {
    return { present: true, ok: false, error: "Ed25519 verification error" };
  }
}

function encodeMuxControl(op: number, connId: number): Uint8Array {
  const frame = new Uint8Array(5);
  frame[0] = op;
  frame[1] = (connId >>> 24) & 0xff;
  frame[2] = (connId >>> 16) & 0xff;
  frame[3] = (connId >>> 8) & 0xff;
  frame[4] = connId & 0xff;
  return frame;
}

function encodeMuxData(connId: number, payloadBytes: Uint8Array): Uint8Array {
  const frame = new Uint8Array(5 + payloadBytes.byteLength);
  frame[0] = MUX_OP_DATA;
  frame[1] = (connId >>> 24) & 0xff;
  frame[2] = (connId >>> 16) & 0xff;
  frame[3] = (connId >>> 8) & 0xff;
  frame[4] = connId & 0xff;
  frame.set(payloadBytes, 5);
  return frame;
}

function toUint8Array(message: string | ArrayBuffer | ArrayBufferView): Uint8Array | null {
  if (message instanceof ArrayBuffer) return new Uint8Array(message);
  if (ArrayBuffer.isView(message)) return new Uint8Array(message.buffer, message.byteOffset, message.byteLength);
  return null;
}

export class BeamLinkBridgeRoom extends DurableObject<Env> {
  constructor(ctx: DurableObjectState, env: Env) {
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
        CREATE TABLE IF NOT EXISTS bridge_state (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          active_host_session TEXT NOT NULL DEFAULT '',
          bridge_token_hash TEXT NOT NULL DEFAULT ''
        );
        CREATE TABLE IF NOT EXISTS client_connect_log (
          ip TEXT NOT NULL,
          ts INTEGER NOT NULL
        );
      `);
    });
    this.ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  private _getBridgeState(): { activeHostSession: string; bridgeTokenHash: string } {
    const rows = this.ctx.storage.sql
      .exec("SELECT active_host_session, bridge_token_hash FROM bridge_state WHERE id = 1")
      .toArray();
    if (rows.length === 0) {
      return { activeHostSession: "", bridgeTokenHash: "" };
    }
    return {
      activeHostSession: String(rows[0].active_host_session || ""),
      bridgeTokenHash: String(rows[0].bridge_token_hash || ""),
    };
  }

  private _setBridgeState(activeHostSession: string, bridgeTokenHash: string): void {
    this.ctx.storage.sql.exec(
      `INSERT INTO bridge_state (id, active_host_session, bridge_token_hash)
       VALUES (1, ?, ?)
       ON CONFLICT(id) DO UPDATE SET
         active_host_session = excluded.active_host_session,
         bridge_token_hash = excluded.bridge_token_hash`,
      activeHostSession,
      bridgeTokenHash
    );
  }

  private _isSocketOpen(ws: WebSocket): boolean {
    return typeof ws.readyState !== "number" || ws.readyState === 1;
  }

  private _activeHost(): WebSocket | null {
    const { activeHostSession } = this._getBridgeState();
    if (activeHostSession) {
      const tagged = this.ctx.getWebSockets("h:" + activeHostSession);
      for (let i = tagged.length - 1; i >= 0; i--) {
        const ws = tagged[i];
        const att = ws.deserializeAttachment() as HostAttachment | null;
        if (att && !att.superseded && this._isSocketOpen(ws)) {
          return ws;
        }
      }
    }
    const hosts = this.ctx.getWebSockets("host");
    for (let i = hosts.length - 1; i >= 0; i--) {
      const ws = hosts[i];
      const att = ws.deserializeAttachment() as HostAttachment | null;
      if (att && !att.superseded && this._isSocketOpen(ws)) {
        return ws;
      }
    }
    return null;
  }

  private _sweepStaleClients(nowMs: number): Array<{ ws: WebSocket; att: ClientAttachment }> {
    const active: Array<{ ws: WebSocket; att: ClientAttachment }> = [];
    for (const ws of this.ctx.getWebSockets("client")) {
      const att = ws.deserializeAttachment() as ClientAttachment | null;
      if (!att || !this._isSocketOpen(ws)) {
        continue;
      }
      if (!att.verified && Number.isFinite(att.connectedAt) && nowMs - att.connectedAt >= BRIDGE_HANDSHAKE_TIMEOUT_MS) {
        try {
          ws.close(1008, "Handshake timeout");
        } catch {}
        const host = this._activeHost();
        if (host && att.connId) {
          try {
            host.send(encodeMuxControl(MUX_OP_CLOSE, att.connId));
          } catch {}
        }
        continue;
      }
      active.push({ ws, att });
    }
    return active;
  }

  async alarm(): Promise<void> {
    const nowMs = Date.now();
    const remaining = this._sweepStaleClients(nowMs);
    let nextWake: number | null = null;
    for (const { att } of remaining) {
      if (!att.verified && Number.isFinite(att.connectedAt)) {
        const exp = att.connectedAt + BRIDGE_HANDSHAKE_TIMEOUT_MS;
        if (nextWake === null || exp < nextWake) nextWake = exp;
      }
    }
    if (nextWake !== null) {
      try {
        await this.ctx.storage.setAlarm(Math.max(nextWake, nowMs + 1000));
      } catch {}
    }
  }

  async fetch(request: Request): Promise<Response> {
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
        if (String(rows[0].pubkey) !== auth.keyB64) {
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
          const oldAtt = (oldHost.deserializeAttachment() as HostAttachment | null) || ({} as HostAttachment);
          oldHost.serializeAttachment({ ...oldAtt, superseded: true });
        } catch {}
        try {
          oldHost.close(1012, "Superseded");
        } catch {}
      }
      for (const oldClient of this.ctx.getWebSockets("client")) {
        try {
          oldClient.close(1012, "Host reconnected");
        } catch {}
      }

      const rawBridgeToken = (request.headers.get("X-NX18-Bridge-Token") || "").trim();
      const bridgeTokenHash = rawBridgeToken ? await sha256HexString(rawBridgeToken) : "";
      const hostSessionId = crypto.randomUUID().replace(/-/g, "").slice(0, 16);
      this._setBridgeState(hostSessionId, bridgeTokenHash);

      const pair = new WebSocketPair();
      const [client, server] = Object.values(pair);
      server.serializeAttachment({ role: "host", hostId, hostSessionId, superseded: false } satisfies HostAttachment);
      this.ctx.acceptWebSocket(server, ["host", "h:" + hostSessionId]);
      return new Response(null, { status: 101, webSocket: client });
    }

    if (path === "/v1/beamlink/client") {
      const host = this._activeHost();
      if (!host) {
        return json({ error: "Mac Beam Link host is offline" }, 503);
      }

      const { bridgeTokenHash } = this._getBridgeState();
      let tokenVerified = false;
      if (bridgeTokenHash) {
        const supplied = (
          request.headers.get("X-NX18-Bridge-Token") ||
          url.searchParams.get("bridge_token") ||
          url.searchParams.get("token") ||
          ""
        ).trim();
        if (!supplied) {
          return json({ error: "Missing bridge token" }, 401);
        }
        const suppliedHash = await sha256HexString(supplied);
        if (!constantTimeEqualStr(suppliedHash, bridgeTokenHash)) {
          return json({ error: "Invalid bridge token" }, 401);
        }
        tokenVerified = true;
      }

      const clientAuth = await verifyOptionalClientUpgradeAuth(request, hostId);
      if (clientAuth.present && !clientAuth.ok) {
        return json({ error: clientAuth.error }, 401);
      }
      const preVerified = tokenVerified || clientAuth.ok;

      const nowMs = Date.now();
      const nowSec = Math.floor(nowMs / 1000);
      const clientIp = (request.headers.get("CF-Connecting-IP") || request.headers.get("X-Forwarded-For") || "unknown")
        .split(",")[0]
        .trim();

      this.ctx.storage.sql.exec("DELETE FROM client_connect_log WHERE ts < ?", nowSec - BRIDGE_CONNECT_WINDOW_S);
      if (!preVerified) {
        const recent = this.ctx.storage.sql
          .exec("SELECT COUNT(*) AS cnt FROM client_connect_log WHERE ip = ?", clientIp)
          .toArray();
        const cnt = recent.length > 0 ? Number(recent[0].cnt || 0) : 0;
        if (cnt >= MAX_BRIDGE_CONNECTS_PER_IP_WINDOW) {
          return json({ error: "Too many connection attempts" }, 429);
        }
      }
      this.ctx.storage.sql.exec("INSERT INTO client_connect_log (ip, ts) VALUES (?, ?)", clientIp, nowSec);

      const activeClients = this._sweepStaleClients(nowMs);
      if (activeClients.length >= MAX_BRIDGE_CLIENTS_PER_HOST) {
        return json({ error: "Too many concurrent connections" }, 429);
      }
      let ipCount = 0;
      let unverifiedTotal = 0;
      let unverifiedIp = 0;
      for (const { att } of activeClients) {
        if (att.clientIp === clientIp) ipCount++;
        if (!att.verified) {
          unverifiedTotal++;
          if (att.clientIp === clientIp) unverifiedIp++;
        }
      }
      if (ipCount >= MAX_BRIDGE_CLIENTS_PER_IP) {
        return json({ error: "Too many concurrent connections from this client" }, 429);
      }
      if (!preVerified) {
        if (unverifiedTotal >= MAX_UNVERIFIED_BRIDGE_CLIENTS_PER_HOST) {
          return json({ error: "Too many pending unverified connections" }, 429);
        }
        if (unverifiedIp >= MAX_UNVERIFIED_BRIDGE_CLIENTS_PER_IP) {
          return json({ error: "Too many pending connections from this client" }, 429);
        }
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
      server.serializeAttachment({
        role: "client",
        connId,
        connHex,
        clientIp,
        verified: preVerified,
        connectedAt: nowMs,
      } satisfies ClientAttachment);
      this.ctx.acceptWebSocket(server, ["client", "c:" + connHex]);

      try {
        host.send(encodeMuxControl(MUX_OP_OPEN, connId));
      } catch {
        try {
          server.close(1012, "Host unreachable");
        } catch {}
        return json({ error: "Mac Beam Link host is offline" }, 503);
      }

      if (!preVerified) {
        try {
          const curAlarm = await this.ctx.storage.getAlarm();
          const targetAlarm = nowMs + BRIDGE_HANDSHAKE_TIMEOUT_MS + 500;
          if (!curAlarm || curAlarm > targetAlarm) {
            await this.ctx.storage.setAlarm(targetAlarm);
          }
        } catch {}
      }
      return new Response(null, { status: 101, webSocket: client });
    }

    return json({ error: "Not found" }, 404);
  }

  async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    if (typeof message === "string") return;
    const bytes = toUint8Array(message);
    if (!bytes) return;
    const att = ws.deserializeAttachment() as SocketAttachment | null;
    if (!att) return;

    if (att.role === "client") {
      const host = this._activeHost();
      if (!host) {
        try {
          ws.close(1012, "Host offline");
        } catch {}
        return;
      }
      try {
        host.send(encodeMuxData(att.connId, bytes));
      } catch {
        try {
          ws.close(1011, "Host write failed");
        } catch {}
      }
      return;
    }

    if (att.role === "host") {
      if (att.superseded) return;
      const { activeHostSession } = this._getBridgeState();
      if (activeHostSession && att.hostSessionId && att.hostSessionId !== activeHostSession) {
        return;
      }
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
          const tAtt = target.deserializeAttachment() as ClientAttachment | null;
          if (tAtt && !tAtt.verified) {
            target.serializeAttachment({ ...tAtt, verified: true });
          }
        } catch {}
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

  async webSocketClose(ws: WebSocket, code: number, reason: string): Promise<void> {
    this._handleDisconnect(ws);
    if (code >= 1000 && code < 5000 && code !== 1004 && code !== 1005 && code !== 1006 && code !== 1015) {
      try {
        ws.close(code, reason || "");
      } catch {}
    }
  }

  async webSocketError(ws: WebSocket): Promise<void> {
    this._handleDisconnect(ws);
    try {
      ws.close(1011, "WebSocket error");
    } catch {}
  }

  private _handleDisconnect(ws: WebSocket): void {
    const att = ws.deserializeAttachment() as SocketAttachment | null;
    if (!att) return;
    if (att.role === "client") {
      const host = this._activeHost();
      if (host) {
        try {
          host.send(encodeMuxControl(MUX_OP_CLOSE, att.connId));
        } catch {}
      }
    } else if (att.role === "host") {
      if (att.superseded) return;
      const { activeHostSession } = this._getBridgeState();
      if (activeHostSession && att.hostSessionId && att.hostSessionId !== activeHostSession) {
        return;
      }
      const remainingHosts = this.ctx
        .getWebSockets("host")
        .filter((h) => h !== ws && this._isSocketOpen(h) && !((h.deserializeAttachment() as HostAttachment | null)?.superseded));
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
  async fetch(request: Request, env: Env): Promise<Response> {
    if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS_HEADERS });

    const url = new URL(request.url);
    const path = url.pathname;

    if (request.method === "GET" && path === "/v1/health") {
      return json({ ok: true, service: "nx18-social-relay", version: 2, beamlinkBridge: true, schemaEngine: "arktype-jitless" });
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
      const stub = env.BEAMLINK_BRIDGE.get(env.BEAMLINK_BRIDGE.idFromName(hostId));
      return stub.fetch(request);
    }

    if (request.method === "GET" && path.startsWith("/v1/profile/")) {
      const code = path.slice("/v1/profile/".length).toUpperCase();
      if (!FRIEND_CODE_RE.test(code)) return json({ error: "Invalid friend code" }, 400);
      const raw = await env.NX18_SOCIAL_KV.get(`profile:${code}`);
      if (!raw) return json({ error: "Profile not found" }, 404);
      try {
        const parsed = JSON.parse(raw) as Record<string, unknown>;
        if (parsed && typeof parsed === "object" && "_storedAt" in parsed) {
          delete parsed._storedAt;
          return json(parsed);
        }
      } catch {}
      return new Response(raw, { status: 200, headers: { "Content-Type": "application/json", ...CORS_HEADERS } });
    }

    const declaredLen = Number(request.headers.get("Content-Length") || "0");
    if (Number.isFinite(declaredLen) && declaredLen > MAX_BODY_BYTES) {
      return json({ error: "Payload too large" }, 413);
    }

    const rawBodyBytes = new Uint8Array(await request.arrayBuffer());
    if (rawBodyBytes.length > MAX_BODY_BYTES) return json({ error: "Payload too large" }, 413);

    const auth = await verifyRequestAuth(request, path, rawBodyBytes);
    if (!auth.ok) return json({ error: auth.error }, 401);

    if (request.method === "POST" && path === "/v1/profile") {
      const parsed = safeJsonObject(rawBodyBytes);
      if (!parsed.ok) return json({ error: "Invalid JSON body" }, 400);
      const validated = PublicProfileSchema(parsed.value);
      if (isValidationError(validated)) {
        return json({ error: "Invalid profile schema", details: validated.summary }, 400);
      }
      if (validated.friendCode.toUpperCase() !== auth.code) return json({ error: "Code mismatch" }, 403);
      const key = `profile:${auth.code}`;
      const now = Math.floor(Date.now() / 1000);
      const existingRaw = await env.NX18_SOCIAL_KV.get(key);
      if (existingRaw) {
        try {
          const existing = JSON.parse(existingRaw) as Record<string, unknown>;
          const storedAt = Number(existing._storedAt ?? existing.lastSeen ?? 0);
          if (
            profileContentKey(existing) === profileContentKey(validated as Record<string, unknown>) &&
            Number.isFinite(storedAt) &&
            now - storedAt < PROFILE_REFRESH_WINDOW_S
          ) {
            return json({ ok: true, unchanged: true });
          }
        } catch {}
      }
      await env.NX18_SOCIAL_KV.put(key, JSON.stringify({ ...validated, friendCode: auth.code, _storedAt: now }), {
        expirationTtl: PROFILE_TTL_S,
      });
      return json({ ok: true });
    }

    if (request.method === "POST" && path === "/v1/send") {
      const parsed = safeJsonObject(rawBodyBytes);
      if (!parsed.ok) return json({ error: "Invalid JSON body" }, 400);
      const envObj = SignedEnvelopeSchema(parsed.value);
      if (isValidationError(envObj)) {
        return json({ error: "Invalid envelope schema", details: envObj.summary }, 400);
      }
      if (envObj.senderCode.toUpperCase() !== auth.code) return json({ error: "Sender mismatch" }, 403);
      const recipient = envObj.recipientCode.toUpperCase();

      const acked = await env.NX18_SOCIAL_KV.get(`ack:${recipient}:${envObj.id}`);
      if (acked) return json({ ok: true, deduped: true });

      const windowBucket = Math.floor(Date.now() / (SEND_RATE_WINDOW_S * 1000));
      const rateKey = `rate:send:${auth.code}:${windowBucket}`;
      const [rateRaw, listed] = await Promise.all([
        env.NX18_SOCIAL_KV.get(rateKey),
        env.NX18_SOCIAL_KV.list<InboxItemMetadata>({ prefix: `item:${recipient}:`, limit: MAX_INBOX_ITEMS + 1 }),
      ]);
      const sentInWindow = Number(rateRaw || "0");
      if (Number.isFinite(sentInWindow) && sentInWindow >= MAX_SENDS_PER_WINDOW) {
        return json({ error: "Send rate limit exceeded" }, 429);
      }

      const itemKey = `item:${recipient}:${envObj.id}`;
      const existingKeys = Array.isArray(listed.keys) ? listed.keys : [];
      const alreadyExists = existingKeys.some((k) => k.name === itemKey);
      if (!alreadyExists) {
        let senderCount = 0;
        for (const k of existingKeys) {
          if (k.metadata && k.metadata.senderCode === auth.code) {
            senderCount++;
          }
        }
        if (senderCount >= MAX_INBOX_PER_SENDER) {
          return json({ error: "Recipient inbox sender quota exceeded" }, 429);
        }
        if (existingKeys.length >= MAX_INBOX_ITEMS) {
          return json({ error: "Recipient inbox full" }, 429);
        }
      }

      await Promise.all([
        env.NX18_SOCIAL_KV.put(itemKey, JSON.stringify(envObj), {
          expirationTtl: INBOX_TTL_S,
          metadata: { serverTsMs: Date.now(), id: envObj.id, senderCode: auth.code },
        }),
        env.NX18_SOCIAL_KV.put(rateKey, String((Number.isFinite(sentInWindow) ? sentInWindow : 0) + 1), {
          expirationTtl: SEND_RATE_WINDOW_S * 2,
        }),
      ]);
      return json({ ok: true });
    }

    if (request.method === "GET" && path.startsWith("/v1/inbox/")) {
      const target = path.slice("/v1/inbox/".length).toUpperCase();
      if (target !== auth.code) return json({ error: "Forbidden" }, 403);
      const rawSince = Number(url.searchParams.get("since") || "0");
      const sinceMs = Number.isFinite(rawSince) && rawSince > 0 ? rawSince : 0;
      const rawStartCursor = (url.searchParams.get("cursor") || "").trim();
      let startOffset = 0;
      let startCursor: string | undefined = undefined;
      if (rawStartCursor.startsWith("off:")) {
        const parsedOff = Number(rawStartCursor.slice(4));
        if (Number.isFinite(parsedOff) && parsedOff > 0) {
          startOffset = Math.floor(parsedOff);
        }
      } else if (rawStartCursor) {
        startCursor = rawStartCursor;
      }
      const rawLimit = Number(url.searchParams.get("limit") || String(INBOX_PAGE_LIMIT));
      const pageLimit = Number.isFinite(rawLimit)
        ? Math.min(Math.max(Math.floor(rawLimit), 1), INBOX_PAGE_LIMIT)
        : INBOX_PAGE_LIMIT;

      const allKeys: KVNamespaceListKey<InboxItemMetadata, string>[] = [];
      let cursor = startCursor;
      let listCalls = 0;
      do {
        const listed = await env.NX18_SOCIAL_KV.list<InboxItemMetadata>(
          cursor ? { prefix: `item:${target}:`, cursor } : { prefix: `item:${target}:` }
        );
        listCalls++;
        if (Array.isArray(listed.keys)) allKeys.push(...listed.keys);
        cursor = listed.list_complete ? undefined : listed.cursor;
      } while (cursor && listCalls < 2 && allKeys.length < MAX_INBOX_ITEMS);

      allKeys.sort((a, b) => Number(a.metadata?.serverTsMs ?? 0) - Number(b.metadata?.serverTsMs ?? 0));
      let excessDeletes: Promise<void>[] = [];
      if (!startCursor && startOffset === 0 && allKeys.length > MAX_INBOX_ITEMS) {
        const excess = allKeys.splice(0, Math.min(32, allKeys.length - MAX_INBOX_ITEMS));
        excessDeletes = excess.map((k) => env.NX18_SOCIAL_KV.delete(k.name));
      }

      const eligibleKeys =
        sinceMs > 0
          ? allKeys.filter((k) => {
              const ts = Number(k.metadata?.serverTsMs ?? 0);
              return ts === 0 || ts >= sinceMs;
            })
          : allKeys;
      const pageKeys = eligibleKeys.slice(startOffset, startOffset + pageLimit);
      let nextCursor: string | null = null;
      if (startOffset + pageKeys.length < eligibleKeys.length) {
        nextCursor = `off:${startOffset + pageKeys.length}`;
      } else if (cursor) {
        nextCursor = cursor;
      }
      const hasMore = nextCursor !== null;

      const [values, legacyRaw] = await Promise.all([
        Promise.all(pageKeys.map((k) => env.NX18_SOCIAL_KV.get(k.name))),
        startCursor || startOffset > 0 ? Promise.resolve(null) : env.NX18_SOCIAL_KV.get(`inbox:${target}`),
        ...excessDeletes,
      ]);

      const byId = new Map<string, { obj: Record<string, unknown>; serverTsMs: number; isLegacy: boolean }>();
      const ordered: Array<{ obj: Record<string, unknown>; serverTsMs: number; isLegacy: boolean }> = [];
      for (let i = 0; i < pageKeys.length; i++) {
        const raw = values[i];
        if (!raw) continue;
        try {
          const obj = JSON.parse(raw) as Record<string, unknown>;
          if (obj && typeof obj === "object" && typeof obj.id === "string" && !byId.has(obj.id)) {
            const serverTsMs = Number(pageKeys[i].metadata?.serverTsMs ?? 0);
            const entry = { obj, serverTsMs, isLegacy: false };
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
              .filter(
                (e): e is Record<string, unknown> & { id: string } =>
                  Boolean(e && typeof e === "object" && typeof e.id === "string" && ENVELOPE_ID_RE.test(e.id) && !byId.has(e.id))
              )
              .slice(0, 8);
            const ackChecks = await Promise.all(
              candidates.map((e) => env.NX18_SOCIAL_KV.get(`ack:${target}:${e.id}`))
            );
            for (let i = 0; i < candidates.length; i++) {
              if (!ackChecks[i]) {
                const entry = { obj: candidates[i], serverTsMs: 0, isLegacy: true };
                byId.set(candidates[i].id, entry);
                ordered.push(entry);
              }
            }
          }
        } catch {}
      }

      const filtered =
        sinceMs > 0
          ? ordered.filter((entry) => entry.isLegacy || entry.serverTsMs === 0 || entry.serverTsMs >= sinceMs)
          : ordered;
      return json({ envelopes: filtered.map((entry) => entry.obj), hasMore, nextCursor });
    }

    if (request.method === "POST" && path === "/v1/ack") {
      const parsed = safeJsonObject(rawBodyBytes);
      if (!parsed.ok) return json({ error: "Invalid JSON body" }, 400);
      const body = AckRequestSchema(parsed.value);
      if (isValidationError(body)) {
        return json({ error: "Invalid ack schema", details: body.summary }, 400);
      }
      if (body.code.toUpperCase() !== auth.code) return json({ error: "Forbidden" }, 403);
      const allIds = Array.from(new Set(body.ids.filter((id) => ENVELOPE_ID_RE.test(id))));
      if (allIds.length === 0) return json({ ok: true, removed: 0, remaining: 0 });
      const ids = allIds.slice(0, MAX_ACK_BATCH);
      const ackSet = new Set(ids);

      const ops: Promise<unknown>[] = [];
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
          const remaining = existing.filter((e: { id?: string } | null) => !e || !e.id || !ackSet.has(e.id));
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
