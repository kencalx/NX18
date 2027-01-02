//! Pure-Rust Beam Link LAN HTTP server for NX18 Ray (zero extra crates).
//! Speaks the exact `/api/v1/*` contract used by iOS `BeamLinkClient.swift`:
//! - `GET  /api/v1/ping`
//! - `POST /api/v1/pair` (6-digit rotating code with constant-time compare + lockout)
//! - `GET  /api/v1/games` (Bearer auth)
//! - `GET/HEAD /api/v1/games/<TID>/nx` (Bearer auth, HTTP 200 + 206 Range streaming)
//! - `GET  /api/v1/games/<TID>/icon` & `/art` (Bearer auth)

use anyhow::{Context, Result};
use nx18_ios_core::nx_format::{inspect_nx_archive_ex, NxArchive};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::net::{TcpListener, TcpStream, UdpSocket};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, Serialize)]
pub struct ServedGameSummary {
    pub id: String,
    pub title: String,
    pub title_id: String,
    pub version: String,
    pub build_id: Option<String>,
    pub is_switch2: bool,
    pub has_cartridge: bool,
    pub has_ipa: bool,
    pub has_nx_cart: bool,
    pub nx_size_bytes: u64,
    pub nx_playable_ready: bool,
    pub has_virtual_cart: bool,
    pub virtual_cart_playable: bool,
}

#[derive(Debug, Clone)]
struct ServedCart {
    summary: ServedGameSummary,
    path: PathBuf,
}

#[derive(Debug, Deserialize)]
struct PairRequest {
    code: String,
    device_name: Option<String>,
    #[serde(rename = "deviceName")]
    device_name_camel: Option<String>,
}

struct AuthState {
    pairing_code: String,
    tokens: HashSet<String>,
    failed_attempts: u32,
    lockout_until: Option<Instant>,
}

struct CachedCartMeta {
    len: u64,
    modified: Option<SystemTime>,
    summary: ServedGameSummary,
    icon: Option<Option<(Vec<u8>, &'static str)>>,
    art: Option<Option<(Vec<u8>, &'static str)>>,
}

pub struct BeamLinkState {
    pub host_name: String,
    pub cart_dir: PathBuf,
    auth: Mutex<AuthState>,
    catalog: Mutex<Vec<ServedCart>>,
    cache: Mutex<HashMap<PathBuf, CachedCartMeta>>,
}

pub struct BeamLinkHandle {
    pub state: Arc<BeamLinkState>,
    pub port: u16,
    pub local_ip: String,
    stop: Arc<AtomicBool>,
    join: Option<thread::JoinHandle<()>>,
    #[cfg(not(any(target_os = "ios", target_os = "android")))]
    mdns: Option<mdns_sd::ServiceDaemon>,
}

impl BeamLinkHandle {
    pub fn pairing_code(&self) -> String {
        self.state.auth.lock().map(|a| a.pairing_code.clone()).unwrap_or_default()
    }

    pub fn game_count(&self) -> usize {
        self.state.catalog.lock().map(|c| c.len()).unwrap_or(0)
    }

    pub fn pairing_uri(&self) -> String {
        let code = self.pairing_code();
        format!("nx18beam://pair?host={}&port={}&code={code}", self.local_ip, self.port)
    }

    pub fn refresh_catalog(&self) -> usize {
        let items = scan_cart_directory(&self.state.cart_dir, &self.state.cache);
        let n = items.len();
        if let Ok(mut guard) = self.state.catalog.lock() {
            *guard = items;
        }
        n
    }

    pub fn stop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        #[cfg(not(any(target_os = "ios", target_os = "android")))]
        if let Some(daemon) = self.mdns.take() {
            let _ = daemon.shutdown();
        }
        // Unblock accept() with a localhost loopback ping.
        let _ = TcpStream::connect_timeout(
            &format!("127.0.0.1:{}", self.port).parse().unwrap(),
            Duration::from_millis(200),
        );
        if let Some(j) = self.join.take() {
            let _ = j.join();
        }
    }
}

impl Drop for BeamLinkHandle {
    fn drop(&mut self) {
        self.stop();
    }
}

fn fill_csprng(buf: &mut [u8]) -> Result<()> {
    getrandom::getrandom(buf).map_err(|e| anyhow::anyhow!("CSPRNG failed: {e}"))
}

fn generate_code() -> String {
    let limit = 4_294_000_000u32;
    let mut bytes = [0u8; 4];
    loop {
        fill_csprng(&mut bytes).expect("OS CSPRNG unavailable for pairing code");
        let v = u32::from_le_bytes(bytes);
        if v < limit {
            return format!("{:06}", v % 1_000_000);
        }
    }
}

fn generate_token() -> String {
    let mut bytes = [0u8; 32];
    fill_csprng(&mut bytes).expect("OS CSPRNG unavailable for auth token");
    let mut out = String::with_capacity(64);
    for b in &bytes {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

pub fn detect_local_ipv4() -> String {
    // UDP connect probe picks the OS default LAN interface without transmitting any packets.
    if let Ok(sock) = UdpSocket::bind("0.0.0.0:0") {
        if sock.connect("192.0.2.1:80").is_ok() {
            if let Ok(addr) = sock.local_addr() {
                let ip = addr.ip().to_string();
                if !ip.starts_with("127.") && ip != "0.0.0.0" {
                    return ip;
                }
            }
        }
    }
    "127.0.0.1".to_string()
}

fn host_display_name() -> String {
    std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .unwrap_or_else(|_| "NX18 Ray".to_string())
}

fn cart_file_stamp(path: &Path) -> Option<(PathBuf, u64, Option<SystemTime>)> {
    let meta = fs::metadata(path).ok()?;
    if !meta.is_file() {
        return None;
    }
    let canon = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    Some((canon, meta.len(), meta.modified().ok()))
}

fn scan_cart_directory(
    dir: &Path,
    cache: &Mutex<HashMap<PathBuf, CachedCartMeta>>,
) -> Vec<ServedCart> {
    let mut out = Vec::new();
    let Ok(rd) = fs::read_dir(dir) else {
        return out;
    };
    let mut live_keys = HashSet::new();
    for ent in rd.flatten() {
        let path = ent.path();
        let is_nx = path
            .extension()
            .and_then(|e| e.to_str())
            .map(|e| e.eq_ignore_ascii_case("nx"))
            .unwrap_or(false);
        if !is_nx {
            continue;
        }
        let Some((canon, len, modified)) = cart_file_stamp(&path) else {
            continue;
        };
        live_keys.insert(canon.clone());

        if let Ok(g) = cache.lock() {
            if let Some(hit) = g.get(&canon) {
                if hit.len == len && hit.modified == modified {
                    out.push(ServedCart {
                        summary: hit.summary.clone(),
                        path,
                    });
                    continue;
                }
            }
        }

        let Ok(insp) = inspect_nx_archive_ex(&path, false) else {
            continue;
        };
        if !insp.is_nx18_sealed {
            // Strictly serve NX18-exclusive sealed N18C carts only.
            continue;
        }
        let Some(app) = insp.applications.first() else {
            continue;
        };
        let newest = app.versions.iter().max_by_key(|v| v.version);
        let tid = app.title_id.to_ascii_uppercase();
        let playable = insp
            .playable_payload
            .as_ref()
            .map(|p| !p.versions.is_empty())
            .unwrap_or(false);
        let summary = ServedGameSummary {
            id: tid.clone(),
            title: if app.name.is_empty() { tid.clone() } else { app.name.clone() },
            title_id: tid,
            version: newest
                .map(|v| {
                    if v.display_version.is_empty() {
                        format!("v{}", v.version)
                    } else {
                        v.display_version.clone()
                    }
                })
                .unwrap_or_else(|| "1.0.0".to_string()),
            build_id: newest.map(|v| v.build_id.clone()).filter(|s| !s.is_empty()),
            is_switch2: app.is_switch2,
            has_cartridge: false,
            has_ipa: false,
            has_nx_cart: true,
            nx_size_bytes: insp.archive_size,
            nx_playable_ready: playable,
            has_virtual_cart: true,
            virtual_cart_playable: playable,
        };
        if let Ok(mut g) = cache.lock() {
            g.insert(
                canon,
                CachedCartMeta {
                    len,
                    modified,
                    summary: summary.clone(),
                    icon: None,
                    art: None,
                },
            );
        }
        out.push(ServedCart { summary, path });
    }
    if let Ok(mut g) = cache.lock() {
        g.retain(|k, _| live_keys.contains(k));
    }
    out.sort_by(|a, b| a.summary.title.to_lowercase().cmp(&b.summary.title.to_lowercase()));
    out
}

pub fn start_server(cart_dir: PathBuf, port: u16) -> Result<BeamLinkHandle> {
    let listener = TcpListener::bind(("0.0.0.0", port))
        .with_context(|| format!("bind Beam Link server on port {port}"))?;
    let actual_port = listener.local_addr()?.port();
    let local_ip = detect_local_ipv4();
    let cache = Mutex::new(HashMap::new());
    let catalog = scan_cart_directory(&cart_dir, &cache);
    let state = Arc::new(BeamLinkState {
        host_name: host_display_name(),
        cart_dir,
        auth: Mutex::new(AuthState {
            pairing_code: generate_code(),
            tokens: HashSet::new(),
            failed_attempts: 0,
            lockout_until: None,
        }),
        catalog: Mutex::new(catalog),
        cache,
    });
    let stop = Arc::new(AtomicBool::new(false));
    let active_conns = Arc::new(AtomicUsize::new(0));
    let st_clone = Arc::clone(&state);
    let stop_clone = Arc::clone(&stop);
    let conns_clone = Arc::clone(&active_conns);

    let join = thread::spawn(move || {
        struct ConnGuard(Arc<AtomicUsize>);
        impl Drop for ConnGuard {
            fn drop(&mut self) {
                self.0.fetch_sub(1, Ordering::AcqRel);
            }
        }

        for stream in listener.incoming() {
            if stop_clone.load(Ordering::Relaxed) {
                break;
            }
            if let Ok(mut sock) = stream {
                // Use fetch_update for compatibility with Rust <1.97 CI toolchains.
                #[allow(deprecated)]
                let reserved = conns_clone
                    .fetch_update(Ordering::AcqRel, Ordering::Acquire, |n| {
                        if n < 16 { Some(n + 1) } else { None }
                    })
                    .is_ok();
                if !reserved {
                    let _ = send_json(&mut sock, "503 Service Unavailable", br#"{"error":"Too many connections"}"#);
                    continue;
                }
                let st = Arc::clone(&st_clone);
                let guard = ConnGuard(Arc::clone(&conns_clone));
                thread::spawn(move || {
                    let _guard = guard;
                    let _ = handle_connection(sock, &st);
                });
            }
        }
    });

    #[cfg(not(any(target_os = "ios", target_os = "android")))]
    let mdns = if local_ip != "127.0.0.1" {
        start_mdns_advert(&state.host_name, &local_ip, actual_port)
    } else {
        None
    };

    Ok(BeamLinkHandle {
        state,
        port: actual_port,
        local_ip,
        stop,
        join: Some(join),
        #[cfg(not(any(target_os = "ios", target_os = "android")))]
        mdns,
    })
}

#[cfg(not(any(target_os = "ios", target_os = "android")))]
fn start_mdns_advert(host_name: &str, local_ip: &str, port: u16) -> Option<mdns_sd::ServiceDaemon> {
    let daemon = mdns_sd::ServiceDaemon::new().ok()?;
    let safe_host: String = host_name
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' { c } else { '-' })
        .collect();
    let host_fqdn = format!(
        "{}.local.",
        if safe_host.is_empty() { "nx18-ray" } else { safe_host.as_str() }
    );
    let port_str = port.to_string();
    let props = [
        ("name", host_name),
        ("port", port_str.as_str()),
        ("role", "ray"),
    ];
    let info = mdns_sd::ServiceInfo::new(
        "_nx18beam._tcp.local.",
        host_name,
        &host_fqdn,
        local_ip,
        port,
        &props[..],
    )
    .ok()?;
    if daemon.register(info).is_err() {
        let _ = daemon.shutdown();
        return None;
    }
    Some(daemon)
}

fn parse_byte_range(header: &str, total: u64) -> Option<(u64, u64)> {
    let h = header.trim();
    if !h.to_ascii_lowercase().starts_with("bytes=") || total == 0 {
        return None;
    }
    let spec = h[6..].split(',').next()?.trim();
    let (start_s, end_s) = spec.split_once('-')?;
    if start_s.is_empty() {
        let suffix: u64 = end_s.parse().ok()?;
        if suffix == 0 {
            return None;
        }
        let len = suffix.min(total);
        return Some((total - len, total - 1));
    }
    let start: u64 = start_s.parse().ok()?;
    if start >= total {
        return None;
    }
    let end = if end_s.is_empty() {
        total - 1
    } else {
        end_s.parse::<u64>().ok()?.min(total - 1)
    };
    if end < start {
        return None;
    }
    Some((start, end))
}

fn send_json_conn(
    stream: &mut TcpStream,
    status: &str,
    body: &[u8],
    keep_alive: bool,
) -> Result<()> {
    let conn = if keep_alive { "keep-alive" } else { "close" };
    let head = format!(
        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: {conn}\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes())?;
    stream.write_all(body)?;
    stream.flush()?;
    Ok(())
}

fn send_json(stream: &mut TcpStream, status: &str, body: &[u8]) -> Result<()> {
    send_json_conn(stream, status, body, false)
}

fn is_authorized(auth_header: Option<&str>, state: &BeamLinkState) -> bool {
    let Some(raw) = auth_header else {
        return false;
    };
    let trimmed = raw.trim();
    let Some(token) = trimmed
        .strip_prefix("Bearer ")
        .or_else(|| trimmed.strip_prefix("bearer "))
        .map(str::trim)
    else {
        return false;
    };
    if token.is_empty() {
        return false;
    }
    state
        .auth
        .lock()
        .map(|a| a.tokens.contains(token))
        .unwrap_or(false)
}

fn handle_pair(body: &[u8], state: &BeamLinkState) -> (&'static str, Vec<u8>) {
    let Ok(req) = serde_json::from_slice::<PairRequest>(body) else {
        return ("400 Bad Request", br#"{"error":"Invalid pairing payload"}"#.to_vec());
    };
    let Ok(mut auth) = state.auth.lock() else {
        return ("500 Internal Server Error", br#"{"error":"Auth state unavailable"}"#.to_vec());
    };
    if let Some(until) = auth.lockout_until {
        if Instant::now() < until {
            return ("429 Too Many Requests", br#"{"error":"Too many failed attempts"}"#.to_vec());
        }
        auth.lockout_until = None;
        auth.failed_attempts = 0;
    }
    let candidate = req.code.trim();
    if candidate.is_empty() || !constant_time_eq(candidate.as_bytes(), auth.pairing_code.as_bytes()) {
        auth.failed_attempts += 1;
        if auth.failed_attempts >= 5 {
            let secs = (5u64 << (auth.failed_attempts - 5).min(5)).min(160);
            auth.lockout_until = Some(Instant::now() + Duration::from_secs(secs));
            auth.pairing_code = generate_code();
            return ("429 Too Many Requests", br#"{"error":"Pairing locked temporarily; code rotated"}"#.to_vec());
        }
        return ("401 Unauthorized", br#"{"error":"Invalid pairing code"}"#.to_vec());
    }
    let device_name = req
        .device_name
        .as_deref()
        .or(req.device_name_camel.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("iOS Device");
    auth.failed_attempts = 0;
    auth.lockout_until = None;
    let token = generate_token();
    auth.tokens.insert(token.clone());
    auth.pairing_code = generate_code();
    let payload = serde_json::json!({
        "token": token,
        "host": state.host_name,
        "mac_name": state.host_name,
        "paired_device": device_name,
    });
    ("200 OK", serde_json::to_vec(&payload).unwrap_or_default())
}

fn read_media_from_nx(nx_path: &Path, candidates: &[&str]) -> Option<(Vec<u8>, &'static str)> {
    let nx = NxArchive::open(nx_path).ok()?;
    for rel in candidates {
        if let Some((false, file_idx)) = nx.find_path(nx.extra_root, rel) {
            if let Ok(bytes) = nx.read_file(file_idx, true) {
                let ctype = if rel.ends_with(".png") {
                    "image/png"
                } else {
                    "image/jpeg"
                };
                return Some((bytes, ctype));
            }
        }
    }
    None
}

fn read_media_cached(
    state: &BeamLinkState,
    nx_path: &Path,
    is_icon: bool,
    candidates: &[&str],
) -> Option<(Vec<u8>, &'static str)> {
    let stamp = cart_file_stamp(nx_path);
    if let Some((ref canon, len, modified)) = stamp {
        if let Ok(g) = state.cache.lock() {
            if let Some(entry) = g.get(canon) {
                if entry.len == len && entry.modified == modified {
                    let cached = if is_icon { &entry.icon } else { &entry.art };
                    if let Some(val) = cached {
                        return val.clone();
                    }
                }
            }
        }
    }
    let loaded = read_media_from_nx(nx_path, candidates);
    if let Some((canon, len, modified)) = stamp {
        if let Ok(mut g) = state.cache.lock() {
            if let Some(entry) = g.get_mut(&canon) {
                if entry.len == len && entry.modified == modified {
                    if is_icon {
                        entry.icon = Some(loaded.clone());
                    } else {
                        entry.art = Some(loaded.clone());
                    }
                }
            }
        }
    }
    loaded
}

fn handle_connection(mut stream: TcpStream, state: &BeamLinkState) -> Result<()> {
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(15)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(30)));
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut transfer_buf: Option<Vec<u8>> = None;

    loop {
        let mut req_line = String::new();
        let req_bytes = match reader.by_ref().take(8192).read_line(&mut req_line) {
            Ok(n) => n,
            Err(_) => return Ok(()), // idle timeout or peer reset between keep-alive requests
        };
        if req_bytes == 0 {
            return Ok(());
        }
        if req_bytes >= 8192 && !req_line.ends_with('\n') {
            return send_json(&mut stream, "414 URI Too Long", br#"{"error":"Request line too long"}"#);
        }
        let parts: Vec<&str> = req_line.split_whitespace().collect();
        if parts.len() < 2 {
            return send_json(&mut stream, "400 Bad Request", br#"{"error":"Malformed request"}"#);
        }
        let method = parts[0];
        let path = parts[1].split('?').next().unwrap_or(parts[1]);
        let version = parts.get(2).copied().unwrap_or("HTTP/1.0");
        let mut keep_alive = version.eq_ignore_ascii_case("HTTP/1.1");

        let mut content_length: usize = 0;
        let mut auth_header: Option<String> = None;
        let mut range_header: Option<String> = None;
        let mut header_count = 0usize;
        loop {
            header_count += 1;
            if header_count > 64 {
                return send_json(
                    &mut stream,
                    "431 Request Header Fields Too Large",
                    br#"{"error":"Too many headers"}"#,
                );
            }
            let mut line = String::new();
            let n = reader.by_ref().take(8192).read_line(&mut line)?;
            if n == 0 || line == "\r\n" || line == "\n" {
                break;
            }
            if n >= 8192 && !line.ends_with('\n') {
                return send_json(
                    &mut stream,
                    "431 Request Header Fields Too Large",
                    br#"{"error":"Header too long"}"#,
                );
            }
            if let Some((k, v)) = line.split_once(':') {
                let kl = k.trim().to_ascii_lowercase();
                let vt = v.trim();
                match kl.as_str() {
                    "content-length" => {
                        content_length = vt.parse::<usize>().unwrap_or(usize::MAX);
                        if content_length > 64 * 1024 {
                            return send_json(
                                &mut stream,
                                "413 Payload Too Large",
                                br#"{"error":"Request body too large"}"#,
                            );
                        }
                    }
                    "authorization" => auth_header = Some(vt.to_string()),
                    "range" => range_header = Some(vt.to_string()),
                    "connection" => {
                        let vl = vt.to_ascii_lowercase();
                        if vl.contains("close") {
                            keep_alive = false;
                        } else if vl.contains("keep-alive") {
                            keep_alive = true;
                        }
                    }
                    _ => {}
                }
            }
        }

        let mut body = vec![0u8; content_length];
        if content_length > 0 {
            reader.read_exact(&mut body)?;
        }

        let conn_hdr = if keep_alive { "keep-alive" } else { "close" };

        if method == "GET" && path == "/api/v1/ping" {
            let payload = serde_json::json!({
                "service": "nx18-beam-link",
                "version": 1,
                "host": state.host_name,
                "requiresPairing": true,
            });
            send_json_conn(&mut stream, "200 OK", &serde_json::to_vec(&payload)?, keep_alive)?;
            if !keep_alive {
                return Ok(());
            }
            continue;
        }

        if method == "POST" && path == "/api/v1/pair" {
            let (status, payload) = handle_pair(&body, state);
            send_json_conn(&mut stream, status, &payload, keep_alive)?;
            if !keep_alive {
                return Ok(());
            }
            continue;
        }

        if !is_authorized(auth_header.as_deref(), state) {
            send_json_conn(
                &mut stream,
                "401 Unauthorized",
                br#"{"error":"Unauthorized"}"#,
                keep_alive,
            )?;
            if !keep_alive {
                return Ok(());
            }
            continue;
        }

        if method == "GET" && path == "/api/v1/games" {
            let games: Vec<ServedGameSummary> = state
                .catalog
                .lock()
                .map(|c| c.iter().map(|x| x.summary.clone()).collect())
                .unwrap_or_default();
            let payload = serde_json::json!({ "games": games });
            send_json_conn(&mut stream, "200 OK", &serde_json::to_vec(&payload)?, keep_alive)?;
            if !keep_alive {
                return Ok(());
            }
            continue;
        }

        let segs: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
        if (method == "GET" || method == "HEAD")
            && segs.len() == 5
            && segs[0] == "api"
            && segs[1] == "v1"
            && segs[2] == "games"
        {
            let tid = segs[3].to_ascii_uppercase();
            let found_path = state
                .catalog
                .lock()
                .ok()
                .and_then(|c| c.iter().find(|x| x.summary.title_id == tid).map(|x| x.path.clone()));
            let Some(nx_path) = found_path else {
                send_json_conn(
                    &mut stream,
                    "404 Not Found",
                    br#"{"error":"Game not found"}"#,
                    keep_alive,
                )?;
                if !keep_alive {
                    return Ok(());
                }
                continue;
            };
            match segs[4] {
                "icon" => {
                    if let Some((bytes, ctype)) = read_media_cached(
                        state,
                        &nx_path,
                        true,
                        &["nx18/media/icon.png", "nx18/media/icon.jpg"],
                    ) {
                        let head = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: {ctype}\r\nContent-Length: {}\r\nConnection: {conn_hdr}\r\n\r\n",
                            bytes.len()
                        );
                        stream.write_all(head.as_bytes())?;
                        if method == "GET" {
                            stream.write_all(&bytes)?;
                        }
                        stream.flush()?;
                    } else {
                        send_json_conn(
                            &mut stream,
                            "404 Not Found",
                            br#"{"error":"No icon"}"#,
                            keep_alive,
                        )?;
                    }
                    if !keep_alive {
                        return Ok(());
                    }
                    continue;
                }
                "art" => {
                    if let Some((bytes, ctype)) = read_media_cached(
                        state,
                        &nx_path,
                        false,
                        &["nx18/media/art.jpg", "nx18/media/art.png"],
                    ) {
                        let head = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: {ctype}\r\nContent-Length: {}\r\nConnection: {conn_hdr}\r\n\r\n",
                            bytes.len()
                        );
                        stream.write_all(head.as_bytes())?;
                        if method == "GET" {
                            stream.write_all(&bytes)?;
                        }
                        stream.flush()?;
                    } else {
                        send_json_conn(
                            &mut stream,
                            "404 Not Found",
                            br#"{"error":"No art"}"#,
                            keep_alive,
                        )?;
                    }
                    if !keep_alive {
                        return Ok(());
                    }
                    continue;
                }
                "nx" => {
                    let mut file = File::open(&nx_path)?;
                    let meta = file.metadata()?;
                    let total = meta.len();
                    let mtime_secs = meta
                        .modified()
                        .ok()
                        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                        .map(|d| d.as_secs())
                        .unwrap_or(0);
                    let etag = format!("\"{total:x}-{mtime_secs:x}\"");
                    let fname = nx_path
                        .file_name()
                        .and_then(|n| n.to_str())
                        .unwrap_or("cart.nx")
                        .replace(['\r', '\n', '"'], "");
                    let (status, start, end) = if let Some(ref rh) = range_header {
                        match parse_byte_range(rh, total) {
                            Some((s, e)) => ("206 Partial Content", s, e),
                            None => {
                                let head = format!(
                                    "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{total}\r\nContent-Length: 0\r\nConnection: {conn_hdr}\r\n\r\n"
                                );
                                stream.write_all(head.as_bytes())?;
                                stream.flush()?;
                                if !keep_alive {
                                    return Ok(());
                                }
                                continue;
                            }
                        }
                    } else {
                        ("200 OK", 0, total.saturating_sub(1))
                    };
                    let length = if total == 0 { 0 } else { end - start + 1 };
                    let range_hdr = if status.starts_with("206") {
                        format!("Content-Range: bytes {start}-{end}/{total}\r\n")
                    } else {
                        String::new()
                    };
                    let head = format!(
                        "HTTP/1.1 {status}\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"{fname}\"\r\nETag: {etag}\r\nAccept-Ranges: bytes\r\n{range_hdr}Content-Length: {length}\r\nConnection: {conn_hdr}\r\n\r\n"
                    );
                    stream.write_all(head.as_bytes())?;
                    if method == "GET" && length > 0 {
                        let mut remaining = length;
                        #[allow(unused_mut)]
                        let mut cur_offset = start;
                        #[cfg(target_os = "linux")]
                        {
                            use std::os::fd::AsRawFd;
                            if let Ok(mut sf_off) = libc::off_t::try_from(cur_offset) {
                                stream.flush()?;
                                let sock_fd = stream.as_raw_fd();
                                let file_fd = file.as_raw_fd();
                                while remaining > 0 {
                                    let max_sf = (libc::off_t::MAX as u64).saturating_sub(cur_offset);
                                    if max_sf == 0 {
                                        break;
                                    }
                                    let chunk = (remaining.min(max_sf) as usize).min(16 * 1024 * 1024);
                                    let sent = unsafe {
                                        libc::sendfile(sock_fd, file_fd, &mut sf_off, chunk)
                                    };
                                    if sent > 0 {
                                        let s = sent as u64;
                                        remaining -= s;
                                        cur_offset += s;
                                    } else if sent == 0 {
                                        break;
                                    } else {
                                        let err = std::io::Error::last_os_error();
                                        match err.raw_os_error() {
                                            Some(libc::EINTR) => continue,
                                            Some(libc::EINVAL) | Some(libc::ENOSYS) => break,
                                            _ => return Err(err.into()),
                                        }
                                    }
                                }
                            }
                        }
                        if remaining > 0 {
                            file.seek(SeekFrom::Start(cur_offset))?;
                            let buf =
                                transfer_buf.get_or_insert_with(|| vec![0u8; 2 * 1024 * 1024]);
                            while remaining > 0 {
                                let want = (remaining as usize).min(buf.len());
                                let n = file.read(&mut buf[..want])?;
                                if n == 0 {
                                    anyhow::bail!(
                                        "unexpected EOF while reading {} (remaining {remaining} bytes)",
                                        nx_path.display()
                                    );
                                }
                                stream.write_all(&buf[..n])?;
                                remaining -= n as u64;
                            }
                        }
                    }
                    stream.flush()?;
                    if !keep_alive {
                        return Ok(());
                    }
                    continue;
                }
                _ => {}
            }
        }

        send_json_conn(&mut stream, "404 Not Found", br#"{"error":"Not found"}"#, keep_alive)?;
        if !keep_alive {
            return Ok(());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_byte_ranges_correctly() {
        assert_eq!(parse_byte_range("bytes=0-9", 100), Some((0, 9)));
        assert_eq!(parse_byte_range("bytes=50-", 100), Some((50, 99)));
        assert_eq!(parse_byte_range("bytes=-10", 100), Some((90, 99)));
        assert_eq!(parse_byte_range("bytes=-0", 100), None);
        assert_eq!(parse_byte_range("bytes=100-120", 100), None);
        assert_eq!(parse_byte_range("bytes=20-10", 100), None);
    }

    #[test]
    fn pair_and_lockout_work() {
        let state = Arc::new(BeamLinkState {
            host_name: "TestPC".to_string(),
            cart_dir: PathBuf::from("/tmp"),
            auth: Mutex::new(AuthState {
                pairing_code: "123456".to_string(),
                tokens: HashSet::new(),
                failed_attempts: 0,
                lockout_until: None,
            }),
            catalog: Mutex::new(Vec::new()),
            cache: Mutex::new(HashMap::new()),
        });
        let (st_ok, body_ok) = handle_pair(br#"{"code":"123456","device_name":"iPhone"}"#, &state);
        assert_eq!(st_ok, "200 OK");
        let v: serde_json::Value = serde_json::from_slice(&body_ok).unwrap();
        let tok = v["token"].as_str().unwrap();
        assert!(is_authorized(Some(&format!("Bearer {tok}")), &state));

        // 5 bad attempts lock out pairing and rotate code.
        for i in 0..5 {
            let (st, _) = handle_pair(br#"{"code":"000000"}"#, &state);
            if i < 4 {
                assert_eq!(st, "401 Unauthorized");
            } else {
                assert_eq!(st, "429 Too Many Requests");
            }
        }
        assert!(state.auth.lock().unwrap().lockout_until.is_some());
    }
}
