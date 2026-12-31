//! NX18 Ray Desktop GUI (`eframe` / `egui`) for Windows & Linux:
//! - Tab 1: Beam Stream client (AV1 preferred / HEVC 10-bit / HEVC / H.264, LAN UDP + WAN Remote Tunnel, gamepad + keyboard + touch)
//! - Tab 2: Virtual Carts & Tools (Build, Batch, Inspect, Enrich, Verify Integrity, FAT32 Split/Join)
//! - Tab 3: Beam Link Server (serve `.nx` carts to Mac/iPhone/iPad over LAN)
//! - Tab 4: Friends & Profile (linked Mac sync OR standalone identity, Friend Code, presence, E2EE chat)
//! - Tab 5: Settings (`prod.keys`, output folder, FFmpeg decoder status, relay URL, controls)

use crate::audio_out::AudioOutput;
use crate::settings::RaySettings;
use crate::video_dec::{self, DecodedRgbaFrame, VideoDecoder};
use eframe::egui;
use gilrs::{Axis, Button as GilButton, Gilrs};
use nx18_ios_core::nx_format::{EnrichNxResult, NxInspection};
use nx18_ray_core::beam_client::{
    self, MacBeamClient, PairedMacConfig, RemoteGame, SocialSyncPayload,
};
use nx18_ray_core::beam_server::{self, BeamLinkHandle};
use nx18_ray_core::builder::{
    self, BuildJob, BuildMode, BuildReport, DetectedGame, ExtraMediaSpec, IntegrityReport,
    DMSH_CHAIN,
};
use nx18_ray_core::profile::Nx18Profile;
use nx18_ray_core::social::{
    build_friend_link, normalize_relay_url, FriendPresence, FriendState, SocialService,
    SocialStateSnapshot, SocialTransportKind,
};
use nx18_ray_core::stream_conn::{StreamEvent, StreamSessionConfig, StreamStats, StreamWorker};
use nx18_ray_core::stream_proto::{InputPacket, TouchPoint, VideoConfig};
use nx18_ray_core::tester_report;
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Mutex};
use std::thread;

const RAY_LOGO_BYTES: &[u8] = include_bytes!("../../../assets/nx18-ray-logo.png");
const RAY_MARK_BYTES: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/nx18-ray-mark.png"));

const BG_OBSIDIAN: egui::Color32 = egui::Color32::from_rgb(11, 14, 20);
const BG_CARD: egui::Color32 = egui::Color32::from_rgb(19, 24, 35);
const BG_ELEVATED: egui::Color32 = egui::Color32::from_rgb(26, 33, 47);
const RAY_CYAN: egui::Color32 = egui::Color32::from_rgb(0, 200, 255);
const RAY_CORAL: egui::Color32 = egui::Color32::from_rgb(255, 75, 99);
const TEXT_MUTED: egui::Color32 = egui::Color32::from_rgb(148, 163, 184);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ActiveTab {
    Stream,
    Carts,
    Server,
    Social,
    Settings,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CartSubTab {
    Build,
    Batch,
    Inspect,
    Tools,
}

#[derive(Debug, Clone)]
enum QueueStatus {
    Pending,
    Building { step: String, frac: f32 },
    Done(BuildReport),
    Failed(String),
}

#[derive(Debug, Clone)]
struct QueueItem {
    label: String,
    job: BuildJob,
    status: QueueStatus,
}

enum WorkerMsg {
    ScanDone(Result<Vec<DetectedGame>, String>),
    BuildProgress { step: String, frac: f32 },
    BuildDone(Result<BuildReport, String>),
    BatchProgress { idx: usize, step: String, frac: f32 },
    BatchItemDone { idx: usize, result: Result<BuildReport, String> },
    BatchFinished,
    InspectDone(Result<NxInspection, String>),
    VerifyDone(Result<IntegrityReport, String>),
    EnrichDone(Result<EnrichNxResult, String>),
    ToolDone(Result<String, String>),
    PairDone(Result<PairedMacConfig, String>),
    MacGamesDone(Result<Vec<RemoteGame>, String>),
    MacArtDone { title_id: String, bytes: Vec<u8> },
    MacSocialSyncDone(Result<(String, SocialSyncPayload), String>),
    SocialOpDone(u64, Result<(SocialStateSnapshot, Option<String>, bool, bool), String>),
    StreamStartDone(Result<(String, nx18_ray_core::beam_client::StreamStartResponse), String>),
    GameShareJoinDone(Result<(String, u16, nx18_ray_core::beam_client::StreamStartResponse), String>),
    StreamFailed(String),
}

struct ActiveStream {
    title: String,
    worker: StreamWorker,
    frame_rx: Arc<Mutex<Option<DecodedRgbaFrame>>>,
    texture: Option<egui::TextureHandle>,
    stats: StreamStats,
    decode_ms: f32,
    assigned_player: u8,
    join_code: Option<String>,
    gameshare_endpoint: Option<(String, u16)>,
    show_hud: bool,
    show_stats: bool,
    touch_mode: bool,
    error: Option<String>,
    _audio: AudioOutput,
    gilrs: Option<Gilrs>,
}

pub struct RayApp {
    settings: RaySettings,
    data_dir: PathBuf,
    tab: ActiveTab,
    cart_tab: CartSubTab,
    has_ffmpeg: bool,

    logo_tex: Option<egui::TextureHandle>,
    avatar_tex: Option<egui::TextureHandle>,

    // Global status & async channel
    busy_label: Option<String>,
    busy_frac: f32,
    status_info: Option<String>,
    status_error: Option<String>,
    rx: Receiver<WorkerMsg>,
    tx: mpsc::Sender<WorkerMsg>,

    // Stream & Mac Beam Client state
    mac_client: Option<Arc<MacBeamClient>>,
    pair_host: String,
    pair_port: String,
    pair_code: String,
    gs_host: String,
    gs_port: String,
    gs_code: String,
    mac_games: Vec<RemoteGame>,
    mac_art_cache: HashMap<String, egui::TextureHandle>,
    active_stream: Option<ActiveStream>,

    // Virtual Carts & Tools state
    detected_games: Vec<DetectedGame>,
    selected_game_idx: usize,
    selected_update_idx: Option<usize>,
    selected_dlc_indices: HashSet<usize>,
    selected_program_index: Option<u32>,
    build_mode: BuildMode,
    compress_zstd: bool,
    out_path: String,
    last_report: Option<BuildReport>,
    queue: Vec<QueueItem>,
    batch_running: bool,
    inspect_path: Option<PathBuf>,
    inspection: Option<NxInspection>,
    integrity_report: Option<IntegrityReport>,
    enrich_updates: Vec<PathBuf>,
    enrich_dlcs: Vec<PathBuf>,
    last_enrich: Option<EnrichNxResult>,
    split_src: String,
    split_out_dir: String,
    join_first_part: String,
    join_out_file: String,

    // Local Beam Link server state
    server_dir: String,
    server_port: String,
    server_handle: Option<BeamLinkHandle>,

    // Profile & Social state
    profile: Nx18Profile,
    profile_name_edit: String,
    social: SocialService,
    social_op_gen: u64,
    add_friend_input: String,
    selected_friend_code: Option<String>,
    chat_draft: String,
}

impl RayApp {
    pub fn new(cc: &eframe::CreationContext<'_>, initial_target: Option<String>) -> Self {
        apply_ray_theme(&cc.egui_ctx);
        let settings = RaySettings::load();
        let data_dir = RaySettings::data_dir();
        let profile = Nx18Profile::load(&data_dir);
        let profile_name_edit = profile.name.clone();
        let social = SocialService::load(&data_dir, Some(&settings.social_relay_url));
        let mac_client = PairedMacConfig::load(&data_dir).map(|c| Arc::new(MacBeamClient::new(c)));
        let (tx, rx) = mpsc::channel();
        let has_ffmpeg = video_dec::ffmpeg_available();

        let logo_tex = load_texture_from_bytes(&cc.egui_ctx, "ray_logo", RAY_LOGO_BYTES);
        let avatar_tex = profile
            .picture_bytes()
            .and_then(|b| load_texture_from_bytes(&cc.egui_ctx, "ray_avatar", &b));

        let server_dir = settings.last_output_dir.clone().unwrap_or_default();
        let build_mode = if settings.default_playable_mode {
            BuildMode::PlayableCodeAndData
        } else {
            BuildMode::DataOnly
        };
        let compress_zstd = settings.default_compress_zstd;

        let mut app = Self {
            settings,
            data_dir,
            tab: ActiveTab::Stream,
            cart_tab: CartSubTab::Build,
            has_ffmpeg,
            logo_tex,
            avatar_tex,
            busy_label: None,
            busy_frac: 0.0,
            status_info: None,
            status_error: None,
            rx,
            tx,
            mac_client: mac_client.clone(),
            pair_host: String::new(),
            pair_port: "41818".to_string(),
            pair_code: String::new(),
            gs_host: String::new(),
            gs_port: "41818".to_string(),
            gs_code: String::new(),
            mac_games: Vec::new(),
            mac_art_cache: HashMap::new(),
            active_stream: None,
            detected_games: Vec::new(),
            selected_game_idx: 0,
            selected_update_idx: None,
            selected_dlc_indices: HashSet::new(),
            selected_program_index: None,
            build_mode,
            compress_zstd,
            out_path: String::new(),
            last_report: None,
            queue: Vec::new(),
            batch_running: false,
            inspect_path: None,
            inspection: None,
            integrity_report: None,
            enrich_updates: Vec::new(),
            enrich_dlcs: Vec::new(),
            last_enrich: None,
            split_src: String::new(),
            split_out_dir: String::new(),
            join_first_part: String::new(),
            join_out_file: String::new(),
            server_dir,
            server_port: "4818".to_string(),
            server_handle: None,
            profile,
            profile_name_edit,
            social,
            social_op_gen: 0,
            add_friend_input: String::new(),
            selected_friend_code: None,
            chat_draft: String::new(),
        };
        if let Some(target) = initial_target {
            let lower = target.to_ascii_lowercase();
            if lower.starts_with("nx18beam://friend") {
                app.tab = ActiveTab::Social;
                app.add_friend_input = target;
            } else if lower.ends_with(".nx") {
                let p = PathBuf::from(&target);
                app.tab = ActiveTab::Carts;
                app.cart_tab = CartSubTab::Inspect;
                app.inspect_path = Some(p.clone());
                if p.is_file() {
                    app.busy_label = Some("Inspecting .nx Virtual Cart…".to_string());
                    let tx = app.tx.clone();
                    let ctx_c = cc.egui_ctx.clone();
                    thread::spawn(move || {
                        let res = nx18_ios_core::nx_format::inspect_nx_archive_ex(&p, false)
                            .map_err(|e| format!("{e:#}"));
                        let _ = tx.send(WorkerMsg::InspectDone(res));
                        ctx_c.request_repaint();
                    });
                }
            }
        }
        if let Some(cli) = mac_client {
            app.refresh_mac_games(cli, cc.egui_ctx.clone());
        }
        app
    }

    fn refresh_mac_games(&self, cli: Arc<MacBeamClient>, ctx: egui::Context) {
        let tx = self.tx.clone();
        thread::spawn(move || {
            let res = cli.list_games().map_err(|e| format!("{e:#}"));
            let games_for_art = res.as_ref().ok().cloned().unwrap_or_default();
            let _ = tx.send(WorkerMsg::MacGamesDone(res));
            ctx.request_repaint();
            for g in games_for_art.into_iter().take(24) {
                if let Ok(bytes) = cli.fetch_game_art(&g.title_id) {
                    if !bytes.is_empty() {
                        let _ = tx.send(WorkerMsg::MacArtDone {
                            title_id: g.title_id.to_ascii_uppercase(),
                            bytes,
                        });
                        ctx.request_repaint();
                    }
                }
            }
        });
    }

    fn poll_messages(&mut self, ctx: &egui::Context) {
        while let Ok(msg) = self.rx.try_recv() {
            match msg {
                WorkerMsg::ScanDone(Ok(games)) => {
                    self.busy_label = None;
                    self.detected_games = games;
                    if !self.detected_games.is_empty() {
                        self.select_game(0);
                        self.status_info = Some(format!("Detected {} game(s).", self.detected_games.len()));
                    } else {
                        self.status_info = Some("No Switch packages found in selection.".to_string());
                    }
                }
                WorkerMsg::ScanDone(Err(e)) => {
                    self.busy_label = None;
                    self.status_error = Some(e);
                }
                WorkerMsg::BuildProgress { step, frac } => {
                    self.busy_label = Some(step);
                    self.busy_frac = frac;
                }
                WorkerMsg::BuildDone(Ok(rep)) => {
                    self.busy_label = None;
                    self.status_info = Some(format!("Built {} ({} bytes, N18C sealed).", rep.name, rep.archive_size));
                    self.last_report = Some(rep);
                }
                WorkerMsg::BuildDone(Err(e)) => {
                    self.busy_label = None;
                    self.status_error = Some(e);
                }
                WorkerMsg::BatchProgress { idx, step, frac } => {
                    if let Some(it) = self.queue.get_mut(idx) {
                        it.status = QueueStatus::Building { step, frac };
                    }
                }
                WorkerMsg::BatchItemDone { idx, result } => {
                    if let Some(it) = self.queue.get_mut(idx) {
                        it.status = match result {
                            Ok(r) => QueueStatus::Done(r),
                            Err(e) => QueueStatus::Failed(e),
                        };
                    }
                }
                WorkerMsg::BatchFinished => {
                    self.batch_running = false;
                    self.status_info = Some("Batch build queue finished.".to_string());
                }
                WorkerMsg::InspectDone(Ok(insp)) => {
                    self.busy_label = None;
                    self.inspection = Some(insp);
                }
                WorkerMsg::InspectDone(Err(e)) => {
                    self.busy_label = None;
                    self.status_error = Some(e);
                }
                WorkerMsg::VerifyDone(Ok(r)) => {
                    self.busy_label = None;
                    self.status_info = Some(r.summary.clone());
                    self.integrity_report = Some(r);
                }
                WorkerMsg::VerifyDone(Err(e)) => {
                    self.busy_label = None;
                    self.status_error = Some(e);
                }
                WorkerMsg::EnrichDone(Ok(r)) => {
                    self.busy_label = None;
                    self.status_info = Some("Virtual Cart enriched and re-sealed (N18C).".to_string());
                    self.enrich_updates.clear();
                    self.enrich_dlcs.clear();
                    self.last_enrich = Some(r);
                }
                WorkerMsg::EnrichDone(Err(e)) => {
                    self.busy_label = None;
                    self.status_error = Some(e);
                }
                WorkerMsg::ToolDone(Ok(m)) => {
                    self.busy_label = None;
                    self.status_info = Some(m);
                }
                WorkerMsg::ToolDone(Err(e)) => {
                    self.busy_label = None;
                    self.status_error = Some(e);
                }
                WorkerMsg::PairDone(Ok(cfg)) => {
                    self.busy_label = None;
                    let _ = cfg.save(&self.data_dir);
                    self.status_info = Some(format!(
                        "Paired with {} ({})",
                        cfg.mac_name,
                        if cfg.has_remote() { "LAN + WAN Remote Ready" } else { "LAN" }
                    ));
                    self.pair_code.clear();
                    let cli = Arc::new(MacBeamClient::new(cfg));
                    self.mac_client = Some(Arc::clone(&cli));
                    self.refresh_mac_games(cli, ctx.clone());
                }
                WorkerMsg::PairDone(Err(e)) => {
                    self.busy_label = None;
                    self.status_error = Some(e);
                }
                WorkerMsg::MacGamesDone(Ok(games)) => {
                    self.mac_games = games;
                }
                WorkerMsg::MacGamesDone(Err(e)) => {
                    self.status_error = Some(e);
                }
                WorkerMsg::MacArtDone { title_id, bytes } => {
                    if let Some(tex) = load_texture_from_bytes(ctx, &format!("art_{title_id}"), &bytes) {
                        self.mac_art_cache.insert(title_id, tex);
                    }
                }
                WorkerMsg::MacSocialSyncDone(Ok((mac_name, sync))) => {
                    self.busy_label = None;
                    let _ = self.social.apply_mac_sync(
                        sync.key_bundle,
                        &sync.social_state,
                        Some(&sync.relay_url),
                    );
                    self.profile.name = sync.profile_name;
                    self.profile_name_edit = self.profile.name.clone();
                    self.profile.picture_base64 = sync.profile_picture_base64.clone();
                    self.profile.linked_to_mac = true;
                    self.profile.linked_mac_name = Some(mac_name);
                    let _ = self.profile.save(&self.data_dir);
                    self.avatar_tex = self
                        .profile
                        .picture_bytes()
                        .and_then(|bytes| load_texture_from_bytes(ctx, "ray_avatar", &bytes));
                    self.status_info = Some(format!(
                        "Linked NX18 Profile & Friend Code ({}) from Mac.",
                        sync.friend_code
                    ));
                }
                WorkerMsg::MacSocialSyncDone(Err(e)) => {
                    self.busy_label = None;
                    self.status_error = Some(format!("Mac sync failed: {e}"));
                }
                WorkerMsg::SocialOpDone(gen, Ok((new_state, info, clear_add, clear_chat))) => {
                    if gen == self.social_op_gen {
                        self.busy_label = None;
                        self.social.state = new_state;
                        if clear_add {
                            self.add_friend_input.clear();
                        }
                        if clear_chat {
                            self.chat_draft.clear();
                        }
                        if let Some(m) = info {
                            self.status_info = Some(m);
                        }
                    }
                }
                WorkerMsg::SocialOpDone(gen, Err(e)) => {
                    if gen == self.social_op_gen {
                        self.busy_label = None;
                        self.status_error = Some(e);
                    }
                }
                WorkerMsg::StreamStartDone(Ok((title, resp))) => {
                    self.busy_label = None;
                    self.launch_stream_player(title, resp, None, ctx);
                }
                WorkerMsg::StreamStartDone(Err(e)) => {
                    self.busy_label = None;
                    self.status_error = Some(e);
                }
                WorkerMsg::GameShareJoinDone(Ok((host, port, resp))) => {
                    self.busy_label = None;
                    let title = if resp.title.is_empty() {
                        "GameShare Party".to_string()
                    } else {
                        resp.title.clone()
                    };
                    self.launch_stream_player(title, resp, Some((host, port)), ctx);
                }
                WorkerMsg::GameShareJoinDone(Err(e)) => {
                    self.busy_label = None;
                    self.status_error = Some(e);
                }
                WorkerMsg::StreamFailed(err) => {
                    self.status_error = Some(err.clone());
                    if let Some(st) = self.active_stream.as_mut() {
                        st.error = Some(err);
                    }
                }
            }
        }
    }

    fn launch_stream_player(
        &mut self,
        title: String,
        resp: nx18_ray_core::beam_client::StreamStartResponse,
        gameshare_endpoint: Option<(String, u16)>,
        ctx: &egui::Context,
    ) {
        let assigned_player = resp.assigned_player.unwrap_or(0);
        let join_code = resp.join_code.clone();
        let frame_slot: Arc<Mutex<Option<DecodedRgbaFrame>>> = Arc::new(Mutex::new(None));
        let frame_slot_c = Arc::clone(&frame_slot);
        let ctx_c = ctx.clone();
        let allow_ff = self.has_ffmpeg;
        let dec_holder: Arc<Mutex<(Option<VideoConfig>, Option<VideoDecoder>)>> =
            Arc::new(Mutex::new((None, None)));
        let audio = AudioOutput::start();
        let audio_cb = audio.sink();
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
        let tx = self.tx.clone();
        match StreamWorker::start(cfg, move |ev| {
            match ev {
                StreamEvent::VideoConfig(vc) => {
                    let mut g = match dec_holder.lock() {
                        Ok(x) => x,
                        Err(_) => return,
                    };
                    if g.0.as_ref() == Some(&vc) && g.1.is_some() {
                        return;
                    }
                    let ctx_ff = ctx_c.clone();
                    let on_frame: Arc<dyn Fn() + Send + Sync> =
                        Arc::new(move || ctx_ff.request_repaint());
                    match VideoDecoder::for_config(&vc, allow_ff, Some(on_frame)) {
                        Ok(d) => {
                            *g = (Some(vc), Some(d));
                        }
                        Err(_) => {
                            let _ = tx.send(WorkerMsg::StreamFailed(format!(
                                "No decoder available for {} — install ffmpeg on PATH for AV1/HEVC.",
                                vc.codec_label()
                            )));
                            ctx_c.request_repaint();
                        }
                    }
                }
                StreamEvent::VideoFrame { config, frame } => {
                    let mut g = match dec_holder.lock() {
                        Ok(x) => x,
                        Err(_) => return,
                    };
                    if g.1.is_none() {
                        if let Some(vc) = config.as_ref() {
                            let ctx_ff = ctx_c.clone();
                            let on_frame: Arc<dyn Fn() + Send + Sync> =
                                Arc::new(move || ctx_ff.request_repaint());
                            if let Ok(d) = VideoDecoder::for_config(vc, allow_ff, Some(on_frame)) {
                                *g = (Some(vc.clone()), Some(d));
                            }
                        }
                    }
                    if let Some(dec) = g.1.as_mut() {
                        if let Some(decoded) = dec.decode(config.as_ref(), &frame) {
                            if let Ok(mut slot) = frame_slot_c.lock() {
                                *slot = Some(decoded);
                            }
                            ctx_c.request_repaint();
                        }
                    }
                }
                StreamEvent::Audio(ap) => {
                    if ap.is_pcm {
                        audio_cb.push_pcm16_interleaved(&ap.data);
                    } else {
                        audio_cb.push_opus_packet(&ap.data);
                    }
                }
                StreamEvent::Haptics(_hp) => {}
                StreamEvent::Failed(err) => {
                    let _ = tx.send(WorkerMsg::StreamFailed(err));
                    ctx_c.request_repaint();
                }
            }
        }) {
            Ok(worker) => {
                self.social.presence = FriendPresence::InGame;
                self.social.active_title_id = Some(resp.title_id.clone());
                self.social.active_game_name = Some(title.clone());
                self.active_stream = Some(ActiveStream {
                    title,
                    worker,
                    frame_rx: frame_slot,
                    texture: None,
                    stats: StreamStats {
                        width: resp.width,
                        height: resp.height,
                        fps: resp.fps,
                        codec_label: resp.codec.to_uppercase(),
                        is_tunnel: resp.used_remote_tunnel,
                        ..Default::default()
                    },
                    decode_ms: 0.0,
                    assigned_player,
                    join_code,
                    gameshare_endpoint,
                    show_hud: true,
                    show_stats: false,
                    touch_mode: false,
                    error: None,
                    _audio: audio,
                    gilrs: Gilrs::new().ok(),
                });
            }
            Err(e) => {
                self.status_error = Some(format!("Failed to start stream worker: {e:#}"));
            }
        }
    }

    fn stop_active_stream(&mut self) {
        let mut gs_leave: Option<(String, u16, String, u8)> = None;
        if let Some(mut st) = self.active_stream.take() {
            if let (Some((host, port)), Some(code)) = (st.gameshare_endpoint.take(), st.join_code.take()) {
                gs_leave = Some((host, port, code, st.assigned_player));
            }
            st.worker.stop();
        }
        if let Some((host, port, code, player)) = gs_leave {
            thread::spawn(move || {
                let _ = beam_client::leave_gameshare(&host, port, &code, player);
            });
        } else if let Some(cli) = self.mac_client.clone() {
            thread::spawn(move || {
                let _ = cli.stop_stream();
            });
        }
        self.social.presence = FriendPresence::Online;
        self.social.active_title_id = None;
        self.social.active_game_name = None;
    }

    fn select_game(&mut self, idx: usize) {
        self.selected_game_idx = idx;
        self.selected_update_idx = None;
        self.selected_dlc_indices.clear();
        self.selected_program_index = None;
        if let Some(g) = self.detected_games.get(idx) {
            if !g.updates.is_empty() {
                self.selected_update_idx = Some(g.updates.len() - 1);
            }
            for i in 0..g.dlcs.len() {
                self.selected_dlc_indices.insert(i);
            }
            let stem = builder::sanitize_filename(&g.name);
            let dir = self
                .settings
                .last_output_dir
                .as_deref()
                .map(PathBuf::from)
                .filter(|p| p.is_dir())
                .unwrap_or_else(|| PathBuf::from("."));
            self.out_path = dir.join(format!("{stem}.nx")).to_string_lossy().into_owned();
        }
    }

    fn current_build_job(&self) -> Option<BuildJob> {
        let g = self.detected_games.get(self.selected_game_idx)?;
        let base_entry = g.base.as_ref().or_else(|| g.updates.first())?;
        let mut update_paths = Vec::new();
        if let Some(ui) = self.selected_update_idx {
            if let Some(u) = g.updates.get(ui) {
                if u.path != base_entry.path {
                    update_paths.push(PathBuf::from(&u.path));
                }
            }
        }
        let mut dlc_paths = Vec::new();
        for (i, d) in g.dlcs.iter().enumerate() {
            if self.selected_dlc_indices.contains(&i) {
                dlc_paths.push(PathBuf::from(&d.path));
            }
        }
        Some(BuildJob {
            base_path: PathBuf::from(&base_entry.path),
            update_paths,
            dlc_paths,
            title_id: Some(g.title_id.clone()),
            program_index: self.selected_program_index,
            prod_keys_path: self.settings.valid_keys_path(),
            out_nx_path: PathBuf::from(self.out_path.trim()),
            mode: self.build_mode,
            compress_zstd: self.compress_zstd,
            extras: ExtraMediaSpec::default(),
        })
    }

    fn render_stream_player(&mut self, ctx: &egui::Context) {
        let mut should_close = false;
        egui::CentralPanel::default()
            .frame(egui::Frame::NONE.fill(egui::Color32::BLACK))
            .show(ctx, |ui| {
                let rect = ui.max_rect();
                if let Some(st) = self.active_stream.as_mut() {
                    if let Ok(mut slot) = st.frame_rx.lock() {
                        if let Some(decoded) = slot.take() {
                            st.decode_ms = decoded.decode_us as f32 / 1000.0;
                            st.worker.note_decode_us(decoded.decode_us);
                            let img = egui::ColorImage::from_rgba_unmultiplied(
                                [decoded.width, decoded.height],
                                &decoded.rgba,
                            );
                            if let Some(tex) = st.texture.as_mut() {
                                tex.set(img, egui::TextureOptions::LINEAR);
                            } else {
                                st.texture = Some(ctx.load_texture(
                                    "stream_video",
                                    img,
                                    egui::TextureOptions::LINEAR,
                                ));
                            }
                        }
                    }
                    st.stats = st.worker.stats();

                    // Aspect-fit video frame
                    if let Some(tex) = &st.texture {
                        let ts = tex.size_vec2();
                        let scale = (rect.width() / ts.x.max(1.0)).min(rect.height() / ts.y.max(1.0));
                        let draw_size = ts * scale;
                        let draw_rect = egui::Rect::from_center_size(rect.center(), draw_size);
                        ui.painter().image(
                            tex.id(),
                            draw_rect,
                            egui::Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)),
                            egui::Color32::WHITE,
                        );
                    } else {
                        ui.centered_and_justified(|ui| {
                            ui.vertical_centered(|ui| {
                                ui.spinner();
                                ui.add_space(8.0);
                                ui.label(
                                    egui::RichText::new(format!("Connecting to {}…", st.title))
                                        .color(egui::Color32::WHITE)
                                        .size(18.0),
                                );
                                ui.label(
                                    egui::RichText::new(if st.stats.is_tunnel {
                                        "Remote Encrypted Tunnel"
                                    } else {
                                        "Direct LAN UDP"
                                    })
                                    .color(RAY_CYAN),
                                );
                            });
                        });
                    }

                    // Collect keyboard + gamepad + touch input
                    let mut inp = InputPacket {
                        player_idx: st.assigned_player,
                        ..Default::default()
                    };
                    ctx.input(|i| {
                        if i.key_pressed(egui::Key::Escape) {
                            st.show_hud = !st.show_hud;
                        }
                        if i.key_down(egui::Key::Z) { inp.buttons |= 1 << 0; } // A
                        if i.key_down(egui::Key::X) { inp.buttons |= 1 << 1; } // B
                        if i.key_down(egui::Key::A) { inp.buttons |= 1 << 2; } // X
                        if i.key_down(egui::Key::S) { inp.buttons |= 1 << 3; } // Y
                        if i.key_down(egui::Key::Q) { inp.buttons |= 1 << 6; } // L
                        if i.key_down(egui::Key::E) { inp.buttons |= 1 << 7; } // R
                        if i.key_down(egui::Key::Enter) { inp.buttons |= 1 << 10; } // Plus
                        if i.key_down(egui::Key::ArrowLeft) { inp.buttons |= 1 << 12; }
                        if i.key_down(egui::Key::ArrowUp) { inp.buttons |= 1 << 13; }
                        if i.key_down(egui::Key::ArrowRight) { inp.buttons |= 1 << 14; }
                        if i.key_down(egui::Key::ArrowDown) { inp.buttons |= 1 << 15; }
                        if st.touch_mode && i.pointer.primary_down() {
                            if let Some(p) = i.pointer.interact_pos() {
                                inp.touches.push(TouchPoint {
                                    id: 0,
                                    x: ((p.x - rect.left()) / rect.width().max(1.0)).clamp(0.0, 1.0),
                                    y: ((p.y - rect.top()) / rect.height().max(1.0)).clamp(0.0, 1.0),
                                });
                            }
                        }
                    });
                    if let Some(g) = st.gilrs.as_mut() {
                        while g.next_event().is_some() {}
                        if let Some((_, pad)) = g.gamepads().next() {
                            if pad.is_pressed(GilButton::East) { inp.buttons |= 1 << 0; }
                            if pad.is_pressed(GilButton::South) { inp.buttons |= 1 << 1; }
                            if pad.is_pressed(GilButton::North) { inp.buttons |= 1 << 2; }
                            if pad.is_pressed(GilButton::West) { inp.buttons |= 1 << 3; }
                            if pad.is_pressed(GilButton::LeftThumb) { inp.buttons |= 1 << 4; }
                            if pad.is_pressed(GilButton::RightThumb) { inp.buttons |= 1 << 5; }
                            if pad.is_pressed(GilButton::LeftTrigger) { inp.buttons |= 1 << 6; }
                            if pad.is_pressed(GilButton::RightTrigger) { inp.buttons |= 1 << 7; }
                            if pad.is_pressed(GilButton::LeftTrigger2) { inp.buttons |= 1 << 8; }
                            if pad.is_pressed(GilButton::RightTrigger2) { inp.buttons |= 1 << 9; }
                            if pad.is_pressed(GilButton::Start) { inp.buttons |= 1 << 10; }
                            if pad.is_pressed(GilButton::Select) { inp.buttons |= 1 << 11; }
                            if pad.is_pressed(GilButton::DPadLeft) { inp.buttons |= 1 << 12; }
                            if pad.is_pressed(GilButton::DPadUp) { inp.buttons |= 1 << 13; }
                            if pad.is_pressed(GilButton::DPadRight) { inp.buttons |= 1 << 14; }
                            if pad.is_pressed(GilButton::DPadDown) { inp.buttons |= 1 << 15; }
                            inp.lx = (pad.value(Axis::LeftStickX) * 32767.0) as i32;
                            inp.ly = (pad.value(Axis::LeftStickY) * 32767.0) as i32;
                            inp.rx = (pad.value(Axis::RightStickX) * 32767.0) as i32;
                            inp.ry = (pad.value(Axis::RightStickY) * 32767.0) as i32;
                        }
                    }
                    st.worker.update_input(inp);

                    if st.show_hud {
                        egui::Area::new(egui::Id::new("ray_stream_hud"))
                            .anchor(egui::Align2::CENTER_TOP, [0.0, 14.0])
                            .show(ctx, |ui| {
                                egui::Frame::NONE
                                    .fill(egui::Color32::from_rgba_unmultiplied(15, 20, 30, 220))
                                    .corner_radius(22.0)
                                    .inner_margin(egui::Margin::symmetric(14, 8))
                                    .show(ui, |ui| {
                                        ui.horizontal(|ui| {
                                            if ui
                                                .add(egui::Button::new("End Stream").fill(RAY_CORAL))
                                                .clicked()
                                            {
                                                should_close = true;
                                            }
                                            ui.separator();
                                            ui.label(
                                                egui::RichText::new(format!("P{}", st.assigned_player + 1))
                                                    .strong()
                                                    .monospace()
                                                    .color(if st.assigned_player == 0 { RAY_CYAN } else { RAY_CORAL }),
                                            );
                                            if let Some(code) = &st.join_code {
                                                ui.label(
                                                    egui::RichText::new(format!("Party {code}"))
                                                        .small()
                                                        .monospace()
                                                        .color(TEXT_MUTED),
                                                );
                                            }
                                            ui.separator();
                                            ui.label(
                                                egui::RichText::new(format!(
                                                    "{}x{} · {} · {} fps · {}",
                                                    st.stats.width,
                                                    st.stats.height,
                                                    st.stats.codec_label,
                                                    st.stats.fps,
                                                    if st.stats.is_tunnel { "WAN" } else { "LAN" }
                                                ))
                                                .monospace()
                                                .color(egui::Color32::WHITE),
                                            );
                                            if st.show_stats {
                                                ui.label(
                                                    egui::RichText::new(format!(
                                                        "RTT {:.1}ms · Jit {:.0}ms · Dec {:.1}ms · Loss {:.1}% · FEC {}",
                                                        st.stats.rtt_ms,
                                                        st.stats.jitter_ms,
                                                        st.decode_ms,
                                                        st.stats.loss_pct,
                                                        st.stats.fec_recovered
                                                    ))
                                                    .monospace()
                                                    .color(RAY_CYAN),
                                                );
                                            }
                                            if ui.selectable_label(st.show_stats, "Stats").clicked() {
                                                st.show_stats = !st.show_stats;
                                            }
                                            if ui.selectable_label(st.touch_mode, "Touch").clicked() {
                                                st.touch_mode = !st.touch_mode;
                                            }
                                            if ui.button("Hide (Esc)").clicked() {
                                                st.show_hud = false;
                                            }
                                        });
                                    });
                            });
                    }
                    if let Some(err) = st.error.as_deref().or(self.status_error.as_deref()) {
                        let err_text = err.to_string();
                        egui::Area::new(egui::Id::new("ray_stream_error_banner"))
                            .anchor(egui::Align2::CENTER_TOP, [0.0, 62.0])
                            .show(ctx, |ui| {
                                egui::Frame::NONE
                                    .fill(egui::Color32::from_rgba_unmultiplied(60, 14, 24, 235))
                                    .corner_radius(12.0)
                                    .inner_margin(egui::Margin::symmetric(14, 8))
                                    .show(ui, |ui| {
                                        ui.horizontal(|ui| {
                                            ui.label(egui::RichText::new(err_text).color(RAY_CORAL).strong());
                                            if ui.small_button("Dismiss").clicked() {
                                                st.error = None;
                                                self.status_error = None;
                                            }
                                        });
                                    });
                            });
                    }
                    ctx.request_repaint();
                }
            });
        if should_close {
            self.stop_active_stream();
        }
    }

    fn render_gameshare_join_card(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        egui::Frame::NONE
            .fill(BG_CARD)
            .corner_radius(14.0)
            .inner_margin(14.0)
            .show(ui, |ui| {
                ui.label(egui::RichText::new("Join GameShare Party (P2–P4)").strong().size(15.0));
                ui.add_space(4.0);
                ui.label(
                    egui::RichText::new("Join a host Mac's live GameShare session directly without pairing using its 6-character party code.")
                        .small()
                        .color(TEXT_MUTED),
                );
                ui.add_space(6.0);
                ui.horizontal(|ui| {
                    ui.label("Host IP:");
                    ui.add(egui::TextEdit::singleline(&mut self.gs_host).hint_text("10.0.0.28").desired_width(140.0));
                    ui.label("Port:");
                    ui.add(egui::TextEdit::singleline(&mut self.gs_port).desired_width(68.0));
                    ui.label("Join Code:");
                    ui.add(egui::TextEdit::singleline(&mut self.gs_code).hint_text("AB12CD").desired_width(90.0));
                    if ui.add(egui::Button::new("Join").fill(RAY_CORAL)).clicked() {
                        let host = self.gs_host.trim().to_string();
                        let port = self.gs_port.parse::<u16>().unwrap_or(41818);
                        let code = self.gs_code.trim().to_string();
                        let tx = self.tx.clone();
                        let ctx_c = ctx.clone();
                        self.busy_label = Some("Joining GameShare party…".to_string());
                        thread::spawn(move || {
                            let dev = format!("NX18 Ray ({})", std::env::consts::OS);
                            let res = beam_client::join_gameshare(&host, port, &code, &dev)
                                .map(|r| (host, port, r))
                                .map_err(|e| format!("{e:#}"));
                            let _ = tx.send(WorkerMsg::GameShareJoinDone(res));
                            ctx_c.request_repaint();
                        });
                    }
                });
            });
    }

    fn render_stream_tab(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        ui.heading("Beam Stream");
        ui.label(
            egui::RichText::new(if self.has_ffmpeg {
                "Decoder: FFmpeg detected — AV1 / HEVC 10-bit / HEVC / H.264 enabled (prefers AV1 to save bandwidth)"
            } else {
                "Decoder: Built-in OpenH264 active (install ffmpeg on PATH to unlock AV1 & HEVC hardware decode)"
            })
            .color(if self.has_ffmpeg { RAY_CYAN } else { TEXT_MUTED })
            .small(),
        );
        ui.add_space(10.0);

        if self.mac_client.is_none() {
            egui::Frame::NONE
                .fill(BG_CARD)
                .corner_radius(14.0)
                .inner_margin(18.0)
                .show(ui, |ui| {
                    ui.label(egui::RichText::new("Pair with Mac NX 18 Beam").strong().size(16.0));
                    ui.add_space(6.0);
                    ui.label(
                        egui::RichText::new("Enter your Mac's LAN IP, port (default 41818), and the 6-digit code from Mac Beam → Settings → Multiplayer & LAN. Remote WAN / Cellular access is saved automatically.")
                            .color(TEXT_MUTED),
                    );
                    ui.add_space(8.0);
                    ui.horizontal(|ui| {
                        ui.label("Mac IP:");
                        ui.add(egui::TextEdit::singleline(&mut self.pair_host).hint_text("10.0.0.28").desired_width(150.0));
                        ui.label("Port:");
                        ui.add(egui::TextEdit::singleline(&mut self.pair_port).desired_width(70.0));
                        ui.label("Code:");
                        ui.add(egui::TextEdit::singleline(&mut self.pair_code).hint_text("123456").desired_width(90.0));
                        if ui.add(egui::Button::new("Pair Mac").fill(RAY_CYAN)).clicked() {
                            let host = self.pair_host.clone();
                            let port = self.pair_port.parse::<u16>().unwrap_or(41818);
                            let code = self.pair_code.clone();
                            let tx = self.tx.clone();
                            let ctx_c = ctx.clone();
                            self.busy_label = Some("Pairing with Mac NX 18 Beam…".to_string());
                            thread::spawn(move || {
                                let dev = format!("NX18 Ray ({})", std::env::consts::OS);
                                let res = beam_client::pair_with_mac(&host, port, &code, &dev)
                                    .map_err(|e| format!("{e:#}"));
                                let _ = tx.send(WorkerMsg::PairDone(res));
                                ctx_c.request_repaint();
                            });
                        }
                    });
                });
            ui.add_space(10.0);
            self.render_gameshare_join_card(ui, ctx);
            return;
        }

        self.render_gameshare_join_card(ui, ctx);
        ui.add_space(10.0);

        // Connected header + stream options
        let mac_name = self.mac_client.as_ref().map(|c| c.config.mac_name.clone()).unwrap_or_default();
        let is_remote = self
            .mac_client
            .as_ref()
            .map(|c| c.using_remote.load(std::sync::atomic::Ordering::Relaxed))
            .unwrap_or(false);
        egui::Frame::NONE
            .fill(BG_CARD)
            .corner_radius(12.0)
            .inner_margin(12.0)
            .show(ui, |ui| {
                ui.horizontal(|ui| {
                    ui.label(egui::RichText::new(format!("Connected: {mac_name}")).strong());
                    ui.label(
                        egui::RichText::new(if is_remote { "● WAN Tunnel" } else { "● LAN Direct" })
                            .color(if is_remote { RAY_CORAL } else { RAY_CYAN }),
                    );
                    if ui.button("Refresh Library").clicked() {
                        if let Some(cli) = self.mac_client.clone() {
                            self.refresh_mac_games(cli, ctx.clone());
                        }
                    }
                    if ui.button("Unpair").clicked() {
                        PairedMacConfig::clear(&self.data_dir);
                        self.mac_client = None;
                        self.mac_games.clear();
                    }
                });
                ui.add_space(6.0);
                ui.horizontal(|ui| {
                    ui.label("Codec:");
                    egui::ComboBox::from_id_salt("ray_codec")
                        .selected_text(match self.settings.preferred_stream_codec.as_str() {
                            "av1" => "AV1",
                            "hevc10" => "HEVC 10-bit",
                            "hevc" => "HEVC",
                            "h264" => "H.264",
                            _ => "Auto (Prefer AV1)",
                        })
                        .show_ui(ui, |ui| {
                            ui.selectable_value(&mut self.settings.preferred_stream_codec, "auto".to_string(), "Auto (Prefer AV1)");
                            ui.selectable_value(&mut self.settings.preferred_stream_codec, "av1".to_string(), "AV1");
                            ui.selectable_value(&mut self.settings.preferred_stream_codec, "hevc10".to_string(), "HEVC 10-bit");
                            ui.selectable_value(&mut self.settings.preferred_stream_codec, "hevc".to_string(), "HEVC");
                            ui.selectable_value(&mut self.settings.preferred_stream_codec, "h264".to_string(), "H.264");
                        });
                    ui.checkbox(&mut self.settings.stream_720p, "720p");
                    egui::ComboBox::from_id_salt("ray_fps")
                        .selected_text(format!("{} fps", self.settings.stream_fps))
                        .show_ui(ui, |ui| {
                            ui.selectable_value(&mut self.settings.stream_fps, 60, "60 fps");
                            ui.selectable_value(&mut self.settings.stream_fps, 120, "120 fps");
                        });
                    ui.add(egui::Slider::new(&mut self.settings.stream_bitrate_kbps, 3000..=25000).text("kbps"));
                    ui.checkbox(&mut self.settings.stream_mute_mac_audio, "Mute Mac");
                });
            });

        ui.add_space(10.0);
        egui::ScrollArea::vertical().show(ui, |ui| {
            let streamable: Vec<RemoteGame> = self.mac_games.iter().filter(|g| g.can_stream).cloned().collect();
            if streamable.is_empty() {
                ui.label(egui::RichText::new("No built Mac games available to stream yet.").color(TEXT_MUTED));
                return;
            }
            ui.horizontal_wrapped(|ui| {
                for g in streamable {
                    egui::Frame::NONE
                        .fill(BG_CARD)
                        .corner_radius(14.0)
                        .inner_margin(10.0)
                        .show(ui, |ui| {
                            ui.set_width(220.0);
                            if let Some(tex) = self.mac_art_cache.get(&g.title_id.to_ascii_uppercase()) {
                                ui.image((tex.id(), egui::vec2(200.0, 112.0)));
                            } else {
                                let (r, _) = ui.allocate_exact_size(egui::vec2(200.0, 112.0), egui::Sense::hover());
                                ui.painter().rect_filled(r, 8.0, BG_ELEVATED);
                                ui.painter().text(r.center(), egui::Align2::CENTER_CENTER, &g.title_id, egui::FontId::monospace(11.0), TEXT_MUTED);
                            }
                            ui.add_space(4.0);
                            ui.label(egui::RichText::new(&g.title).strong());
                            ui.label(egui::RichText::new(format!("{} · v{}", if g.is_switch2 { "Switch 2" } else { "Switch" }, g.version)).small().color(TEXT_MUTED));
                            ui.add_space(4.0);
                            if ui.add(egui::Button::new("Stream").fill(RAY_CYAN).min_size(egui::vec2(200.0, 30.0))).clicked() {
                                if let Some(cli) = self.mac_client.clone() {
                                    self.settings.save();
                                    let codec = video_dec::negotiate_codec(&self.settings.preferred_stream_codec, self.has_ffmpeg).to_string();
                                    let (w, h) = if self.settings.stream_720p { (1280, 720) } else { (1920, 1080) };
                                    let fps = self.settings.stream_fps;
                                    let kbps = self.settings.stream_bitrate_kbps;
                                    let mute = self.settings.stream_mute_mac_audio;
                                    let tid = g.title_id.clone();
                                    let title = g.title.clone();
                                    let tx = self.tx.clone();
                                    let ctx_c = ctx.clone();
                                    self.busy_label = Some(format!("Starting stream: {title}…"));
                                    thread::spawn(move || {
                                        let res = cli
                                            .start_stream(&tid, w, h, fps, kbps, &codec, false, mute)
                                            .map(|r| (title, r))
                                            .map_err(|e| format!("{e:#}"));
                                        let _ = tx.send(WorkerMsg::StreamStartDone(res));
                                        ctx_c.request_repaint();
                                    });
                                }
                            }
                        });
                }
            });
        });
    }

    fn render_carts_tab(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        ui.horizontal(|ui| {
            ui.heading("Virtual Carts & Tools");
            ui.add_space(12.0);
            ui.selectable_value(&mut self.cart_tab, CartSubTab::Build, "Build");
            ui.selectable_value(&mut self.cart_tab, CartSubTab::Batch, format!("Batch ({})", self.queue.len()));
            ui.selectable_value(&mut self.cart_tab, CartSubTab::Inspect, "Inspect & Enrich");
            ui.selectable_value(&mut self.cart_tab, CartSubTab::Tools, "Verify & FAT32 Split/Join");
        });
        ui.label(
            egui::RichText::new(format!(
                "Builds NX18-exclusive N18C sealed Virtual Carts (.nx) for Apple Silicon NX18 X3 (chain {DMSH_CHAIN})"
            ))
            .small()
            .color(TEXT_MUTED),
        );
        ui.add_space(8.0);

        match self.cart_tab {
            CartSubTab::Build => {
                ui.horizontal(|ui| {
                    if ui.add(egui::Button::new("Add Files (NSP/XCI/NSZ/NUP)").fill(RAY_CYAN)).clicked() {
                        if let Some(files) = rfd::FileDialog::new()
                            .add_filter("Switch Packages", &["nsp", "xci", "nsz", "xcz", "nup"])
                            .pick_files()
                        {
                            self.spawn_scan(files, ctx.clone());
                        }
                    }
                    if ui.button("Scan Folder…").clicked() {
                        if let Some(dir) = rfd::FileDialog::new().pick_folder() {
                            self.spawn_scan(vec![dir], ctx.clone());
                        }
                    }
                });
                ui.add_space(8.0);
                if !self.detected_games.is_empty() {
                    let cur_name = self.detected_games.get(self.selected_game_idx).map(|g| format!("{} [{}]", g.name, g.title_id)).unwrap_or_default();
                    let mut pick_idx = self.selected_game_idx;
                    egui::ComboBox::from_label("Game")
                        .selected_text(cur_name)
                        .show_ui(ui, |ui| {
                            for (i, g) in self.detected_games.iter().enumerate() {
                                ui.selectable_value(&mut pick_idx, i, format!("{} [{}]", g.name, g.title_id));
                            }
                        });
                    if pick_idx != self.selected_game_idx {
                        self.select_game(pick_idx);
                    }
                    ui.horizontal(|ui| {
                        ui.radio_value(&mut self.build_mode, BuildMode::PlayableCodeAndData, "Playable Code + Data");
                        ui.radio_value(&mut self.build_mode, BuildMode::DataOnly, "Data-Only (fast)");
                        ui.checkbox(&mut self.compress_zstd, "Zstd compression");
                        let prog_label = match self.selected_program_index {
                            None => "Auto".to_string(),
                            Some(n) => format!("Program {n}"),
                        };
                        egui::ComboBox::from_id_salt("ray_program_idx")
                            .selected_text(format!("Program: {prog_label}"))
                            .show_ui(ui, |ui| {
                                ui.selectable_value(&mut self.selected_program_index, None, "Auto");
                                for idx in 0..=3u32 {
                                    ui.selectable_value(&mut self.selected_program_index, Some(idx), format!("Program {idx}"));
                                }
                            });
                    });
                    ui.horizontal(|ui| {
                        ui.label("Output .nx:");
                        ui.add(egui::TextEdit::singleline(&mut self.out_path).desired_width(420.0));
                        if ui.button("Browse…").clicked() {
                            if let Some(p) = rfd::FileDialog::new().add_filter("NX18 Cart", &["nx"]).save_file() {
                                self.out_path = p.to_string_lossy().into_owned();
                            }
                        }
                    });
                    ui.horizontal(|ui| {
                        if ui.add(egui::Button::new("Build Virtual Cart (.nx)").fill(RAY_CORAL)).clicked() {
                            if let Some(job) = self.current_build_job() {
                                if let Some(parent) = job.out_nx_path.parent() {
                                    if parent.is_dir() {
                                        self.settings.last_output_dir = Some(parent.to_string_lossy().into_owned());
                                        self.settings.save();
                                    }
                                }
                                self.busy_label = Some("Building N18C Virtual Cart…".to_string());
                                self.busy_frac = 0.0;
                                let tx = self.tx.clone();
                                let ctx_c = ctx.clone();
                                thread::spawn(move || {
                                    let res = builder::build_virtual_cart(&job, |step, f| {
                                        let _ = tx.send(WorkerMsg::BuildProgress {
                                            step: step.to_string(),
                                            frac: f,
                                        });
                                        ctx_c.request_repaint();
                                    })
                                    .map_err(|e| format!("{e:#}"));
                                    let _ = tx.send(WorkerMsg::BuildDone(res));
                                    ctx_c.request_repaint();
                                });
                            }
                        }
                        if ui.button("Add to Batch Queue").clicked() {
                            if let Some(job) = self.current_build_job() {
                                let label = job.out_nx_path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "Cart".to_string());
                                self.queue.push(QueueItem { label, job, status: QueueStatus::Pending });
                                self.cart_tab = CartSubTab::Batch;
                            }
                        }
                    });
                }
                if let Some(rep) = &self.last_report {
                    ui.add_space(6.0);
                    ui.label(egui::RichText::new(format!("Last Build: {} ({} bytes, dedup saved {} bytes)", rep.out_nx_path, rep.archive_size, rep.dedup_saved_bytes)).color(RAY_CYAN));
                }
            }
            CartSubTab::Batch => {
                if !self.batch_running && self.queue.iter().any(|q| matches!(q.status, QueueStatus::Pending)) {
                    if ui.add(egui::Button::new("Run Batch Queue").fill(RAY_CORAL)).clicked() {
                        self.batch_running = true;
                        let jobs: Vec<(usize, BuildJob)> = self
                            .queue
                            .iter()
                            .enumerate()
                            .filter(|(_, q)| matches!(q.status, QueueStatus::Pending))
                            .map(|(i, q)| (i, q.job.clone()))
                            .collect();
                        let tx = self.tx.clone();
                        let ctx_c = ctx.clone();
                        thread::spawn(move || {
                            for (idx, job) in jobs {
                                let res = builder::build_virtual_cart(&job, |s, f| {
                                    let _ = tx.send(WorkerMsg::BatchProgress { idx, step: s.to_string(), frac: f });
                                    ctx_c.request_repaint();
                                })
                                .map_err(|e| format!("{e:#}"));
                                let _ = tx.send(WorkerMsg::BatchItemDone { idx, result: res });
                                ctx_c.request_repaint();
                            }
                            let _ = tx.send(WorkerMsg::BatchFinished);
                            ctx_c.request_repaint();
                        });
                    }
                }
                egui::ScrollArea::vertical().show(ui, |ui| {
                    for it in &self.queue {
                        ui.horizontal(|ui| {
                            ui.label(egui::RichText::new(&it.label).strong());
                            match &it.status {
                                QueueStatus::Pending => ui.label(egui::RichText::new("Pending").color(TEXT_MUTED)),
                                QueueStatus::Building { step, frac } => ui.label(format!("{:.0}% · {step}", frac * 100.0)),
                                QueueStatus::Done(r) => ui.label(egui::RichText::new(format!("Done ({} B)", r.archive_size)).color(RAY_CYAN)),
                                QueueStatus::Failed(e) => ui.label(egui::RichText::new(format!("Failed: {e}")).color(RAY_CORAL)),
                            };
                        });
                    }
                });
            }
            CartSubTab::Inspect => {
                ui.horizontal(|ui| {
                    if ui.add(egui::Button::new("Open .nx Cart…").fill(RAY_CYAN)).clicked() {
                        if let Some(p) = rfd::FileDialog::new().add_filter("NX18 Cart", &["nx"]).pick_file() {
                            self.inspect_path = Some(p.clone());
                            self.enrich_updates.clear();
                            self.enrich_dlcs.clear();
                            self.busy_label = Some("Inspecting .nx Virtual Cart…".to_string());
                            let tx = self.tx.clone();
                            let ctx_c = ctx.clone();
                            thread::spawn(move || {
                                let res = nx18_ios_core::nx_format::inspect_nx_archive_ex(&p, false)
                                    .map_err(|e| format!("{e:#}"));
                                let _ = tx.send(WorkerMsg::InspectDone(res));
                                ctx_c.request_repaint();
                            });
                        }
                    }
                });
                if let Some(insp) = &self.inspection {
                    ui.add_space(6.0);
                    ui.horizontal(|ui| {
                        ui.label(egui::RichText::new(format!("N18C Sealed: {} | Applications: {}", insp.is_nx18_sealed, insp.applications.len())).strong().color(RAY_CYAN));
                        if insp.has_switch2_edition {
                            egui::Frame::NONE
                                .fill(RAY_CORAL)
                                .corner_radius(6.0)
                                .inner_margin(egui::Margin::symmetric(8, 2))
                                .show(ui, |ui| {
                                    ui.label(egui::RichText::new("Switch 2 Edition").strong().small().color(egui::Color32::WHITE));
                                });
                        }
                    });
                    for app in &insp.applications {
                        ui.label(format!("• {} [{}] — {} version(s), {} DLC(s)", app.name, app.title_id, app.versions.len(), app.dlcs.len()));
                    }
                    if !insp.programs.is_empty() {
                        ui.add_space(4.0);
                        ui.label(egui::RichText::new(format!("Programs ({}):", insp.programs.len())).strong().small());
                        for p in &insp.programs {
                            ui.label(
                                egui::RichText::new(format!(
                                    "  Slot {} · Program {} · {} ({})",
                                    p.slot,
                                    p.program_index,
                                    p.title_id,
                                    if p.is_switch2 { "Switch 2" } else { "Switch 1" }
                                ))
                                .monospace()
                                .small()
                                .color(if p.is_switch2 { RAY_CORAL } else { TEXT_MUTED }),
                            );
                        }
                    }
                    if let Some(p) = self.inspect_path.clone() {
                        ui.add_space(6.0);
                        ui.horizontal(|ui| {
                            if ui.button("Add Update…").clicked() {
                                if let Some(u) = rfd::FileDialog::new().pick_files() {
                                    self.enrich_updates.extend(u);
                                }
                            }
                            if ui.button("Add DLC…").clicked() {
                                if let Some(d) = rfd::FileDialog::new().pick_files() {
                                    self.enrich_dlcs.extend(d);
                                }
                            }
                            if ui.add(egui::Button::new("Apply Enrichment").fill(RAY_CORAL)).clicked() {
                                let ups = self.enrich_updates.clone();
                                let dlcs = self.enrich_dlcs.clone();
                                let keys = self.settings.valid_keys_path();
                                let extras = ExtraMediaSpec::default();
                                let zstd = self.compress_zstd;
                                let tx = self.tx.clone();
                                let ctx_c = ctx.clone();
                                self.busy_label = Some("Enriching .nx Virtual Cart…".to_string());
                                thread::spawn(move || {
                                    let res = builder::enrich_cart(&p, &ups, &dlcs, keys.as_deref(), &extras, zstd, |_, _| {})
                                        .map_err(|e| format!("{e:#}"));
                                    let _ = tx.send(WorkerMsg::EnrichDone(res));
                                    ctx_c.request_repaint();
                                });
                            }
                        });
                    }
                }
            }
            CartSubTab::Tools => {
                ui.label(egui::RichText::new("Archive Integrity Verifier").strong());
                if ui.button("Verify .nx Cart Seal & Structure…").clicked() {
                    if let Some(p) = rfd::FileDialog::new().add_filter("NX18 Cart", &["nx"]).pick_file() {
                        self.busy_label = Some("Verifying .nx archive…".to_string());
                        let tx = self.tx.clone();
                        let ctx_c = ctx.clone();
                        thread::spawn(move || {
                            let res = builder::verify_nx_integrity(&p).map_err(|e| format!("{e:#}"));
                            let _ = tx.send(WorkerMsg::VerifyDone(res));
                            ctx_c.request_repaint();
                        });
                    }
                }
                if let Some(r) = &self.integrity_report {
                    ui.label(egui::RichText::new(&r.summary).color(if r.ok { RAY_CYAN } else { RAY_CORAL }));
                }
                ui.add_space(12.0);
                ui.label(egui::RichText::new("PSO Prewarm Seed (nx18_pso/pso_user.tsv)").strong());
                ui.horizontal(|ui| {
                    if ui.add(egui::Button::new("Embed PSO Seed (.tsv)").fill(RAY_CYAN)).clicked() {
                        if let Some(nx) = rfd::FileDialog::new().add_filter("NX18 Cart", &["nx"]).pick_file() {
                            if let Some(tsv) = rfd::FileDialog::new().add_filter("PSO Seed TSV", &["tsv", "txt"]).pick_file() {
                                let tx = self.tx.clone();
                                let ctx_c = ctx.clone();
                                self.busy_label = Some("Embedding PSO seed into .nx…".to_string());
                                thread::spawn(move || {
                                    let res = builder::embed_pso_seed_into_nx(&nx, &tsv)
                                        .map(|r| format!("Embedded PSO seed: {} total row(s), {} added (N18C sealed).", r.pso_seed_rows, r.pso_added_rows))
                                        .map_err(|e| format!("{e:#}"));
                                    let _ = tx.send(WorkerMsg::ToolDone(res));
                                    ctx_c.request_repaint();
                                });
                            }
                        }
                    }
                    if ui.button("Extract PSO Seed (.tsv)").clicked() {
                        if let Some(nx) = rfd::FileDialog::new().add_filter("NX18 Cart", &["nx"]).pick_file() {
                            if let Some(out) = rfd::FileDialog::new()
                                .add_filter("PSO Seed TSV", &["tsv"])
                                .set_file_name("pso_user.tsv")
                                .save_file()
                            {
                                let tx = self.tx.clone();
                                let ctx_c = ctx.clone();
                                self.busy_label = Some("Extracting PSO seed from .nx…".to_string());
                                thread::spawn(move || {
                                    let res = builder::extract_pso_seed_to_file(&nx, &out)
                                        .map(|(found, rows)| {
                                            if found {
                                                format!("Extracted {rows} PSO seed row(s) to {}.", out.display())
                                            } else {
                                                "No embedded PSO seed found in this Virtual Cart.".to_string()
                                            }
                                        })
                                        .map_err(|e| format!("{e:#}"));
                                    let _ = tx.send(WorkerMsg::ToolDone(res));
                                    ctx_c.request_repaint();
                                });
                            }
                        }
                    }
                });
                ui.add_space(12.0);
                ui.label(egui::RichText::new("FAT32 4 GiB Split (.nx.00, .nx.01, …)").strong());
                ui.horizontal(|ui| {
                    ui.add(egui::TextEdit::singleline(&mut self.split_src).hint_text("Source .nx").desired_width(260.0));
                    if ui.button("Pick .nx").clicked() {
                        if let Some(p) = rfd::FileDialog::new().add_filter("NX18 Cart", &["nx"]).pick_file() {
                            self.split_src = p.to_string_lossy().into_owned();
                        }
                    }
                    ui.add(egui::TextEdit::singleline(&mut self.split_out_dir).hint_text("Output folder").desired_width(200.0));
                    if ui.button("Split").clicked() {
                        let src = PathBuf::from(&self.split_src);
                        let out = PathBuf::from(&self.split_out_dir);
                        let tx = self.tx.clone();
                        let ctx_c = ctx.clone();
                        self.busy_label = Some("Splitting .nx archive…".to_string());
                        thread::spawn(move || {
                            let res = builder::split_nx_for_fat32(&src, &out, 4_000_000_000, |_, _| {})
                                .map(|ps| format!("Created {} split parts.", ps.len()))
                                .map_err(|e| format!("{e:#}"));
                            let _ = tx.send(WorkerMsg::ToolDone(res));
                            ctx_c.request_repaint();
                        });
                    }
                });
                ui.add_space(8.0);
                ui.label(egui::RichText::new("Join Split Parts (.nx.00 -> .nx)").strong());
                ui.horizontal(|ui| {
                    ui.add(egui::TextEdit::singleline(&mut self.join_first_part).hint_text("First part .nx.00").desired_width(260.0));
                    if ui.button("Pick .00").clicked() {
                        if let Some(p) = rfd::FileDialog::new().pick_file() {
                            self.join_first_part = p.to_string_lossy().into_owned();
                        }
                    }
                    ui.add(egui::TextEdit::singleline(&mut self.join_out_file).hint_text("Output .nx").desired_width(200.0));
                    if ui.button("Join").clicked() {
                        let src = PathBuf::from(&self.join_first_part);
                        let out = PathBuf::from(&self.join_out_file);
                        let tx = self.tx.clone();
                        let ctx_c = ctx.clone();
                        self.busy_label = Some("Joining split archive…".to_string());
                        thread::spawn(move || {
                            let res = builder::join_split_nx(&src, &out, |_, _| {})
                                .map(|n| format!("Joined {n} bytes."))
                                .map_err(|e| format!("{e:#}"));
                            let _ = tx.send(WorkerMsg::ToolDone(res));
                            ctx_c.request_repaint();
                        });
                    }
                });
            }
        }
    }

    fn render_server_tab(&mut self, ui: &mut egui::Ui) {
        ui.heading("Beam Link Cart Server");
        ui.label(egui::RichText::new("Serve sealed N18C Virtual Carts (.nx) over LAN so iPhone, iPad, and Mac NX 18 Beam can pull them directly.").color(TEXT_MUTED));
        ui.add_space(10.0);
        ui.horizontal(|ui| {
            ui.label("Carts Folder:");
            ui.add(egui::TextEdit::singleline(&mut self.server_dir).desired_width(360.0));
            if ui.button("Browse…").clicked() {
                if let Some(d) = rfd::FileDialog::new().pick_folder() {
                    self.server_dir = d.to_string_lossy().into_owned();
                }
            }
            ui.label("Port:");
            ui.add(egui::TextEdit::singleline(&mut self.server_port).desired_width(64.0));
        });
        ui.add_space(8.0);
        let mut stop_srv = false;
        if let Some(srv) = self.server_handle.as_mut() {
            egui::Frame::NONE
                .fill(BG_CARD)
                .corner_radius(14.0)
                .inner_margin(16.0)
                .show(ui, |ui| {
                    ui.label(egui::RichText::new(format!("● Serving {} carts on http://{}:{}", srv.game_count(), srv.local_ip, srv.port)).color(RAY_CYAN).strong());
                    ui.label(egui::RichText::new(format!("6-Digit Pairing Code: {}", srv.pairing_code())).monospace().size(20.0));
                    ui.label(egui::RichText::new(srv.pairing_uri()).small().monospace().color(TEXT_MUTED));
                    ui.horizontal(|ui| {
                        if ui.button("Rescan Folder").clicked() {
                            srv.refresh_catalog();
                        }
                        if ui.add(egui::Button::new("Stop Server").fill(RAY_CORAL)).clicked() {
                            stop_srv = true;
                        }
                    });
                });
        } else if ui.add(egui::Button::new("Start Beam Link Server").fill(RAY_CYAN)).clicked() {
            let dir = PathBuf::from(self.server_dir.trim());
            let port = self.server_port.parse::<u16>().unwrap_or(4818);
            match beam_server::start_server(dir, port) {
                Ok(h) => self.server_handle = Some(h),
                Err(e) => self.status_error = Some(format!("Could not start server: {e:#}")),
            }
        }
        if stop_srv {
            if let Some(mut srv) = self.server_handle.take() {
                srv.stop();
            }
        }
    }

    fn render_social_tab(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        ui.heading("NX18 Profile & Friends");
        let my_id = self.social.identity(&self.profile.name).ok();

        egui::Frame::NONE
            .fill(BG_CARD)
            .corner_radius(14.0)
            .inner_margin(14.0)
            .show(ui, |ui| {
                ui.horizontal(|ui| {
                    if let Some(tex) = &self.avatar_tex {
                        ui.image((tex.id(), egui::vec2(56.0, 56.0)));
                    } else {
                        let (r, _) = ui.allocate_exact_size(egui::vec2(56.0, 56.0), egui::Sense::hover());
                        ui.painter().circle_filled(r.center(), 28.0, BG_ELEVATED);
                        ui.painter().text(r.center(), egui::Align2::CENTER_CENTER, &self.profile.name.chars().next().unwrap_or('P').to_string(), egui::FontId::proportional(24.0), RAY_CYAN);
                    }
                    ui.vertical(|ui| {
                        ui.horizontal(|ui| {
                            ui.label("Nickname:");
                            ui.add(egui::TextEdit::singleline(&mut self.profile_name_edit).desired_width(140.0));
                            if ui.button("Save").clicked() {
                                match self.profile.set_name(&self.profile_name_edit) {
                                    Ok(()) => {
                                        let _ = self.profile.save(&self.data_dir);
                                        self.status_info = Some("Profile name updated.".to_string());
                                    }
                                    Err(e) => self.status_error = Some(e.to_string()),
                                }
                            }
                            if ui.button("Avatar…").clicked() {
                                if let Some(p) = rfd::FileDialog::new().add_filter("Image", &["jpg", "jpeg", "png"]).pick_file() {
                                    if let Ok(bytes) = std::fs::read(&p) {
                                        if self.profile.set_picture_bytes(&bytes).is_ok() {
                                            let _ = self.profile.save(&self.data_dir);
                                            self.avatar_tex = load_texture_from_bytes(ctx, "ray_avatar", &bytes);
                                        }
                                    }
                                }
                            }
                        });
                        if let Some(id) = &my_id {
                            ui.horizontal(|ui| {
                                ui.label(egui::RichText::new(format!("Friend Code: {}", id.friend_code)).monospace().strong().color(RAY_CYAN));
                                if ui.button("Copy Link").clicked() {
                                    ctx.copy_text(build_friend_link(id));
                                    self.status_info = Some("Copied nx18beam://friend invite link.".to_string());
                                }
                                ui.label(
                                    egui::RichText::new(if self.profile.linked_to_mac {
                                        format!("Linked: {}", self.profile.linked_mac_name.as_deref().unwrap_or("Mac"))
                                    } else {
                                        "Standalone Identity".to_string()
                                    })
                                    .small()
                                    .color(TEXT_MUTED),
                                );
                            });
                        }
                    });
                });
                ui.add_space(6.0);
                ui.horizontal(|ui| {
                    if let Some(cli) = self.mac_client.clone() {
                        if ui.add(egui::Button::new("Sync / Link from Paired Mac").fill(RAY_CYAN)).clicked() {
                            let mac_name = cli.config.mac_name.clone();
                            let tx = self.tx.clone();
                            let ctx_c = ctx.clone();
                            self.busy_label = Some("Syncing profile from paired Mac…".to_string());
                            thread::spawn(move || {
                                let res = cli
                                    .pull_social_sync()
                                    .map(|sync| (mac_name, sync))
                                    .map_err(|e| format!("{e:#}"));
                                let _ = tx.send(WorkerMsg::MacSocialSyncDone(res));
                                ctx_c.request_repaint();
                            });
                        }
                    }
                    if ui.button("Refresh Relay").clicked() {
                        let mut soc = self.social.clone();
                        let name = self.profile.name.clone();
                        let tx = self.tx.clone();
                        let ctx_c = ctx.clone();
                        self.social_op_gen = self.social_op_gen.wrapping_add(1);
                        let gen = self.social_op_gen;
                        self.busy_label = Some("Syncing with relay…".to_string());
                        thread::spawn(move || {
                            let res = soc
                                .refresh_from_relay(&name)
                                .map(|m| (soc.state, Some(m), false, false))
                                .map_err(|e| format!("{e:#}"));
                            let _ = tx.send(WorkerMsg::SocialOpDone(gen, res));
                            ctx_c.request_repaint();
                        });
                    }
                    if ui.button("New Standalone Code").clicked() {
                        if self.social.reset_standalone_identity(&self.profile.name).is_ok() {
                            self.selected_friend_code = None;
                            self.profile.linked_to_mac = false;
                            self.profile.linked_mac_name = None;
                            let _ = self.profile.save(&self.data_dir);
                            self.status_info = Some("Generated new standalone NX18 Friend Code.".to_string());
                        }
                    }
                });
            });

        ui.add_space(8.0);
        ui.horizontal(|ui| {
            ui.add(egui::TextEdit::singleline(&mut self.add_friend_input).hint_text("NX-XXXX-XXXX-XXXX or nx18beam://friend link").desired_width(340.0));
            if ui.add(egui::Button::new("Add Friend").fill(RAY_CORAL)).clicked() {
                let mut soc = self.social.clone();
                let name = self.profile.name.clone();
                let input = self.add_friend_input.clone();
                let tx = self.tx.clone();
                let ctx_c = ctx.clone();
                self.social_op_gen = self.social_op_gen.wrapping_add(1);
                let gen = self.social_op_gen;
                self.busy_label = Some("Sending friend request…".to_string());
                thread::spawn(move || {
                    let res = soc
                        .add_friend(&name, &input)
                        .map(|rec| (soc.state, Some(format!("Sent friend request to {}.", rec.display_name)), true, false))
                        .map_err(|e| format!("{e:#}"));
                    let _ = tx.send(WorkerMsg::SocialOpDone(gen, res));
                    ctx_c.request_repaint();
                });
            }
        });

        ui.add_space(8.0);
        ui.columns(2, |cols| {
            cols[0].label(egui::RichText::new("Friends").strong());
            egui::ScrollArea::vertical().id_salt("ray_friends_list").show(&mut cols[0], |ui| {
                let list = self.social.state.friends.clone();
                for f in list {
                    ui.horizontal(|ui| {
                        let dot_col = match f.presence {
                            FriendPresence::InGame => RAY_CYAN,
                            FriendPresence::Online => egui::Color32::from_rgb(52, 211, 153),
                            FriendPresence::Offline => TEXT_MUTED,
                        };
                        let sel = self.selected_friend_code.as_deref() == Some(f.friend_code.as_str());
                        if ui.selectable_label(sel, format!("● {} ({})", f.display_name, f.friend_code)).clicked() {
                            self.selected_friend_code = Some(f.friend_code.clone());
                        }
                        if f.state == FriendState::PendingIncoming && ui.small_button("Accept").clicked() {
                            let mut soc = self.social.clone();
                            let name = self.profile.name.clone();
                            let fcode = f.friend_code.clone();
                            let tx = self.tx.clone();
                            let ctx_c = ctx.clone();
                            self.social_op_gen = self.social_op_gen.wrapping_add(1);
                            let gen = self.social_op_gen;
                            self.busy_label = Some("Accepting friend request…".to_string());
                            thread::spawn(move || {
                                let res = soc
                                    .accept_friend(&name, &fcode)
                                    .map(|()| (soc.state, Some("Friend request accepted.".to_string()), false, false))
                                    .map_err(|e| format!("{e:#}"));
                                let _ = tx.send(WorkerMsg::SocialOpDone(gen, res));
                                ctx_c.request_repaint();
                            });
                        }
                        if let Some(gm) = &f.current_game_name {
                            ui.label(egui::RichText::new(gm).small().color(dot_col));
                        }
                    });
                }
            });

            cols[1].label(egui::RichText::new("E2EE Chat").strong());
            if let Some(code) = self.selected_friend_code.clone() {
                egui::ScrollArea::vertical().id_salt("ray_chat_msgs").max_height(260.0).show(&mut cols[1], |ui| {
                    for m in self.social.state.messages.iter().filter(|m| m.conversation_id.eq_ignore_ascii_case(&code)) {
                        let mine = my_id.as_ref().map(|i| i.friend_code == m.sender_code).unwrap_or(false);
                        ui.label(
                            egui::RichText::new(format!("{}: {}", if mine { "You" } else { "Friend" }, m.body))
                                .color(if mine { RAY_CYAN } else { egui::Color32::WHITE }),
                        );
                    }
                    let _ = SocialTransportKind::Relay;
                });
                cols[1].horizontal(|ui| {
                    ui.add(egui::TextEdit::singleline(&mut self.chat_draft).hint_text("Encrypted message…").desired_width(220.0));
                    if ui.button("Send").clicked() {
                        let mut soc = self.social.clone();
                        let name = self.profile.name.clone();
                        let draft = self.chat_draft.clone();
                        let tx = self.tx.clone();
                        let ctx_c = ctx.clone();
                        self.social_op_gen = self.social_op_gen.wrapping_add(1);
                        let gen = self.social_op_gen;
                        self.busy_label = Some("Sending encrypted message…".to_string());
                        thread::spawn(move || {
                            let res = soc
                                .send_text_message(&name, &code, &draft)
                                .map(|_| (soc.state, None, false, true))
                                .map_err(|e| format!("{e:#}"));
                            let _ = tx.send(WorkerMsg::SocialOpDone(gen, res));
                            ctx_c.request_repaint();
                        });
                    }
                });
            } else {
                cols[1].label(egui::RichText::new("Select an accepted friend to chat (E2EE ChaCha20-Poly1305).").color(TEXT_MUTED));
            }
        });
    }

    fn render_settings_tab(&mut self, ui: &mut egui::Ui) {
        ui.heading("Settings");
        ui.add_space(8.0);
        ui.horizontal(|ui| {
            ui.label("prod.keys:");
            let status = if self.settings.valid_keys_path().is_some() { "Configured (not logged)" } else { "Not set" };
            ui.label(egui::RichText::new(status).color(RAY_CYAN));
            if ui.button("Choose prod.keys…").clicked() {
                if let Some(p) = rfd::FileDialog::new().add_filter("Keys", &["keys"]).pick_file() {
                    self.settings.prod_keys_path = Some(p.to_string_lossy().into_owned());
                    self.settings.save();
                }
            }
        });
        ui.add_space(6.0);
        ui.horizontal(|ui| {
            ui.label("Social Relay URL:");
            ui.add(egui::TextEdit::singleline(&mut self.settings.social_relay_url).desired_width(360.0));
            if ui.button("Save Relay").clicked() {
                match normalize_relay_url(&self.settings.social_relay_url) {
                    Some(norm) => {
                        self.settings.social_relay_url = norm.clone();
                        self.social.relay_url = norm;
                        self.settings.save();
                        self.status_info = Some("Saved relay URL.".to_string());
                    }
                    None => {
                        self.status_error = Some(
                            "Invalid relay URL — must start with https:// or http://.".to_string(),
                        );
                    }
                }
            }
        });
        ui.add_space(6.0);
        ui.label(format!("FFmpeg on PATH: {}", if self.has_ffmpeg { "Yes (AV1/HEVC/H.264)" } else { "No (Built-in OpenH264 H.264)" }));
        ui.label(format!("Data Directory: {}", self.data_dir.display()));
        ui.add_space(8.0);
        if ui.add(egui::Button::new("Copy Discord Tester Report").fill(RAY_CYAN)).clicked() {
            let platform = format!("{} {}", std::env::consts::OS, std::env::consts::ARCH);
            let codec_summary = format!(
                "{} (preferred: {})",
                if self.has_ffmpeg { "FFmpeg (AV1/HEVC/H.264)" } else { "OpenH264 (H.264)" },
                self.settings.preferred_stream_codec
            );
            let mut notes = format!("chain={DMSH_CHAIN}");
            if let Some(cli) = &self.mac_client {
                notes.push_str(&format!(", paired={}", cli.config.mac_name));
            }
            let log_tail = self
                .status_error
                .as_deref()
                .or(self.status_info.as_deref())
                .unwrap_or("No recent errors.");
            let report = tester_report::build_discord_report(
                &platform,
                env!("CARGO_PKG_VERSION"),
                &codec_summary,
                &notes,
                log_tail,
            );
            ui.ctx().copy_text(report);
            self.status_info = Some("Copied sanitized Discord tester report to clipboard.".to_string());
        }
        ui.add_space(4.0);
        ui.label(egui::RichText::new("Note: Virtual Carts created by NX18 Ray are N18C-sealed exclusively for NX18 X3 on Apple Silicon (macOS M1–M5, iPad M3+, iPhone/iPad mini A20 / A20 Pro).").small().color(TEXT_MUTED));
    }
}

impl eframe::App for RayApp {
    fn on_exit(&mut self, _gl: Option<&eframe::glow::Context>) {
        self.stop_active_stream();
        if let Some(mut srv) = self.server_handle.take() {
            srv.stop();
        }
    }

    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        self.poll_messages(ctx);

        if self.active_stream.is_some() {
            self.render_stream_player(ctx);
            return;
        }

        egui::TopBottomPanel::top("ray_header")
            .frame(egui::Frame::NONE.fill(BG_CARD).inner_margin(egui::Margin::symmetric(16, 10)))
            .show(ctx, |ui| {
                ui.horizontal(|ui| {
                    if let Some(tex) = &self.logo_tex {
                        ui.image((tex.id(), egui::vec2(38.0, 38.0)));
                    }
                    ui.label(egui::RichText::new("NX18").strong().size(20.0).color(RAY_CYAN));
                    ui.label(egui::RichText::new("RAY").strong().size(20.0).color(RAY_CORAL));
                    ui.add_space(18.0);
                    ui.selectable_value(&mut self.tab, ActiveTab::Stream, "Beam Stream");
                    ui.selectable_value(&mut self.tab, ActiveTab::Carts, "Virtual Carts");
                    ui.selectable_value(&mut self.tab, ActiveTab::Server, "Cart Server");
                    ui.selectable_value(&mut self.tab, ActiveTab::Social, "Friends & Profile");
                    ui.selectable_value(&mut self.tab, ActiveTab::Settings, "Settings");
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        ui.label(egui::RichText::new(&self.profile.name).strong().color(egui::Color32::WHITE));
                    });
                });
            });

        egui::CentralPanel::default()
            .frame(egui::Frame::NONE.fill(BG_OBSIDIAN).inner_margin(16.0))
            .show(ctx, |ui| {
                if let Some(label) = &self.busy_label {
                    ui.horizontal(|ui| {
                        ui.spinner();
                        ui.label(label);
                        if self.busy_frac > 0.0 {
                            ui.add(egui::ProgressBar::new(self.busy_frac).desired_width(180.0));
                        }
                    });
                    ui.add_space(6.0);
                }
                if let Some(err) = self.status_error.clone() {
                    ui.horizontal(|ui| {
                        ui.label(egui::RichText::new(err).color(RAY_CORAL));
                        if ui.small_button("Dismiss").clicked() {
                            self.status_error = None;
                        }
                    });
                } else if let Some(info) = self.status_info.clone() {
                    ui.horizontal(|ui| {
                        ui.label(egui::RichText::new(info).color(RAY_CYAN));
                        if ui.small_button("Dismiss").clicked() {
                            self.status_info = None;
                        }
                    });
                }

                match self.tab {
                    ActiveTab::Stream => self.render_stream_tab(ui, ctx),
                    ActiveTab::Carts => self.render_carts_tab(ui, ctx),
                    ActiveTab::Server => self.render_server_tab(ui),
                    ActiveTab::Social => self.render_social_tab(ui, ctx),
                    ActiveTab::Settings => self.render_settings_tab(ui),
                }
            });
    }
}

impl RayApp {
    fn spawn_scan(&mut self, paths: Vec<PathBuf>, ctx: egui::Context) {
        self.busy_label = Some("Scanning Switch packages…".to_string());
        let keys = self.settings.valid_keys_path();
        let tx = self.tx.clone();
        thread::spawn(move || {
            let res = builder::scan_sources(&paths, keys.as_deref()).map_err(|e| format!("{e:#}"));
            let _ = tx.send(WorkerMsg::ScanDone(res));
            ctx.request_repaint();
        });
    }
}

fn load_texture_from_bytes(ctx: &egui::Context, name: &str, bytes: &[u8]) -> Option<egui::TextureHandle> {
    let img = image::load_from_memory(bytes).ok()?.to_rgba8();
    let size = [img.width() as usize, img.height() as usize];
    let color = egui::ColorImage::from_rgba_unmultiplied(size, img.as_raw());
    Some(ctx.load_texture(name, color, egui::TextureOptions::LINEAR))
}

fn load_window_icon() -> Option<egui::IconData> {
    let img = image::load_from_memory(RAY_MARK_BYTES).ok()?.to_rgba8();
    let (w, h) = img.dimensions();
    Some(egui::IconData {
        rgba: img.into_raw(),
        width: w,
        height: h,
    })
}

fn apply_ray_theme(ctx: &egui::Context) {
    let mut visuals = egui::Visuals::dark();
    visuals.panel_fill = BG_OBSIDIAN;
    visuals.window_fill = BG_CARD;
    visuals.widgets.inactive.bg_fill = BG_ELEVATED;
    visuals.selection.bg_fill = egui::Color32::from_rgb(0, 125, 165);
    ctx.set_visuals(visuals);
}

pub fn run_gui(initial_target: Option<String>) -> anyhow::Result<()> {
    let mut vp = egui::ViewportBuilder::default()
        .with_title("NX18 Ray")
        .with_inner_size([1120.0, 740.0])
        .with_min_inner_size([840.0, 560.0]);
    if let Some(icon) = load_window_icon() {
        vp = vp.with_icon(icon);
    }
    let options = eframe::NativeOptions {
        viewport: vp,
        ..Default::default()
    };
    eframe::run_native(
        "NX18 Ray",
        options,
        Box::new(move |cc| Ok(Box::new(RayApp::new(cc, initial_target)))),
    )
    .map_err(|e| anyhow::anyhow!("eframe error: {e}"))
}
