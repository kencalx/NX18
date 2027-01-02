//! Beam Link client for connecting NX18 Ray (Windows, Linux, Android) to a paired Mac `NX 18 Beam`:
//! - Direct LAN / Tailscale HTTP (`3.5s` timeout)
//! - Encrypted Remote Tunnel (`"N18R\x01"` X25519 + HKDF-SHA256 + ChaCha20-Poly1305)
//!   over direct NAT-PMP TCP (`public_endpoint`) OR Cloudflare Cloud Bridge WebSocket
//!   (`wss://.../v1/beamlink/client?host_id=<id>`).
//! - Built-in ephemeral loopback HTTP proxy (`127.0.0.1:<port>`) so `GET /api/v1/stream/tunnel`
//!   and all `/api/v1/*` requests work transparently across LAN and WAN/5G!

use crate::profile::Nx18Profile;
use crate::social::{SocialKeyBundle, SocialStateSnapshot};
use anyhow::{anyhow, bail, Context, Result};
use chacha20poly1305::aead::{Aead, KeyInit};
use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream, ToSocketAddrs};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread;
use std::time::Duration;
use tungstenite::stream::MaybeTlsStream;
use tungstenite::{Message, WebSocket};
use x25519_dalek::{EphemeralSecret, PublicKey as X25519PublicKey};

type HmacSha256 = Hmac<Sha256>;

pub const TUNNEL_MAGIC: [u8; 5] = [0x4E, 0x31, 0x38, 0x52, 0x01]; // "N18R\x01"
pub const TUNNEL_CLIENT_HELLO_LEN: usize = 5 + 32 + 16 + 32 + 32; // 117
pub const TUNNEL_SERVER_HELLO_LEN: usize = 5 + 32 + 16 + 32; // 85
pub const TUNNEL_MAX_CHUNK: usize = 65_536;
pub const TUNNEL_TAG_LEN: usize = 16;

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct PairedMacConfig {
    pub mac_name: String,
    pub lan_base_url: String,
    pub bearer_token: String,
    pub host_id: Option<String>,
    pub remote_port: Option<u16>,
    pub public_endpoint: Option<String>,
    pub relay_url: Option<String>,
}

impl PairedMacConfig {
    pub fn load(data_dir: &Path) -> Option<Self> {
        let p = data_dir.join("paired_mac.json");
        let s = fs::read_to_string(p).ok()?;
        let cfg: Self = serde_json::from_str(&s).ok()?;
        if cfg.bearer_token.is_empty() {
            None
        } else {
            Some(cfg)
        }
    }

    pub fn save(&self, data_dir: &Path) -> Result<()> {
        fs::create_dir_all(data_dir)?;
        let p = data_dir.join("paired_mac.json");
        let tmp = data_dir.join(".paired_mac.json.tmp");
        fs::write(&tmp, serde_json::to_vec_pretty(self)?)?;
        fs::rename(&tmp, &p)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&p, fs::Permissions::from_mode(0o600));
        }
        Ok(())
    }

    pub fn clear(data_dir: &Path) {
        let _ = fs::remove_file(data_dir.join("paired_mac.json"));
    }

    pub fn has_remote(&self) -> bool {
        let has_ep = self
            .public_endpoint
            .as_deref()
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false);
        let has_relay = self
            .relay_url
            .as_deref()
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false)
            && self
                .host_id
                .as_deref()
                .map(|s| !s.trim().is_empty())
                .unwrap_or(false);
        has_ep || has_relay
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PairResponse {
    pub token: String,
    pub host: String,
    pub mac_name: String,
    pub host_id: Option<String>,
    pub remote_port: Option<u16>,
    pub public_endpoint: Option<String>,
    pub relay_url: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RemoteGame {
    pub title_id: String,
    pub title: String,
    #[serde(default = "default_version")]
    pub version: String,
    #[serde(default)]
    pub build_id: Option<String>,
    #[serde(default)]
    pub is_switch2: bool,
    #[serde(default)]
    pub has_nx_cart: bool,
    #[serde(default)]
    pub nx_size_bytes: Option<u64>,
    #[serde(default)]
    pub nx_playable_ready: bool,
    #[serde(default)]
    pub can_stream: bool,
}

fn default_version() -> String {
    "1.0.0".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StreamStartResponse {
    pub session_id: String,
    pub title_id: String,
    pub title: String,
    pub udp_port: u16,
    pub session_key_hex: String,
    pub width: u16,
    pub height: u16,
    pub fps: u16,
    pub bitrate_kbps: u32,
    pub codec: String,
    pub hdr: bool,
    pub protocol_version: u32,
    #[serde(default)]
    pub used_remote_tunnel: bool,
    #[serde(default)]
    pub connect_host: String,
    #[serde(default)]
    pub tunnel_port: Option<u16>,
    #[serde(default)]
    pub tunnel_path: Option<String>,
    #[serde(default)]
    pub tunnel_url: Option<String>,
    #[serde(default)]
    pub tunnel_bearer_token: Option<String>,
    #[serde(default)]
    pub assigned_player: Option<u8>,
    #[serde(default)]
    pub join_code: Option<String>,
    #[serde(default)]
    pub guest_count: Option<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SocialSyncPayload {
    pub profile_name: String,
    pub profile_picture_base64: Option<String>,
    pub profile_stamp: Option<String>,
    pub friend_code: String,
    pub relay_url: String,
    pub key_bundle: SocialKeyBundle,
    pub social_state: SocialStateSnapshot,
}

#[derive(Debug, Clone, Serialize)]
pub struct SocialSyncPushRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub profile_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub profile_picture_base64: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub social_state: Option<SocialStateSnapshot>,
}

fn normalize_http_base(host: &str, port: u16) -> (String, String) {
    let clean_host = host
        .trim()
        .trim_start_matches("http://")
        .trim_start_matches("https://")
        .trim_end_matches('/');
    let host_part = if clean_host.contains(':') && !clean_host.starts_with('[') {
        format!("[{clean_host}]")
    } else {
        clean_host.to_string()
    };
    (clean_host.to_string(), format!("http://{host_part}:{port}"))
}

/// Pairs with a Mac running `NX 18 Beam` over LAN using the 6-digit code.
pub fn pair_with_mac(host: &str, port: u16, code: &str, device_name: &str) -> Result<PairedMacConfig> {
    let (_, base_url) = normalize_http_base(host, port);
    let url = format!("{base_url}/api/v1/pair");
    let digits: String = code.chars().filter(|c| c.is_ascii_digit()).collect();
    if digits.len() != 6 {
        bail!("Enter the 6-digit pairing code shown in NX 18 Beam on your Mac.");
    }
    let body = serde_json::json!({
        "code": digits,
        "device_name": device_name,
    });
    let resp = ureq::post(&url)
        .timeout(Duration::from_secs(6))
        .send_json(body)
        .map_err(|e| match e {
            ureq::Error::Status(code, r) => {
                let txt = r.into_string().unwrap_or_default();
                anyhow!("Pairing rejected (HTTP {code}): {txt}")
            }
            other => anyhow!("Could not reach Mac at {url}: {other}"),
        })?;
    let parsed: PairResponse = resp.into_json().context("decode pair response")?;
    Ok(PairedMacConfig {
        mac_name: if parsed.mac_name.is_empty() {
            parsed.host
        } else {
            parsed.mac_name
        },
        lan_base_url: base_url,
        bearer_token: parsed.token,
        host_id: parsed.host_id,
        remote_port: parsed.remote_port,
        public_endpoint: parsed.public_endpoint,
        relay_url: parsed.relay_url,
    })
}

/// Abstract bidirectional byte stream (direct TCP socket or Cloud Bridge WebSocket).
enum RawTransport {
    Tcp(TcpStream),
    Ws(Box<WebSocket<MaybeTlsStream<TcpStream>>>, Vec<u8>),
}

impl RawTransport {
    fn write_all(&mut self, bytes: &[u8]) -> Result<()> {
        match self {
            RawTransport::Tcp(s) => s.write_all(bytes).map_err(Into::into),
            RawTransport::Ws(ws, _) => ws
                .send(Message::Binary(bytes.to_vec()))
                .map_err(|e| anyhow!("WebSocket send failed: {e}")),
        }
    }

    fn read_exact(&mut self, buf: &mut [u8]) -> Result<()> {
        match self {
            RawTransport::Tcp(s) => s.read_exact(buf).map_err(Into::into),
            RawTransport::Ws(ws, pending) => {
                let mut filled = 0;
                while filled < buf.len() {
                    if !pending.is_empty() {
                        let take = (buf.len() - filled).min(pending.len());
                        buf[filled..filled + take].copy_from_slice(&pending[..take]);
                        pending.drain(..take);
                        filled += take;
                        continue;
                    }
                    match ws.read() {
                        Ok(Message::Binary(b)) => {
                            if !b.is_empty() {
                                pending.extend_from_slice(&b);
                            }
                        }
                        Ok(Message::Ping(p)) => {
                            let _ = ws.send(Message::Pong(p));
                        }
                        Ok(Message::Close(_)) => bail!("Relay WebSocket closed"),
                        Ok(_) => {}
                        Err(e) => bail!("Relay WebSocket read error: {e}"),
                    }
                }
                Ok(())
            }
        }
    }

    fn set_nonblocking_poll_timeout(&mut self, dur: Duration) {
        match self {
            RawTransport::Tcp(s) => {
                let _ = s.set_read_timeout(Some(dur));
            }
            RawTransport::Ws(ws, _) => match ws.get_mut() {
                MaybeTlsStream::Plain(s) => {
                    let _ = s.set_read_timeout(Some(dur));
                }
                MaybeTlsStream::Rustls(tls) => {
                    let _ = tls.get_mut().set_read_timeout(Some(dur));
                }
                _ => {}
            },
        }
    }

    fn try_read_some(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        match self {
            RawTransport::Tcp(s) => s.read(buf),
            RawTransport::Ws(ws, pending) => {
                if !pending.is_empty() {
                    let take = buf.len().min(pending.len());
                    buf[..take].copy_from_slice(&pending[..take]);
                    pending.drain(..take);
                    return Ok(take);
                }
                match ws.read() {
                    Ok(Message::Binary(b)) => {
                        let take = buf.len().min(b.len());
                        buf[..take].copy_from_slice(&b[..take]);
                        if take < b.len() {
                            pending.extend_from_slice(&b[take..]);
                        }
                        Ok(take)
                    }
                    Ok(Message::Ping(p)) => {
                        let _ = ws.send(Message::Pong(p));
                        Err(std::io::Error::new(std::io::ErrorKind::WouldBlock, "ping"))
                    }
                    Ok(Message::Close(_)) => Ok(0),
                    Ok(_) => Err(std::io::Error::new(std::io::ErrorKind::WouldBlock, "ctrl")),
                    Err(tungstenite::Error::Io(e)) => Err(e),
                    Err(e) => Err(std::io::Error::new(std::io::ErrorKind::Other, e.to_string())),
                }
            }
        }
    }
}

/// Pure-Rust implementation of Mac `BeamLinkSecureTunnel` (`"N18R\x01"`).
pub struct SecureTunnelSession {
    send_key: [u8; 32],
    recv_key: [u8; 32],
    send_seq: u64,
    recv_seq: u64,
}

/// Split sending half of `SecureTunnelSession`.
pub struct SecureTunnelSender {
    send_key: [u8; 32],
    send_seq: u64,
}

impl SecureTunnelSender {
    pub fn seal_frame(&mut self, plaintext: &[u8]) -> Result<Vec<u8>> {
        seal_frame_with(&self.send_key, &mut self.send_seq, plaintext)
    }
}

/// Split receiving half of `SecureTunnelSession`.
pub struct SecureTunnelReceiver {
    recv_key: [u8; 32],
    recv_seq: u64,
}

impl SecureTunnelReceiver {
    pub fn open_frame(&mut self, payload: &[u8]) -> Result<Vec<u8>> {
        open_frame_with(&self.recv_key, &mut self.recv_seq, payload)
    }
}

fn seal_frame_with(send_key: &[u8; 32], send_seq: &mut u64, plaintext: &[u8]) -> Result<Vec<u8>> {
    if *send_seq == u64::MAX {
        bail!("Tunnel sequence exhausted");
    }
    let seq = *send_seq;
    *send_seq = seq + 1;
    let cipher = ChaCha20Poly1305::new(Key::from_slice(send_key));
    let nonce = SecureTunnelSession::make_nonce(seq);
    let ct = cipher
        .encrypt(Nonce::from_slice(&nonce), plaintext)
        .map_err(|_| anyhow!("Tunnel encrypt failed"))?;
    let mut out = Vec::with_capacity(4 + ct.len());
    out.extend_from_slice(&(ct.len() as u32).to_be_bytes());
    out.extend_from_slice(&ct);
    Ok(out)
}

fn open_frame_with(recv_key: &[u8; 32], recv_seq: &mut u64, payload: &[u8]) -> Result<Vec<u8>> {
    if payload.len() < TUNNEL_TAG_LEN || payload.len() > TUNNEL_MAX_CHUNK + TUNNEL_TAG_LEN {
        bail!("Invalid tunnel frame size");
    }
    if *recv_seq == u64::MAX {
        bail!("Tunnel sequence exhausted");
    }
    let seq = *recv_seq;
    *recv_seq = seq + 1;
    let cipher = ChaCha20Poly1305::new(Key::from_slice(recv_key));
    let nonce = SecureTunnelSession::make_nonce(seq);
    cipher
        .decrypt(Nonce::from_slice(&nonce), payload)
        .map_err(|_| anyhow!("Tunnel decrypt failed"))
}

impl SecureTunnelSession {
    pub fn into_split(self) -> (SecureTunnelSender, SecureTunnelReceiver) {
        (
            SecureTunnelSender {
                send_key: self.send_key,
                send_seq: self.send_seq,
            },
            SecureTunnelReceiver {
                recv_key: self.recv_key,
                recv_seq: self.recv_seq,
            },
        )
    }

    fn make_nonce(seq: u64) -> [u8; 12] {
        let mut n = [0u8; 12];
        n[4..12].copy_from_slice(&seq.to_be_bytes());
        n
    }

    fn transcript_digest(client_hello: &[u8], server_pub: &[u8], server_nonce: &[u8]) -> [u8; 32] {
        let mut h = Sha256::new();
        h.update(b"NX18-BEAM-REMOTE-V1");
        h.update(client_hello);
        h.update(TUNNEL_MAGIC);
        h.update(server_pub);
        h.update(server_nonce);
        h.finalize().into()
    }

    fn hmac_sha256(key: &[u8], parts: &[&[u8]]) -> [u8; 32] {
        let mut mac = <HmacSha256 as Mac>::new_from_slice(key).expect("HMAC key");
        for p in parts {
            mac.update(p);
        }
        mac.finalize().into_bytes().into()
    }

    fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
        if a.len() != b.len() {
            return false;
        }
        let mut diff = 0u8;
        for (x, y) in a.iter().zip(b.iter()) {
            diff |= x ^ y;
        }
        diff == 0
    }

    pub fn client_handshake_io<RW: Read + Write>(io: &mut RW, secret: &str) -> Result<Self> {
        if secret.is_empty() {
            bail!("Empty remote tunnel secret");
        }
        let psk: [u8; 32] = Sha256::digest(secret.as_bytes()).into();
        let client_priv = EphemeralSecret::random_from_rng(rand_core::OsRng);
        let client_pub = X25519PublicKey::from(&client_priv);
        let client_pub_bytes = client_pub.as_bytes();
        let mut client_nonce = [0u8; 16];
        getrandom::getrandom(&mut client_nonce).map_err(|_| anyhow!("CSPRNG failed"))?;

        let key_tag = Self::hmac_sha256(&psk, &[b"key-tag", client_pub_bytes, &client_nonce]);
        let client_mac = Self::hmac_sha256(
            &psk,
            &[b"client-hello-v1", &TUNNEL_MAGIC, client_pub_bytes, &client_nonce],
        );

        let mut client_hello = Vec::with_capacity(TUNNEL_CLIENT_HELLO_LEN);
        client_hello.extend_from_slice(&TUNNEL_MAGIC);
        client_hello.extend_from_slice(client_pub_bytes);
        client_hello.extend_from_slice(&client_nonce);
        client_hello.extend_from_slice(&key_tag);
        client_hello.extend_from_slice(&client_mac);
        io.write_all(&client_hello)?;
        io.flush()?;

        let mut server_hello = [0u8; TUNNEL_SERVER_HELLO_LEN];
        io.read_exact(&mut server_hello)?;
        if server_hello[..5] != TUNNEL_MAGIC {
            bail!("Invalid encrypted Beam Link handshake magic");
        }
        let server_pub_bytes: [u8; 32] = server_hello[5..37].try_into().unwrap();
        let server_nonce = &server_hello[37..53];
        let server_mac = &server_hello[53..85];

        let transcript = Self::transcript_digest(&client_hello, &server_pub_bytes, server_nonce);
        let expect_mac = Self::hmac_sha256(&psk, &[b"server-hello-v1", &transcript]);
        if !Self::constant_time_eq(server_mac, &expect_mac) {
            bail!("Remote Beam Link authentication rejected");
        }

        let shared = client_priv.diffie_hellman(&X25519PublicKey::from(server_pub_bytes));
        let mut salt = Vec::with_capacity(64);
        salt.extend_from_slice(&psk);
        salt.extend_from_slice(&transcript);
        let hk = Hkdf::<Sha256>::new(Some(&salt), shared.as_bytes());
        let mut send_key = [0u8; 32];
        let mut recv_key = [0u8; 32];
        hk.expand(b"nx18-c2s", &mut send_key).map_err(|_| anyhow!("HKDF c2s"))?;
        hk.expand(b"nx18-s2c", &mut recv_key).map_err(|_| anyhow!("HKDF s2c"))?;

        Ok(Self {
            send_key,
            recv_key,
            send_seq: 0,
            recv_seq: 0,
        })
    }

    pub fn seal_frame(&mut self, plaintext: &[u8]) -> Result<Vec<u8>> {
        seal_frame_with(&self.send_key, &mut self.send_seq, plaintext)
    }

    pub fn open_frame(&mut self, payload: &[u8]) -> Result<Vec<u8>> {
        open_frame_with(&self.recv_key, &mut self.recv_seq, payload)
    }
}

fn open_remote_transport(cfg: &PairedMacConfig) -> Result<RawTransport> {
    if let Some(ep) = &cfg.public_endpoint {
        let ep = ep.trim();
        if !ep.is_empty() {
            if let Ok(mut addrs) = ep.to_socket_addrs() {
                if let Some(addr) = addrs.next() {
                    if let Ok(s) = TcpStream::connect_timeout(&addr, Duration::from_millis(2200)) {
                        let _ = s.set_nodelay(true);
                        let _ = s.set_read_timeout(Some(Duration::from_secs(6)));
                        let _ = s.set_write_timeout(Some(Duration::from_secs(6)));
                        return Ok(RawTransport::Tcp(s));
                    }
                }
            }
        }
    }
    if let (Some(relay), Some(host_id)) = (cfg.relay_url.as_deref(), cfg.host_id.as_deref()) {
        let relay = relay.trim().trim_end_matches('/');
        let host_id = host_id.trim();
        if !relay.is_empty() && !host_id.is_empty() {
            let ws_base = if let Some(rest) = relay.strip_prefix("https://") {
                format!("wss://{rest}")
            } else if let Some(rest) = relay.strip_prefix("http://") {
                format!("ws://{rest}")
            } else {
                relay.to_string()
            };
            let ws_url = format!("{ws_base}/v1/beamlink/client?host_id={host_id}");
            let (mut ws, _) = tungstenite::connect(&ws_url)
                .map_err(|e| anyhow!("Cloud Bridge WebSocket connect failed: {e}"))?;
            match ws.get_mut() {
                MaybeTlsStream::Plain(s) => {
                    let _ = s.set_nodelay(true);
                    let _ = s.set_read_timeout(Some(Duration::from_secs(6)));
                }
                MaybeTlsStream::Rustls(tls) => {
                    let _ = tls.get_mut().set_nodelay(true);
                    let _ = tls.get_mut().set_read_timeout(Some(Duration::from_secs(6)));
                }
                _ => {}
            }
            return Ok(RawTransport::Ws(Box::new(ws), Vec::new()));
        }
    }
    bail!("No reachable remote Mac endpoint or Cloud Bridge relay configured.")
}

struct TransportRw<'a>(&'a mut RawTransport);

impl<'a> Read for TransportRw<'a> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        self.0.try_read_some(buf)
    }
    fn read_exact(&mut self, buf: &mut [u8]) -> std::io::Result<()> {
        self.0
            .read_exact(buf)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::UnexpectedEof, e.to_string()))
    }
}

impl<'a> Write for TransportRw<'a> {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0
            .write_all(buf)
            .map(|_| buf.len())
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::BrokenPipe, e.to_string()))
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Ephemeral loopback HTTP proxy (`127.0.0.1:<port>`) wrapping every TCP connection
/// in `BeamLinkSecureTunnel` (`"N18R\x01"`) to reach Mac Beam across WAN / Cellular / Cloud Bridge.
pub struct RemoteLoopbackProxy {
    pub port: u16,
    stop: Arc<AtomicBool>,
}

impl RemoteLoopbackProxy {
    pub fn start(cfg: PairedMacConfig) -> Result<Self> {
        let listener = TcpListener::bind("127.0.0.1:0")?;
        let port = listener.local_addr()?.port();
        listener.set_nonblocking(true)?;
        let stop = Arc::new(AtomicBool::new(false));
        let stop_c = Arc::clone(&stop);
        let cfg = Arc::new(cfg);
        thread::Builder::new()
            .name("nx18-ray-remote-proxy".to_string())
            .spawn(move || {
                while !stop_c.load(Ordering::Relaxed) {
                    match listener.accept() {
                        Ok((local, _)) => {
                            let cfg = Arc::clone(&cfg);
                            thread::spawn(move || bridge_proxy_conn(local, &cfg));
                        }
                        Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                            thread::sleep(Duration::from_millis(15));
                        }
                        Err(_) => break,
                    }
                }
            })?;
        Ok(Self { port, stop })
    }

    pub fn base_url(&self) -> String {
        format!("http://127.0.0.1:{}", self.port)
    }
}

impl Drop for RemoteLoopbackProxy {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
    }
}

fn bridge_proxy_conn(local: TcpStream, cfg: &PairedMacConfig) {
    let _ = local.set_nodelay(true);
    let _ = local.set_write_timeout(Some(Duration::from_secs(30)));

    let Ok(mut remote) = open_remote_transport(cfg) else {
        return;
    };
    let Ok(session) = SecureTunnelSession::client_handshake_io(&mut TransportRw(&mut remote), &cfg.bearer_token) else {
        return;
    };
    let (mut tx_sess, mut rx_sess) = session.into_split();

    match remote {
        RawTransport::Tcp(remote_tcp) => {
            let Ok(mut local_r) = local.try_clone() else {
                return;
            };
            let mut local_w = local;
            let Ok(mut remote_r) = remote_tcp.try_clone() else {
                return;
            };
            let mut remote_w = remote_tcp;

            let _ = local_r.set_read_timeout(None);
            let _ = remote_r.set_read_timeout(None);
            let _ = remote_w.set_nodelay(true);
            let _ = local_w.set_nodelay(true);

            let local_shut = local_w.try_clone().ok();
            let remote_shut = remote_w.try_clone().ok();
            let local_shut2 = local_w.try_clone().ok();
            let remote_shut2 = remote_w.try_clone().ok();

            let c2s = thread::spawn(move || {
                let mut buf = [0u8; 65_536];
                let mut failed = false;
                loop {
                    match local_r.read(&mut buf) {
                        Ok(0) => {
                            if let Ok(frame) = tx_sess.seal_frame(&[]) {
                                if remote_w.write_all(&frame).is_err() {
                                    failed = true;
                                }
                            }
                            let _ = remote_w.shutdown(std::net::Shutdown::Write);
                            break;
                        }
                        Ok(n) => {
                            let mut off = 0;
                            while off < n {
                                let end = (off + TUNNEL_MAX_CHUNK).min(n);
                                match tx_sess.seal_frame(&buf[off..end]) {
                                    Ok(frame) => {
                                        if remote_w.write_all(&frame).is_err() {
                                            failed = true;
                                            break;
                                        }
                                    }
                                    Err(_) => {
                                        failed = true;
                                        break;
                                    }
                                }
                                off = end;
                            }
                            if failed {
                                break;
                            }
                        }
                        Err(ref e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                        Err(_) => {
                            failed = true;
                            break;
                        }
                    }
                }
                if failed {
                    if let Some(s) = local_shut {
                        let _ = s.shutdown(std::net::Shutdown::Both);
                    }
                    if let Some(s) = remote_shut {
                        let _ = s.shutdown(std::net::Shutdown::Both);
                    }
                }
            });

            let s2c = thread::spawn(move || {
                let mut acc: Vec<u8> = Vec::with_capacity(65_536);
                let mut read_buf = [0u8; 65_536];
                let mut failed = false;
                'outer: loop {
                    match remote_r.read(&mut read_buf) {
                        Ok(0) => break,
                        Ok(n) => {
                            acc.extend_from_slice(&read_buf[..n]);
                            while acc.len() >= 4 {
                                let plen = u32::from_be_bytes([acc[0], acc[1], acc[2], acc[3]]) as usize;
                                if plen < TUNNEL_TAG_LEN || plen > TUNNEL_MAX_CHUNK + TUNNEL_TAG_LEN {
                                    failed = true;
                                    break 'outer;
                                }
                                if acc.len() < 4 + plen {
                                    break;
                                }
                                let Ok(plain) = rx_sess.open_frame(&acc[4..4 + plen]) else {
                                    failed = true;
                                    break 'outer;
                                };
                                acc.drain(..4 + plen);
                                if plain.is_empty() {
                                    let _ = local_w.shutdown(std::net::Shutdown::Write);
                                    break 'outer;
                                }
                                if local_w.write_all(&plain).is_err() {
                                    failed = true;
                                    break 'outer;
                                }
                            }
                        }
                        Err(ref e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                        Err(_) => {
                            failed = true;
                            break;
                        }
                    }
                }
                let _ = local_w.shutdown(std::net::Shutdown::Write);
                if failed {
                    if let Some(s) = local_shut2 {
                        let _ = s.shutdown(std::net::Shutdown::Both);
                    }
                    if let Some(s) = remote_shut2 {
                        let _ = s.shutdown(std::net::Shutdown::Both);
                    }
                }
            });

            let _ = c2s.join();
            let _ = s2c.join();
        }
        mut ws_remote => {
            let Ok(mut local_r) = local.try_clone() else {
                return;
            };
            let mut local_w = local;
            let _ = local_r.set_read_timeout(None);
            ws_remote.set_nonblocking_poll_timeout(Duration::from_millis(2));

            let (tx_local, rx_local) = mpsc::sync_channel::<Option<Vec<u8>>>(64);
            let reader_handle = thread::spawn(move || {
                let mut buf = [0u8; 65_536];
                loop {
                    match local_r.read(&mut buf) {
                        Ok(0) => {
                            let _ = tx_local.send(None);
                            break;
                        }
                        Ok(n) => {
                            if tx_local.send(Some(buf[..n].to_vec())).is_err() {
                                break;
                            }
                        }
                        Err(ref e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                        Err(_) => {
                            let _ = tx_local.send(None);
                            break;
                        }
                    }
                }
            });

            let mut remote_acc: Vec<u8> = Vec::with_capacity(65_536);
            let mut remote_read_buf = [0u8; 65_536];
            let mut local_eof = false;

            'ws_loop: loop {
                // 1. Drain all pending outbound frames from the local reader thread.
                if !local_eof {
                    loop {
                        match rx_local.try_recv() {
                            Ok(Some(chunk)) => {
                                let mut off = 0;
                                while off < chunk.len() {
                                    let end = (off + TUNNEL_MAX_CHUNK).min(chunk.len());
                                    match tx_sess.seal_frame(&chunk[off..end]) {
                                        Ok(frame) => {
                                            if ws_remote.write_all(&frame).is_err() {
                                                break 'ws_loop;
                                            }
                                        }
                                        Err(_) => break 'ws_loop,
                                    }
                                    off = end;
                                }
                            }
                            Ok(None) | Err(mpsc::TryRecvError::Disconnected) => {
                                local_eof = true;
                                if let Ok(frame) = tx_sess.seal_frame(&[]) {
                                    let _ = ws_remote.write_all(&frame);
                                }
                                break;
                            }
                            Err(mpsc::TryRecvError::Empty) => break,
                        }
                    }
                }

                // 2. Poll incoming encrypted frames from the WebSocket (2ms timeout).
                match ws_remote.try_read_some(&mut remote_read_buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        remote_acc.extend_from_slice(&remote_read_buf[..n]);
                        while remote_acc.len() >= 4 {
                            let plen = u32::from_be_bytes([
                                remote_acc[0],
                                remote_acc[1],
                                remote_acc[2],
                                remote_acc[3],
                            ]) as usize;
                            if plen < TUNNEL_TAG_LEN || plen > TUNNEL_MAX_CHUNK + TUNNEL_TAG_LEN {
                                break 'ws_loop;
                            }
                            if remote_acc.len() < 4 + plen {
                                break;
                            }
                            let Ok(plain) = rx_sess.open_frame(&remote_acc[4..4 + plen]) else {
                                break 'ws_loop;
                            };
                            remote_acc.drain(..4 + plen);
                            if plain.is_empty() {
                                let _ = local_w.shutdown(std::net::Shutdown::Write);
                                break 'ws_loop;
                            }
                            if local_w.write_all(&plain).is_err() {
                                break 'ws_loop;
                            }
                        }
                    }
                    Err(ref e)
                        if e.kind() == std::io::ErrorKind::WouldBlock
                            || e.kind() == std::io::ErrorKind::TimedOut
                            || e.kind() == std::io::ErrorKind::Interrupted => {}
                    Err(_) => break,
                }
            }

            let _ = local_w.shutdown(std::net::Shutdown::Both);
            drop(rx_local);
            let _ = reader_handle.join();
        }
    }
}

/// High-level client handling automatic LAN -> Encrypted Remote failover.
pub struct MacBeamClient {
    pub config: PairedMacConfig,
    proxy: Mutex<Option<RemoteLoopbackProxy>>,
    pub using_remote: AtomicBool,
}

impl MacBeamClient {
    pub fn new(config: PairedMacConfig) -> Self {
        Self {
            config,
            proxy: Mutex::new(None),
            using_remote: AtomicBool::new(false),
        }
    }

    fn ensure_proxy_port(&self) -> Result<u16> {
        let mut g = self.proxy.lock().map_err(|_| anyhow!("proxy lock"))?;
        if let Some(p) = g.as_ref() {
            return Ok(p.port);
        }
        let p = RemoteLoopbackProxy::start(self.config.clone())?;
        let port = p.port;
        *g = Some(p);
        Ok(port)
    }

    fn request_with_failover(
        &self,
        method: &str,
        path: &str,
        json_body: Option<&serde_json::Value>,
        lan_timeout: Duration,
    ) -> Result<(ureq::Response, bool, Option<u16>)> {
        let token = &self.config.bearer_token;
        let send = |base: &str, timeout: Duration| -> std::result::Result<ureq::Response, ureq::Error> {
            let url = format!("{base}{path}");
            let req = match method {
                "POST" => ureq::post(&url).set("Content-Type", "application/json"),
                _ => ureq::get(&url),
            }
            .set("Authorization", &format!("Bearer {token}"))
            .timeout(timeout);
            if let Some(b) = json_body {
                req.send_json(b.clone())
            } else {
                req.call()
            }
        };

        if !self.config.lan_base_url.is_empty() {
            match send(&self.config.lan_base_url, lan_timeout) {
                Ok(resp) => {
                    self.using_remote.store(false, Ordering::Relaxed);
                    return Ok((resp, false, None));
                }
                Err(ureq::Error::Status(code, r)) => {
                    let msg = r.into_string().unwrap_or_default();
                    bail!("Mac returned HTTP {code}: {msg}");
                }
                Err(_) if self.config.has_remote() => {}
                Err(e) => bail!("Could not reach Mac on LAN: {e}"),
            }
        }

        let port = self.ensure_proxy_port()?;
        let base = format!("http://127.0.0.1:{port}");
        let resp = send(&base, Duration::from_secs(20)).map_err(|e| match e {
            ureq::Error::Status(code, r) => {
                anyhow!("Mac returned HTTP {code}: {}", r.into_string().unwrap_or_default())
            }
            other => anyhow!("Could not reach Mac over Encrypted Remote / Cloud Bridge: {other}"),
        })?;
        self.using_remote.store(true, Ordering::Relaxed);
        Ok((resp, true, Some(port)))
    }

    pub fn list_games(&self) -> Result<Vec<RemoteGame>> {
        let (resp, _, _) =
            self.request_with_failover("GET", "/api/v1/games", None, Duration::from_millis(3500))?;
        let data: serde_json::Value = resp.into_json()?;
        if data.is_array() {
            return Ok(serde_json::from_value(data)?);
        }
        let arr = data.get("games").cloned().unwrap_or(serde_json::json!([]));
        Ok(serde_json::from_value(arr)?)
    }

    pub fn fetch_game_art(&self, title_id: &str) -> Result<Vec<u8>> {
        let tid = title_id.to_ascii_uppercase();
        for path in [
            format!("/api/v1/games/{tid}/art"),
            format!("/api/v1/games/{tid}/design/heroArt"),
            format!("/api/v1/games/{tid}/icon"),
        ] {
            if let Ok((resp, _, _)) =
                self.request_with_failover("GET", &path, None, Duration::from_millis(3500))
            {
                let mut out = Vec::new();
                if resp.into_reader().take(8 * 1024 * 1024).read_to_end(&mut out).is_ok()
                    && !out.is_empty()
                {
                    return Ok(out);
                }
            }
        }
        bail!("Artwork not available for {tid}")
    }

    pub fn fetch_game_logo(&self, title_id: &str) -> Result<Vec<u8>> {
        let tid = title_id.to_ascii_uppercase();
        let path = format!("/api/v1/games/{tid}/design/logo");
        let (resp, _, _) =
            self.request_with_failover("GET", &path, None, Duration::from_millis(3500))?;
        let mut out = Vec::new();
        resp.into_reader().take(6 * 1024 * 1024).read_to_end(&mut out)?;
        if out.is_empty() {
            bail!("Empty logo response for {tid}");
        }
        Ok(out)
    }

    pub fn fetch_game_icon(&self, title_id: &str) -> Result<Vec<u8>> {
        let path = format!("/api/v1/games/{}/icon", title_id.to_ascii_uppercase());
        let (resp, _, _) =
            self.request_with_failover("GET", &path, None, Duration::from_millis(3500))?;
        let mut out = Vec::new();
        resp.into_reader().take(4 * 1024 * 1024).read_to_end(&mut out)?;
        Ok(out)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn start_stream(
        &self,
        title_id: &str,
        width: u16,
        height: u16,
        fps: u16,
        bitrate_kbps: u32,
        codec: &str,
        hdr: bool,
        mute_mac_audio: bool,
    ) -> Result<StreamStartResponse> {
        let remote_mode =
            self.using_remote.load(Ordering::Relaxed) || self.config.lan_base_url.trim().is_empty();
        let eff_bitrate = if remote_mode && bitrate_kbps >= 8000 {
            bitrate_kbps.min(5500)
        } else {
            bitrate_kbps
        };
        let body = serde_json::json!({
            "title_id": title_id,
            "width": width,
            "height": height,
            "fps": fps,
            "bitrate_kbps": eff_bitrate,
            "codec": codec,
            "hdr": hdr,
            "mute_mac_audio": mute_mac_audio,
            "hide_mac_window": true,
        });
        let (resp, used_remote, proxy_port) = self.request_with_failover(
            "POST",
            "/api/v1/stream/start",
            Some(&body),
            Duration::from_millis(3500),
        )?;
        let mut started: StreamStartResponse = resp.into_json()?;
        started.used_remote_tunnel = used_remote;
        if used_remote {
            started.connect_host = "127.0.0.1".to_string();
            started.tunnel_port = proxy_port;
            started.tunnel_path = Some(format!("/api/v1/stream/tunnel?session_id={}", started.session_id));
            started.tunnel_bearer_token = Some(self.config.bearer_token.clone());
        } else {
            started.connect_host = extract_url_host(&self.config.lan_base_url)
                .unwrap_or_else(|| "127.0.0.1".to_string());
        }
        Ok(started)
    }

    pub fn stop_stream(&self) -> Result<()> {
        let _ = self.request_with_failover("POST", "/api/v1/stream/stop", Some(&serde_json::json!({})), Duration::from_secs(3));
        Ok(())
    }

    pub fn pull_social_sync(&self) -> Result<SocialSyncPayload> {
        let (resp, _, _) =
            self.request_with_failover("GET", "/api/v1/social/sync", None, Duration::from_millis(3500))?;
        Ok(resp.into_json()?)
    }

    pub fn push_social_sync(&self, profile: Option<&Nx18Profile>, social_state: Option<&SocialStateSnapshot>) -> Result<SocialSyncPayload> {
        let body = SocialSyncPushRequest {
            profile_name: profile.map(|p| p.name.clone()),
            profile_picture_base64: profile.and_then(|p| p.picture_base64.clone()),
            social_state: social_state.cloned(),
        };
        let val = serde_json::to_value(body)?;
        let (resp, _, _) =
            self.request_with_failover("POST", "/api/v1/social/sync", Some(&val), Duration::from_millis(4000))?;
        Ok(resp.into_json()?)
    }
}

/// Joins a Mac Beam GameShare party (P2–P4) using a 6-character join code.
/// Calls `POST /api/v1/stream/join` with `{ "join_code": "XXXXXX", "device_name": "..." }`.
pub fn join_gameshare(
    host: &str,
    port: u16,
    join_code: &str,
    device_name: &str,
) -> Result<StreamStartResponse> {
    let (clean_host, base_url) = normalize_http_base(host, port);
    if clean_host.is_empty() {
        bail!("Enter the host Mac IP address.");
    }
    let code: String = join_code
        .trim()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .map(|c| c.to_ascii_uppercase())
        .collect();
    if code.len() != 6 {
        bail!("Enter the 6-character GameShare join code.");
    }
    let url = format!("{base_url}/api/v1/stream/join");
    let body = serde_json::json!({
        "join_code": code,
        "device_name": device_name,
    });
    let resp = ureq::post(&url)
        .timeout(Duration::from_secs(6))
        .send_json(body)
        .map_err(|e| match e {
            ureq::Error::Status(status, r) => {
                let txt = r.into_string().unwrap_or_default();
                anyhow!("GameShare join rejected (HTTP {status}): {txt}")
            }
            other => anyhow!("Could not reach Mac at {url}: {other}"),
        })?;
    let mut started: StreamStartResponse =
        resp.into_json().context("decode gameshare join response")?;
    if started.connect_host.trim().is_empty() {
        started.connect_host = clean_host.clone();
    }
    if started.tunnel_port.is_none() || started.tunnel_path.is_none() {
        if let Some(turl) = started.tunnel_url.as_deref() {
            if let Some(after) = turl.strip_prefix("http://").or_else(|| turl.strip_prefix("https://")) {
                let (authority, path_part) = match after.find('/') {
                    Some(idx) => (&after[..idx], &after[idx..]),
                    None => (after, "/api/v1/stream/tunnel"),
                };
                if started.tunnel_path.is_none() {
                    started.tunnel_path = Some(path_part.to_string());
                }
                if started.tunnel_port.is_none() {
                    let parsed_port = if let Some(rest) = authority.strip_prefix('[') {
                        rest.split_once(']')
                            .and_then(|(_, after_bracket)| after_bracket.strip_prefix(':'))
                            .and_then(|p| p.parse::<u16>().ok())
                            .unwrap_or(port)
                    } else {
                        authority
                            .rsplit_once(':')
                            .and_then(|(_, p)| p.parse::<u16>().ok())
                            .unwrap_or(port)
                    };
                    started.tunnel_port = Some(parsed_port);
                }
            }
        }
    }
    if started.join_code.is_none() {
        started.join_code = Some(code);
    }
    Ok(started)
}

/// Leaves an active GameShare party slot on the host Mac.
/// Calls `POST /api/v1/stream/leave` with `{ "join_code": "XXXXXX", "assigned_player": u8 }`.
pub fn leave_gameshare(host: &str, port: u16, join_code: &str, assigned_player: u8) -> Result<()> {
    let (clean_host, base_url) = normalize_http_base(host, port);
    if clean_host.is_empty() {
        return Ok(());
    }
    let code: String = join_code
        .trim()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .map(|c| c.to_ascii_uppercase())
        .collect();
    if code.is_empty() {
        return Ok(());
    }
    let url = format!("{base_url}/api/v1/stream/leave");
    let body = serde_json::json!({
        "join_code": code,
        "assigned_player": assigned_player,
    });
    let _ = ureq::post(&url)
        .timeout(Duration::from_secs(3))
        .send_json(body);
    Ok(())
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiscoveredBeamHost {
    pub name: String,
    pub host: String,
    pub port: u16,
    pub host_id: Option<String>,
}

/// Discovers NX18 Beam hosts advertising `_nx18beam._tcp.local.` on the local LAN via mDNS-SD.
pub fn discover_lan_hosts(timeout: Duration) -> Vec<DiscoveredBeamHost> {
    #[cfg(not(any(target_os = "ios", target_os = "android")))]
    {
        use std::collections::HashSet;
        use std::time::Instant;

        let Ok(daemon) = mdns_sd::ServiceDaemon::new() else {
            return Vec::new();
        };
        let Ok(receiver) = daemon.browse("_nx18beam._tcp.local.") else {
            let _ = daemon.shutdown();
            return Vec::new();
        };
        let deadline = Instant::now() + timeout;
        let mut seen: HashSet<(String, u16)> = HashSet::new();
        let mut found: Vec<DiscoveredBeamHost> = Vec::new();
        while let Some(rem) = deadline.checked_duration_since(Instant::now()) {
            if rem.is_zero() {
                break;
            }
            match receiver.recv_timeout(rem.min(Duration::from_millis(120))) {
                Ok(mdns_sd::ServiceEvent::ServiceResolved(info)) => {
                    if info
                        .get_property_val_str("role")
                        .is_some_and(|r| r.trim().eq_ignore_ascii_case("ray"))
                    {
                        continue;
                    }
                    let ip = info
                        .get_addresses_v4()
                        .into_iter()
                        .next()
                        .map(|a| a.to_string())
                        .or_else(|| info.get_addresses().iter().next().map(|a| a.to_string()));
                    let Some(host) = ip else {
                        continue;
                    };
                    let port = info.get_port();
                    if port == 0 || !seen.insert((host.clone(), port)) {
                        continue;
                    }
                    let txt_name = info
                        .get_property_val_str("name")
                        .map(str::trim)
                        .filter(|s| !s.is_empty());
                    let fallback_name = info
                        .get_fullname()
                        .split("._nx18beam.")
                        .next()
                        .unwrap_or(&host)
                        .trim();
                    let name = txt_name.unwrap_or(fallback_name).to_string();
                    let host_id = info
                        .get_property_val_str("host_id")
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(|s| s.to_string());
                    found.push(DiscoveredBeamHost {
                        name,
                        host,
                        port,
                        host_id,
                    });
                }
                Ok(_) => {}
                Err(_) if receiver.is_disconnected() => break,
                Err(_) => {}
            }
        }
        let _ = daemon.shutdown();
        found.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
        found
    }
    #[cfg(any(target_os = "ios", target_os = "android"))]
    {
        let _ = timeout;
        Vec::new()
    }
}

fn extract_url_host(base_url: &str) -> Option<String> {
    let trimmed = base_url.trim();
    let s = trimmed
        .strip_prefix("http://")
        .or_else(|| trimmed.strip_prefix("https://"))?;
    let host_port = s.split('/').next()?;
    if let Some(rest) = host_port.strip_prefix('[') {
        let (host, _) = rest.split_once(']')?;
        let host = host.trim();
        return (!host.is_empty()).then(|| host.to_string());
    }
    if host_port.parse::<std::net::IpAddr>().is_ok() {
        return Some(host_port.to_string());
    }
    let host = host_port.split(':').next()?.trim();
    (!host.is_empty()).then(|| host.to_string())
}

#[cfg(test)]
mod tests {
    use super::extract_url_host;

    #[test]
    fn extract_url_host_handles_ipv4_ipv6_and_hostnames() {
        assert_eq!(
            extract_url_host("http://192.168.1.50:41818/api"),
            Some("192.168.1.50".to_string())
        );
        assert_eq!(
            extract_url_host("http://[2001:db8::1]:41818/api"),
            Some("2001:db8::1".to_string())
        );
        assert_eq!(
            extract_url_host("https://[::1]/"),
            Some("::1".to_string())
        );
        assert_eq!(
            extract_url_host("http://macbook.local:41818"),
            Some("macbook.local".to_string())
        );
        assert_eq!(extract_url_host("http://[2001:db8::1"), None);
    }
}
