//! C-ABI bridge (`libnx18_ray_ffi.a`) exposing `nx18-ray-core` to Swift on iOS & iPadOS:
//! - Profile & Friends (Linked Mac sync + Standalone Friend Code + E2EE chat + Cloudflare Relay)
//! - Mac Beam pairing, LAN/WAN failover, game shelf, cover art & game logos
//! - Dual UDP / WAN-tunnel Beam Stream v1 session worker with VideoToolbox-ready length-prefixed
//!   frames + in-process Rust Opus -> 48 kHz stereo PCM16 audio decoding + decode-stall IDR watchdog
//! - N18C Virtual Cart builder/verifier & embedded LAN Beam Link server

use nx18_ray_core::beam_client::{self, MacBeamClient, PairedMacConfig};
use nx18_ray_core::beam_server::{self, BeamLinkHandle};
use nx18_ray_core::builder::{self, BuildJob, BuildMode, ExtraMediaSpec};
use nx18_ray_core::profile::Nx18Profile;
use nx18_ray_core::social::{build_friend_link, FriendPresence, SocialService};
use nx18_ray_core::stream_conn::{StreamEvent, StreamSessionConfig, StreamWorker};
use nx18_ray_core::stream_proto::{self, InputPacket, TouchPoint, VideoConfig};
use nx18_ray_core::tester_report;
use opus_decoder::OpusDecoder;
use std::collections::VecDeque;
use std::ffi::{c_char, CStr, CString};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};

#[repr(C)]
pub struct RayByteBuf {
    pub ptr: *mut u8,
    pub len: usize,
    pub cap: usize,
}

impl RayByteBuf {
    fn empty() -> Self {
        Self {
            ptr: std::ptr::null_mut(),
            len: 0,
            cap: 0,
        }
    }

    fn from_vec(mut v: Vec<u8>) -> Self {
        if v.is_empty() {
            return Self::empty();
        }
        let ptr = v.as_mut_ptr();
        let len = v.len();
        let cap = v.capacity();
        std::mem::forget(v);
        Self { ptr, len, cap }
    }
}

struct QueuedVideo {
    codec: u8,
    /// 0 = delta frame, 1 = keyframe, 2 = VideoConfig descriptor for VideoToolbox.
    flags: u8,
    pts_us: u32,
    data: Vec<u8>,
}

struct StreamRuntime {
    worker: Mutex<Option<StreamWorker>>,
    decode_sink: Mutex<Option<Arc<dyn Fn(u64) + Send + Sync>>>,
    video_q: Arc<Mutex<VecDeque<QueuedVideo>>>,
    audio_pcm_q: Arc<Mutex<VecDeque<Vec<u8>>>>,
    haptics_q: Arc<Mutex<VecDeque<stream_proto::HapticsPacket>>>,
    error: Arc<Mutex<Option<String>>>,
    active_assigned_player: Mutex<u8>,
    active_join_code: Mutex<Option<String>>,
    active_gameshare_endpoint: Mutex<Option<(String, u16)>>,
}

impl StreamRuntime {
    fn new() -> Self {
        Self {
            worker: Mutex::new(None),
            decode_sink: Mutex::new(None),
            video_q: Arc::new(Mutex::new(VecDeque::with_capacity(24))),
            audio_pcm_q: Arc::new(Mutex::new(VecDeque::with_capacity(48))),
            haptics_q: Arc::new(Mutex::new(VecDeque::with_capacity(8))),
            error: Arc::new(Mutex::new(None)),
            active_assigned_player: Mutex::new(0),
            active_join_code: Mutex::new(None),
            active_gameshare_endpoint: Mutex::new(None),
        }
    }
}

#[derive(Clone, Default)]
struct BuildProgressState {
    active: bool,
    frac: f32,
    step: String,
    started_at: Option<std::time::Instant>,
    out_path: Option<PathBuf>,
    last_log_prefix: String,
    log: Vec<String>,
}

impl BuildProgressState {
    fn begin(&mut self, out_path: PathBuf, step: &str) {
        self.active = true;
        self.frac = 0.0;
        self.step = step.to_string();
        self.started_at = Some(std::time::Instant::now());
        self.out_path = Some(out_path);
        self.last_log_prefix.clear();
        self.log = vec![format!("[00:00] {step}")];
    }

    fn update(&mut self, step: &str, frac: f32) {
        self.active = true;
        self.frac = frac.clamp(0.0, 1.0);
        self.step = step.to_string();
        let prefix = step
            .split(" · ")
            .next()
            .unwrap_or(step)
            .trim()
            .to_ascii_lowercase();
        if !prefix.is_empty() && prefix != self.last_log_prefix {
            self.last_log_prefix = prefix;
            let secs = self.started_at.map(|t| t.elapsed().as_secs()).unwrap_or(0);
            self.log.push(format!("[{:02}:{:02}] {step}", secs / 60, secs % 60));
            if self.log.len() > 40 {
                let drop_n = self.log.len() - 40;
                self.log.drain(0..drop_n);
            }
        }
    }

    fn finish(&mut self, frac: f32, step: String) {
        self.active = false;
        self.frac = frac;
        self.step = step;
    }

    fn probe_disk_bytes(&self) -> u64 {
        let Some(ref out) = self.out_path else {
            return 0;
        };
        let mut best = std::fs::metadata(out).map(|m| m.len()).unwrap_or(0);
        if let (Some(parent), Some(fname)) = (out.parent(), out.file_name().and_then(|s| s.to_str())) {
            let partial_pfx = format!(".{fname}.partial.");
            let enrich_pfx = format!(".{fname}.enrich.");
            if let Ok(rd) = std::fs::read_dir(parent) {
                for ent in rd.flatten() {
                    if let Some(name) = ent.file_name().to_str() {
                        if name.starts_with(&partial_pfx) || name.starts_with(&enrich_pfx) {
                            if let Ok(md) = ent.metadata() {
                                best = best.max(md.len());
                            }
                        }
                    }
                }
            }
        }
        best
    }
}

struct CoreRuntime {
    data_dir: PathBuf,
    profile: Nx18Profile,
    social: SocialService,
    mac_client: Option<Arc<MacBeamClient>>,
    local_server: Option<BeamLinkHandle>,
    build_progress: Arc<Mutex<BuildProgressState>>,
}

static CORE: OnceLock<Mutex<CoreRuntime>> = OnceLock::new();
static STREAM: OnceLock<StreamRuntime> = OnceLock::new();

fn stream_rt() -> &'static StreamRuntime {
    STREAM.get_or_init(StreamRuntime::new)
}

fn with_core<T>(f: impl FnOnce(&mut CoreRuntime) -> T) -> Option<T> {
    let mtx = CORE.get()?;
    let mut guard = mtx.lock().ok()?;
    Some(f(&mut guard))
}

fn read_cstr(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned()
}

fn into_cstr(s: &str) -> *mut c_char {
    let sanitized = if s.as_bytes().contains(&0) {
        s.replace('\0', "")
    } else {
        s.to_string()
    };
    CString::new(sanitized)
        .map(|cs| cs.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

fn json_ok(val: serde_json::Value) -> String {
    serde_json::json!({ "ok": true, "data": val }).to_string()
}

fn json_err(msg: impl ToString) -> String {
    serde_json::json!({ "ok": false, "error": msg.to_string() }).to_string()
}

/// Serializes `VideoConfig` into a compact binary payload for Swift VideoToolbox:
/// `[vc.flags:u8][width:u16_le][height:u16_le][fps:u16_le][ps_count:u8][(len:u16_le, ps_bytes)...]`
fn encode_video_config_payload(vc: &VideoConfig) -> Vec<u8> {
    let ps_count = vc.param_sets.len().min(stream_proto::MAX_PARAM_SETS);
    let mut out = Vec::with_capacity(8 + ps_count * 32);
    out.push(vc.flags);
    out.extend_from_slice(&vc.width.to_le_bytes());
    out.extend_from_slice(&vc.height.to_le_bytes());
    out.extend_from_slice(&vc.fps.to_le_bytes());
    out.push(ps_count as u8);
    for ps in vc.param_sets.iter().take(ps_count) {
        let n = ps.len().min(u16::MAX as usize) as u16;
        out.extend_from_slice(&n.to_le_bytes());
        out.extend_from_slice(&ps[..n as usize]);
    }
    out
}

fn push_video_bounded(q: &mut VecDeque<QueuedVideo>, item: QueuedVideo) {
    while q.len() > 24 {
        if let Some(pos) = q.iter().position(|x| x.flags == 0) {
            q.remove(pos);
        } else if let Some(pos) = q.iter().position(|x| x.flags != 2) {
            q.remove(pos);
        } else {
            q.pop_front();
        }
    }
    q.push_back(item);
}

/// Frees a heap-allocated NUL-terminated string previously returned by `nx18_ray_*`.
///
/// # Safety
/// `ptr` must be null or a pointer previously returned by this crate that has not yet been freed.
#[no_mangle]
pub unsafe extern "C" fn nx18_ray_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

#[no_mangle]
pub extern "C" fn nx18_ray_bytes_free(buf: RayByteBuf) {
    if !buf.ptr.is_null() && buf.cap > 0 {
        unsafe {
            let _ = Vec::from_raw_parts(buf.ptr, buf.len, buf.cap);
        }
    }
}

#[no_mangle]
pub extern "C" fn nx18_ray_init(files_dir: *const c_char) -> *mut c_char {
    let dir_str = read_cstr(files_dir);
    let data_dir = PathBuf::from(dir_str).join("nx18_ray");
    let _ = std::fs::create_dir_all(&data_dir);
    let _ = CORE.get_or_init(|| {
        let profile = Nx18Profile::load(&data_dir);
        let social = SocialService::load(&data_dir, None);
        let mac_client = PairedMacConfig::load(&data_dir).map(|c| Arc::new(MacBeamClient::new(c)));
        Mutex::new(CoreRuntime {
            data_dir,
            profile,
            social,
            mac_client,
            local_server: None,
            build_progress: Arc::new(Mutex::new(BuildProgressState::default())),
        })
    });
    into_cstr(&json_ok(serde_json::json!({ "initialized": true })))
}

#[no_mangle]
pub extern "C" fn nx18_ray_get_profile_json() -> *mut c_char {
    let out = with_core(|c| {
        let id = c.social.identity(&c.profile.name).ok();
        let friend_code = id.as_ref().map(|i| i.friend_code.clone()).unwrap_or_default();
        let friend_link = id.as_ref().map(build_friend_link).unwrap_or_default();
        json_ok(serde_json::json!({
            "name": c.profile.name,
            "picture_base64": c.profile.picture_base64,
            "friend_code": friend_code,
            "friend_link": friend_link,
            "linked_to_mac": c.profile.linked_to_mac,
            "linked_mac_name": c.profile.linked_mac_name,
            "relay_url": c.social.relay_url,
        }))
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_set_profile_name(name: *const c_char) -> *mut c_char {
    let raw = read_cstr(name);
    let out = with_core(|c| match c.profile.set_name(&raw) {
        Ok(()) => {
            let _ = c.profile.save(&c.data_dir);
            json_ok(serde_json::json!({ "name": c.profile.name }))
        }
        Err(e) => json_err(e),
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    into_cstr(&out)
}

/// Updates the local profile avatar image from raw encoded bytes.
///
/// # Safety
/// If `len > 0` and `bytes` is non-null, `bytes` must point to at least `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn nx18_ray_set_profile_avatar(bytes: *const u8, len: usize) -> *mut c_char {
    let raw = if bytes.is_null() || len == 0 {
        &[][..]
    } else {
        std::slice::from_raw_parts(bytes, len)
    };
    let out = with_core(|c| match c.profile.set_picture_bytes(raw) {
        Ok(()) => {
            let _ = c.profile.save(&c.data_dir);
            json_ok(serde_json::json!({ "updated": true }))
        }
        Err(e) => json_err(e),
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_sync_profile_with_mac() -> *mut c_char {
    let cli = with_core(|c| c.mac_client.clone()).flatten();
    let Some(cli) = cli else {
        return into_cstr(&json_err("Pair with your Mac first."));
    };
    let out = match cli.pull_social_sync() {
        Ok(sync) => with_core(|c| {
            let _ = c
                .social
                .apply_mac_sync(sync.key_bundle, &sync.social_state, Some(&sync.relay_url));
            c.profile.name = sync.profile_name;
            c.profile.picture_base64 = sync.profile_picture_base64;
            c.profile.linked_to_mac = true;
            c.profile.linked_mac_name = Some(cli.config.mac_name.clone());
            let _ = c.profile.save(&c.data_dir);
            json_ok(serde_json::json!({ "friend_code": sync.friend_code, "name": c.profile.name }))
        })
        .unwrap_or_else(|| json_err("Core not initialized")),
        Err(e) => json_err(format!("{e:#}")),
    };
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_reset_standalone_identity() -> *mut c_char {
    let out = with_core(|c| match c.social.reset_standalone_identity(&c.profile.name) {
        Ok(id) => {
            c.profile.linked_to_mac = false;
            c.profile.linked_mac_name = None;
            let _ = c.profile.save(&c.data_dir);
            json_ok(serde_json::json!({ "friend_code": id.friend_code }))
        }
        Err(e) => json_err(e),
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_get_friends_snapshot_json() -> *mut c_char {
    let out = with_core(|c| json_ok(serde_json::to_value(&c.social.state).unwrap_or_default()))
        .unwrap_or_else(|| json_err("Core not initialized"));
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_refresh_social_now() -> *mut c_char {
    let out = with_core(|c| match c.social.refresh_from_relay(&c.profile.name) {
        Ok(msg) => json_ok(serde_json::json!({ "message": msg })),
        Err(e) => json_err(format!("{e:#}")),
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_add_friend(code_or_link: *const c_char) -> *mut c_char {
    let raw = read_cstr(code_or_link);
    let out = with_core(|c| match c.social.add_friend(&c.profile.name, &raw) {
        Ok(rec) => json_ok(serde_json::to_value(rec).unwrap_or_default()),
        Err(e) => json_err(format!("{e:#}")),
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_accept_friend(code: *const c_char) -> *mut c_char {
    let raw = read_cstr(code);
    let out = with_core(|c| match c.social.accept_friend(&c.profile.name, &raw) {
        Ok(()) => json_ok(serde_json::json!({ "accepted": true })),
        Err(e) => json_err(format!("{e:#}")),
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_send_chat_message(
    friend_code: *const c_char,
    text: *const c_char,
) -> *mut c_char {
    let fc = read_cstr(friend_code);
    let txt = read_cstr(text);
    let out = with_core(|c| match c.social.send_text_message(&c.profile.name, &fc, &txt) {
        Ok(msg) => json_ok(serde_json::to_value(msg).unwrap_or_default()),
        Err(e) => json_err(format!("{e:#}")),
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_pair_with_mac(
    host: *const c_char,
    port: u16,
    code: *const c_char,
    device_name: *const c_char,
) -> *mut c_char {
    let h = read_cstr(host);
    let cd = read_cstr(code);
    let dev = read_cstr(device_name);
    let out = match beam_client::pair_with_mac(&h, port, &cd, &dev) {
        Ok(cfg) => with_core(|c| {
            let _ = cfg.save(&c.data_dir);
            let name = cfg.mac_name.clone();
            let has_remote = cfg.has_remote();
            c.mac_client = Some(Arc::new(MacBeamClient::new(cfg)));
            json_ok(serde_json::json!({ "mac_name": name, "has_remote": has_remote }))
        })
        .unwrap_or_else(|| json_err("Core not initialized")),
        Err(e) => json_err(format!("{e:#}")),
    };
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_get_mac_status_json() -> *mut c_char {
    let out = with_core(|c| {
        if let Some(cli) = &c.mac_client {
            json_ok(serde_json::json!({
                "paired": true,
                "mac_name": cli.config.mac_name,
                "has_remote": cli.config.has_remote(),
                "using_remote": cli.using_remote.load(std::sync::atomic::Ordering::Relaxed),
            }))
        } else {
            json_ok(serde_json::json!({ "paired": false }))
        }
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_unpair_mac() -> *mut c_char {
    let out = with_core(|c| {
        PairedMacConfig::clear(&c.data_dir);
        c.mac_client = None;
        json_ok(serde_json::json!({ "paired": false }))
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_list_mac_games_json() -> *mut c_char {
    let cli = with_core(|c| c.mac_client.clone()).flatten();
    let out = match cli {
        Some(c) => match c.list_games() {
            Ok(games) => json_ok(serde_json::to_value(games).unwrap_or_default()),
            Err(e) => json_err(format!("{e:#}")),
        },
        None => json_err("Not paired with a Mac running NX 18 Beam."),
    };
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_fetch_mac_game_art(title_id: *const c_char) -> RayByteBuf {
    let tid = read_cstr(title_id);
    let cli = with_core(|c| c.mac_client.clone()).flatten();
    let bytes = cli
        .and_then(|c| c.fetch_game_art(&tid).ok())
        .unwrap_or_default();
    RayByteBuf::from_vec(bytes)
}

#[no_mangle]
pub extern "C" fn nx18_ray_fetch_mac_game_logo(title_id: *const c_char) -> RayByteBuf {
    let tid = read_cstr(title_id);
    let cli = with_core(|c| c.mac_client.clone()).flatten();
    let bytes = cli
        .and_then(|c| c.fetch_game_logo(&tid).ok())
        .unwrap_or_default();
    RayByteBuf::from_vec(bytes)
}

fn start_stream_worker(
    resp: beam_client::StreamStartResponse,
    gameshare_endpoint: Option<(String, u16)>,
) -> String {
    let srt = stream_rt();
    if let Ok(mut wg) = srt.worker.lock() {
        if let Some(mut old) = wg.take() {
            old.stop();
        }
    }
    if let Ok(mut ds) = srt.decode_sink.lock() {
        *ds = None;
    }
    if let Ok(mut vq) = srt.video_q.lock() {
        vq.clear();
    }
    if let Ok(mut aq) = srt.audio_pcm_q.lock() {
        aq.clear();
    }
    if let Ok(mut hq) = srt.haptics_q.lock() {
        hq.clear();
    }
    if let Ok(mut eg) = srt.error.lock() {
        *eg = None;
    }

    let assigned_player = resp.assigned_player.unwrap_or(0);
    let join_code = resp.join_code.clone();
    let vq = Arc::clone(&srt.video_q);
    let aq = Arc::clone(&srt.audio_pcm_q);
    let hq = Arc::clone(&srt.haptics_q);
    let err_slot = Arc::clone(&srt.error);
    let opus = Arc::new(Mutex::new(OpusDecoder::new(48_000, 2).ok()));

    let cfg = StreamSessionConfig {
        host: resp.connect_host.clone(),
        udp_port: resp.udp_port,
        session_key_hex: resp.session_key_hex.clone(),
        initial_fps: resp.fps,
        tunnel_host: if resp.used_remote_tunnel {
            Some("127.0.0.1".to_string())
        } else {
            None
        },
        tunnel_port: resp.tunnel_port,
        tunnel_path: resp.tunnel_path.clone(),
        tunnel_bearer_token: resp.tunnel_bearer_token.clone(),
        assigned_player,
        join_code: join_code.clone(),
    };

    match StreamWorker::start(cfg, move |ev| match ev {
        StreamEvent::VideoConfig(vc) => {
            let payload = encode_video_config_payload(&vc);
            if let Ok(mut q) = vq.lock() {
                push_video_bounded(
                    &mut q,
                    QueuedVideo {
                        codec: vc.codec,
                        flags: 2,
                        pts_us: 0,
                        data: payload,
                    },
                );
            }
        }
        StreamEvent::VideoFrame { config, frame } => {
            let codec_id = config
                .as_ref()
                .map(|x| x.codec)
                .unwrap_or(stream_proto::CODEC_H264);
            // Keep raw 4-byte length-prefixed AVCC/HVCC (or AV1 OBU) payload for VideoToolbox.
            if let Ok(mut q) = vq.lock() {
                push_video_bounded(
                    &mut q,
                    QueuedVideo {
                        codec: codec_id,
                        flags: if frame.is_keyframe { 1 } else { 0 },
                        pts_us: frame.pts_us,
                        data: frame.data,
                    },
                );
            }
        }
        StreamEvent::Audio(ap) => {
            let pcm_bytes: Option<Vec<u8>> = if ap.is_pcm {
                Some(ap.data)
            } else if let Ok(mut g) = opus.lock() {
                if let Some(dec) = g.as_mut() {
                    let mut pcm = [0i16; 5760 * 2];
                    if let Ok(frames) = dec.decode(&ap.data, &mut pcm, false) {
                        let total = (frames * 2).min(pcm.len());
                        let mut out = Vec::with_capacity(total * 2);
                        for &s in &pcm[..total] {
                            out.extend_from_slice(&s.to_le_bytes());
                        }
                        Some(out)
                    } else {
                        None
                    }
                } else {
                    None
                }
            } else {
                None
            };
            if let Some(bytes) = pcm_bytes {
                if !bytes.is_empty() {
                    if let Ok(mut q) = aq.lock() {
                        while q.len() > 32 {
                            q.pop_front();
                        }
                        q.push_back(bytes);
                    }
                }
            }
        }
        StreamEvent::Haptics(hp) => {
            if hp.player == assigned_player {
                if let Ok(mut q) = hq.lock() {
                    if q.len() > 8 {
                        q.pop_front();
                    }
                    q.push_back(hp);
                }
            }
        }
        StreamEvent::Failed(msg) => {
            if let Ok(mut eg) = err_slot.lock() {
                *eg = Some(msg);
            }
        }
    }) {
        Ok(worker) => {
            let sink = worker.decode_report_sink();
            if let Ok(mut ds) = srt.decode_sink.lock() {
                *ds = Some(sink);
            }
            if let Ok(mut wg) = srt.worker.lock() {
                *wg = Some(worker);
            }
            if let Ok(mut p) = srt.active_assigned_player.lock() {
                *p = assigned_player;
            }
            if let Ok(mut jc) = srt.active_join_code.lock() {
                *jc = join_code;
            }
            if let Ok(mut ep) = srt.active_gameshare_endpoint.lock() {
                *ep = gameshare_endpoint;
            }
            let _ = with_core(|c| {
                c.social.presence = FriendPresence::InGame;
                c.social.active_title_id = Some(resp.title_id.clone());
                c.social.active_game_name = Some(resp.title.clone());
            });
            json_ok(serde_json::to_value(&resp).unwrap_or_default())
        }
        Err(e) => json_err(format!("{e:#}")),
    }
}

#[no_mangle]
pub extern "C" fn nx18_ray_start_stream_session(
    title_id: *const c_char,
    width: u16,
    height: u16,
    fps: u16,
    bitrate_kbps: u32,
    codec: *const c_char,
    hdr: bool,
    mute_mac: bool,
) -> *mut c_char {
    let tid = read_cstr(title_id);
    let cod = read_cstr(codec);
    let cli = with_core(|c| c.mac_client.clone()).flatten();
    let Some(cli) = cli else {
        return into_cstr(&json_err("Pair with a Mac first."));
    };
    let resp = match cli.start_stream(&tid, width, height, fps, bitrate_kbps, &cod, hdr, mute_mac) {
        Ok(r) => r,
        Err(e) => return into_cstr(&json_err(format!("{e:#}"))),
    };
    into_cstr(&start_stream_worker(resp, None))
}

#[no_mangle]
pub extern "C" fn nx18_ray_join_gameshare_party(
    host: *const c_char,
    port: u16,
    join_code: *const c_char,
    device_name: *const c_char,
) -> *mut c_char {
    let h = read_cstr(host);
    let jc = read_cstr(join_code);
    let dev = read_cstr(device_name);
    let resp = match beam_client::join_gameshare(&h, port, &jc, &dev) {
        Ok(r) => r,
        Err(e) => return into_cstr(&json_err(format!("{e:#}"))),
    };
    into_cstr(&start_stream_worker(resp, Some((h, port))))
}

#[no_mangle]
pub extern "C" fn nx18_ray_poll_video_packet() -> RayByteBuf {
    let item = stream_rt().video_q.lock().ok().and_then(|mut q| q.pop_front());
    let Some(v) = item else {
        return RayByteBuf::empty();
    };
    let mut out = Vec::with_capacity(6 + v.data.len());
    out.push(v.codec);
    out.push(v.flags);
    out.extend_from_slice(&v.pts_us.to_le_bytes());
    out.extend_from_slice(&v.data);
    RayByteBuf::from_vec(out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_poll_audio_pcm() -> RayByteBuf {
    let item = stream_rt()
        .audio_pcm_q
        .lock()
        .ok()
        .and_then(|mut q| q.pop_front());
    match item {
        Some(pcm) => RayByteBuf::from_vec(pcm),
        None => RayByteBuf::empty(),
    }
}

#[no_mangle]
pub extern "C" fn nx18_ray_poll_haptics_json() -> *mut c_char {
    let item = stream_rt()
        .haptics_q
        .lock()
        .ok()
        .and_then(|mut q| q.pop_front());
    match item {
        Some(hp) => into_cstr(&serde_json::to_string(&hp).unwrap_or_default()),
        None => std::ptr::null_mut(),
    }
}

/// Sends the latest controller, motion, and touch state to the active stream worker.
///
/// # Safety
/// If `touch_floats` is non-null and `touch_float_count >= 3`, `touch_floats` must point to at
/// least `touch_float_count.min(12)` readable `f32` values.
#[no_mangle]
pub unsafe extern "C" fn nx18_ray_send_input_state(
    buttons: u64,
    lx: i32,
    ly: i32,
    rx: i32,
    ry: i32,
    has_motion: bool,
    ax: f32,
    ay: f32,
    az: f32,
    gx: f32,
    gy: f32,
    gz: f32,
    touch_floats: *const f32,
    touch_float_count: usize,
) {
    let mut inp = InputPacket {
        buttons,
        lx,
        ly,
        rx,
        ry,
        has_motion,
        acc: [ax, ay, az],
        rot: [gx, gy, gz],
        ..Default::default()
    };
    if !touch_floats.is_null() && touch_float_count >= 3 {
        let n = touch_float_count.min(12);
        let slice = std::slice::from_raw_parts(touch_floats, n);
        for chunk in slice.chunks_exact(3).take(4) {
            inp.touches.push(TouchPoint {
                id: chunk[0] as u8,
                x: chunk[1],
                y: chunk[2],
            });
        }
    }
    let srt = stream_rt();
    inp.player_idx = srt.active_assigned_player.lock().map(|g| *g).unwrap_or(0);
    if let Ok(guard) = srt.worker.lock() {
        if let Some(st) = guard.as_ref() {
            st.update_input(inp);
        }
    }
}

#[no_mangle]
pub extern "C" fn nx18_ray_note_frame_decoded(decode_us: u64) {
    let sink = stream_rt().decode_sink.lock().ok().and_then(|g| g.clone());
    if let Some(cb) = sink {
        cb(decode_us.max(1));
    }
}

#[no_mangle]
pub extern "C" fn nx18_ray_request_stream_idr() {
    if let Ok(guard) = stream_rt().worker.lock() {
        if let Some(w) = guard.as_ref() {
            w.request_idr();
        }
    }
}

#[no_mangle]
pub extern "C" fn nx18_ray_get_stream_stats_json() -> *mut c_char {
    let srt = stream_rt();
    let st = srt
        .worker
        .lock()
        .ok()
        .and_then(|g| g.as_ref().map(|s| s.stats()))
        .unwrap_or_default();
    let err = srt.error.lock().ok().and_then(|g| g.clone());
    let mut val = serde_json::to_value(&st).unwrap_or_else(|_| serde_json::json!({}));
    if let Some(obj) = val.as_object_mut() {
        obj.insert(
            "error".to_string(),
            err.map(serde_json::Value::String)
                .unwrap_or(serde_json::Value::Null),
        );
    }
    into_cstr(&val.to_string())
}

#[no_mangle]
pub extern "C" fn nx18_ray_stop_stream_session() -> *mut c_char {
    let srt = stream_rt();
    if let Ok(mut ds) = srt.decode_sink.lock() {
        *ds = None;
    }
    if let Ok(mut wg) = srt.worker.lock() {
        if let Some(mut old) = wg.take() {
            old.stop();
        }
    }
    if let Ok(mut vq) = srt.video_q.lock() {
        vq.clear();
    }
    if let Ok(mut aq) = srt.audio_pcm_q.lock() {
        aq.clear();
    }
    if let Ok(mut hq) = srt.haptics_q.lock() {
        hq.clear();
    }
    if let Ok(mut eg) = srt.error.lock() {
        *eg = None;
    }
    let player = srt
        .active_assigned_player
        .lock()
        .map(|mut g| {
            let p = *g;
            *g = 0;
            p
        })
        .unwrap_or(0);
    let code = srt.active_join_code.lock().ok().and_then(|mut g| g.take());
    let ep = srt
        .active_gameshare_endpoint
        .lock()
        .ok()
        .and_then(|mut g| g.take());
    let action = with_core(|c| {
        c.social.presence = FriendPresence::Online;
        c.social.active_title_id = None;
        c.social.active_game_name = None;
        if let (Some((host, port)), Some(jc)) = (ep, code) {
            (Some((host, port, jc, player)), None)
        } else {
            (None, c.mac_client.clone())
        }
    });
    if let Some((gs_leave, mac_cli)) = action {
        if let Some((host, port, jc, player)) = gs_leave {
            let _ = beam_client::leave_gameshare(&host, port, &jc, player);
        } else if let Some(c) = mac_cli {
            let _ = c.stop_stream();
        }
    }
    into_cstr(&json_ok(serde_json::json!({ "stopped": true })))
}

#[no_mangle]
pub extern "C" fn nx18_ray_inspect_nx_json(nx_path: *const c_char) -> *mut c_char {
    let p = PathBuf::from(read_cstr(nx_path));
    let out = match builder::verify_nx_integrity(&p) {
        Ok(r) => json_ok(serde_json::to_value(r).unwrap_or_default()),
        Err(e) => json_err(format!("{e:#}")),
    };
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_build_virtual_cart_json(spec_json: *const c_char) -> *mut c_char {
    #[derive(serde::Deserialize)]
    struct BuildReq {
        base_path: String,
        out_nx_path: String,
        #[serde(default)]
        update_paths: Option<Vec<String>>,
        #[serde(default)]
        dlc_paths: Option<Vec<String>>,
        prod_keys_path: Option<String>,
        playable_mode: Option<bool>,
        compress_zstd: Option<bool>,
    }
    let raw = read_cstr(spec_json);
    let Ok(req) = serde_json::from_str::<BuildReq>(&raw) else {
        return into_cstr(&json_err("Invalid build spec JSON"));
    };
    let out_path_buf = PathBuf::from(&req.out_nx_path);
    let prog = with_core(|c| Arc::clone(&c.build_progress));
    if let Some(p) = &prog {
        if let Ok(mut g) = p.lock() {
            g.begin(out_path_buf.clone(), "Starting build…");
        }
    }
    let prog_cb = prog.clone();
    let res = builder::build_virtual_cart(
        &BuildJob {
            base_path: PathBuf::from(req.base_path),
            update_paths: req
                .update_paths
                .unwrap_or_default()
                .into_iter()
                .map(PathBuf::from)
                .collect(),
            dlc_paths: req
                .dlc_paths
                .unwrap_or_default()
                .into_iter()
                .map(PathBuf::from)
                .collect(),
            title_id: None,
            program_index: None,
            prod_keys_path: req.prod_keys_path.map(PathBuf::from),
            out_nx_path: out_path_buf,
            mode: if req.playable_mode.unwrap_or(true) {
                BuildMode::PlayableCodeAndData
            } else {
                BuildMode::DataOnly
            },
            compress_zstd: req.compress_zstd.unwrap_or(true),
            extras: ExtraMediaSpec::default(),
        },
        move |step, f| {
            if let Some(p) = &prog_cb {
                if let Ok(mut g) = p.lock() {
                    g.update(step, f);
                }
            }
        },
    );
    let out = match res {
        Ok(rep) => {
            if let Some(p) = &prog {
                if let Ok(mut g) = p.lock() {
                    g.finish(1.0, "Done".to_string());
                }
            }
            json_ok(serde_json::to_value(rep).unwrap_or_default())
        }
        Err(e) => {
            if let Some(p) = &prog {
                if let Ok(mut g) = p.lock() {
                    g.finish(0.0, format!("Error: {e:#}"));
                }
            }
            json_err(format!("{e:#}"))
        }
    };
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_get_build_progress_json() -> *mut c_char {
    let out = with_core(|c| {
        let state = c
            .build_progress
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        let elapsed_secs = state
            .started_at
            .map(|t| t.elapsed().as_secs_f64())
            .unwrap_or(0.0);
        let eta_secs = if state.active && elapsed_secs >= 4.0 && state.frac >= 0.04 && state.frac < 0.985 {
            let proj = elapsed_secs * (1.0 - state.frac as f64) / (state.frac as f64);
            (proj.is_finite() && proj >= 1.0 && proj < 6.0 * 3600.0).then_some(proj)
        } else {
            None
        };
        let out_bytes = if state.active {
            state.probe_disk_bytes()
        } else {
            0
        };
        serde_json::json!({
            "active": state.active,
            "fraction": state.frac,
            "step": state.step,
            "elapsed_secs": elapsed_secs,
            "eta_secs": eta_secs,
            "out_bytes": out_bytes,
            "log": state.log,
        })
        .to_string()
    })
    .unwrap_or_else(|| "{}".to_string());
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_start_local_cart_server(
    cart_dir: *const c_char,
    port: u16,
) -> *mut c_char {
    let dir = PathBuf::from(read_cstr(cart_dir));
    let out = with_core(|c| {
        if let Some(mut old) = c.local_server.take() {
            old.stop();
        }
        match beam_server::start_server(dir, port) {
            Ok(h) => {
                let info = serde_json::json!({
                    "running": true,
                    "ip": h.local_ip,
                    "port": h.port,
                    "pairing_code": h.pairing_code(),
                    "game_count": h.game_count(),
                });
                c.local_server = Some(h);
                json_ok(info)
            }
            Err(e) => json_err(format!("{e:#}")),
        }
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    into_cstr(&out)
}

#[no_mangle]
pub extern "C" fn nx18_ray_stop_local_cart_server() -> *mut c_char {
    let _ = with_core(|c| {
        if let Some(mut old) = c.local_server.take() {
            old.stop();
        }
    });
    into_cstr(&json_ok(serde_json::json!({ "running": false })))
}

#[no_mangle]
pub extern "C" fn nx18_ray_get_tester_report_json(
    codec_summary: *const c_char,
    extra_notes: *const c_char,
    log_tail: *const c_char,
) -> *mut c_char {
    let codec = read_cstr(codec_summary);
    let notes = read_cstr(extra_notes);
    let log = read_cstr(log_tail);
    let report = tester_report::build_discord_report(
        "ios",
        env!("CARGO_PKG_VERSION"),
        &codec,
        &notes,
        &log,
    );
    let char_count = report.chars().count();
    into_cstr(&json_ok(serde_json::json!({
        "report": report,
        "char_count": char_count,
    })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn video_config_payload_roundtrips_header_and_param_sets() {
        let vc = VideoConfig {
            codec: stream_proto::CODEC_HEVC,
            width: 1920,
            height: 1080,
            fps: 60,
            flags: 0x06,
            param_sets: vec![vec![0x40, 0x01], vec![0x42, 0x01, 0x02]],
        };
        let encoded = encode_video_config_payload(&vc);
        assert_eq!(encoded[0], 0x06);
        assert_eq!(u16::from_le_bytes([encoded[1], encoded[2]]), 1920);
        assert_eq!(u16::from_le_bytes([encoded[3], encoded[4]]), 1080);
        assert_eq!(u16::from_le_bytes([encoded[5], encoded[6]]), 60);
        assert_eq!(encoded[7], 2);
        assert_eq!(u16::from_le_bytes([encoded[8], encoded[9]]), 2);
        assert_eq!(&encoded[10..12], &[0x40, 0x01]);
        assert_eq!(u16::from_le_bytes([encoded[12], encoded[13]]), 3);
        assert_eq!(&encoded[14..17], &[0x42, 0x01, 0x02]);
    }

    #[test]
    fn opus_decoder_initializes_for_ios_pcm_bridge() {
        let dec = OpusDecoder::new(48_000, 2);
        assert!(dec.is_ok());
    }

    #[test]
    fn c_abi_init_and_profile_json_roundtrip() {
        let tmp = std::env::temp_dir().join("nx18_ray_ffi_test");
        let _ = std::fs::create_dir_all(&tmp);
        let cdir = CString::new(tmp.to_string_lossy().as_ref()).unwrap();
        let init_ptr = nx18_ray_init(cdir.as_ptr());
        let init_str = read_cstr(init_ptr);
        unsafe { nx18_ray_string_free(init_ptr) };
        assert!(init_str.contains("\"ok\":true"), "{init_str}");

        let prof_ptr = nx18_ray_get_profile_json();
        let prof_str = read_cstr(prof_ptr);
        unsafe { nx18_ray_string_free(prof_ptr) };
        assert!(prof_str.contains("\"friend_code\":\"NX-"), "{prof_str}");
    }
}
