//! Android JNI bridge (`org.nx18.ray.RayBridge`) exposing `nx18-ray-core`:
//! - Profile & Friends (Linked Mac sync + Standalone Friend Code + E2EE chat + relay)
//! - Mac Beam pairing, LAN/WAN failover, game shelf & artwork
//! - Dual UDP / WAN-tunnel Beam Stream v1 session worker with thread-safe queues
//! - Virtual Cart builder/tools & embedded LAN Beam Link server

use jni::objects::{JByteArray, JByteBuffer, JClass, JFloatArray, JString};
use jni::sys::{jboolean, jbyteArray, jint, jlong, jstring};
use jni::JNIEnv;
use nx18_ray_core::beam_client::{self, MacBeamClient, PairedMacConfig};
use nx18_ray_core::beam_server::{self, BeamLinkHandle};
use nx18_ray_core::builder::{self, BuildJob, BuildMode, ExtraMediaSpec};
use nx18_ray_core::profile::Nx18Profile;
use nx18_ray_core::social::{build_friend_link, FriendPresence, SocialService};
use nx18_ray_core::stream_conn::{StreamEvent, StreamSessionConfig, StreamWorker};
use nx18_ray_core::stream_proto::{self, InputPacket, TouchPoint};
mod aaudio_out;
use aaudio_out::NativeAAudio;
use nx18_ray_core::tester_report;
use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::Duration;

struct QueuedVideo {
    codec: u8,
    /// bits 0..1: 0 = delta frame, 1 = keyframe, 2 = codec config CSD (Annex-B SPS/PPS/VPS).
    /// bit 2 (0x04): 1 when 10-bit bitstream.
    /// bit 3 (0x08): 1 when HDR10 (BT.2020 PQ).
    flags: u8,
    pts_us: u32,
    data: Vec<u8>,
}

const VFLAG_10BIT: u8 = 0x04;
const VFLAG_HDR10: u8 = 0x08;

struct QueuedAudio {
    is_pcm: bool,
    pts_us: u32,
    data: Vec<u8>,
}

struct StreamRuntime {
    worker: Mutex<Option<StreamWorker>>,
    decode_sink: Mutex<Option<Arc<dyn Fn(u64) + Send + Sync>>>,
    idr_sink: Arc<Mutex<Option<Arc<dyn Fn() + Send + Sync>>>>,
    video_q: Arc<Mutex<VecDeque<QueuedVideo>>>,
    video_cv: Arc<Condvar>,
    audio_q: Arc<Mutex<VecDeque<QueuedAudio>>>,
    aaudio: Arc<Mutex<Option<NativeAAudio>>>,
    audio_paused: Arc<AtomicBool>,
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
            idr_sink: Arc::new(Mutex::new(None)),
            video_q: Arc::new(Mutex::new(VecDeque::with_capacity(48))),
            video_cv: Arc::new(Condvar::new()),
            audio_q: Arc::new(Mutex::new(VecDeque::with_capacity(32))),
            aaudio: Arc::new(Mutex::new(None)),
            audio_paused: Arc::new(AtomicBool::new(false)),
            haptics_q: Arc::new(Mutex::new(VecDeque::with_capacity(8))),
            error: Arc::new(Mutex::new(None)),
            active_assigned_player: Mutex::new(0),
            active_join_code: Mutex::new(None),
            active_gameshare_endpoint: Mutex::new(None),
        }
    }
}

struct CoreRuntime {
    data_dir: PathBuf,
    profile: Nx18Profile,
    social: SocialService,
    mac_client: Option<Arc<MacBeamClient>>,
    local_server: Option<BeamLinkHandle>,
    build_progress: Arc<Mutex<(bool, f32, String)>>,
}

static CORE: OnceLock<Mutex<CoreRuntime>> = OnceLock::new();
static STREAM: OnceLock<StreamRuntime> = OnceLock::new();

fn stream_rt() -> &'static StreamRuntime {
    STREAM.get_or_init(StreamRuntime::new)
}

fn push_video_bounded(q: &mut VecDeque<QueuedVideo>, item: QueuedVideo) -> bool {
    let mut dropped_frame = false;
    while q.len() >= 48 {
        if let Some(pos) = q.iter().position(|x| (x.flags & 0x03) == 0) {
            q.remove(pos);
            dropped_frame = true;
        } else if let Some(pos) = q.iter().position(|x| (x.flags & 0x03) != 2) {
            q.remove(pos);
            dropped_frame = true;
        } else {
            q.pop_front();
        }
    }
    q.push_back(item);
    dropped_frame
}

fn with_core<T>(f: impl FnOnce(&mut CoreRuntime) -> T) -> Option<T> {
    let mtx = CORE.get()?;
    let mut guard = mtx.lock().ok()?;
    Some(f(&mut guard))
}

fn jstr(env: &mut JNIEnv, s: &str) -> jstring {
    env.new_string(s)
        .map(|js| js.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

fn read_jstr(env: &mut JNIEnv, s: &JString) -> String {
    match env.get_string(s) {
        Ok(g) => g.into(),
        Err(_) => {
            if env.exception_check().unwrap_or(false) {
                let _ = env.exception_clear();
            }
            String::new()
        }
    }
}

fn json_ok(val: serde_json::Value) -> String {
    serde_json::json!({ "ok": true, "data": val }).to_string()
}

fn json_err(msg: impl ToString) -> String {
    serde_json::json!({ "ok": false, "error": msg.to_string() }).to_string()
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_initCore(
    mut env: JNIEnv,
    _cls: JClass,
    files_dir: JString,
) -> jstring {
    let dir_str = read_jstr(&mut env, &files_dir);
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
            build_progress: Arc::new(Mutex::new((false, 0.0, String::new()))),
        })
    });
    jstr(&mut env, &json_ok(serde_json::json!({ "initialized": true })))
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_getProfileJson(
    mut env: JNIEnv,
    _cls: JClass,
) -> jstring {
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
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_setProfileName(
    mut env: JNIEnv,
    _cls: JClass,
    name: JString,
) -> jstring {
    let raw = read_jstr(&mut env, &name);
    let out = with_core(|c| match c.profile.set_name(&raw) {
        Ok(()) => {
            let _ = c.profile.save(&c.data_dir);
            json_ok(serde_json::json!({ "name": c.profile.name }))
        }
        Err(e) => json_err(e),
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_setProfileAvatar(
    mut env: JNIEnv,
    _cls: JClass,
    bytes: JByteArray,
) -> jstring {
    let raw = env.convert_byte_array(bytes).unwrap_or_default();
    let out = with_core(|c| match c.profile.set_picture_bytes(&raw) {
        Ok(()) => {
            let _ = c.profile.save(&c.data_dir);
            json_ok(serde_json::json!({ "updated": true }))
        }
        Err(e) => json_err(e),
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_pairWithMac(
    mut env: JNIEnv,
    _cls: JClass,
    host: JString,
    port: jint,
    code: JString,
    device_name: JString,
) -> jstring {
    let h = read_jstr(&mut env, &host);
    let cd = read_jstr(&mut env, &code);
    let dev = read_jstr(&mut env, &device_name);
    let res = beam_client::pair_with_mac(&h, port as u16, &cd, &dev);
    let out = match res {
        Ok(cfg) => {
            with_core(|c| {
                let _ = cfg.save(&c.data_dir);
                let name = cfg.mac_name.clone();
                let has_remote = cfg.has_remote();
                c.mac_client = Some(Arc::new(MacBeamClient::new(cfg)));
                json_ok(serde_json::json!({ "mac_name": name, "has_remote": has_remote }))
            })
            .unwrap_or_else(|| json_err("Core not initialized"))
        }
        Err(e) => json_err(format!("{e:#}")),
    };
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_getMacStatusJson(
    mut env: JNIEnv,
    _cls: JClass,
) -> jstring {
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
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_unpairMac(
    mut env: JNIEnv,
    _cls: JClass,
) -> jstring {
    let out = with_core(|c| {
        PairedMacConfig::clear(&c.data_dir);
        c.mac_client = None;
        json_ok(serde_json::json!({ "paired": false }))
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_listMacGamesJson(
    mut env: JNIEnv,
    _cls: JClass,
) -> jstring {
    let cli = with_core(|c| c.mac_client.clone()).flatten();
    let out = match cli {
        Some(c) => match c.list_games() {
            Ok(games) => json_ok(serde_json::to_value(games).unwrap_or_default()),
            Err(e) => json_err(format!("{e:#}")),
        },
        None => json_err("Not paired with a Mac running NX 18 Beam."),
    };
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_fetchMacGameArt(
    mut env: JNIEnv,
    _cls: JClass,
    title_id: JString,
) -> jbyteArray {
    let tid = read_jstr(&mut env, &title_id);
    let cli = with_core(|c| c.mac_client.clone()).flatten();
    let bytes = cli
        .and_then(|c| c.fetch_game_art(&tid).ok())
        .unwrap_or_default();
    env.byte_array_from_slice(&bytes)
        .map(|a| a.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_fetchMacGameLogo(
    mut env: JNIEnv,
    _cls: JClass,
    title_id: JString,
) -> jbyteArray {
    let tid = read_jstr(&mut env, &title_id);
    let cli = with_core(|c| c.mac_client.clone()).flatten();
    let bytes = cli
        .and_then(|c| c.fetch_game_logo(&tid).ok())
        .unwrap_or_default();
    env.byte_array_from_slice(&bytes)
        .map(|a| a.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_syncProfileWithMac(
    mut env: JNIEnv,
    _cls: JClass,
) -> jstring {
    let cli = with_core(|c| c.mac_client.clone()).flatten();
    let Some(cli) = cli else {
        return jstr(&mut env, &json_err("Pair with your Mac first."));
    };
    let out = match cli.pull_social_sync() {
        Ok(sync) => with_core(|c| {
            let _ = c.social.apply_mac_sync(sync.key_bundle, &sync.social_state, Some(&sync.relay_url));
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
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_resetStandaloneIdentity(
    mut env: JNIEnv,
    _cls: JClass,
) -> jstring {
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
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_getFriendsSnapshotJson(
    mut env: JNIEnv,
    _cls: JClass,
) -> jstring {
    let out = with_core(|c| json_ok(serde_json::to_value(&c.social.state).unwrap_or_default()))
        .unwrap_or_else(|| json_err("Core not initialized"));
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_refreshSocialNow(
    mut env: JNIEnv,
    _cls: JClass,
) -> jstring {
    let out = with_core(|c| match c.social.refresh_from_relay(&c.profile.name) {
        Ok(msg) => json_ok(serde_json::json!({ "message": msg })),
        Err(e) => json_err(format!("{e:#}")),
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_addFriend(
    mut env: JNIEnv,
    _cls: JClass,
    code_or_link: JString,
) -> jstring {
    let raw = read_jstr(&mut env, &code_or_link);
    let out = with_core(|c| match c.social.add_friend(&c.profile.name, &raw) {
        Ok(rec) => json_ok(serde_json::to_value(rec).unwrap_or_default()),
        Err(e) => json_err(format!("{e:#}")),
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_acceptFriend(
    mut env: JNIEnv,
    _cls: JClass,
    code: JString,
) -> jstring {
    let raw = read_jstr(&mut env, &code);
    let out = with_core(|c| match c.social.accept_friend(&c.profile.name, &raw) {
        Ok(()) => json_ok(serde_json::json!({ "accepted": true })),
        Err(e) => json_err(format!("{e:#}")),
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_sendChatMessage(
    mut env: JNIEnv,
    _cls: JClass,
    friend_code: JString,
    text: JString,
) -> jstring {
    let fc = read_jstr(&mut env, &friend_code);
    let txt = read_jstr(&mut env, &text);
    let out = with_core(|c| match c.social.send_text_message(&c.profile.name, &fc, &txt) {
        Ok(msg) => json_ok(serde_json::to_value(msg).unwrap_or_default()),
        Err(e) => json_err(format!("{e:#}")),
    })
    .unwrap_or_else(|| json_err("Core not initialized"));
    jstr(&mut env, &out)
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
    if let Ok(mut idrs) = srt.idr_sink.lock() {
        *idrs = None;
    }
    if let Ok(mut vq) = srt.video_q.lock() { vq.clear(); }
    srt.video_cv.notify_all();
    if let Ok(mut aq) = srt.audio_q.lock() { aq.clear(); }
    if let Ok(mut hq) = srt.haptics_q.lock() { hq.clear(); }
    if let Ok(mut eg) = srt.error.lock() { *eg = None; }

    let assigned_player = resp.assigned_player.unwrap_or(0);
    let join_code = resp.join_code.clone();
    let vq = Arc::clone(&srt.video_q);
    let vcv = Arc::clone(&srt.video_cv);
    let idr_sink = Arc::clone(&srt.idr_sink);
    let aq = Arc::clone(&srt.audio_q);
    let aa_inst = NativeAAudio::start();
    if let Ok(mut g) = srt.aaudio.lock() {
        *g = aa_inst;
    }
    srt.audio_paused.store(false, Ordering::Release);
    let aa = Arc::clone(&srt.aaudio);
    let audio_paused = Arc::clone(&srt.audio_paused);
    let hq = Arc::clone(&srt.haptics_q);
    let err_slot = Arc::clone(&srt.error);
    let cfg = StreamSessionConfig {
        host: resp.connect_host.clone(),
        udp_port: resp.udp_port,
        session_key_hex: resp.session_key_hex.clone(),
        initial_fps: resp.fps,
        tunnel_host: if resp.used_remote_tunnel {
            Some("127.0.0.1".to_string())
        } else if resp.tunnel_path.is_some() && resp.tunnel_port.is_some() {
            Some(resp.connect_host.clone())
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
            let csd = vc.to_annex_b_csd();
            if !csd.is_empty() {
                let mut flags = 2u8;
                if vc.is_10bit() { flags |= VFLAG_10BIT; }
                if vc.is_hdr() { flags |= VFLAG_HDR10; }
                let dropped = if let Ok(mut q) = vq.lock() {
                    let d = push_video_bounded(
                        &mut q,
                        QueuedVideo { codec: vc.codec, flags, pts_us: 0, data: csd },
                    );
                    vcv.notify_all();
                    d
                } else {
                    false
                };
                if dropped {
                    if let Some(cb) = idr_sink.lock().ok().and_then(|g| g.clone()) {
                        cb();
                    }
                }
            }
        }
        StreamEvent::VideoFrame { config, frame } => {
            let codec_id = config.as_ref().map(|x| x.codec).unwrap_or(stream_proto::CODEC_H264);
            let mut flags = if frame.is_keyframe { 1u8 } else { 0u8 };
            if let Some(vc) = config.as_ref() {
                if vc.is_10bit() { flags |= VFLAG_10BIT; }
                if vc.is_hdr() { flags |= VFLAG_HDR10; }
            }
            let data = if codec_id == stream_proto::CODEC_AV1 {
                frame.data
            } else {
                let csd = if frame.is_keyframe { config.as_ref().map(|x| x.to_annex_b_csd()) } else { None };
                stream_proto::avcc_frame_to_annex_b(&frame.data, csd.as_deref())
            };
            let dropped = if let Ok(mut q) = vq.lock() {
                let d = push_video_bounded(
                    &mut q,
                    QueuedVideo {
                        codec: codec_id,
                        flags,
                        pts_us: frame.pts_us,
                        data,
                    },
                );
                vcv.notify_all();
                d
            } else {
                false
            };
            if dropped {
                if let Some(cb) = idr_sink.lock().ok().and_then(|g| g.clone()) {
                    cb();
                }
            }
        }
        StreamEvent::Audio(ap) => {
            if audio_paused.load(Ordering::Acquire) {
                return;
            }
            let handled_native = aa
                .lock()
                .ok()
                .and_then(|g| {
                    g.as_ref().filter(|a| a.is_active()).map(|a| {
                        a.push_opus_or_pcm(ap.is_pcm, &ap.data);
                    })
                })
                .is_some();
            if !handled_native {
                if let Ok(mut q) = aq.lock() {
                    while q.len() > 64 {
                        q.pop_front();
                    }
                    q.push_back(QueuedAudio {
                        is_pcm: ap.is_pcm,
                        pts_us: ap.pts_us,
                        data: ap.data,
                    });
                }
            }
        }
        StreamEvent::Haptics(hp) => {
            if hp.player == assigned_player {
                if let Ok(mut q) = hq.lock() {
                    if q.len() > 8 { q.pop_front(); }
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
            if let Ok(mut idrs) = srt.idr_sink.lock() {
                *idrs = Some(Arc::new(|| {
                    if let Ok(guard) = stream_rt().worker.try_lock() {
                        if let Some(w) = guard.as_ref() {
                            w.request_idr();
                        }
                    }
                }));
            }
            if let Ok(mut wg) = srt.worker.lock() {
                *wg = Some(worker);
            }
            srt.video_cv.notify_all();
            if let Ok(mut p) = srt.active_assigned_player.lock() { *p = assigned_player; }
            if let Ok(mut jc) = srt.active_join_code.lock() { *jc = join_code; }
            if let Ok(mut ep) = srt.active_gameshare_endpoint.lock() { *ep = gameshare_endpoint; }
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
pub extern "system" fn Java_org_nx18_ray_RayBridge_joinGameShareParty(
    mut env: JNIEnv,
    _cls: JClass,
    host: JString,
    port: jint,
    join_code: JString,
    device_name: JString,
) -> jstring {
    let h = read_jstr(&mut env, &host);
    let jc = read_jstr(&mut env, &join_code);
    let dev = read_jstr(&mut env, &device_name);
    let resp = match beam_client::join_gameshare(&h, port as u16, &jc, &dev) {
        Ok(r) => r,
        Err(e) => return jstr(&mut env, &json_err(format!("{e:#}"))),
    };
    let out = start_stream_worker(resp, Some((h, port as u16)));
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_getSanitizedTesterReportJson(
    mut env: JNIEnv,
    _cls: JClass,
    codec_summary: JString,
    extra_notes: JString,
    log_tail: JString,
) -> jstring {
    let codec = read_jstr(&mut env, &codec_summary);
    let notes = read_jstr(&mut env, &extra_notes);
    let log = read_jstr(&mut env, &log_tail);
    let report = tester_report::build_discord_report(
        "android",
        env!("CARGO_PKG_VERSION"),
        &codec,
        &notes,
        &log,
    );
    let char_count = report.chars().count();
    jstr(
        &mut env,
        &json_ok(serde_json::json!({
            "report": report,
            "char_count": char_count,
        })),
    )
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_startStreamSession(
    mut env: JNIEnv,
    _cls: JClass,
    title_id: JString,
    width: jint,
    height: jint,
    fps: jint,
    bitrate_kbps: jint,
    codec: JString,
    hdr: jint,
    mute_mac: jint,
) -> jstring {
    let tid = read_jstr(&mut env, &title_id);
    let cod = read_jstr(&mut env, &codec);
    let cli = with_core(|c| c.mac_client.clone()).flatten();
    let Some(cli) = cli else {
        return jstr(&mut env, &json_err("Pair with a Mac first."));
    };
    let resp = match cli.start_stream(
        &tid,
        width as u16,
        height as u16,
        fps as u16,
        bitrate_kbps as u32,
        &cod,
        hdr != 0,
        mute_mac != 0,
    ) {
        Ok(r) => r,
        Err(e) => return jstr(&mut env, &json_err(format!("{e:#}"))),
    };

    let out = start_stream_worker(resp, None);
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_pollVideoFrame(
    env: JNIEnv,
    _cls: JClass,
) -> jbyteArray {
    // Wire format: [codec:u8][flags:u8][pts_us:u32_le][bytes...]
    // flags: bits 0..1: 0 = delta frame, 1 = keyframe, 2 = codec config CSD; bit 2 = 10-bit; bit 3 = HDR10
    let item = stream_rt().video_q.lock().ok().and_then(|mut q| q.pop_front());
    let Some(v) = item else {
        return std::ptr::null_mut();
    };
    let mut out = Vec::with_capacity(6 + v.data.len());
    out.push(v.codec);
    out.push(v.flags);
    out.extend_from_slice(&v.pts_us.to_le_bytes());
    out.extend_from_slice(&v.data);
    env.byte_array_from_slice(&out)
        .map(|a| a.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_waitVideoFrameInto(
    env: JNIEnv,
    _cls: JClass,
    direct_buf: JByteBuffer,
    timeout_ms: jint,
) -> jint {
    let Ok(ptr) = env.get_direct_buffer_address(&direct_buf) else {
        return 0;
    };
    let Ok(cap) = env.get_direct_buffer_capacity(&direct_buf) else {
        return 0;
    };
    if ptr.is_null() || cap < 6 {
        return 0;
    }
    let srt = stream_rt();
    let timeout = Duration::from_millis(timeout_ms.clamp(0, 250) as u64);
    let mut guard = match srt.video_q.lock() {
        Ok(g) => g,
        Err(_) => return 0,
    };
    if guard.is_empty() && !timeout.is_zero() {
        if let Ok((g, _)) = srt.video_cv.wait_timeout(guard, timeout) {
            guard = g;
        } else {
            return 0;
        }
    }
    let Some(front) = guard.front() else {
        return 0;
    };
    let needed = 6 + front.data.len();
    if needed > cap {
        return -(needed.min(i32::MAX as usize) as jint);
    }
    let Some(v) = guard.pop_front() else {
        return 0;
    };
    drop(guard);
    unsafe {
        let dst = std::slice::from_raw_parts_mut(ptr, needed);
        dst[0] = v.codec;
        dst[1] = v.flags;
        dst[2..6].copy_from_slice(&v.pts_us.to_le_bytes());
        dst[6..needed].copy_from_slice(&v.data);
    }
    needed as jint
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_getVideoQueueDepth(
    _env: JNIEnv,
    _cls: JClass,
) -> jint {
    stream_rt()
        .video_q
        .lock()
        .map(|q| q.len() as jint)
        .unwrap_or(0)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_wakeVideoWaiters(
    _env: JNIEnv,
    _cls: JClass,
) {
    stream_rt().video_cv.notify_all();
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_isNativeAAudioActive(
    _env: JNIEnv,
    _cls: JClass,
) -> jboolean {
    let active = stream_rt()
        .aaudio
        .lock()
        .ok()
        .and_then(|g| g.as_ref().map(|a| a.is_active()))
        .unwrap_or(false);
    if active { 1 } else { 0 }
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_setNativeAudioActive(
    _env: JNIEnv,
    _cls: JClass,
    active: jboolean,
) -> jboolean {
    let srt = stream_rt();
    if active == 0 {
        srt.audio_paused.store(true, Ordering::Release);
        if let Ok(mut g) = srt.aaudio.lock() {
            *g = None;
        }
        if let Ok(mut aq) = srt.audio_q.lock() {
            aq.clear();
        }
        return 0;
    }
    srt.audio_paused.store(false, Ordering::Release);
    if let Ok(mut g) = srt.aaudio.lock() {
        if g.as_ref().map(|a| a.is_active()).unwrap_or(false) {
            return 1;
        }
        *g = NativeAAudio::start();
        if g.as_ref().map(|a| a.is_active()).unwrap_or(false) {
            return 1;
        }
    }
    0
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_requestIdr(
    _env: JNIEnv,
    _cls: JClass,
) {
    if let Ok(guard) = stream_rt().worker.lock() {
        if let Some(st) = guard.as_ref() {
            st.request_idr();
        }
    }
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_pollAudioPacket(
    env: JNIEnv,
    _cls: JClass,
) -> jbyteArray {
    // Wire format: [is_pcm:u8][pts_us:u32_le][bytes...]
    let item = stream_rt().audio_q.lock().ok().and_then(|mut q| q.pop_front());
    let Some(a) = item else {
        return std::ptr::null_mut();
    };
    let mut out = Vec::with_capacity(5 + a.data.len());
    out.push(if a.is_pcm { 1 } else { 0 });
    out.extend_from_slice(&a.pts_us.to_le_bytes());
    out.extend_from_slice(&a.data);
    env.byte_array_from_slice(&out)
        .map(|a| a.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_pollHapticsJson(
    mut env: JNIEnv,
    _cls: JClass,
) -> jstring {
    let item = stream_rt().haptics_q.lock().ok().and_then(|mut q| q.pop_front());
    match item {
        Some(hp) => jstr(&mut env, &serde_json::to_string(&hp).unwrap_or_default()),
        None => std::ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_sendInputState(
    env: JNIEnv,
    _cls: JClass,
    buttons: jlong,
    lx: jint,
    ly: jint,
    rx: jint,
    ry: jint,
    motion_floats: JFloatArray,
    touch_floats: JFloatArray,
) {
    let mut inp = InputPacket {
        buttons: buttons as u64,
        lx,
        ly,
        rx,
        ry,
        ..Default::default()
    };
    if !motion_floats.is_null() {
        let mut m = [0f32; 6];
        if env.get_float_array_region(&motion_floats, 0, &mut m).is_ok() {
            inp.has_motion = true;
            inp.acc = [m[0], m[1], m[2]];
            inp.rot = [m[3], m[4], m[5]];
        }
    }
    if !touch_floats.is_null() {
        if let Ok(len) = env.get_array_length(&touch_floats) {
            let n = (len as usize).min(12);
            if n >= 3 {
                let mut t = vec![0f32; n];
                if env.get_float_array_region(&touch_floats, 0, &mut t).is_ok() {
                    for chunk in t.chunks_exact(3).take(4) {
                        inp.touches.push(TouchPoint {
                            id: chunk[0] as u8,
                            x: chunk[1],
                            y: chunk[2],
                        });
                    }
                }
            }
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
pub extern "system" fn Java_org_nx18_ray_RayBridge_getStreamStatsJson(
    mut env: JNIEnv,
    _cls: JClass,
) -> jstring {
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
            err.map(serde_json::Value::String).unwrap_or(serde_json::Value::Null),
        );
    }
    let out = val.to_string();
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_noteFrameDecoded(
    _env: JNIEnv,
    _cls: JClass,
    decode_us: jlong,
) {
    let sink = stream_rt()
        .decode_sink
        .lock()
        .ok()
        .and_then(|g| g.clone());
    if let Some(cb) = sink {
        cb(decode_us.max(1) as u64);
    }
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_requestStreamIdr(
    _env: JNIEnv,
    _cls: JClass,
) {
    if let Ok(guard) = stream_rt().worker.lock() {
        if let Some(w) = guard.as_ref() {
            w.request_idr();
        }
    }
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_stopStreamSession(
    mut env: JNIEnv,
    _cls: JClass,
) -> jstring {
    let srt = stream_rt();
    if let Ok(mut ds) = srt.decode_sink.lock() {
        *ds = None;
    }
    if let Ok(mut idrs) = srt.idr_sink.lock() {
        *idrs = None;
    }
    srt.video_cv.notify_all();
    if let Ok(mut wg) = srt.worker.lock() {
        if let Some(mut old) = wg.take() {
            old.stop();
        }
    }
    srt.audio_paused.store(false, Ordering::Release);
    if let Ok(mut g) = srt.aaudio.lock() {
        *g = None;
    }
    if let Ok(mut vq) = srt.video_q.lock() { vq.clear(); }
    srt.video_cv.notify_all();
    if let Ok(mut aq) = srt.audio_q.lock() { aq.clear(); }
    if let Ok(mut hq) = srt.haptics_q.lock() { hq.clear(); }
    if let Ok(mut eg) = srt.error.lock() { *eg = None; }
    let player = srt.active_assigned_player.lock().map(|mut g| { let p = *g; *g = 0; p }).unwrap_or(0);
    let code = srt.active_join_code.lock().ok().and_then(|mut g| g.take());
    let ep = srt.active_gameshare_endpoint.lock().ok().and_then(|mut g| g.take());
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
    jstr(&mut env, &json_ok(serde_json::json!({ "stopped": true })))
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_inspectNxJson(
    mut env: JNIEnv,
    _cls: JClass,
    nx_path: JString,
) -> jstring {
    let p = PathBuf::from(read_jstr(&mut env, &nx_path));
    let out = match builder::verify_nx_integrity(&p) {
        Ok(r) => json_ok(serde_json::to_value(r).unwrap_or_default()),
        Err(e) => json_err(format!("{e:#}")),
    };
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_buildVirtualCartJson(
    mut env: JNIEnv,
    _cls: JClass,
    spec_json: JString,
) -> jstring {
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
    let raw = read_jstr(&mut env, &spec_json);
    let Ok(req) = serde_json::from_str::<BuildReq>(&raw) else {
        return jstr(&mut env, &json_err("Invalid build spec JSON"));
    };
    let prog = with_core(|c| Arc::clone(&c.build_progress));
    if let Some(p) = &prog {
        if let Ok(mut g) = p.lock() { *g = (true, 0.0, "Starting build…".to_string()); }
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
            out_nx_path: PathBuf::from(req.out_nx_path),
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
                    *g = (true, f, step.to_string());
                }
            }
        },
    );
    let out = match res {
        Ok(rep) => {
            if let Some(p) = &prog {
                if let Ok(mut g) = p.lock() { *g = (false, 1.0, "Done".to_string()); }
            }
            json_ok(serde_json::to_value(rep).unwrap_or_default())
        }
        Err(e) => {
            if let Some(p) = &prog {
                if let Ok(mut g) = p.lock() { *g = (false, 0.0, format!("Error: {e:#}")); }
            }
            json_err(format!("{e:#}"))
        }
    };
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_getBuildProgressJson(
    mut env: JNIEnv,
    _cls: JClass,
) -> jstring {
    let out = with_core(|c| {
        let (active, frac, step) = c
            .build_progress
            .lock()
            .map(|g| g.clone())
            .unwrap_or((false, 0.0, String::new()));
        serde_json::json!({ "active": active, "fraction": frac, "step": step }).to_string()
    })
    .unwrap_or_else(|| "{}".to_string());
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_startLocalCartServer(
    mut env: JNIEnv,
    _cls: JClass,
    cart_dir: JString,
    port: jint,
) -> jstring {
    let dir = PathBuf::from(read_jstr(&mut env, &cart_dir));
    let out = with_core(|c| {
        if let Some(mut old) = c.local_server.take() {
            old.stop();
        }
        match beam_server::start_server(dir, port as u16) {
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
    jstr(&mut env, &out)
}

#[no_mangle]
pub extern "system" fn Java_org_nx18_ray_RayBridge_stopLocalCartServer(
    mut env: JNIEnv,
    _cls: JClass,
) -> jstring {
    let _ = with_core(|c| {
        if let Some(mut old) = c.local_server.take() {
            old.stop();
        }
    });
    jstr(&mut env, &json_ok(serde_json::json!({ "running": false })))
}
