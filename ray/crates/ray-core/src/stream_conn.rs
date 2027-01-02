//! Dual-transport Beam Stream v1 session worker:
//! - LAN / Tailscale: direct UDP `NX1S` datagrams (125 Hz input heartbeat, 40 Hz feedback).
//! - WAN / Cellular / Cloud Bridge: `HTTP/1.1 101 Upgrade: nx18-stream` tunnel with
//!   `[u16_be len][NX1S]` framing (20-60 Hz input, 20 Hz feedback, auto-reconnect).

use crate::stream_proto::{
    self, AssembledFrame, AudioPacket, FeedbackPacket, FrameAssembler, HapticsPacket, InputPacket,
    ReplayWindow, StreamAead, VideoConfig,
};
use anyhow::{anyhow, bail, Context, Result};
use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

#[derive(Debug, Clone)]
pub enum StreamEvent {
    VideoConfig(VideoConfig),
    VideoFrame {
        config: Option<VideoConfig>,
        frame: AssembledFrame,
    },
    Audio(AudioPacket),
    Haptics(HapticsPacket),
    Failed(String),
}

#[derive(Debug, Clone, Default, serde::Serialize, serde::Deserialize)]
pub struct StreamStats {
    pub width: u16,
    pub height: u16,
    pub fps: u16,
    pub codec_label: String,
    pub rtt_ms: f32,
    pub jitter_ms: f32,
    pub loss_pct: f32,
    pub fec_recovered: u64,
    pub frames_assembled: u64,
    pub is_tunnel: bool,
    pub connected: bool,
}

pub struct StreamSessionConfig {
    pub host: String,
    pub udp_port: u16,
    pub session_key_hex: String,
    pub initial_fps: u16,
    pub tunnel_host: Option<String>,
    pub tunnel_port: Option<u16>,
    pub tunnel_path: Option<String>,
    pub tunnel_bearer_token: Option<String>,
    pub assigned_player: u8,
    pub join_code: Option<String>,
}

struct SharedState {
    input: Mutex<InputPacket>,
    stats: Mutex<StreamStats>,
    need_idr: AtomicBool,
    c2h_seq: AtomicU64,
    last_frame_id: AtomicU64,
    decode_us: AtomicU64,
    frames_decoded: AtomicU64,
    decode_watchdog: AtomicBool,
    assigned_player: u8,
}

pub struct StreamWorker {
    stop: Arc<AtomicBool>,
    shared: Arc<SharedState>,
    io_thread: Option<JoinHandle<()>>,
    input_thread: Option<JoinHandle<()>>,
}

/// Raises UDP socket receive/send buffers (`8 MB` RX / `1 MB` TX) so high-bitrate keyframe bursts
/// (up to 250 KB in <1 ms) never overflow Winsock's 64 KB default `SO_RCVBUF`, disables
/// Windows `SIO_UDP_CONNRESET` so transient ICMP errors never interrupt `recv`, and marks
/// packets DSCP CS4 + L4S ECT(1) (`0x81`, WMM `AC_VI`).
pub fn configure_udp_socket(sock: &UdpSocket) {
    let sref = socket2::SockRef::from(sock);
    if sref.set_recv_buffer_size(8 * 1024 * 1024).is_err() {
        let _ = sref.set_recv_buffer_size(4 * 1024 * 1024);
    }
    let _ = sref.set_send_buffer_size(1024 * 1024);

    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawSocket;
        const SIO_UDP_CONNRESET: u32 = 0x9800_000C;

        #[link(name = "ws2_32")]
        extern "system" {
            fn setsockopt(
                s: usize,
                level: i32,
                optname: i32,
                optval: *const u8,
                optlen: i32,
            ) -> i32;
            fn WSAIoctl(
                s: usize,
                dw_io_control_code: u32,
                lpv_in_buffer: *const u8,
                cb_in_buffer: u32,
                lpv_out_buffer: *mut u8,
                cb_out_buffer: u32,
                lpcb_bytes_returned: *mut u32,
                lp_overlapped: *mut std::ffi::c_void,
                lp_completion_routine: *const std::ffi::c_void,
            ) -> i32;
        }

        let raw = sock.as_raw_socket() as usize;
        unsafe {
            let disable_connreset: u32 = 0;
            let mut bytes_returned: u32 = 0;
            let _ = WSAIoctl(
                raw,
                SIO_UDP_CONNRESET,
                &disable_connreset as *const u32 as *const u8,
                std::mem::size_of::<u32>() as u32,
                std::ptr::null_mut(),
                0,
                &mut bytes_returned,
                std::ptr::null_mut(),
                std::ptr::null(),
            );
            const IPPROTO_IP: i32 = 0;
            const IP_TOS: i32 = 3;
            const IPPROTO_IPV6: i32 = 41;
            const IPV6_TCLASS: i32 = 39;
            let tos: i32 = 0x81; // DSCP CS4 / WMM AC_VI + L4S ECT(1)
            let _ = setsockopt(
                raw,
                IPPROTO_IP,
                IP_TOS,
                &tos as *const i32 as *const u8,
                std::mem::size_of::<i32>() as i32,
            );
            let _ = setsockopt(
                raw,
                IPPROTO_IPV6,
                IPV6_TCLASS,
                &tos as *const i32 as *const u8,
                std::mem::size_of::<i32>() as i32,
            );
        }
    }

    #[cfg(unix)]
    {
        use std::os::fd::AsRawFd;
        let fd = sock.as_raw_fd();
        unsafe {
            let tos: i32 = 0x81; // DSCP CS4 / WMM AC_VI + L4S ECT(1) (matches Mac dm_stream.m)
            let _ = libc::setsockopt(
                fd,
                libc::IPPROTO_IP,
                libc::IP_TOS,
                &tos as *const i32 as *const libc::c_void,
                std::mem::size_of::<i32>() as libc::socklen_t,
            );
            let _ = libc::setsockopt(
                fd,
                libc::IPPROTO_IPV6,
                libc::IPV6_TCLASS,
                &tos as *const i32 as *const libc::c_void,
                std::mem::size_of::<i32>() as libc::socklen_t,
            );
        }
    }
}

fn hello_caps(ecn_enabled: bool) -> [u8; 1] {
    #[cfg(not(target_vendor = "apple"))]
    {
        let caps = if ecn_enabled {
            stream_proto::HELLO_CAP_RS_FEC | stream_proto::HELLO_CAP_ECN
        } else {
            stream_proto::HELLO_CAP_RS_FEC
        };
        [caps]
    }
    #[cfg(target_vendor = "apple")]
    {
        let _ = ecn_enabled;
        [stream_proto::HELLO_CAP_RS_FEC]
    }
}

fn strip_ipv6_brackets(host: &str) -> &str {
    let h = host.trim();
    h.strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(h)
}

fn resolve_host_port(host: &str, port: u16) -> std::io::Result<std::net::SocketAddr> {
    let clean = strip_ipv6_brackets(host);
    if let Ok(ip) = clean.parse::<std::net::IpAddr>() {
        return Ok(std::net::SocketAddr::new(ip, port));
    }
    (clean, port)
        .to_socket_addrs()?
        .next()
        .ok_or_else(|| {
            std::io::Error::new(
                std::io::ErrorKind::AddrNotAvailable,
                format!("Could not resolve stream endpoint {host}:{port}"),
            )
        })
}

fn format_http_host_port(host: &str, port: u16) -> String {
    let clean = strip_ipv6_brackets(host);
    if clean.contains(':') {
        format!("[{clean}]:{port}")
    } else {
        format!("{clean}:{port}")
    }
}

/// Binds a UDP socket matching `prefer_v6` (and compatible with `quinn_udp::UdpSocketState::new`).
/// On Windows, `quinn-udp 0.5.16` queries `IPV6_V6ONLY` unconditionally (failing with
/// `WSAENOPROTOOPT` on pure `AF_INET` sockets), so we bind a dual-stack `[::]:0` socket
/// (`set_only_v6(false)`) and fall back cleanly to `0.0.0.0:0` if IPv6 is unavailable.
/// On Unix, binds `[::]:0` when the peer is IPv6 and `0.0.0.0:0` for IPv4.
fn bind_stream_udp_socket(prefer_v6: bool) -> std::io::Result<UdpSocket> {
    #[cfg(windows)]
    {
        let _ = prefer_v6;
        if let Ok(s) = socket2::Socket::new(
            socket2::Domain::IPV6,
            socket2::Type::DGRAM,
            Some(socket2::Protocol::UDP),
        ) {
            if s.set_only_v6(false).is_ok() {
                let addr: std::net::SocketAddr = "[::]:0".parse().unwrap();
                if s.bind(&socket2::SockAddr::from(addr)).is_ok() {
                    return Ok(UdpSocket::from(s));
                }
            }
        }
        UdpSocket::bind("0.0.0.0:0")
    }
    #[cfg(not(windows))]
    {
        if prefer_v6 {
            if let Ok(sock) = UdpSocket::bind("[::]:0") {
                return Ok(sock);
            }
        }
        UdpSocket::bind("0.0.0.0:0")
    }
}

#[cfg(not(target_vendor = "apple"))]
type UdpEcnState = Option<quinn_udp::UdpSocketState>;
#[cfg(target_vendor = "apple")]
type UdpEcnState = ();

fn init_udp_ecn_state(sock: &UdpSocket) -> (UdpEcnState, bool) {
    #[cfg(not(target_vendor = "apple"))]
    {
        let state = quinn_udp::UdpSocketState::new(sock.into()).ok();
        let enabled = state.is_some();
        (state, enabled)
    }
    #[cfg(target_vendor = "apple")]
    {
        let _ = sock;
        ((), false)
    }
}

/// Normalizes a peer address for `sock.connect`: if `sock` is bound to an IPv6 dual-stack
/// socket and `remote` is IPv4, converts `remote` to an IPv4-mapped IPv6 address.
fn normalize_peer_for_socket(
    sock: &UdpSocket,
    remote: std::net::SocketAddr,
) -> std::net::SocketAddr {
    let is_v6_sock = sock.local_addr().map(|a| a.is_ipv6()).unwrap_or(false);
    if is_v6_sock {
        if let std::net::SocketAddr::V4(v4) = remote {
            return std::net::SocketAddr::V6(std::net::SocketAddrV6::new(
                v4.ip().to_ipv6_mapped(),
                v4.port(),
                0,
                0,
            ));
        }
    }
    remote
}

fn try_direct_udp_punch(
    t_host: &str,
    t_port: u16,
    t_tok: &str,
    key: &[u8; 32],
    assigned_player: u8,
    c2h_seq: &AtomicU64,
) -> Option<(UdpSocket, UdpEcnState, bool, u64)> {
    let mut sock = bind_stream_udp_socket(false).ok()?;
    configure_udp_socket(&sock);
    let client_ep = match crate::stun::probe_socket(&sock, Duration::from_millis(300)) {
        Some(ep) => ep,
        None if sock.local_addr().map(|a| a.is_ipv6()).unwrap_or(false) => {
            sock = UdpSocket::bind("0.0.0.0:0").ok()?;
            configure_udp_socket(&sock);
            crate::stun::probe_socket(&sock, Duration::from_millis(300))?
        }
        None => return None,
    };
    let proxy_addr = resolve_host_port(t_host, t_port).ok()?;
    let http_host = format_http_host_port(t_host, t_port);
    let mut http = TcpStream::connect_timeout(&proxy_addr, Duration::from_millis(800)).ok()?;
    let _ = http.set_read_timeout(Some(Duration::from_millis(900)));
    let _ = http.set_write_timeout(Some(Duration::from_millis(500)));
    let body = format!(
        "{{\"player_slot\":{},\"client_ip\":\"{}\",\"client_port\":{}}}",
        assigned_player,
        client_ep.ip(),
        client_ep.port()
    );
    let req = format!(
        "POST /api/v1/stream/punch HTTP/1.1\r\nHost: {http_host}\r\nAuthorization: Bearer {t_tok}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    http.write_all(req.as_bytes()).ok()?;
    let mut resp = String::new();
    let _ = http.read_to_string(&mut resp);
    let body_start = resp.find("\r\n\r\n")?;
    let json: serde_json::Value = serde_json::from_str(&resp[body_start + 4..]).ok()?;
    let host_ip = json.get("host_ip")?.as_str()?;
    let host_port = json.get("host_port")?.as_u64()? as u16;
    if host_port == 0 {
        return None;
    }
    let remote = resolve_host_port(host_ip, host_port).ok()?;
    let target = normalize_peer_for_socket(&sock, remote);
    if sock.connect(target).is_err() {
        let local_is_v6 = sock.local_addr().map(|a| a.is_ipv6()).unwrap_or(false);
        if remote.is_ipv4() && local_is_v6 {
            sock = UdpSocket::bind("0.0.0.0:0").ok()?;
            configure_udp_socket(&sock);
            sock.connect(remote).ok()?;
        } else if remote.is_ipv6() && !local_is_v6 {
            sock = UdpSocket::bind("[::]:0").ok()?;
            configure_udp_socket(&sock);
            sock.connect(remote).ok()?;
        } else {
            return None;
        }
    }
    let _ = sock.set_read_timeout(Some(Duration::from_millis(100)));
    let (udp_state, ecn_enabled) = init_udp_ecn_state(&sock);
    let caps = hello_caps(ecn_enabled);
    let deadline = Instant::now() + Duration::from_millis(750);
    let mut probes = 0u32;
    let aead = StreamAead::new(key);
    let mut tx_wire = [0u8; 2048];
    let mut buf = [0u8; 2048];
    while Instant::now() < deadline {
        if probes < 6 {
            let seq = c2h_seq.fetch_add(1, Ordering::Relaxed) + 1;
            if let Some(n) = aead.pack_into(
                stream_proto::DIR_C2H,
                stream_proto::PKT_HELLO,
                0,
                seq,
                &caps,
                &mut tx_wire,
            ) {
                let _ = sock.send(&tx_wire[..n]);
            }
            probes += 1;
        }
        if let Ok(n) = sock.recv(&mut buf) {
            if aead.unpack_in_place(stream_proto::DIR_H2C, &mut buf[..n]).is_some() {
                let _ = sock.set_read_timeout(Some(Duration::from_millis(12)));
                let next_seq = c2h_seq.load(Ordering::Relaxed) + 1;
                return Some((sock, udp_state, ecn_enabled, next_seq));
            }
        }
    }
    None
}

impl StreamWorker {
    pub fn start(
        cfg: StreamSessionConfig,
        on_event: impl Fn(StreamEvent) + Send + Sync + 'static,
    ) -> Result<Self> {
        let key = stream_proto::parse_hex_key(&cfg.session_key_hex)
            .ok_or_else(|| anyhow!("Invalid 64-hex stream session key"))?;
        let is_tunnel = cfg.tunnel_path.is_some() && cfg.tunnel_port.is_some();
        let stop = Arc::new(AtomicBool::new(false));
        let shared = Arc::new(SharedState {
            input: Mutex::new(InputPacket {
                player_idx: cfg.assigned_player,
                ..Default::default()
            }),
            stats: Mutex::new(StreamStats {
                fps: cfg.initial_fps.clamp(30, 120),
                codec_label: "HEVC".to_string(),
                is_tunnel,
                connected: false,
                ..Default::default()
            }),
            need_idr: AtomicBool::new(true),
            c2h_seq: AtomicU64::new(0),
            last_frame_id: AtomicU64::new(0),
            decode_us: AtomicU64::new(0),
            frames_decoded: AtomicU64::new(0),
            decode_watchdog: AtomicBool::new(false),
            assigned_player: cfg.assigned_player,
        });
        let aead = Arc::new(StreamAead::new(&key));
        let on_event = Arc::new(on_event);
        let t0 = Instant::now();

        if is_tunnel {
            let t_host = cfg
                .tunnel_host
                .filter(|h| !h.trim().is_empty())
                .unwrap_or_else(|| {
                    if !cfg.host.trim().is_empty() {
                        cfg.host.clone()
                    } else {
                        "127.0.0.1".to_string()
                    }
                });
            let t_port = cfg.tunnel_port.unwrap_or(41818);
            let t_path = cfg.tunnel_path.unwrap();
            let t_tok = cfg.tunnel_bearer_token.unwrap_or_default();

            // Happy-Eyeballs: attempt direct STUN-punched P2P UDP before falling back to HTTP 101 Cloud Bridge.
            if let Some((punched_sock, udp_state, ecn_enabled, next_seq)) = try_direct_udp_punch(
                &t_host,
                t_port,
                &t_tok,
                &key,
                shared.assigned_player,
                &shared.c2h_seq,
            ) {
                // Ensure c2h_seq never reuses any nonce already transmitted during UDP hole-punching.
                let min_used = next_seq.saturating_sub(1);
                let _ = shared.c2h_seq.fetch_max(min_used, Ordering::Relaxed);
                if let Ok(mut st) = shared.stats.lock() {
                    st.is_tunnel = false;
                }
                let sock_send = punched_sock.try_clone()?;
                let send_fn: Arc<dyn Fn(u8, &[u8]) + Send + Sync> = {
                    let shared = Arc::clone(&shared);
                    let aead_tx = Arc::clone(&aead);
                    Arc::new(move |pkt_type: u8, payload: &[u8]| {
                        let seq = shared.c2h_seq.fetch_add(1, Ordering::Relaxed) + 1;
                        let mut wire = [0u8; 2048];
                        if let Some(n) = aead_tx.pack_into(
                            stream_proto::DIR_C2H,
                            pkt_type,
                            0,
                            seq,
                            payload,
                            &mut wire,
                        ) {
                            let _ = sock_send.send(&wire[..n]);
                        }
                    })
                };
                send_fn(stream_proto::PKT_HELLO, &hello_caps(ecn_enabled));
                let io_thread = {
                    let stop = Arc::clone(&stop);
                    let shared = Arc::clone(&shared);
                    let on_event = Arc::clone(&on_event);
                    let send_fn = Arc::clone(&send_fn);
                    let aead_rx = Arc::clone(&aead);
                    thread::Builder::new()
                        .name("nx18-ray-stream-p2p".to_string())
                        .spawn(move || {
                            run_udp_rx_loop(
                                punched_sock,
                                udp_state,
                                ecn_enabled,
                                aead_rx,
                                t0,
                                stop,
                                shared,
                                on_event,
                                send_fn,
                            )
                        })?
                };
                let input_thread = {
                    let stop = Arc::clone(&stop);
                    let shared = Arc::clone(&shared);
                    thread::Builder::new()
                        .name("nx18-ray-stream-input".to_string())
                        .spawn(move || run_input_loop(stop, shared, send_fn, false))?
                };
                return Ok(Self {
                    stop,
                    shared,
                    io_thread: Some(io_thread),
                    input_thread: Some(input_thread),
                });
            }

            let (stream, remainder) = open_stream_tunnel(&t_host, t_port, &t_path, &t_tok)?;
            let tcp_writer = Arc::new(Mutex::new(stream.try_clone()?));

            let send_fn: Arc<dyn Fn(u8, &[u8]) + Send + Sync> = {
                let writer = Arc::clone(&tcp_writer);
                let shared = Arc::clone(&shared);
                let aead_tx = Arc::clone(&aead);
                Arc::new(move |pkt_type: u8, payload: &[u8]| {
                    let seq = shared.c2h_seq.fetch_add(1, Ordering::Relaxed) + 1;
                    let mut framed = [0u8; 2050];
                    if let Some(n) = aead_tx.pack_into(
                        stream_proto::DIR_C2H,
                        pkt_type,
                        0,
                        seq,
                        payload,
                        &mut framed[2..],
                    ) {
                        if n <= 2048 {
                            framed[0..2].copy_from_slice(&(n as u16).to_be_bytes());
                            if let Ok(mut w) = writer.lock() {
                                let _ = w.write_all(&framed[..2 + n]);
                            }
                        }
                    }
                })
            };

            // Initial HELLO (TCP tunnel has no UDP ECN-CE cmsg)
            send_fn(stream_proto::PKT_HELLO, &hello_caps(false));

            let io_thread = {
                let stop = Arc::clone(&stop);
                let shared = Arc::clone(&shared);
                let on_event = Arc::clone(&on_event);
                let send_fn = Arc::clone(&send_fn);
                let aead_rx = Arc::clone(&aead);
                thread::Builder::new()
                    .name("nx18-ray-stream-tcp".to_string())
                    .spawn(move || {
                        run_tunnel_rx_loop(
                            stream,
                            remainder,
                            aead_rx,
                            t0,
                            stop,
                            shared,
                            on_event,
                            send_fn,
                            t_host,
                            t_port,
                            t_path,
                            t_tok,
                            tcp_writer,
                        );
                    })?
            };

            let input_thread = {
                let stop = Arc::clone(&stop);
                let shared = Arc::clone(&shared);
                thread::Builder::new()
                    .name("nx18-ray-stream-input".to_string())
                    .spawn(move || run_input_loop(stop, shared, send_fn, true))?
            };

            Ok(Self {
                stop,
                shared,
                io_thread: Some(io_thread),
                input_thread: Some(input_thread),
            })
        } else {
            let remote = resolve_host_port(&cfg.host, cfg.udp_port)
                .with_context(|| format!("resolve stream endpoint {}:{}", cfg.host, cfg.udp_port))?;
            let mut sock = bind_stream_udp_socket(remote.is_ipv6())
                .context("bind UDP stream socket")?;
            configure_udp_socket(&sock);
            let target = normalize_peer_for_socket(&sock, remote);
            if let Err(err) = sock.connect(target) {
                let local_is_v6 = sock.local_addr().map(|a| a.is_ipv6()).unwrap_or(false);
                if remote.is_ipv4() && local_is_v6 {
                    sock = UdpSocket::bind("0.0.0.0:0").context("bind IPv4 fallback UDP socket")?;
                    configure_udp_socket(&sock);
                    sock.connect(remote).context("connect UDP stream socket")?;
                } else if remote.is_ipv6() && !local_is_v6 {
                    sock = UdpSocket::bind("[::]:0").context("bind IPv6 fallback UDP socket")?;
                    configure_udp_socket(&sock);
                    sock.connect(remote).context("connect UDP stream socket")?;
                } else {
                    return Err(err).context("connect UDP stream socket");
                }
            }
            sock.set_read_timeout(Some(Duration::from_millis(12)))?;
            let (udp_state, ecn_enabled) = init_udp_ecn_state(&sock);
            let sock_send = sock.try_clone()?;

            let send_fn: Arc<dyn Fn(u8, &[u8]) + Send + Sync> = {
                let shared = Arc::clone(&shared);
                let aead_tx = Arc::clone(&aead);
                Arc::new(move |pkt_type: u8, payload: &[u8]| {
                    let seq = shared.c2h_seq.fetch_add(1, Ordering::Relaxed) + 1;
                    let mut wire = [0u8; 2048];
                    if let Some(n) = aead_tx.pack_into(
                        stream_proto::DIR_C2H,
                        pkt_type,
                        0,
                        seq,
                        payload,
                        &mut wire,
                    ) {
                        let _ = sock_send.send(&wire[..n]);
                    }
                })
            };

            send_fn(stream_proto::PKT_HELLO, &hello_caps(ecn_enabled));

            let io_thread = {
                let stop = Arc::clone(&stop);
                let shared = Arc::clone(&shared);
                let on_event = Arc::clone(&on_event);
                let send_fn = Arc::clone(&send_fn);
                let aead_rx = Arc::clone(&aead);
                thread::Builder::new()
                    .name("nx18-ray-stream-udp".to_string())
                    .spawn(move || {
                        run_udp_rx_loop(
                            sock,
                            udp_state,
                            ecn_enabled,
                            aead_rx,
                            t0,
                            stop,
                            shared,
                            on_event,
                            send_fn,
                        )
                    })?
            };

            let input_thread = {
                let stop = Arc::clone(&stop);
                let shared = Arc::clone(&shared);
                thread::Builder::new()
                    .name("nx18-ray-stream-input".to_string())
                    .spawn(move || run_input_loop(stop, shared, send_fn, false))?
            };

            Ok(Self {
                stop,
                shared,
                io_thread: Some(io_thread),
                input_thread: Some(input_thread),
            })
        }
    }

    pub fn update_input(&self, mut inp: InputPacket) {
        inp.player_idx = self.shared.assigned_player;
        if let Ok(mut g) = self.shared.input.lock() {
            *g = inp;
        }
    }

    pub fn note_frame_decoded(&self, decode_us: u64) {
        self.shared.decode_us.store(decode_us.max(1), Ordering::Relaxed);
        self.shared.frames_decoded.fetch_add(1, Ordering::Relaxed);
    }

    pub fn decode_report_sink(&self) -> Arc<dyn Fn(u64) + Send + Sync> {
        self.shared.decode_watchdog.store(true, Ordering::Release);
        let shared = Arc::clone(&self.shared);
        Arc::new(move |decode_us: u64| {
            shared.decode_us.store(decode_us.max(1), Ordering::Relaxed);
            shared.frames_decoded.fetch_add(1, Ordering::Relaxed);
        })
    }

    pub fn request_idr(&self) {
        self.shared.need_idr.store(true, Ordering::Relaxed);
    }

    pub fn stats(&self) -> StreamStats {
        self.shared
            .stats
            .lock()
            .map(|s| s.clone())
            .unwrap_or_default()
    }

    pub fn stop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(j) = self.io_thread.take() {
            let _ = j.join();
        }
        if let Some(j) = self.input_thread.take() {
            let _ = j.join();
        }
    }
}

impl Drop for StreamWorker {
    fn drop(&mut self) {
        self.stop();
    }
}

fn open_stream_tunnel(
    host: &str,
    port: u16,
    path: &str,
    bearer_token: &str,
) -> Result<(TcpStream, Vec<u8>)> {
    let resolved = resolve_host_port(host, port)
        .with_context(|| format!("resolve tunnel {host}:{port}"))?;
    let http_host = format_http_host_port(host, port);
    let mut stream = TcpStream::connect_timeout(&resolved, Duration::from_secs(6))
        .context("connect to local stream tunnel proxy")?;
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(12)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));

    let req = format!(
        "GET {path} HTTP/1.1\r\nHost: {http_host}\r\nAuthorization: Bearer {bearer_token}\r\nConnection: Upgrade\r\nUpgrade: nx18-stream\r\n\r\n"
    );
    stream.write_all(req.as_bytes())?;
    stream.flush()?;

    let mut acc = Vec::with_capacity(1024);
    let mut tmp = [0u8; 2048];
    let sep = loop {
        let n = stream.read(&mut tmp)?;
        if n == 0 {
            bail!("Stream tunnel closed before HTTP 101 handshake completed");
        }
        acc.extend_from_slice(&tmp[..n]);
        if let Some(pos) = acc.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
        if acc.len() > 16_384 {
            bail!("Invalid stream tunnel handshake response");
        }
    };
    let head = String::from_utf8_lossy(&acc[..sep - 4]);
    let status = head.lines().next().unwrap_or("");
    if !status.starts_with("HTTP/1.1 101") && !status.starts_with("HTTP/1.0 101") {
        bail!("Mac rejected stream tunnel ({status}). Update NX 18 Beam on your Mac if needed.");
    }
    let remainder = acc[sep..].to_vec();
    let _ = stream.set_read_timeout(Some(Duration::from_millis(16)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(500)));
    Ok((stream, remainder))
}

fn mono_us(t0: Instant) -> u32 {
    let us = (t0.elapsed().as_micros() as u64) as u32;
    if us == 0 { 1 } else { us }
}

struct RxProcessor {
    replay: ReplayWindow,
    assembler: FrameAssembler,
    video_config: Option<VideoConfig>,
    last_frame_arrival: Option<Instant>,
    max_gap_ms: f32,
    frames_assembled: u64,
    prev_drops: u64,
    prev_frames: u64,
    last_loss_eval: Instant,
    last_hello: Instant,
    last_fb: Instant,
    last_idr_req: Instant,
    last_decode_idr_req: Instant,
    watchdog_assembled_snap: u64,
    watchdog_decoded_snap: u64,
    current_loss_ppm: u32,
    rtt_us: u32,
    ecn_rx_count: u64,
    last_reported_ecn_rx: u64,
    ecn_ce_count: u64,
    last_reported_ecn_ce: u64,
}

impl RxProcessor {
    fn new() -> Self {
        let now = Instant::now();
        Self {
            replay: ReplayWindow::new(),
            assembler: FrameAssembler::new(),
            video_config: None,
            last_frame_arrival: None,
            max_gap_ms: 0.0,
            frames_assembled: 0,
            prev_drops: 0,
            prev_frames: 0,
            last_loss_eval: now,
            last_hello: now,
            last_fb: now,
            last_idr_req: now,
            last_decode_idr_req: now,
            watchdog_assembled_snap: 0,
            watchdog_decoded_snap: 0,
            current_loss_ppm: 0,
            rtt_us: 0,
            ecn_rx_count: 0,
            last_reported_ecn_rx: 0,
            ecn_ce_count: 0,
            last_reported_ecn_ce: 0,
        }
    }

    #[cfg(any(not(target_vendor = "apple"), test))]
    fn record_ecn_segment(&mut self, is_ce: bool) {
        self.ecn_rx_count = self.ecn_rx_count.saturating_add(1);
        if is_ce {
            self.ecn_ce_count = self.ecn_ce_count.saturating_add(1);
        }
    }

    fn handle_datagram_in_place(
        &mut self,
        aead: &StreamAead,
        datagram: &mut [u8],
        t0: Instant,
        shared: &SharedState,
        on_event: &dyn Fn(StreamEvent),
    ) {
        let Some((hdr, payload)) = aead.unpack_in_place(stream_proto::DIR_H2C, datagram) else {
            return;
        };
        if !self.replay.check(hdr.seq) {
            return;
        }
        match hdr.pkt_type {
            stream_proto::PKT_VIDEO_CONFIG => {
                if let Some(cfg) = stream_proto::decode_video_config(payload) {
                    if let Ok(mut st) = shared.stats.lock() {
                        st.width = cfg.width;
                        st.height = cfg.height;
                        if cfg.fps >= 30 && cfg.fps <= 120 {
                            st.fps = cfg.fps;
                        }
                        st.codec_label = cfg.codec_label().to_string();
                        st.connected = true;
                    }
                    if self.video_config.as_ref() != Some(&cfg) {
                        self.video_config = Some(cfg.clone());
                        on_event(StreamEvent::VideoConfig(cfg));
                    }
                }
            }
            stream_proto::PKT_VIDEO_FRAG => {
                if self.video_config.is_none() {
                    shared.need_idr.store(true, Ordering::Relaxed);
                }
                if let Some(frag) = stream_proto::decode_video_frag(payload, hdr.flags) {
                    let (frames, req_idr) = self.assembler.push_frag(frag);
                    if req_idr {
                        shared.need_idr.store(true, Ordering::Relaxed);
                    }
                    self.emit_frames(frames, shared, on_event);
                }
            }
            stream_proto::PKT_VIDEO_FEC => {
                if let Some(fec) = stream_proto::decode_video_fec(payload) {
                    let (frames, req_idr) = self.assembler.push_fec(fec);
                    if req_idr {
                        shared.need_idr.store(true, Ordering::Relaxed);
                    }
                    self.emit_frames(frames, shared, on_event);
                }
            }
            stream_proto::PKT_VIDEO_FEC_RS => {
                if let Some(fec) = stream_proto::decode_video_fec_rs(payload) {
                    let (frames, req_idr) = self.assembler.push_fec_rs(fec);
                    if req_idr {
                        shared.need_idr.store(true, Ordering::Relaxed);
                    }
                    self.emit_frames(frames, shared, on_event);
                }
            }
            stream_proto::PKT_AUDIO_OPUS => {
                if let Some(ap) = stream_proto::decode_audio(payload, hdr.flags) {
                    on_event(StreamEvent::Audio(ap));
                }
            }
            stream_proto::PKT_HAPTICS => {
                if let Some(hp) = stream_proto::decode_haptics(payload) {
                    if hp.player == shared.assigned_player {
                        on_event(StreamEvent::Haptics(hp));
                    }
                }
            }
            stream_proto::PKT_PONG => {
                if let Some(echoed) = stream_proto::decode_pong(payload) {
                    let sample = mono_us(t0).wrapping_sub(echoed);
                    if sample < 2_000_000 {
                        self.rtt_us = if self.rtt_us == 0 {
                            sample
                        } else {
                            (self.rtt_us * 3 + sample) / 4
                        };
                        if let Ok(mut st) = shared.stats.lock() {
                            st.rtt_ms = self.rtt_us as f32 / 1000.0;
                        }
                    }
                }
            }
            _ => {}
        }
    }

    fn emit_frames(
        &mut self,
        frames: Vec<AssembledFrame>,
        shared: &SharedState,
        on_event: &dyn Fn(StreamEvent),
    ) {
        if frames.is_empty() {
            return;
        }
        let now = Instant::now();
        if let Some(prev) = self.last_frame_arrival {
            let gap_ms = prev.elapsed().as_secs_f32() * 1000.0;
            if gap_ms >= 3.0 && gap_ms < 1000.0 && gap_ms > self.max_gap_ms {
                self.max_gap_ms = gap_ms;
            }
        }
        self.last_frame_arrival = Some(now);

        for f in frames {
            self.frames_assembled += 1;
            shared.last_frame_id.store(f.frame_id as u64, Ordering::Relaxed);
            on_event(StreamEvent::VideoFrame {
                config: self.video_config.clone(),
                frame: f,
            });
        }
        if let Ok(mut st) = shared.stats.lock() {
            st.frames_assembled = self.frames_assembled;
            st.fec_recovered = self.assembler.fec_recovered;
            st.connected = true;
        }
    }

    fn tick_timers(
        &mut self,
        t0: Instant,
        shared: &SharedState,
        send_fn: &(dyn Fn(u8, &[u8]) + Send + Sync),
        fb_interval: Duration,
        ecn_enabled: bool,
    ) {
        let now = Instant::now();
        let no_frames = self.frames_assembled == 0;
        if no_frames && now.duration_since(self.last_hello) >= Duration::from_millis(250) {
            send_fn(stream_proto::PKT_HELLO, &hello_caps(ecn_enabled));
            self.last_hello = now;
        }
        if (no_frames || self.assembler.is_awaiting_keyframe())
            && now.duration_since(self.last_idr_req) >= Duration::from_millis(100)
        {
            shared.need_idr.store(true, Ordering::Relaxed);
            self.last_idr_req = now;
        } else if self.frames_assembled > 0
            && shared.decode_watchdog.load(Ordering::Acquire)
            && now.duration_since(self.last_decode_idr_req) >= Duration::from_millis(350)
        {
            self.last_decode_idr_req = now;
            let cur_dec = shared.frames_decoded.load(Ordering::Relaxed);
            let cur_asm = self.frames_assembled;
            if cur_dec > self.watchdog_decoded_snap {
                self.watchdog_decoded_snap = cur_dec;
                self.watchdog_assembled_snap = cur_asm;
            } else if cur_dec == 0 || cur_asm >= self.watchdog_assembled_snap.saturating_add(12) {
                shared.need_idr.store(true, Ordering::Relaxed);
                self.watchdog_assembled_snap = cur_asm;
            }
        }
        if now.duration_since(self.last_loss_eval) >= Duration::from_millis(500) {
            let d_drops = self.assembler.dropped_frames.saturating_sub(self.prev_drops);
            let d_frames = self.frames_assembled.saturating_sub(self.prev_frames);
            self.prev_drops = self.assembler.dropped_frames;
            self.prev_frames = self.frames_assembled;
            let total = d_drops + d_frames;
            self.current_loss_ppm = if total > 0 {
                ((d_drops * 1_000_000) / total).min(1_000_000) as u32
            } else {
                0
            };
            if let Ok(mut st) = shared.stats.lock() {
                st.loss_pct = self.current_loss_ppm as f32 / 10_000.0;
                let frame_period_ms = 1000.0 / st.fps.max(30) as f32;
                st.jitter_ms = (self.max_gap_ms - frame_period_ms).max(0.0);
            }
            self.max_gap_ms = 0.0;
            self.last_loss_eval = now;
        }
        let need_idr = shared.need_idr.load(Ordering::Relaxed);
        if need_idr || now.duration_since(self.last_fb) >= fb_interval {
            let req_idr = shared.need_idr.swap(false, Ordering::Relaxed);
            let ce_delta = self.ecn_ce_count.saturating_sub(self.last_reported_ecn_ce);
            let rx_delta = self.ecn_rx_count.saturating_sub(self.last_reported_ecn_rx);
            self.last_reported_ecn_ce = self.ecn_ce_count;
            self.last_reported_ecn_rx = self.ecn_rx_count;
            let mut flags = stream_proto::FB_SUPPORTS_RS_FEC
                | if req_idr { stream_proto::FB_REQ_IDR } else { 0 };
            if ce_delta > 0 {
                flags |= stream_proto::encode_ecn_ce_flags(ce_delta, rx_delta);
            }
            let fb = FeedbackPacket {
                last_frame_id: shared.last_frame_id.load(Ordering::Relaxed) as u32,
                rtt_us: self.rtt_us,
                loss_ppm: self.current_loss_ppm,
                decode_us: shared.decode_us.load(Ordering::Relaxed) as u32,
                flags,
                client_ts_us: mono_us(t0),
            };
            let enc = stream_proto::encode_feedback(&fb);
            send_fn(stream_proto::PKT_FEEDBACK, &enc);
            self.last_fb = now;
        }
    }
}

#[cfg(unix)]
fn drain_socket_error(sock: &UdpSocket) -> i32 {
    use std::os::fd::AsRawFd;
    let mut err: libc::c_int = 0;
    let mut len: libc::socklen_t = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            sock.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_ERROR,
            &mut err as *mut libc::c_int as *mut libc::c_void,
            &mut len,
        )
    };
    if rc == 0 { err } else { 0 }
}

#[cfg(unix)]
fn wait_udp_readable_ms(sock: &UdpSocket, timeout_ms: i32) -> bool {
    use std::os::fd::AsRawFd;
    let mut pfd = libc::pollfd {
        fd: sock.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    let pr = unsafe { libc::poll(&mut pfd, 1, timeout_ms) };
    if pr <= 0 {
        return false;
    }
    let has_in = (pfd.revents & libc::POLLIN) != 0;
    let has_err = (pfd.revents & (libc::POLLERR | libc::POLLHUP)) != 0;
    if has_err && !has_in {
        // Clear pending SO_ERROR (e.g., ICMP Port Unreachable -> ECONNREFUSED on connected UDP)
        // and yield briefly so poll() never busy-spins at 100% CPU.
        let _ = drain_socket_error(sock);
        thread::sleep(Duration::from_millis(4));
    }
    has_in || has_err
}

#[cfg(windows)]
fn wait_udp_readable_ms(sock: &UdpSocket, timeout_ms: i32) -> bool {
    use std::os::windows::io::AsRawSocket;
    #[repr(C)]
    struct WsaPollFd {
        fd: usize,
        events: i16,
        revents: i16,
    }
    const POLLRDNORM: i16 = 0x0100;
    const POLLERR: i16 = 0x0001;
    const POLLHUP: i16 = 0x0002;
    const SOL_SOCKET: i32 = 0xFFFF;
    const SO_ERROR: i32 = 0x1007;
    #[link(name = "ws2_32")]
    extern "system" {
        fn WSAPoll(fdarray: *mut WsaPollFd, fds: u32, timeout: i32) -> i32;
        fn getsockopt(
            s: usize,
            level: i32,
            optname: i32,
            optval: *mut u8,
            optlen: *mut i32,
        ) -> i32;
    }
    let raw = sock.as_raw_socket() as usize;
    let mut pfd = WsaPollFd {
        fd: raw,
        events: POLLRDNORM,
        revents: 0,
    };
    let rc = unsafe { WSAPoll(&mut pfd, 1, timeout_ms) };
    if rc <= 0 {
        return false;
    }
    let has_in = (pfd.revents & POLLRDNORM) != 0;
    let has_err = (pfd.revents & (POLLERR | POLLHUP)) != 0;
    if has_err && !has_in {
        let mut err: i32 = 0;
        let mut len: i32 = std::mem::size_of::<i32>() as i32;
        unsafe {
            let _ = getsockopt(
                raw,
                SOL_SOCKET,
                SO_ERROR,
                &mut err as *mut i32 as *mut u8,
                &mut len,
            );
        }
        thread::sleep(Duration::from_millis(4));
    }
    has_in || has_err
}

#[allow(clippy::too_many_arguments)]
fn run_udp_rx_loop(
    sock: UdpSocket,
    udp_state: UdpEcnState,
    ecn_enabled: bool,
    aead: Arc<StreamAead>,
    t0: Instant,
    stop: Arc<AtomicBool>,
    shared: Arc<SharedState>,
    on_event: Arc<dyn Fn(StreamEvent) + Send + Sync>,
    send_fn: Arc<dyn Fn(u8, &[u8]) + Send + Sync>,
) {
    let mut proc = RxProcessor::new();

    #[cfg(target_vendor = "apple")]
    let _ = udp_state;

    #[cfg(not(target_vendor = "apple"))]
    {
        // Use quinn-udp on Windows/Linux/Android for batched recvmmsg / WSARecvMsg + real ECN-CE cmsg reading.
        if let Some(udp_state) = udp_state {
            let batch_cap = quinn_udp::BATCH_SIZE;
            let gro_segs = udp_state.gro_segments().max(1);
            let buf_size = (2048usize.saturating_mul(gro_segs)).min(65536);
            let mut bufs: [Vec<u8>; quinn_udp::BATCH_SIZE] =
                std::array::from_fn(|_| vec![0u8; buf_size]);
            let mut metas: [quinn_udp::RecvMeta; quinn_udp::BATCH_SIZE] =
                std::array::from_fn(|_| quinn_udp::RecvMeta::default());
            let _ = sock.set_nonblocking(true);
            while !stop.load(Ordering::Relaxed) {
                #[cfg(any(unix, windows))]
                let readable = wait_udp_readable_ms(&sock, 12);
                #[cfg(not(any(unix, windows)))]
                let readable = true;

                if readable {
                    loop {
                        let recv_res = {
                            let mut bufs_iter = bufs.iter_mut();
                            let mut slices: [std::io::IoSliceMut<'_>; quinn_udp::BATCH_SIZE] =
                                std::array::from_fn(|_| {
                                    std::io::IoSliceMut::new(
                                        bufs_iter.next().unwrap().as_mut_slice(),
                                    )
                                });
                            udp_state.recv((&sock).into(), &mut slices, &mut metas)
                        };
                        match recv_res {
                            Ok(count) if count > 0 => {
                                for i in 0..count.min(batch_cap) {
                                    let meta = metas[i];
                                    let is_ce = meta.ecn == Some(quinn_udp::EcnCodepoint::Ce);
                                    let total = meta.len.min(bufs[i].len());
                                    let stride = if meta.stride > 0 {
                                        meta.stride
                                    } else {
                                        total.max(1)
                                    };
                                    let mut off = 0usize;
                                    while off < total {
                                        let end = (off + stride).min(total);
                                        proc.record_ecn_segment(is_ce);
                                        proc.handle_datagram_in_place(
                                            &aead,
                                            &mut bufs[i][off..end],
                                            t0,
                                            &shared,
                                            &*on_event,
                                        );
                                        off = end;
                                    }
                                }
                            }
                            Err(ref e) if e.kind() == std::io::ErrorKind::ConnectionRefused => {
                                #[cfg(unix)]
                                let _ = drain_socket_error(&sock);
                                thread::sleep(Duration::from_millis(4));
                                break;
                            }
                            _ => break,
                        }
                    }
                }
                proc.tick_timers(t0, &shared, &*send_fn, Duration::from_millis(25), ecn_enabled);
            }
            send_fn(stream_proto::PKT_BYE, &[]);
            return;
        }
    }

    let mut buf = [0u8; 2048];
    #[cfg(unix)]
    {
        let _ = sock.set_nonblocking(true);
        while !stop.load(Ordering::Relaxed) {
            if wait_udp_readable_ms(&sock, 12) {
                loop {
                    match sock.recv(&mut buf) {
                        Ok(n) if n > 0 => {
                            proc.handle_datagram_in_place(
                                &aead,
                                &mut buf[..n],
                                t0,
                                &shared,
                                &*on_event,
                            );
                        }
                        Err(ref e) if e.kind() == std::io::ErrorKind::ConnectionRefused => {
                            let _ = drain_socket_error(&sock);
                            thread::sleep(Duration::from_millis(4));
                            break;
                        }
                        _ => break,
                    }
                }
            }
            proc.tick_timers(t0, &shared, &*send_fn, Duration::from_millis(25), ecn_enabled);
        }
    }
    #[cfg(not(unix))]
    {
        while !stop.load(Ordering::Relaxed) {
            match sock.recv(&mut buf) {
                Ok(n) => {
                    proc.handle_datagram_in_place(&aead, &mut buf[..n], t0, &shared, &*on_event);
                    // Drain burst
                    let _ = sock.set_nonblocking(true);
                    while !stop.load(Ordering::Relaxed) {
                        match sock.recv(&mut buf) {
                            Ok(m) if m > 0 => proc.handle_datagram_in_place(
                                &aead,
                                &mut buf[..m],
                                t0,
                                &shared,
                                &*on_event,
                            ),
                            Err(ref e) if e.kind() == std::io::ErrorKind::ConnectionRefused => {
                                thread::sleep(Duration::from_millis(4));
                                break;
                            }
                            _ => break,
                        }
                    }
                    let _ = sock.set_nonblocking(false);
                    let _ = sock.set_read_timeout(Some(Duration::from_millis(12)));
                }
                Err(ref e) if e.kind() == std::io::ErrorKind::ConnectionRefused => {
                    thread::sleep(Duration::from_millis(4));
                }
                Err(_) => {}
            }
            proc.tick_timers(t0, &shared, &*send_fn, Duration::from_millis(25), ecn_enabled);
        }
    }
    send_fn(stream_proto::PKT_BYE, &[]);
}

#[allow(clippy::too_many_arguments)]
fn run_tunnel_rx_loop(
    mut stream: TcpStream,
    initial_remainder: Vec<u8>,
    aead: Arc<StreamAead>,
    t0: Instant,
    stop: Arc<AtomicBool>,
    shared: Arc<SharedState>,
    on_event: Arc<dyn Fn(StreamEvent) + Send + Sync>,
    send_fn: Arc<dyn Fn(u8, &[u8]) + Send + Sync>,
    t_host: String,
    t_port: u16,
    t_path: String,
    t_tok: String,
    tcp_writer: Arc<Mutex<TcpStream>>,
) {
    let mut proc = RxProcessor::new();
    let mut acc = initial_remainder;
    let mut read_off = 0usize;
    let mut scratch = [0u8; 65_536];

    while !stop.load(Ordering::Relaxed) {
        let mut disconnected = false;
        match stream.read(&mut scratch) {
            Ok(0) => disconnected = true,
            Ok(n) => {
                acc.extend_from_slice(&scratch[..n]);
                while acc.len() - read_off >= 2 {
                    let flen = ((acc[read_off] as usize) << 8) | (acc[read_off + 1] as usize);
                    if !(16..=2048).contains(&flen) {
                        disconnected = true;
                        break;
                    }
                    if acc.len() - read_off < 2 + flen {
                        break;
                    }
                    let start = read_off + 2;
                    proc.handle_datagram_in_place(
                        &aead,
                        &mut acc[start..start + flen],
                        t0,
                        &shared,
                        &*on_event,
                    );
                    read_off += 2 + flen;
                }
                if read_off == acc.len() {
                    acc.clear();
                    read_off = 0;
                } else if read_off >= 32_768 {
                    acc.drain(..read_off);
                    read_off = 0;
                }
            }
            Err(ref e)
                if e.kind() == std::io::ErrorKind::WouldBlock
                    || e.kind() == std::io::ErrorKind::TimedOut
                    || e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(_) => disconnected = true,
        }

        if disconnected && !stop.load(Ordering::Relaxed) {
            let mut reconnected = false;
            for attempt in 1..=2u32 {
                if stop.load(Ordering::Relaxed) {
                    return;
                }
                thread::sleep(Duration::from_millis(250 * attempt as u64));
                if let Ok((new_stream, rem)) = open_stream_tunnel(&t_host, t_port, &t_path, &t_tok) {
                    if let Ok(cloned) = new_stream.try_clone() {
                        if let Ok(mut w) = tcp_writer.lock() {
                            *w = cloned;
                        }
                    }
                    stream = new_stream;
                    acc = rem;
                    read_off = 0;
                    proc.assembler.mark_need_keyframe();
                    shared.need_idr.store(true, Ordering::Relaxed);
                    send_fn(stream_proto::PKT_HELLO, &hello_caps(false));
                    reconnected = true;
                    break;
                }
            }
            if reconnected {
                continue;
            }
            on_event(StreamEvent::Failed("Remote stream tunnel reconnect failed.".to_string()));
            return;
        }

        proc.tick_timers(t0, &shared, &*send_fn, Duration::from_millis(50), false);
    }
    send_fn(stream_proto::PKT_BYE, &[]);
}

fn run_input_loop(
    stop: Arc<AtomicBool>,
    shared: Arc<SharedState>,
    send_fn: Arc<dyn Fn(u8, &[u8]) + Send + Sync>,
    is_tunnel: bool,
) {
    let mut last_sent = Instant::now() - Duration::from_secs(1);
    let mut last_pkt = InputPacket::default();
    while !stop.load(Ordering::Relaxed) {
        let pkt = shared.input.lock().map(|g| g.clone()).unwrap_or_default();
        let active = pkt.buttons != 0
            || pkt.lx != 0
            || pkt.ly != 0
            || pkt.rx != 0
            || pkt.ry != 0
            || !pkt.touches.is_empty();
        let changed = pkt.buttons != last_pkt.buttons
            || (pkt.lx - last_pkt.lx).abs() >= 64
            || (pkt.ly - last_pkt.ly).abs() >= 64
            || (pkt.rx - last_pkt.rx).abs() >= 64
            || (pkt.ry - last_pkt.ry).abs() >= 64
            || pkt.touches.len() != last_pkt.touches.len()
            || !pkt.touches.is_empty();
        let cadence = if is_tunnel {
            Duration::from_millis(if active { 16 } else { 50 })
        } else {
            Duration::from_millis(8) // 125 Hz Wi-Fi anti-PSM heartbeat
        };
        if changed || last_sent.elapsed() >= cadence {
            let enc = stream_proto::encode_input(&pkt);
            send_fn(stream_proto::PKT_INPUT, &enc);
            last_pkt = pkt;
            last_sent = Instant::now();
        }
        thread::sleep(Duration::from_millis(4));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn udp_socket_rcvbuf_configured_to_megabytes() {
        let sock = UdpSocket::bind("127.0.0.1:0").expect("bind loopback UDP socket");
        configure_udp_socket(&sock);

        #[cfg(windows)]
        {
            use std::os::windows::io::AsRawSocket;
            const SOL_SOCKET: i32 = 0xFFFF;
            const SO_RCVBUF: i32 = 0x1002;
            #[link(name = "ws2_32")]
            extern "system" {
                fn getsockopt(
                    s: usize,
                    level: i32,
                    optname: i32,
                    optval: *mut u8,
                    optlen: *mut i32,
                ) -> i32;
            }
            let mut val: i32 = 0;
            let mut len: i32 = std::mem::size_of::<i32>() as i32;
            let rc = unsafe {
                getsockopt(
                    sock.as_raw_socket() as usize,
                    SOL_SOCKET,
                    SO_RCVBUF,
                    &mut val as *mut i32 as *mut u8,
                    &mut len,
                )
            };
            assert_eq!(rc, 0, "getsockopt(SO_RCVBUF) failed");
            assert!(
                val >= 4 * 1024 * 1024,
                "expected Windows SO_RCVBUF >= 4 MB, got {val} bytes"
            );
        }

        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            let mut val: i32 = 0;
            let mut len: libc::socklen_t = std::mem::size_of::<i32>() as libc::socklen_t;
            let rc = unsafe {
                libc::getsockopt(
                    sock.as_raw_fd(),
                    libc::SOL_SOCKET,
                    libc::SO_RCVBUF,
                    &mut val as *mut i32 as *mut libc::c_void,
                    &mut len,
                )
            };
            assert_eq!(rc, 0, "getsockopt(SO_RCVBUF) failed");
            assert!(val >= 256 * 1024, "expected SO_RCVBUF >= 256 KB, got {val} bytes");
        }
    }

    #[test]
    fn runtime_decode_stall_watchdog_requests_idr_even_after_initial_frames() {
        let shared = SharedState {
            input: Mutex::new(InputPacket::default()),
            stats: Mutex::new(StreamStats::default()),
            need_idr: AtomicBool::new(false),
            c2h_seq: AtomicU64::new(0),
            last_frame_id: AtomicU64::new(10),
            decode_us: AtomicU64::new(2000),
            frames_decoded: AtomicU64::new(10),
            decode_watchdog: AtomicBool::new(true),
            assigned_player: 0,
        };
        let mut proc = RxProcessor::new();
        // Complete an initial keyframe so assembler is NOT awaiting_keyframe.
        let (frames, _) = proc.assembler.push_frag(stream_proto::VideoFrag {
            frame_id: 1,
            frag_idx: 0,
            frag_count: 1,
            pts_us: 1000,
            is_keyframe: true,
            data: vec![0, 0, 0, 2, 0x26, 0x01],
        });
        assert_eq!(frames.len(), 1);
        assert!(!proc.assembler.is_awaiting_keyframe());

        let t0 = Instant::now();
        let saw_idr_req = Arc::new(AtomicBool::new(false));
        let saw_idr_c = Arc::clone(&saw_idr_req);
        let send_fn = move |pkt_type: u8, payload: &[u8]| {
            if pkt_type == stream_proto::PKT_FEEDBACK && payload.len() >= 20 {
                let flags = u32::from_le_bytes(payload[16..20].try_into().unwrap());
                if (flags & stream_proto::FB_REQ_IDR) != 0 {
                    saw_idr_c.store(true, Ordering::Relaxed);
                }
            }
        };

        // Healthy tick: decoded advances to 10, assembled = 10 -> no IDR requested.
        proc.frames_assembled = 10;
        proc.last_decode_idr_req = Instant::now() - Duration::from_millis(400);
        proc.tick_timers(t0, &shared, &send_fn, Duration::from_millis(25), false);
        assert!(!saw_idr_req.load(Ordering::Relaxed));

        // Now decoder stalls at 10 while 15 more frames assemble -> must request IDR.
        proc.frames_assembled = 25;
        proc.last_decode_idr_req = Instant::now() - Duration::from_millis(400);
        proc.tick_timers(t0, &shared, &send_fn, Duration::from_millis(25), false);
        assert!(
            saw_idr_req.load(Ordering::Relaxed),
            "runtime decode stall watchdog must emit FB_REQ_IDR when assembled advances >=12 with 0 new decodes"
        );
    }

    #[test]
    fn ecn_ce_feedback_is_interval_paced_and_encodes_segment_ratio() {
        let shared = SharedState {
            input: Mutex::new(InputPacket::default()),
            stats: Mutex::new(StreamStats::default()),
            need_idr: AtomicBool::new(false),
            c2h_seq: AtomicU64::new(0),
            last_frame_id: AtomicU64::new(1),
            decode_us: AtomicU64::new(1000),
            frames_decoded: AtomicU64::new(1),
            decode_watchdog: AtomicBool::new(false),
            assigned_player: 0,
        };
        let mut proc = RxProcessor::new();
        proc.frames_assembled = 1;
        let t0 = Instant::now();
        let captured = Arc::new(Mutex::new(Vec::<u32>::new()));
        let captured_c = Arc::clone(&captured);
        let send_fn = move |pkt_type: u8, payload: &[u8]| {
            if pkt_type == stream_proto::PKT_FEEDBACK && payload.len() >= 20 {
                let flags = u32::from_le_bytes(payload[16..20].try_into().unwrap());
                captured_c.lock().unwrap().push(flags);
            }
        };

        // 25 CE out of 1000 GRO segments -> must NOT bypass fb_interval.
        for i in 0..1000u64 {
            proc.record_ecn_segment(i < 25);
        }
        proc.last_fb = Instant::now();
        proc.tick_timers(t0, &shared, &send_fn, Duration::from_millis(25), true);
        assert!(
            captured.lock().unwrap().is_empty(),
            "ECN-CE must not bypass fb_interval pacing"
        );

        // Once fb_interval elapses, feedback carries FB_ECN_CE | (6 << 16).
        proc.last_fb = Instant::now() - Duration::from_millis(30);
        proc.tick_timers(t0, &shared, &send_fn, Duration::from_millis(25), true);
        let got = captured.lock().unwrap().pop().expect("feedback packet");
        assert_ne!(got & stream_proto::FB_ECN_CE, 0);
        assert_eq!(got & stream_proto::FB_ECN_CE_MASK, 6 << 16);

        // Verify remaining wire ratios: 256/1000 -> 64<<16, 1000/1000 -> 250<<16, 1/10000 -> 1<<16.
        for (ce, rx, expect) in [
            (256u64, 1000u64, 64u32 << 16),
            (1000u64, 1000u64, 250u32 << 16),
            (1u64, 10_000u64, 1u32 << 16),
        ] {
            for i in 0..rx {
                proc.record_ecn_segment(i < ce);
            }
            proc.last_fb = Instant::now() - Duration::from_millis(30);
            proc.tick_timers(t0, &shared, &send_fn, Duration::from_millis(25), true);
            let flags = captured.lock().unwrap().pop().expect("feedback packet");
            assert_ne!(flags & stream_proto::FB_ECN_CE, 0);
            assert_eq!(flags & stream_proto::FB_ECN_CE_MASK, expect);
        }
    }

    #[test]
    fn hello_caps_gates_ecn_by_transport_and_platform() {
        // TCP tunnel / non-ECN fallback UDP must never advertise HELLO_CAP_ECN
        let caps_no_ecn = hello_caps(false)[0];
        assert_ne!(caps_no_ecn & stream_proto::HELLO_CAP_RS_FEC, 0);
        assert_eq!(caps_no_ecn & stream_proto::HELLO_CAP_ECN, 0);

        // ECN-enabled UDP advertises HELLO_CAP_ECN on non-Apple targets only
        let caps_ecn = hello_caps(true)[0];
        assert_ne!(caps_ecn & stream_proto::HELLO_CAP_RS_FEC, 0);
        #[cfg(target_vendor = "apple")]
        assert_eq!(caps_ecn & stream_proto::HELLO_CAP_ECN, 0);
        #[cfg(not(target_vendor = "apple"))]
        assert_ne!(caps_ecn & stream_proto::HELLO_CAP_ECN, 0);
    }

    #[test]
    fn ipv6_host_resolution_and_socket_family_binding() {
        let bare = resolve_host_port("2001:db8::1", 41819).expect("bare ipv6");
        let bracketed = resolve_host_port("[2001:db8::1]", 41819).expect("bracketed ipv6");
        assert_eq!(bare, bracketed);
        assert!(bare.is_ipv6());
        assert_eq!(bare.port(), 41819);

        let v4 = resolve_host_port("192.168.1.50", 41819).expect("ipv4");
        assert!(v4.is_ipv4());
        assert_eq!(v4.port(), 41819);

        assert_eq!(format_http_host_port("2001:db8::1", 41818), "[2001:db8::1]:41818");
        assert_eq!(format_http_host_port("[2001:db8::1]", 41818), "[2001:db8::1]:41818");
        assert_eq!(format_http_host_port("192.168.1.50", 41818), "192.168.1.50:41818");

        if let Ok(sock6) = bind_stream_udp_socket(true) {
            assert!(
                sock6.local_addr().map(|a| a.is_ipv6()).unwrap_or(false),
                "prefer_v6=true must bind an AF_INET6 socket"
            );
        }
    }

    #[test]
    fn normalize_peer_maps_v4_for_v6_socket() {
        let v4_peer: std::net::SocketAddr = "192.168.1.50:41819".parse().unwrap();
        let v4_sock = UdpSocket::bind("127.0.0.1:0").expect("bind v4");
        assert_eq!(normalize_peer_for_socket(&v4_sock, v4_peer), v4_peer);

        if let Ok(s) = socket2::Socket::new(
            socket2::Domain::IPV6,
            socket2::Type::DGRAM,
            Some(socket2::Protocol::UDP),
        ) {
            let _ = s.set_only_v6(false);
            let bind_addr: std::net::SocketAddr = "[::]:0".parse().unwrap();
            if s.bind(&socket2::SockAddr::from(bind_addr)).is_ok() {
                let v6_sock = UdpSocket::from(s);
                let mapped = normalize_peer_for_socket(&v6_sock, v4_peer);
                assert_eq!(
                    mapped,
                    "[::ffff:192.168.1.50]:41819".parse::<std::net::SocketAddr>().unwrap()
                );
            }
        }
    }

    #[test]
    fn stack_io_slice_batch_borrow_pattern_compiles_without_vec() {
        const BATCH: usize = 32;
        let mut bufs: [Vec<u8>; BATCH] = std::array::from_fn(|_| vec![0u8; 4096]);
        {
            let mut bufs_iter = bufs.iter_mut();
            let mut slices: [std::io::IoSliceMut<'_>; BATCH] = std::array::from_fn(|_| {
                std::io::IoSliceMut::new(bufs_iter.next().unwrap().as_mut_slice())
            });
            slices[0][0] = 0x5A;
        }
        assert_eq!(bufs[0][0], 0x5A);
    }
}
