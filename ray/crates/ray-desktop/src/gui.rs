//! NX18 Ray Desktop GUI (`eframe` / `egui`) for Windows & Linux:
//! - Mac `NX 18 Beam`-inspired split-rail sidebar & grouped dark glass cards
//! - Beam Stream client (HEVC 10-bit / HEVC / AV1 / H.264, LAN UDP + WAN Tunnel, gamepad + keyboard + touch)
//! - Virtual Carts & Tools (Build, Batch, Inspect, Enrich, Verify Integrity, PSO Seed, FAT32 Split/Join)
//! - Beam Link Cart Server (serve `.nx` carts to Mac/iPhone/iPad over LAN)
//! - Friends & Profile (linked Mac sync OR standalone identity, Friend Code, presence, E2EE chat)
//! - Settings (`prod.keys`, defaults, FFmpeg decoder status, relay URL, tester diagnostics)

use crate::audio_out::AudioOutput;
use crate::gpu_postfx::{self, GlowPostFxRenderer, RayPostFxMode};
use crate::settings::RaySettings;
use std::sync::Mutex;
use crate::theme::{
    self, NavIcon, BG_CARD, BG_ELEVATED, BG_HEADER, BG_INPUT, BG_SIDEBAR, BORDER_STRONG,
    BORDER_SUBTLE, RAY_CORAL, RAY_CYAN, STATUS_AMBER, STATUS_GREEN, TEXT_DIM, TEXT_MUTED,
    TEXT_PRIMARY,
};
use crate::video_dec::{self, AsyncVideoPipeline, DecodedFrameQueue};
use eframe::egui::{self, Color32, CornerRadius, Margin, Stroke, StrokeKind, Vec2};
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
    SocialStateSnapshot,
};
use nx18_ray_core::stream_conn::{StreamEvent, StreamSessionConfig, StreamStats, StreamWorker};
use nx18_ray_core::stream_proto::{InputPacket, TouchPoint};
use nx18_ray_core::tester_report;
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering as AtomicOrdering};
use std::sync::mpsc::{self, Receiver};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

const RAY_EMBLEM_BYTES: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/nx18-ray-emblem.png"));
const RAY_TITLE_BYTES: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/nx18-ray-title.png"));
const RAY_WORDMARK_BYTES: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/nx18-ray-wordmark.png"));
const RAY_WINICON_BYTES: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/nx18-ray-winicon.png"));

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
    MacLogoDone { title_id: String, bytes: Vec<u8> },
    MacSocialSyncDone(Result<(String, SocialSyncPayload), String>),
    SocialOpDone(u64, Result<(SocialStateSnapshot, Option<String>, bool, bool), String>),
    StreamStartDone(Result<(String, nx18_ray_core::beam_client::StreamStartResponse), String>),
    GameShareJoinDone(Result<(String, u16, nx18_ray_core::beam_client::StreamStartResponse), String>),
    StreamFailed(String),
}

struct ActiveStream {
    title: String,
    worker: StreamWorker,
    _video_pipe: Arc<AsyncVideoPipeline>,
    frame_queue: Arc<DecodedFrameQueue>,
    texture: Option<egui::TextureHandle>,
    last_frame_size: Option<[usize; 2]>,
    stats: StreamStats,
    decode_ms: f32,
    assigned_player: u8,
    join_code: Option<String>,
    gameshare_endpoint: Option<(String, u16)>,
    show_hud: bool,
    show_stats: bool,
    touch_mode: bool,
    is_fullscreen: bool,
    hud_combo_latched: bool,
    last_hud_rect: Option<egui::Rect>,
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

    emblem_tex: Option<egui::TextureHandle>,
    title_logo_tex: Option<egui::TextureHandle>,
    wordmark_tex: Option<egui::TextureHandle>,
    avatar_tex: Option<egui::TextureHandle>,

    // Global status & async channel
    busy_label: Option<String>,
    busy_frac: f32,
    busy_started_at: Option<Instant>,
    busy_log: Vec<String>,
    busy_last_log_prefix: String,
    show_busy_details: bool,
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
    library_search: String,
    show_gameshare_drawer: bool,
    mac_games: Vec<RemoteGame>,
    mac_art_cache: HashMap<String, egui::TextureHandle>,
    mac_logo_cache: HashMap<String, egui::TextureHandle>,
    active_stream: Option<ActiveStream>,
    gpu_postfx: Arc<Mutex<GlowPostFxRenderer>>,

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
        theme::apply_ray_theme(&cc.egui_ctx);
        let settings = RaySettings::load();
        let data_dir = RaySettings::data_dir();
        let profile = Nx18Profile::load(&data_dir);
        let profile_name_edit = profile.name.clone();
        let social = SocialService::load(&data_dir, Some(&settings.social_relay_url));
        let mac_client = PairedMacConfig::load(&data_dir).map(|c| Arc::new(MacBeamClient::new(c)));
        let (tx, rx) = mpsc::channel();
        let has_ffmpeg = video_dec::ffmpeg_available();

        let emblem_tex = load_texture_from_bytes(&cc.egui_ctx, "ray_emblem", RAY_EMBLEM_BYTES);
        let title_logo_tex = load_texture_from_bytes(&cc.egui_ctx, "ray_title_logo", RAY_TITLE_BYTES);
        let wordmark_tex = load_texture_from_bytes(&cc.egui_ctx, "ray_wordmark", RAY_WORDMARK_BYTES);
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
            emblem_tex,
            title_logo_tex,
            wordmark_tex,
            avatar_tex,
            busy_label: None,
            busy_frac: 0.0,
            busy_started_at: None,
            busy_log: Vec::new(),
            busy_last_log_prefix: String::new(),
            show_busy_details: false,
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
            library_search: String::new(),
            show_gameshare_drawer: false,
            mac_games: Vec::new(),
            mac_art_cache: HashMap::new(),
            mac_logo_cache: HashMap::new(),
            active_stream: None,
            gpu_postfx: Arc::new(Mutex::new(GlowPostFxRenderer::new())),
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
                app.open_inspect_cart(p, cc.egui_ctx.clone());
            }
        }
        if let Some(cli) = mac_client {
            app.refresh_mac_games(cli, cc.egui_ctx.clone());
        }
        app
    }

    fn open_inspect_cart(&mut self, p: PathBuf, ctx: egui::Context) {
        self.inspect_path = Some(p.clone());
        self.enrich_updates.clear();
        self.enrich_dlcs.clear();
        self.last_enrich = None;
        if p.is_file() {
            self.busy_label = Some("Inspecting .nx Virtual Cart…".to_string());
            self.busy_frac = 0.0;
            let tx = self.tx.clone();
            thread::spawn(move || {
                let res = nx18_ios_core::nx_format::inspect_nx_archive_ex(&p, false)
                    .map_err(|e| format!("{e:#}"));
                let _ = tx.send(WorkerMsg::InspectDone(res));
                ctx.request_repaint();
            });
        }
    }

    fn refresh_mac_games(&self, cli: Arc<MacBeamClient>, ctx: egui::Context) {
        let tx = self.tx.clone();
        thread::spawn(move || {
            let res = cli.list_games().map_err(|e| format!("{e:#}"));
            let mut games_for_art = res.as_ref().ok().cloned().unwrap_or_default();
            let _ = tx.send(WorkerMsg::MacGamesDone(res));
            ctx.request_repaint();

            // Prioritize streamable titles first so every visible library card gets art & logo fast.
            games_for_art.sort_by_key(|g| !g.can_stream);
            let streamable_count = games_for_art.iter().filter(|g| g.can_stream).count();
            let limit = streamable_count.max(24);
            games_for_art.truncate(limit);
            if games_for_art.is_empty() {
                return;
            }
            let shared_games = Arc::new(games_for_art);
            let cursor = Arc::new(AtomicUsize::new(0));
            let worker_count = shared_games.len().min(4);
            let mut joins = Vec::with_capacity(worker_count);
            for _ in 0..worker_count {
                let cli_c = Arc::clone(&cli);
                let games_c = Arc::clone(&shared_games);
                let cursor_c = Arc::clone(&cursor);
                let tx_c = tx.clone();
                let ctx_c = ctx.clone();
                joins.push(thread::spawn(move || {
                    loop {
                        let idx = cursor_c.fetch_add(1, AtomicOrdering::Relaxed);
                        let Some(g) = games_c.get(idx) else {
                            break;
                        };
                        let tid = g.title_id.to_ascii_uppercase();
                        if let Ok(bytes) = cli_c.fetch_game_art(&tid) {
                            if !bytes.is_empty() {
                                let _ = tx_c.send(WorkerMsg::MacArtDone {
                                    title_id: tid.clone(),
                                    bytes,
                                });
                                ctx_c.request_repaint();
                            }
                        }
                        if let Ok(bytes) = cli_c.fetch_game_logo(&tid) {
                            if !bytes.is_empty() {
                                let _ = tx_c.send(WorkerMsg::MacLogoDone {
                                    title_id: tid,
                                    bytes,
                                });
                                ctx_c.request_repaint();
                            }
                        }
                    }
                }));
            }
            for j in joins {
                let _ = j.join();
            }
        });
    }

    fn poll_messages(&mut self, ctx: &egui::Context) {
        while let Ok(msg) = self.rx.try_recv() {
            match msg {
                WorkerMsg::ScanDone(Ok(games)) => {
                    self.busy_label = None;
                    self.busy_frac = 0.0;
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
                    self.busy_frac = 0.0;
                    self.status_error = Some(e);
                }
                WorkerMsg::BuildProgress { step, frac } => {
                    if self.busy_started_at.is_none() {
                        self.busy_started_at = Some(Instant::now());
                        self.busy_log.clear();
                        self.busy_last_log_prefix.clear();
                    }
                    let prefix = step.split(" · ").next().unwrap_or(&step).trim().to_ascii_lowercase();
                    if !prefix.is_empty() && prefix != self.busy_last_log_prefix {
                        self.busy_last_log_prefix = prefix;
                        let secs = self
                            .busy_started_at
                            .map(|t| t.elapsed().as_secs())
                            .unwrap_or(0);
                        self.busy_log.push(format!("[{:02}:{:02}] {step}", secs / 60, secs % 60));
                        if self.busy_log.len() > 40 {
                            let drop_n = self.busy_log.len() - 40;
                            self.busy_log.drain(0..drop_n);
                        }
                    }
                    self.busy_label = Some(step);
                    self.busy_frac = frac;
                }
                WorkerMsg::BuildDone(Ok(rep)) => {
                    self.busy_label = None;
                    self.busy_frac = 0.0;
                    self.busy_started_at = None;
                    self.status_info = Some(format!(
                        "Built {} ({}, N18C sealed).",
                        rep.name,
                        theme::format_bytes(rep.archive_size)
                    ));
                    self.last_report = Some(rep);
                }
                WorkerMsg::BuildDone(Err(e)) => {
                    self.busy_label = None;
                    self.busy_frac = 0.0;
                    self.busy_started_at = None;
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
                    self.show_gameshare_drawer = false;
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
                WorkerMsg::MacLogoDone { title_id, bytes } => {
                    if let Some(tex) = load_trimmed_logo_texture(ctx, &format!("logo_{title_id}"), &bytes) {
                        self.mac_logo_cache.insert(title_id, tex);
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
        let frame_queue = Arc::new(DecodedFrameQueue::new());
        let decode_sink_slot: Arc<std::sync::OnceLock<Arc<dyn Fn(u64) + Send + Sync>>> =
            Arc::new(std::sync::OnceLock::new());
        let decode_sink_c = Arc::clone(&decode_sink_slot);
        let ctx_c = ctx.clone();
        let allow_ff = self.has_ffmpeg;
        let tx = self.tx.clone();
        let on_frame: Arc<dyn Fn(u64) + Send + Sync> = {
            let ctx_ff = ctx_c.clone();
            Arc::new(move |decode_us| {
                if let Some(sink) = decode_sink_c.get() {
                    sink(decode_us);
                }
                ctx_ff.request_repaint();
            })
        };
        let on_error: Arc<dyn Fn(String) + Send + Sync> = {
            let tx_err = tx.clone();
            let ctx_err = ctx_c.clone();
            Arc::new(move |err| {
                let _ = tx_err.send(WorkerMsg::StreamFailed(err));
                ctx_err.request_repaint();
            })
        };
        let video_pipe = Arc::new(AsyncVideoPipeline::start(
            allow_ff,
            Arc::clone(&frame_queue),
            Some(on_frame),
            Some(on_error),
        ));
        let video_pipe_c = Arc::clone(&video_pipe);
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
        match StreamWorker::start(cfg, move |ev| {
            match ev {
                StreamEvent::VideoConfig(vc) => {
                    video_pipe_c.submit_config(vc);
                }
                StreamEvent::VideoFrame { config, frame } => {
                    video_pipe_c.submit_frame(config, frame);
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
                let _ = decode_sink_slot.set(worker.decode_report_sink());
                self.social.presence = FriendPresence::InGame;
                self.social.active_title_id = Some(resp.title_id.clone());
                self.social.active_game_name = Some(title.clone());
                self.active_stream = Some(ActiveStream {
                    title,
                    worker,
                    _video_pipe: video_pipe,
                    frame_queue,
                    texture: None,
                    last_frame_size: None,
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
                    show_hud: false,
                    show_stats: false,
                    touch_mode: false,
                    is_fullscreen: false,
                    hud_combo_latched: false,
                    last_hud_rect: None,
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

    fn stop_active_stream(&mut self, ctx: Option<&egui::Context>) {
        let mut gs_leave: Option<(String, u16, String, u8)> = None;
        if let Some(mut st) = self.active_stream.take() {
            if st.is_fullscreen {
                if let Some(c) = ctx {
                    c.send_viewport_cmd(egui::ViewportCommand::Fullscreen(false));
                }
            }
            if let (Some((host, port)), Some(code)) = (st.gameshare_endpoint.take(), st.join_code.take()) {
                gs_leave = Some((host, port, code, st.assigned_player));
            }
            st.worker.stop();
            if let Ok(mut pfx) = self.gpu_postfx.lock() {
                pfx.reset_stream();
            }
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
        let emblem_id = self.emblem_tex.as_ref().map(|t| t.id());
        egui::CentralPanel::default()
            .frame(egui::Frame::NONE.fill(Color32::BLACK))
            .show(ctx, |ui| {
                let rect = ui.max_rect();
                if let Some(st) = self.active_stream.as_mut() {
                    st.stats = st.worker.stats();
                    st.frame_queue.update_network_jitter(st.stats.jitter_ms, st.stats.fps);
                    let (maybe_frame, next_delay) =
                        st.frame_queue.pop_for_display(Instant::now(), st.stats.fps);
                    let pfx_mode = RayPostFxMode::from_id(&self.settings.stream_post_fx);
                    let pfx_available = pfx_mode != RayPostFxMode::Off
                        && self.gpu_postfx.lock().map(|g| g.is_available()).unwrap_or(false);
                    if let Some(decoded) = maybe_frame {
                        st.decode_ms = decoded.decode_us as f32 / 1000.0;
                        st.last_frame_size = Some(decoded.image.size);
                        if pfx_available {
                            if let Ok(mut pfx) = self.gpu_postfx.lock() {
                                pfx.stage_color_image(&decoded.image);
                            }
                            // Seed st.texture once so toggling post-FX back to Off never flashes "Connecting...".
                            if st.texture.is_none() {
                                st.texture = Some(ctx.load_texture(
                                    "stream_video",
                                    decoded.image,
                                    egui::TextureOptions::LINEAR,
                                ));
                            }
                        } else if let Some(tex) = st.texture.as_mut() {
                            tex.set(decoded.image, egui::TextureOptions::LINEAR);
                        } else {
                            st.texture = Some(ctx.load_texture(
                                "stream_video",
                                decoded.image,
                                egui::TextureOptions::LINEAR,
                            ));
                        }
                    }

                    // Aspect-fit video frame (Rust-GPU GL shader when a visual filter is active) or connecting overlay
                    let use_gpu_pfx = pfx_available
                        && self.gpu_postfx.lock().map(|g| g.has_frame()).unwrap_or(false);
                    let frame_size_vec = st
                        .last_frame_size
                        .map(|[w, h]| Vec2::new(w as f32, h as f32))
                        .or_else(|| st.texture.as_ref().map(|t| t.size_vec2()));
                    if let Some(ts) = frame_size_vec {
                        let scale = (rect.width() / ts.x.max(1.0)).min(rect.height() / ts.y.max(1.0));
                        let draw_size = ts * scale;
                        let draw_rect = egui::Rect::from_center_size(rect.center(), draw_size);
                        if use_gpu_pfx {
                            ui.painter().add(gpu_postfx::make_paint_callback(
                                Arc::clone(&self.gpu_postfx),
                                draw_rect,
                                pfx_mode,
                            ));
                        } else if let Some(tex) = &st.texture {
                            ui.painter().image(
                                tex.id(),
                                draw_rect,
                                egui::Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)),
                                Color32::WHITE,
                            );
                        }
                    } else {
                        ui.centered_and_justified(|ui| {
                            ui.vertical_centered(|ui| {
                                ui.add_space(rect.height() * 0.28);
                                if let Some(eid) = emblem_id {
                                    ui.image((eid, Vec2::splat(64.0)));
                                    ui.add_space(10.0);
                                }
                                ui.label(
                                    egui::RichText::new(format!("Connecting to {}…", st.title))
                                        .color(TEXT_PRIMARY)
                                        .strong()
                                        .size(19.0),
                                );
                                ui.add_space(8.0);
                                ui.horizontal(|ui| {
                                    ui.add_space((ui.available_width() - 220.0).max(0.0) * 0.5);
                                    theme::gradient_progress_bar(ui, None, 220.0, 6.0);
                                });
                                ui.add_space(10.0);
                                ui.label(
                                    egui::RichText::new(if st.stats.is_tunnel {
                                        "Remote Encrypted Tunnel"
                                    } else {
                                        "Direct LAN UDP · Low-Latency Stream"
                                    })
                                    .color(RAY_CYAN)
                                    .size(12.5),
                                );
                                ui.add_space(14.0);
                                if theme::secondary_button(ui, "Cancel").clicked() {
                                    should_close = true;
                                }
                            });
                        });
                    }

                    // Top-edge double-click/tap + Esc + controller shortcut HUD toggling
                    let mut toggle_fullscreen = false;
                    let mut suppress_touch_this_frame = false;
                    let mut inp = InputPacket {
                        player_idx: st.assigned_player,
                        ..Default::default()
                    };
                    ctx.input(|i| {
                        if i.pointer.button_double_clicked(egui::PointerButton::Primary) {
                            if let Some(pos) = i.pointer.interact_pos().or_else(|| i.pointer.latest_pos()) {
                                let top_zone_h = (rect.height() * 0.18).max(96.0);
                                let on_hud = st.show_hud
                                    && st.last_hud_rect.map_or(false, |r| r.contains(pos));
                                if pos.y <= rect.top() + top_zone_h && !on_hud {
                                    st.show_hud = !st.show_hud;
                                    suppress_touch_this_frame = true;
                                }
                            }
                        }
                        if i.key_pressed(egui::Key::Escape) {
                            st.show_hud = !st.show_hud;
                        }
                        if i.key_pressed(egui::Key::F11)
                            || (i.modifiers.alt && i.key_pressed(egui::Key::Enter))
                        {
                            toggle_fullscreen = true;
                        }
                        if i.key_down(egui::Key::Z) { inp.buttons |= 1 << 0; }
                        if i.key_down(egui::Key::X) { inp.buttons |= 1 << 1; }
                        if i.key_down(egui::Key::A) { inp.buttons |= 1 << 2; }
                        if i.key_down(egui::Key::S) { inp.buttons |= 1 << 3; }
                        if i.key_down(egui::Key::Q) { inp.buttons |= 1 << 6; }
                        if i.key_down(egui::Key::E) { inp.buttons |= 1 << 7; }
                        if i.key_down(egui::Key::Enter) && !i.modifiers.alt { inp.buttons |= 1 << 10; }
                        if i.key_down(egui::Key::ArrowLeft) { inp.buttons |= 1 << 12; }
                        if i.key_down(egui::Key::ArrowUp) { inp.buttons |= 1 << 13; }
                        if i.key_down(egui::Key::ArrowRight) { inp.buttons |= 1 << 14; }
                        if i.key_down(egui::Key::ArrowDown) { inp.buttons |= 1 << 15; }
                        if st.touch_mode && !suppress_touch_this_frame && i.pointer.primary_down() {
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
                        let any_connected = g.gamepads().any(|(_, p)| p.is_connected());
                        let mut any_hud_combo = false;
                        for (_, pad) in g.gamepads() {
                            if any_connected && !pad.is_connected() {
                                continue;
                            }
                            let l3_r3 = pad.is_pressed(GilButton::LeftThumb)
                                && pad.is_pressed(GilButton::RightThumb);
                            let sel_start = pad.is_pressed(GilButton::Select)
                                && pad.is_pressed(GilButton::Start);
                            let mode_btn = pad.is_pressed(GilButton::Mode);
                            if l3_r3 || sel_start || mode_btn {
                                any_hud_combo = true;
                            }
                            if pad.is_pressed(GilButton::East) { inp.buttons |= 1 << 0; }
                            if pad.is_pressed(GilButton::South) { inp.buttons |= 1 << 1; }
                            if pad.is_pressed(GilButton::North) { inp.buttons |= 1 << 2; }
                            if pad.is_pressed(GilButton::West) { inp.buttons |= 1 << 3; }
                            if pad.is_pressed(GilButton::LeftThumb) { inp.buttons |= 1 << 4; }
                            if pad.is_pressed(GilButton::RightThumb) { inp.buttons |= 1 << 5; }
                            if pad.is_pressed(GilButton::LeftTrigger) { inp.buttons |= 1 << 6; }
                            if pad.is_pressed(GilButton::RightTrigger) { inp.buttons |= 1 << 7; }
                            if pad.is_pressed(GilButton::LeftTrigger2)
                                || pad.button_data(GilButton::LeftTrigger2).map(|d| d.value() > 0.35).unwrap_or(false)
                            {
                                inp.buttons |= 1 << 8;
                            }
                            if pad.is_pressed(GilButton::RightTrigger2)
                                || pad.button_data(GilButton::RightTrigger2).map(|d| d.value() > 0.35).unwrap_or(false)
                            {
                                inp.buttons |= 1 << 9;
                            }
                            if pad.is_pressed(GilButton::Start) { inp.buttons |= 1 << 10; }
                            if pad.is_pressed(GilButton::Select) { inp.buttons |= 1 << 11; }
                            if pad.is_pressed(GilButton::DPadLeft) { inp.buttons |= 1 << 12; }
                            if pad.is_pressed(GilButton::DPadUp) { inp.buttons |= 1 << 13; }
                            if pad.is_pressed(GilButton::DPadRight) { inp.buttons |= 1 << 14; }
                            if pad.is_pressed(GilButton::DPadDown) { inp.buttons |= 1 << 15; }
                            let lx = (pad.value(Axis::LeftStickX).clamp(-1.0, 1.0) * 32767.0) as i32;
                            let ly = (pad.value(Axis::LeftStickY).clamp(-1.0, 1.0) * 32767.0) as i32;
                            let rx = (pad.value(Axis::RightStickX).clamp(-1.0, 1.0) * 32767.0) as i32;
                            let ry = (pad.value(Axis::RightStickY).clamp(-1.0, 1.0) * 32767.0) as i32;
                            if lx.abs() > inp.lx.abs() { inp.lx = lx; }
                            if ly.abs() > inp.ly.abs() { inp.ly = ly; }
                            if rx.abs() > inp.rx.abs() { inp.rx = rx; }
                            if ry.abs() > inp.ry.abs() { inp.ry = ry; }
                        }
                        if any_hud_combo {
                            inp.buttons &= !((1 << 4) | (1 << 5) | (1 << 10) | (1 << 11));
                            if !st.hud_combo_latched {
                                st.hud_combo_latched = true;
                                st.show_hud = !st.show_hud;
                            }
                        } else {
                            st.hud_combo_latched = false;
                        }
                    }
                    st.worker.update_input(inp);

                    let hud_visible = st.show_hud;

                    if hud_visible {
                        let area_resp = egui::Area::new(egui::Id::new("ray_stream_hud"))
                            .anchor(egui::Align2::CENTER_TOP, [0.0, 14.0])
                            .show(ctx, |ui| {
                                egui::Frame::NONE
                                    .fill(Color32::from_rgba_unmultiplied(13, 17, 25, 224))
                                    .corner_radius(CornerRadius::same(24))
                                    .stroke(Stroke::new(1.0_f32, BORDER_STRONG))
                                    .inner_margin(Margin::symmetric(14, 7))
                                    .show(ui, |ui| {
                                        ui.horizontal(|ui| {
                                            ui.spacing_mut().item_spacing.x = 8.0;
                                            let end_btn = egui::Button::new(
                                                egui::RichText::new("End Stream").strong().size(12.0).color(Color32::WHITE),
                                            )
                                            .fill(RAY_CORAL)
                                            .corner_radius(CornerRadius::same(14))
                                            .min_size(Vec2::new(0.0, 26.0));
                                            if ui.add(end_btn).on_hover_cursor(egui::CursorIcon::PointingHand).clicked() {
                                                should_close = true;
                                            }
                                            ui.label(
                                                egui::RichText::new(format!("P{}", st.assigned_player + 1))
                                                    .strong()
                                                    .monospace()
                                                    .size(12.0)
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
                                            ui.label(
                                                egui::RichText::new(format!(
                                                    "{}×{} · {} · {} fps · {}",
                                                    st.stats.width,
                                                    st.stats.height,
                                                    st.stats.codec_label,
                                                    st.stats.fps,
                                                    if st.stats.is_tunnel { "WAN" } else { "LAN" }
                                                ))
                                                .monospace()
                                                .size(12.0)
                                                .color(TEXT_PRIMARY),
                                            );
                                            if st.show_stats {
                                                let (q_depth, q_target) = st.frame_queue.snapshot_depths();
                                                ui.label(
                                                    egui::RichText::new(format!(
                                                        "RTT {:.1}ms · Jit {:.0}ms · Q {q_depth}/{q_target} · Dec {:.1}ms · Loss {:.1}% · FEC {}",
                                                        st.stats.rtt_ms,
                                                        st.stats.jitter_ms,
                                                        st.decode_ms,
                                                        st.stats.loss_pct,
                                                        st.stats.fec_recovered
                                                    ))
                                                    .monospace()
                                                    .size(11.5)
                                                    .color(RAY_CYAN),
                                                );
                                            }
                                            if ui.selectable_label(st.show_stats, "Stats").clicked() {
                                                st.show_stats = !st.show_stats;
                                            }
                                            let cur_pfx = RayPostFxMode::from_id(&self.settings.stream_post_fx);
                                            let pfx_btn_label = format!("FX: {}", cur_pfx.label());
                                            if ui.selectable_label(cur_pfx != RayPostFxMode::Off, pfx_btn_label).clicked() {
                                                self.settings.stream_post_fx = cur_pfx.next().id().to_string();
                                                self.settings.save();
                                            }
                                            if ui.selectable_label(st.touch_mode, "Touch").clicked() {
                                                st.touch_mode = !st.touch_mode;
                                            }
                                            let fs_label = if st.is_fullscreen { "Windowed" } else { "Fullscreen" };
                                            if ui.selectable_label(st.is_fullscreen, fs_label).clicked() {
                                                toggle_fullscreen = true;
                                            }
                                            if ui.button("Hide (Esc)").clicked() {
                                                st.show_hud = false;
                                            }
                                        });
                                    });
                            });
                        st.last_hud_rect = Some(area_resp.response.rect);
                    } else {
                        st.last_hud_rect = None;
                    }
                    if toggle_fullscreen {
                        st.is_fullscreen = !st.is_fullscreen;
                        ctx.send_viewport_cmd(egui::ViewportCommand::Fullscreen(st.is_fullscreen));
                    }
                    if let Some(err) = st.error.as_deref() {
                        let err_text = err.to_string();
                        egui::Area::new(egui::Id::new("ray_stream_error_banner"))
                            .anchor(egui::Align2::CENTER_TOP, [0.0, 64.0])
                            .show(ctx, |ui| {
                                egui::Frame::NONE
                                    .fill(Color32::from_rgba_unmultiplied(64, 16, 26, 238))
                                    .corner_radius(CornerRadius::same(12))
                                    .stroke(Stroke::new(1.0_f32, RAY_CORAL.gamma_multiply(0.6)))
                                    .inner_margin(Margin::symmetric(14, 8))
                                    .show(ui, |ui| {
                                        ui.horizontal(|ui| {
                                            ui.label(egui::RichText::new(err_text).color(RAY_CORAL).strong());
                                            if ui.small_button("Dismiss").clicked() {
                                                st.error = None;
                                            }
                                        });
                                    });
                            });
                    }
                    ctx.request_repaint_after(next_delay.min(Duration::from_millis(16)));
                }
            });
        if should_close {
            self.stop_active_stream(Some(ctx));
        }
    }

    fn render_gameshare_join_card(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        theme::section_card(ui, Some("GAMESHARE PARTY (P2–P4)"), |ui| {
            ui.label(
                egui::RichText::new(
                    "Join a host Mac's live GameShare session directly without pairing using its 6-character party code.",
                )
                .size(12.0)
                .color(TEXT_MUTED),
            );
            ui.add_space(6.0);
            ui.horizontal_wrapped(|ui| {
                ui.label(egui::RichText::new("Host IP").small().color(TEXT_MUTED));
                ui.add(egui::TextEdit::singleline(&mut self.gs_host).hint_text("10.0.0.28").desired_width(148.0));
                ui.label(egui::RichText::new("Port").small().color(TEXT_MUTED));
                ui.add(egui::TextEdit::singleline(&mut self.gs_port).desired_width(68.0));
                ui.label(egui::RichText::new("Join Code").small().color(TEXT_MUTED));
                ui.add(egui::TextEdit::singleline(&mut self.gs_code).hint_text("AB12CD").desired_width(96.0));
                if theme::primary_button(ui, "Join Party", RAY_CORAL, Some(NavIcon::Play), Vec2::new(108.0, 30.0))
                    .clicked()
                {
                    let host = self.gs_host.trim().to_string();
                    let port = self.gs_port.parse::<u16>().unwrap_or(41818);
                    let code = self.gs_code.trim().to_string();
                    let tx = self.tx.clone();
                    let ctx_c = ctx.clone();
                    self.busy_label = Some("Joining GameShare party…".to_string());
                    self.busy_frac = 0.0;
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
        if self.mac_client.is_none() {
            theme::section_card(ui, Some("PAIR WITH MAC NX 18 BEAM"), |ui| {
                ui.horizontal(|ui| {
                    if let Some(wm) = &self.wordmark_tex {
                        ui.image((wm.id(), Vec2::splat(96.0)));
                        ui.add_space(12.0);
                    }
                    ui.vertical(|ui| {
                        ui.label(
                            egui::RichText::new("Stream your Mac NX 18 library at low latency")
                                .size(16.0)
                                .strong()
                                .color(TEXT_PRIMARY),
                        );
                        ui.add_space(3.0);
                        ui.label(
                            egui::RichText::new(
                                "Enter your Mac's LAN IP, port (default 41818), and the 6-digit code from Mac Beam → Settings → Multiplayer & LAN. WAN / Cellular relay access is synced automatically.",
                            )
                            .size(12.5)
                            .color(TEXT_MUTED),
                        );
                        ui.add_space(10.0);
                        ui.horizontal_wrapped(|ui| {
                            ui.label(egui::RichText::new("Mac IP").small().color(TEXT_MUTED));
                            ui.add(egui::TextEdit::singleline(&mut self.pair_host).hint_text("10.0.0.28").desired_width(150.0));
                            ui.label(egui::RichText::new("Port").small().color(TEXT_MUTED));
                            ui.add(egui::TextEdit::singleline(&mut self.pair_port).desired_width(70.0));
                            ui.label(egui::RichText::new("6-Digit Code").small().color(TEXT_MUTED));
                            ui.add(egui::TextEdit::singleline(&mut self.pair_code).hint_text("123456").desired_width(96.0));
                            if theme::primary_button(ui, "Pair Mac", RAY_CYAN, Some(NavIcon::Link), Vec2::new(110.0, 32.0))
                                .clicked()
                            {
                                let host = self.pair_host.clone();
                                let port = self.pair_port.parse::<u16>().unwrap_or(41818);
                                let code = self.pair_code.clone();
                                let tx = self.tx.clone();
                                let ctx_c = ctx.clone();
                                self.busy_label = Some("Pairing with Mac NX 18 Beam…".to_string());
                                self.busy_frac = 0.0;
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
                });
            });
            ui.add_space(14.0);
            self.render_gameshare_join_card(ui, ctx);
            return;
        }

        if self.show_gameshare_drawer {
            self.render_gameshare_join_card(ui, ctx);
            ui.add_space(12.0);
        }

        // Compact Stream Quality & Search Bar Card
        theme::section_card(ui, None, |ui| {
            let mut settings_changed = false;
            ui.horizontal_wrapped(|ui| {
                // Search field with painted magnifying glass
                egui::Frame::NONE
                    .fill(BG_INPUT)
                    .corner_radius(CornerRadius::same(9))
                    .stroke(Stroke::new(1.0_f32, BORDER_SUBTLE))
                    .inner_margin(Margin::symmetric(8, 4))
                    .show(ui, |ui| {
                        ui.horizontal(|ui| {
                            ui.spacing_mut().item_spacing.x = 6.0;
                            let (ir, _) = ui.allocate_exact_size(Vec2::splat(14.0), egui::Sense::hover());
                            theme::paint_icon(ui.painter(), ir, NavIcon::Search, TEXT_MUTED);
                            ui.add(
                                egui::TextEdit::singleline(&mut self.library_search)
                                    .frame(false)
                                    .hint_text("Filter library…")
                                    .desired_width(148.0),
                            );
                        });
                    });

                ui.add_space(4.0);
                ui.label(egui::RichText::new("Codec").small().color(TEXT_MUTED));
                let prev_codec = self.settings.preferred_stream_codec.clone();
                egui::ComboBox::from_id_salt("ray_codec")
                    .selected_text(match self.settings.preferred_stream_codec.as_str() {
                        "av1" => "AV1",
                        "hevc10" => "HEVC 10-bit",
                        "hevc" => "HEVC",
                        "h264" => "H.264",
                        _ => "Auto (HEVC 10-bit)",
                    })
                    .show_ui(ui, |ui| {
                        ui.selectable_value(&mut self.settings.preferred_stream_codec, "auto".to_string(), "Auto (HEVC 10-bit)");
                        ui.selectable_value(&mut self.settings.preferred_stream_codec, "hevc10".to_string(), "HEVC 10-bit");
                        ui.selectable_value(&mut self.settings.preferred_stream_codec, "hevc".to_string(), "HEVC");
                        ui.selectable_value(&mut self.settings.preferred_stream_codec, "av1".to_string(), "AV1");
                        ui.selectable_value(&mut self.settings.preferred_stream_codec, "h264".to_string(), "H.264");
                    });
                if self.settings.preferred_stream_codec != prev_codec {
                    settings_changed = true;
                }

                if theme::segmented_pills(
                    ui,
                    "ray_res_pills",
                    &mut self.settings.stream_720p,
                    &[(false, "1080p"), (true, "720p")],
                ) {
                    settings_changed = true;
                }
                if theme::segmented_pills(
                    ui,
                    "ray_fps_pills",
                    &mut self.settings.stream_fps,
                    &[(60, "60 fps"), (120, "120 fps")],
                ) {
                    settings_changed = true;
                }

                let mut mbps = (self.settings.stream_bitrate_kbps / 1000).clamp(3, 50);
                if ui
                    .add(egui::Slider::new(&mut mbps, 3..=50).suffix(" Mbps").fixed_decimals(0))
                    .changed()
                {
                    self.settings.stream_bitrate_kbps = mbps * 1000;
                    settings_changed = true;
                }

                ui.label(egui::RichText::new("HDR").small().color(TEXT_MUTED));
                if theme::ios_toggle(ui, &mut self.settings.stream_hdr).changed() {
                    settings_changed = true;
                }

                ui.label(egui::RichText::new("Mute Mac").small().color(TEXT_MUTED));
                if theme::ios_toggle(ui, &mut self.settings.stream_mute_mac_audio).changed() {
                    settings_changed = true;
                }

                ui.add_space(4.0);
                ui.label(egui::RichText::new("Filter (Rust-GPU)").small().color(TEXT_MUTED));
                let prev_pfx = self.settings.stream_post_fx.clone();
                let cur_pfx = RayPostFxMode::from_id(&self.settings.stream_post_fx);
                egui::ComboBox::from_id_salt("ray_post_fx")
                    .selected_text(cur_pfx.label())
                    .show_ui(ui, |ui| {
                        for mode in RayPostFxMode::ALL {
                            ui.selectable_value(
                                &mut self.settings.stream_post_fx,
                                mode.id().to_string(),
                                mode.label(),
                            );
                        }
                    });
                if self.settings.stream_post_fx != prev_pfx {
                    settings_changed = true;
                }
            });
            if settings_changed {
                self.settings.save();
            }
        });

        ui.add_space(14.0);

        let q = self.library_search.trim().to_ascii_lowercase();
        let streamable: Vec<RemoteGame> = self
            .mac_games
            .iter()
            .filter(|g| {
                g.can_stream
                    && (q.is_empty()
                        || g.title.to_ascii_lowercase().contains(&q)
                        || g.title_id.to_ascii_lowercase().contains(&q))
            })
            .cloned()
            .collect();

        if streamable.is_empty() {
            theme::section_card(ui, None, |ui| {
                ui.vertical_centered(|ui| {
                    ui.add_space(24.0);
                    ui.label(
                        egui::RichText::new(if q.is_empty() {
                            "No built Mac games available to stream yet."
                        } else {
                            "No games match your search filter."
                        })
                        .size(14.0)
                        .color(TEXT_MUTED),
                    );
                    ui.add_space(24.0);
                });
            });
            return;
        }

        // Deterministic uniform multi-column poster grid (exact fixed card dimensions per cell).
        let avail_w = ui.available_width().max(240.0);
        let gap = 16.0_f32;
        let cols = (((avail_w + gap) / (252.0 + gap)).floor() as usize).clamp(1, 5);
        let card_w = ((avail_w - gap * (cols.saturating_sub(1) as f32)) / cols as f32).floor();
        let pad = 12.0_f32;
        let inner_w = (card_w - pad * 2.0).max(120.0);
        let art_h = (inner_w * 9.0 / 16.0).round();
        let logo_h = 50.0_f32;
        let meta_h = 18.0_f32;
        let btn_h = 34.0_f32;
        let card_h = pad + art_h + 10.0 + logo_h + 4.0 + meta_h + 10.0 + btn_h + pad;

        let mut launch_game: Option<RemoteGame> = None;

        for row in streamable.chunks(cols) {
            ui.horizontal(|ui| {
                ui.spacing_mut().item_spacing.x = gap;
                for g in row {
                    let (card_rect, card_resp) =
                        ui.allocate_exact_size(Vec2::new(card_w, card_h), egui::Sense::hover());
                    let pointer_in_card = ui.rect_contains_pointer(card_rect);
                    let border_col = if pointer_in_card {
                        RAY_CYAN.gamma_multiply(0.65)
                    } else {
                        BORDER_SUBTLE
                    };
                    let p = ui.painter();
                    p.rect(
                        card_rect,
                        CornerRadius::same(14),
                        BG_CARD,
                        Stroke::new(1.0_f32, border_col),
                        StrokeKind::Inside,
                    );

                    // 1. Fixed 16:9 cover artwork (aspect-fill center-crop UVs so every banner fills cleanly)
                    let art_rect = egui::Rect::from_min_size(
                        egui::pos2(card_rect.left() + pad, card_rect.top() + pad),
                        Vec2::new(inner_w, art_h),
                    );
                    let tid_upper = g.title_id.to_ascii_uppercase();
                    if let Some(tex) = self.mac_art_cache.get(&tid_upper) {
                        let ts = tex.size_vec2();
                        let src_aspect = (ts.x / ts.y.max(1.0)).max(0.01);
                        let dst_aspect = (art_rect.width() / art_rect.height().max(1.0)).max(0.01);
                        let uv = if src_aspect > dst_aspect {
                            let half = (dst_aspect / src_aspect) * 0.5;
                            egui::Rect::from_min_max(egui::pos2(0.5 - half, 0.0), egui::pos2(0.5 + half, 1.0))
                        } else {
                            let half = (src_aspect / dst_aspect) * 0.5;
                            egui::Rect::from_min_max(egui::pos2(0.0, 0.5 - half), egui::pos2(1.0, 0.5 + half))
                        };
                        p.image(tex.id(), art_rect, uv, Color32::WHITE);
                        p.rect_stroke(
                            art_rect,
                            CornerRadius::same(8),
                            Stroke::new(1.0_f32, BORDER_SUBTLE),
                            StrokeKind::Inside,
                        );
                    } else {
                        p.rect(
                            art_rect,
                            CornerRadius::same(8),
                            BG_ELEVATED,
                            Stroke::new(1.0_f32, BORDER_SUBTLE),
                            StrokeKind::Inside,
                        );
                        p.text(
                            art_rect.center(),
                            egui::Align2::CENTER_CENTER,
                            &tid_upper,
                            egui::FontId::monospace(11.0),
                            TEXT_DIM,
                        );
                    }
                    if g.is_switch2 {
                        let pill_rect = egui::Rect::from_min_size(
                            egui::pos2(art_rect.right() - 68.0, art_rect.top() + 7.0),
                            Vec2::new(61.0, 20.0),
                        );
                        p.rect_filled(pill_rect, CornerRadius::same(10), RAY_CORAL);
                        p.text(
                            pill_rect.center(),
                            egui::Align2::CENTER_CENTER,
                            "Switch 2",
                            egui::FontId::proportional(10.5),
                            Color32::WHITE,
                        );
                    }

                    // 2. Fixed 50 px game logo slot (renders actual trimmed transparent logo when available)
                    let logo_rect = egui::Rect::from_min_size(
                        egui::pos2(card_rect.left() + pad, art_rect.bottom() + 10.0),
                        Vec2::new(inner_w, logo_h),
                    );
                    if let Some(logo_tex) = self.mac_logo_cache.get(&tid_upper) {
                        let ls = logo_tex.size_vec2();
                        let max_w = inner_w * 0.90;
                        let max_h = logo_h - 4.0;
                        let scale = (max_w / ls.x.max(1.0)).min(max_h / ls.y.max(1.0));
                        let draw_sz = ls * scale;
                        let draw_rect = egui::Rect::from_center_size(logo_rect.center(), draw_sz);
                        p.image(
                            logo_tex.id(),
                            draw_rect,
                            egui::Rect::from_min_max(egui::pos2(0.0, 0.0), egui::pos2(1.0, 1.0)),
                            Color32::WHITE,
                        );
                    } else {
                        let lp = p.with_clip_rect(logo_rect);
                        let galley = lp.layout(
                            g.title.clone(),
                            egui::FontId::proportional(14.5),
                            TEXT_PRIMARY,
                            inner_w - 4.0,
                        );
                        let text_pos = egui::pos2(
                            logo_rect.center().x - galley.size().x * 0.5,
                            logo_rect.center().y - galley.size().y * 0.5,
                        );
                        lp.galley(text_pos, galley, TEXT_PRIMARY);
                    }
                    let _ = card_resp.on_hover_text(&g.title);

                    // 3. Fixed 18 px metadata line (normalized single 'v' prefix)
                    let meta_rect = egui::Rect::from_min_size(
                        egui::pos2(card_rect.left() + pad, logo_rect.bottom() + 4.0),
                        Vec2::new(inner_w, meta_h),
                    );
                    let clean_ver = g.version.trim().trim_start_matches(['v', 'V']);
                    let meta_text = format!(
                        "{} · v{}",
                        if g.is_switch2 { "Switch 2" } else { "Switch" },
                        clean_ver
                    );
                    p.text(
                        meta_rect.center(),
                        egui::Align2::CENTER_CENTER,
                        meta_text,
                        egui::FontId::proportional(11.5),
                        TEXT_MUTED,
                    );

                    // 4. Fixed bottom Play Stream CTA button
                    let btn_rect = egui::Rect::from_min_size(
                        egui::pos2(card_rect.left() + pad, meta_rect.bottom() + 10.0),
                        Vec2::new(inner_w, btn_h),
                    );
                    let mut btn_ui = ui.new_child(egui::UiBuilder::new().max_rect(btn_rect));
                    if theme::primary_button(
                        &mut btn_ui,
                        "Play Stream",
                        RAY_CYAN,
                        Some(NavIcon::Play),
                        Vec2::new(inner_w, btn_h),
                    )
                    .clicked()
                    {
                        launch_game = Some(g.clone());
                    }
                }
            });
            ui.add_space(gap);
        }

        if let Some(g) = launch_game {
            if let Some(cli) = self.mac_client.clone() {
                self.settings.save();
                let codec = video_dec::negotiate_codec(
                    &self.settings.preferred_stream_codec,
                    self.has_ffmpeg,
                )
                .to_string();
                let (w, h) = if self.settings.stream_720p { (1280, 720) } else { (1920, 1080) };
                let fps = self.settings.stream_fps;
                let kbps = self.settings.stream_bitrate_kbps;
                let hdr = self.settings.stream_hdr && codec != "h264";
                let mute = self.settings.stream_mute_mac_audio;
                let tid = g.title_id.clone();
                let title = g.title.clone();
                let tx = self.tx.clone();
                let ctx_c = ctx.clone();
                self.busy_label = Some(format!("Starting stream: {title}…"));
                self.busy_frac = 0.0;
                thread::spawn(move || {
                    let res = cli
                        .start_stream(&tid, w, h, fps, kbps, &codec, hdr, mute)
                        .map(|r| (title, r))
                        .map_err(|e| format!("{e:#}"));
                    let _ = tx.send(WorkerMsg::StreamStartDone(res));
                    ctx_c.request_repaint();
                });
            }
        }
    }

    fn render_carts_tab(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        // Support drag-and-drop onto Virtual Carts window
        let dropped: Vec<PathBuf> = ctx.input(|i| {
            i.raw
                .dropped_files
                .iter()
                .filter_map(|f| f.path.clone())
                .collect()
        });
        if !dropped.is_empty() {
            if dropped.len() == 1
                && dropped[0]
                    .extension()
                    .and_then(|e| e.to_str())
                    .map(|s| s.eq_ignore_ascii_case("nx"))
                    .unwrap_or(false)
            {
                self.cart_tab = CartSubTab::Inspect;
                self.open_inspect_cart(dropped[0].clone(), ctx.clone());
            } else {
                self.cart_tab = CartSubTab::Build;
                self.spawn_scan(dropped, ctx.clone());
            }
        }

        match self.cart_tab {
            CartSubTab::Build => {
                theme::section_card(ui, Some("SOURCE PACKAGES (DRAG & DROP SUPPORTED)"), |ui| {
                    ui.horizontal_wrapped(|ui| {
                        if theme::primary_button(
                            ui,
                            "Add Packages (NSP / XCI / NSZ / NUP)",
                            RAY_CYAN,
                            Some(NavIcon::Folder),
                            Vec2::new(0.0, 32.0),
                        )
                        .clicked()
                        {
                            if let Some(files) = rfd::FileDialog::new()
                                .add_filter("Switch Packages", &["nsp", "xci", "nsz", "xcz", "nup"])
                                .pick_files()
                            {
                                self.spawn_scan(files, ctx.clone());
                            }
                        }
                        if theme::secondary_button(ui, "Scan Folder…").clicked() {
                            if let Some(dir) = rfd::FileDialog::new().pick_folder() {
                                self.spawn_scan(vec![dir], ctx.clone());
                            }
                        }
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            if self.settings.valid_keys_path().is_some() {
                                theme::status_pill(ui, "prod.keys Ready", STATUS_GREEN, true);
                            } else {
                                if theme::secondary_button(ui, "Configure prod.keys").clicked() {
                                    self.tab = ActiveTab::Settings;
                                }
                                theme::status_pill(ui, "prod.keys Missing", STATUS_AMBER, true);
                            }
                        });
                    });
                    ui.add_space(4.0);
                    ui.label(
                        egui::RichText::new(format!(
                            "Drag and drop game files or folders anywhere here to seal N18C Virtual Carts for NX18 X3 (shader chain {DMSH_CHAIN})."
                        ))
                        .size(12.0)
                        .color(TEXT_MUTED),
                    );
                });

                if !self.detected_games.is_empty() {
                    ui.add_space(12.0);
                    theme::section_card(ui, Some("VIRTUAL CART CONFIGURATION"), |ui| {
                        let cur_name = self
                            .detected_games
                            .get(self.selected_game_idx)
                            .map(|g| format!("{} [{}]", g.name, g.title_id))
                            .unwrap_or_default();
                        let mut pick_idx = self.selected_game_idx;
                        theme::setting_row(
                            ui,
                            "Detected Game",
                            "Select the base title to package into this Virtual Cart",
                            |ui| {
                                egui::ComboBox::from_id_salt("ray_build_game")
                                    .selected_text(cur_name)
                                    .width(340.0)
                                    .show_ui(ui, |ui| {
                                        for (i, g) in self.detected_games.iter().enumerate() {
                                            ui.selectable_value(
                                                &mut pick_idx,
                                                i,
                                                format!("{} [{}]", g.name, g.title_id),
                                            );
                                        }
                                    });
                            },
                        );
                        if pick_idx != self.selected_game_idx {
                            self.select_game(pick_idx);
                        }

                        if let Some(g) = self.detected_games.get(self.selected_game_idx).cloned() {
                            if !g.updates.is_empty() {
                                theme::card_divider(ui);
                                let upd_label = self
                                    .selected_update_idx
                                    .and_then(|i| g.updates.get(i))
                                    .map(|u| format!("v{} ({})", u.version, u.path))
                                    .unwrap_or_else(|| "None".to_string());
                                theme::setting_row(
                                    ui,
                                    "Update Patch",
                                    "Optional update package bundled into the Virtual Cart",
                                    |ui| {
                                        egui::ComboBox::from_id_salt("ray_build_update")
                                            .selected_text(upd_label)
                                            .width(340.0)
                                            .show_ui(ui, |ui| {
                                                ui.selectable_value(&mut self.selected_update_idx, None, "None");
                                                for (i, u) in g.updates.iter().enumerate() {
                                                    ui.selectable_value(
                                                        &mut self.selected_update_idx,
                                                        Some(i),
                                                        format!("v{} — {}", u.version, u.path),
                                                    );
                                                }
                                            });
                                    },
                                );
                            }
                            if !g.dlcs.is_empty() {
                                theme::card_divider(ui);
                                ui.label(egui::RichText::new(format!("DLC Packages ({} detected)", g.dlcs.len())).strong().size(13.0));
                                ui.horizontal_wrapped(|ui| {
                                    for (i, d) in g.dlcs.iter().enumerate() {
                                        let mut on = self.selected_dlc_indices.contains(&i);
                                        if ui.selectable_label(on, format!("DLC {}", d.title_id)).clicked() {
                                            on = !on;
                                            if on {
                                                self.selected_dlc_indices.insert(i);
                                            } else {
                                                self.selected_dlc_indices.remove(&i);
                                            }
                                        }
                                    }
                                });
                            }
                        }

                        theme::card_divider(ui);
                        theme::setting_row(
                            ui,
                            "Build Mode",
                            "Playable Code + Data includes executable modules; Data-Only skips code extraction",
                            |ui| {
                                theme::segmented_pills(
                                    ui,
                                    "ray_build_mode_pills",
                                    &mut self.build_mode,
                                    &[
                                        (BuildMode::PlayableCodeAndData, "Playable Code + Data"),
                                        (BuildMode::DataOnly, "Data-Only"),
                                    ],
                                );
                            },
                        );

                        theme::card_divider(ui);
                        theme::setting_row(
                            ui,
                            "Zstd Compression",
                            "Shrinks archive footprint with fast streaming decompression on Apple Silicon",
                            |ui| {
                                theme::ios_toggle(ui, &mut self.compress_zstd);
                            },
                        );

                        theme::card_divider(ui);
                        let prog_label = match self.selected_program_index {
                            None => "Auto".to_string(),
                            Some(n) => format!("Program {n}"),
                        };
                        theme::setting_row(
                            ui,
                            "Multi-Program Slot",
                            "Leave on Auto unless targeting a secondary title inside a multi-program cart",
                            |ui| {
                                egui::ComboBox::from_id_salt("ray_program_idx")
                                    .selected_text(prog_label)
                                    .show_ui(ui, |ui| {
                                        ui.selectable_value(&mut self.selected_program_index, None, "Auto");
                                        for idx in 0..=3u32 {
                                            ui.selectable_value(&mut self.selected_program_index, Some(idx), format!("Program {idx}"));
                                        }
                                    });
                            },
                        );

                        theme::card_divider(ui);
                        theme::setting_row(ui, "Output .nx Path", "Destination file for the sealed Virtual Cart", |ui| {
                            if theme::secondary_button(ui, "Browse…").clicked() {
                                if let Some(p) = rfd::FileDialog::new().add_filter("NX18 Cart", &["nx"]).save_file() {
                                    self.out_path = p.to_string_lossy().into_owned();
                                }
                            }
                            ui.add(egui::TextEdit::singleline(&mut self.out_path).desired_width(360.0));
                        });

                        ui.add_space(12.0);
                        ui.horizontal(|ui| {
                            if theme::primary_button(
                                ui,
                                "Build Virtual Cart (.nx)",
                                RAY_CORAL,
                                Some(NavIcon::Carts),
                                Vec2::new(196.0, 36.0),
                            )
                            .clicked()
                            {
                                if let Some(job) = self.current_build_job() {
                                    if let Some(parent) = job.out_nx_path.parent() {
                                        if parent.is_dir() {
                                            self.settings.last_output_dir = Some(parent.to_string_lossy().into_owned());
                                            self.settings.save();
                                        }
                                    }
                                    self.busy_label = Some("Building N18C Virtual Cart…".to_string());
                                    self.busy_frac = 0.0;
                                    self.busy_started_at = Some(Instant::now());
                                    self.busy_log = vec!["[00:00] Building N18C Virtual Cart…".to_string()];
                                    self.busy_last_log_prefix.clear();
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
                            if theme::secondary_button(ui, "Add to Batch Queue").clicked() {
                                if let Some(job) = self.current_build_job() {
                                    let label = job
                                        .out_nx_path
                                        .file_name()
                                        .map(|n| n.to_string_lossy().into_owned())
                                        .unwrap_or_else(|| "Cart".to_string());
                                    self.queue.push(QueueItem {
                                        label,
                                        job,
                                        status: QueueStatus::Pending,
                                    });
                                    self.cart_tab = CartSubTab::Batch;
                                }
                            }
                        });
                    });
                }

                if let Some(rep) = &self.last_report {
                    ui.add_space(12.0);
                    theme::section_card(ui, Some("LAST BUILD"), |ui| {
                        ui.horizontal_wrapped(|ui| {
                            theme::status_pill(ui, "N18C Sealed", STATUS_GREEN, true);
                            ui.label(egui::RichText::new(&rep.out_nx_path).monospace().color(TEXT_PRIMARY));
                            ui.label(
                                egui::RichText::new(format!(
                                    "{} · dedup saved {}",
                                    theme::format_bytes(rep.archive_size),
                                    theme::format_bytes(rep.dedup_saved_bytes)
                                ))
                                .color(RAY_CYAN),
                            );
                        });
                    });
                }
            }
            CartSubTab::Batch => {
                theme::section_card(ui, Some("BATCH BUILD QUEUE"), |ui| {
                    ui.horizontal(|ui| {
                        let has_pending = self.queue.iter().any(|q| matches!(q.status, QueueStatus::Pending));
                        if !self.batch_running && has_pending {
                            if theme::primary_button(
                                ui,
                                "Run Batch Queue",
                                RAY_CORAL,
                                Some(NavIcon::Play),
                                Vec2::new(150.0, 32.0),
                            )
                            .clicked()
                            {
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
                                            let _ = tx.send(WorkerMsg::BatchProgress {
                                                idx,
                                                step: s.to_string(),
                                                frac: f,
                                            });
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
                        if !self.batch_running && !self.queue.is_empty() && theme::secondary_button(ui, "Clear Queue").clicked() {
                            self.queue.clear();
                        }
                    });
                    ui.add_space(8.0);
                    if self.queue.is_empty() {
                        ui.label(egui::RichText::new("No carts queued yet. Add jobs from the Build view.").color(TEXT_MUTED));
                    } else {
                        for (i, it) in self.queue.iter().enumerate() {
                            if i > 0 {
                                theme::card_divider(ui);
                            }
                            ui.horizontal(|ui| {
                                ui.label(egui::RichText::new(&it.label).strong().color(TEXT_PRIMARY));
                                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                    match &it.status {
                                        QueueStatus::Pending => theme::status_pill(ui, "Pending", TEXT_MUTED, false),
                                        QueueStatus::Building { step, frac } => {
                                            theme::gradient_progress_bar(ui, Some(*frac), 140.0, 6.0);
                                            ui.label(egui::RichText::new(format!("{:.0}% · {step}", frac * 100.0)).small().color(RAY_CYAN));
                                        }
                                        QueueStatus::Done(r) => {
                                            theme::status_pill(ui, &format!("Done · {}", theme::format_bytes(r.archive_size)), STATUS_GREEN, true);
                                        }
                                        QueueStatus::Failed(e) => {
                                            ui.label(egui::RichText::new(format!("Failed: {e}")).color(RAY_CORAL));
                                        }
                                    }
                                });
                            });
                        }
                    }
                });
            }
            CartSubTab::Inspect => {
                theme::section_card(ui, Some("INSPECT & ENRICH VIRTUAL CART"), |ui| {
                    ui.horizontal(|ui| {
                        if theme::primary_button(
                            ui,
                            "Open .nx Cart…",
                            RAY_CYAN,
                            Some(NavIcon::Folder),
                            Vec2::new(146.0, 32.0),
                        )
                        .clicked()
                        {
                            if let Some(p) = rfd::FileDialog::new().add_filter("NX18 Cart", &["nx"]).pick_file() {
                                self.open_inspect_cart(p, ctx.clone());
                            }
                        }
                        if let Some(p) = &self.inspect_path {
                            ui.label(egui::RichText::new(p.display().to_string()).monospace().small().color(TEXT_MUTED));
                        }
                    });
                    if let Some(insp) = &self.inspection {
                        theme::card_divider(ui);
                        ui.horizontal_wrapped(|ui| {
                            theme::status_pill(
                                ui,
                                if insp.is_nx18_sealed { "N18C Sealed" } else { "Unsealed" },
                                if insp.is_nx18_sealed { STATUS_GREEN } else { STATUS_AMBER },
                                true,
                            );
                            theme::status_pill(
                                ui,
                                &format!("{} Application(s)", insp.applications.len()),
                                RAY_CYAN,
                                false,
                            );
                            if insp.has_switch2_edition {
                                theme::status_pill(ui, "Switch 2 Edition", RAY_CORAL, true);
                            }
                        });
                        ui.add_space(6.0);
                        for app in &insp.applications {
                            ui.label(
                                egui::RichText::new(format!(
                                    "{} [{}] — {} version(s), {} DLC(s)",
                                    app.name,
                                    app.title_id,
                                    app.versions.len(),
                                    app.dlcs.len()
                                ))
                                .color(TEXT_PRIMARY),
                            );
                        }
                        if !insp.programs.is_empty() {
                            ui.add_space(6.0);
                            ui.label(egui::RichText::new(format!("Programs ({}):", insp.programs.len())).strong().small().color(TEXT_DIM));
                            for p in &insp.programs {
                                ui.label(
                                    egui::RichText::new(format!(
                                        "Slot {} · Program {} · {} ({})",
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
                            theme::card_divider(ui);
                            ui.horizontal_wrapped(|ui| {
                                if theme::secondary_button(
                                    ui,
                                    &format!("Add Update… ({})", self.enrich_updates.len()),
                                )
                                .clicked()
                                {
                                    if let Some(u) = rfd::FileDialog::new().pick_files() {
                                        self.enrich_updates.extend(u);
                                    }
                                }
                                if theme::secondary_button(
                                    ui,
                                    &format!("Add DLC… ({})", self.enrich_dlcs.len()),
                                )
                                .clicked()
                                {
                                    if let Some(d) = rfd::FileDialog::new().pick_files() {
                                        self.enrich_dlcs.extend(d);
                                    }
                                }
                                if theme::primary_button(
                                    ui,
                                    "Apply Enrichment",
                                    RAY_CORAL,
                                    Some(NavIcon::Check),
                                    Vec2::new(152.0, 32.0),
                                )
                                .clicked()
                                {
                                    let ups = self.enrich_updates.clone();
                                    let dlcs = self.enrich_dlcs.clone();
                                    let keys = self.settings.valid_keys_path();
                                    let extras = ExtraMediaSpec::default();
                                    let zstd = self.compress_zstd;
                                    let tx = self.tx.clone();
                                    let ctx_c = ctx.clone();
                                    self.busy_label = Some("Enriching .nx Virtual Cart…".to_string());
                                    self.busy_frac = 0.0;
                                    self.busy_started_at = Some(Instant::now());
                                    self.busy_log = vec!["[00:00] Enriching .nx Virtual Cart…".to_string()];
                                    self.busy_last_log_prefix.clear();
                                    thread::spawn(move || {
                                        let tx_p = tx.clone();
                                        let ctx_p = ctx_c.clone();
                                        let res = builder::enrich_cart(&p, &ups, &dlcs, keys.as_deref(), &extras, zstd, |step, f| {
                                            let _ = tx_p.send(WorkerMsg::BuildProgress {
                                                step: step.to_string(),
                                                frac: f,
                                            });
                                            ctx_p.request_repaint();
                                        })
                                            .map_err(|e| format!("{e:#}"));
                                        let _ = tx.send(WorkerMsg::EnrichDone(res));
                                        ctx_c.request_repaint();
                                    });
                                }
                            });
                        }
                        if let Some(enr) = &self.last_enrich {
                            ui.add_space(6.0);
                            ui.label(
                                egui::RichText::new(format!(
                                    "Enriched {} (+{} block(s), final size {})",
                                    enr.nx_path,
                                    enr.added_blocks,
                                    theme::format_bytes(enr.archive_size)
                                ))
                                .small()
                                .color(STATUS_GREEN),
                            );
                        }
                    }
                });
            }
            CartSubTab::Tools => {
                theme::section_card(ui, Some("INTEGRITY & PSO PREWARM SEED"), |ui| {
                    theme::setting_row(
                        ui,
                        "Archive Integrity Verifier",
                        "Validates N18C cryptographic seal, container headers, and internal structure",
                        |ui| {
                            if theme::secondary_button(ui, "Verify .nx Cart…").clicked() {
                                if let Some(p) = rfd::FileDialog::new().add_filter("NX18 Cart", &["nx"]).pick_file() {
                                    self.busy_label = Some("Verifying .nx archive…".to_string());
                                    self.busy_frac = 0.0;
                                    let tx = self.tx.clone();
                                    let ctx_c = ctx.clone();
                                    thread::spawn(move || {
                                        let res = builder::verify_nx_integrity(&p).map_err(|e| format!("{e:#}"));
                                        let _ = tx.send(WorkerMsg::VerifyDone(res));
                                        ctx_c.request_repaint();
                                    });
                                }
                            }
                        },
                    );
                    if let Some(r) = &self.integrity_report {
                        ui.add_space(4.0);
                        ui.label(
                            egui::RichText::new(&r.summary)
                                .small()
                                .color(if r.ok { STATUS_GREEN } else { RAY_CORAL }),
                        );
                    }
                    theme::card_divider(ui);
                    theme::setting_row(
                        ui,
                        "PSO Prewarm Seed (nx18_pso/pso_user.tsv)",
                        "Embed or extract shader pipeline prewarm rows inside an N18C Virtual Cart",
                        |ui| {
                            if theme::secondary_button(ui, "Extract .tsv").clicked() {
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
                            if theme::primary_button(ui, "Embed .tsv", RAY_CYAN, None, Vec2::new(108.0, 30.0)).clicked() {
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
                        },
                    );
                });

                ui.add_space(12.0);
                theme::section_card(ui, Some("FAT32 4 GIB SPLIT & JOIN"), |ui| {
                    ui.label(egui::RichText::new("Split .nx for FAT32 (.nx.00, .nx.01, …)").strong().size(13.0));
                    ui.horizontal_wrapped(|ui| {
                        ui.add(egui::TextEdit::singleline(&mut self.split_src).hint_text("Source .nx").desired_width(240.0));
                        if theme::secondary_button(ui, "Pick .nx").clicked() {
                            if let Some(p) = rfd::FileDialog::new().add_filter("NX18 Cart", &["nx"]).pick_file() {
                                self.split_src = p.to_string_lossy().into_owned();
                            }
                        }
                        ui.add(egui::TextEdit::singleline(&mut self.split_out_dir).hint_text("Output folder").desired_width(190.0));
                        if theme::primary_button(ui, "Split", RAY_CYAN, None, Vec2::new(76.0, 30.0)).clicked() {
                            let src = PathBuf::from(&self.split_src);
                            let out = PathBuf::from(&self.split_out_dir);
                            let tx = self.tx.clone();
                            let ctx_c = ctx.clone();
                            self.busy_label = Some("Splitting .nx archive…".to_string());
                            self.busy_frac = 0.0;
                            self.busy_started_at = Some(Instant::now());
                            self.busy_log = vec!["[00:00] Splitting .nx archive…".to_string()];
                            self.busy_last_log_prefix.clear();
                            thread::spawn(move || {
                                let tx_p = tx.clone();
                                let ctx_p = ctx_c.clone();
                                let res = builder::split_nx_for_fat32(&src, &out, 4_000_000_000, |step, f| {
                                    let _ = tx_p.send(WorkerMsg::BuildProgress {
                                        step: step.to_string(),
                                        frac: f,
                                    });
                                    ctx_p.request_repaint();
                                })
                                    .map(|ps| format!("Created {} split part(s).", ps.len()))
                                    .map_err(|e| format!("{e:#}"));
                                let _ = tx.send(WorkerMsg::ToolDone(res));
                                ctx_c.request_repaint();
                            });
                        }
                    });
                    theme::card_divider(ui);
                    ui.label(egui::RichText::new("Join Split Parts (.nx.00 → .nx)").strong().size(13.0));
                    ui.horizontal_wrapped(|ui| {
                        ui.add(egui::TextEdit::singleline(&mut self.join_first_part).hint_text("First part .nx.00").desired_width(240.0));
                        if theme::secondary_button(ui, "Pick .00").clicked() {
                            if let Some(p) = rfd::FileDialog::new().pick_file() {
                                self.join_first_part = p.to_string_lossy().into_owned();
                            }
                        }
                        ui.add(egui::TextEdit::singleline(&mut self.join_out_file).hint_text("Output .nx").desired_width(190.0));
                        if theme::primary_button(ui, "Join", RAY_CYAN, None, Vec2::new(76.0, 30.0)).clicked() {
                            let src = PathBuf::from(&self.join_first_part);
                            let out = PathBuf::from(&self.join_out_file);
                            let tx = self.tx.clone();
                            let ctx_c = ctx.clone();
                            self.busy_label = Some("Joining split archive…".to_string());
                            self.busy_frac = 0.0;
                            self.busy_started_at = Some(Instant::now());
                            self.busy_log = vec!["[00:00] Joining split archive…".to_string()];
                            self.busy_last_log_prefix.clear();
                            thread::spawn(move || {
                                let tx_p = tx.clone();
                                let ctx_p = ctx_c.clone();
                                let res = builder::join_split_nx(&src, &out, |step, f| {
                                    let _ = tx_p.send(WorkerMsg::BuildProgress {
                                        step: step.to_string(),
                                        frac: f,
                                    });
                                    ctx_p.request_repaint();
                                })
                                    .map(|n| format!("Joined {}.", theme::format_bytes(n)))
                                    .map_err(|e| format!("{e:#}"));
                                let _ = tx.send(WorkerMsg::ToolDone(res));
                                ctx_c.request_repaint();
                            });
                        }
                    });
                });
            }
        }
    }

    fn render_server_tab(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        theme::section_card(ui, Some("BEAM LINK LAN SERVER CONFIGURATION"), |ui| {
            theme::setting_row(
                ui,
                "Virtual Carts Folder",
                "Serve N18C-sealed .nx Virtual Carts over LAN to Mac, iPhone, and iPad NX 18 Beam",
                |ui| {
                    if theme::secondary_button(ui, "Browse…").clicked() {
                        if let Some(d) = rfd::FileDialog::new().pick_folder() {
                            self.server_dir = d.to_string_lossy().into_owned();
                        }
                    }
                    ui.add(egui::TextEdit::singleline(&mut self.server_dir).desired_width(310.0));
                },
            );
            theme::card_divider(ui);
            theme::setting_row(ui, "HTTP Port", "Default Beam Link port is 4818", |ui| {
                ui.add(egui::TextEdit::singleline(&mut self.server_port).desired_width(78.0));
            });

            if self.server_handle.is_none() {
                ui.add_space(10.0);
                if theme::primary_button(
                    ui,
                    "Start Beam Link Server",
                    RAY_CYAN,
                    Some(NavIcon::Server),
                    Vec2::new(196.0, 34.0),
                )
                .clicked()
                {
                    let dir = PathBuf::from(self.server_dir.trim());
                    let port = self.server_port.parse::<u16>().unwrap_or(4818);
                    match beam_server::start_server(dir, port) {
                        Ok(h) => self.server_handle = Some(h),
                        Err(e) => self.status_error = Some(format!("Could not start server: {e:#}")),
                    }
                }
            }
        });

        let mut stop_srv = false;
        let mut copied_msg: Option<&'static str> = None;
        if let Some(srv) = self.server_handle.as_mut() {
            ui.add_space(14.0);
            let url = format!("http://{}:{}", srv.local_ip, srv.port);
            let code = srv.pairing_code();
            let uri = srv.pairing_uri();
            let count = srv.game_count();

            theme::section_card(ui, Some("ACTIVE PAIRING SESSION"), |ui| {
                ui.horizontal(|ui| {
                    theme::status_pill(ui, &format!("Serving {count} cart(s)"), STATUS_GREEN, true);
                    ui.label(egui::RichText::new(&url).monospace().color(TEXT_PRIMARY));
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if theme::secondary_button(ui, "Copy URL").clicked() {
                            ctx.copy_text(url.clone());
                            copied_msg = Some("Copied server URL to clipboard.");
                        }
                    });
                });
                theme::card_divider(ui);
                theme::setting_row(
                    ui,
                    "6-Digit Pairing Code",
                    "Enter this code on Mac or iOS NX 18 Beam to link this cart catalog",
                    |ui| {
                        if theme::secondary_button(ui, "Copy Code").clicked() {
                            ctx.copy_text(code.clone());
                            copied_msg = Some("Copied 6-digit pairing code.");
                        }
                        egui::Frame::NONE
                            .fill(BG_INPUT)
                            .corner_radius(CornerRadius::same(10))
                            .stroke(Stroke::new(1.0_f32, RAY_CYAN.gamma_multiply(0.5)))
                            .inner_margin(Margin::symmetric(14, 6))
                            .show(ui, |ui| {
                                ui.label(egui::RichText::new(&code).monospace().strong().size(20.0).color(RAY_CYAN));
                            });
                    },
                );
                theme::card_divider(ui);
                theme::setting_row(ui, "Pairing URI", &uri, |ui| {
                    if theme::secondary_button(ui, "Copy URI").clicked() {
                        ctx.copy_text(uri.clone());
                        copied_msg = Some("Copied pairing URI.");
                    }
                });
                ui.add_space(10.0);
                ui.horizontal(|ui| {
                    if theme::secondary_button(ui, "Rescan Folder").clicked() {
                        srv.refresh_catalog();
                    }
                    if theme::primary_button(ui, "Stop Server", RAY_CORAL, None, Vec2::new(122.0, 32.0)).clicked() {
                        stop_srv = true;
                    }
                });
            });
        }
        if let Some(m) = copied_msg {
            self.status_info = Some(m.to_string());
        }
        if stop_srv {
            if let Some(mut srv) = self.server_handle.take() {
                srv.stop();
            }
        }
    }

    fn render_social_tab(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let my_id = self.social.identity(&self.profile.name).ok();

        theme::section_card(ui, Some("NX18 PLAYER IDENTITY"), |ui| {
            ui.horizontal(|ui| {
                if let Some(tex) = &self.avatar_tex {
                    ui.image((tex.id(), Vec2::splat(60.0)));
                } else {
                    let (r, _) = ui.allocate_exact_size(Vec2::splat(60.0), egui::Sense::hover());
                    ui.painter().circle_filled(r.center(), 30.0, RAY_CYAN.gamma_multiply(0.18));
                    ui.painter().circle_stroke(r.center(), 30.0, Stroke::new(1.5_f32, RAY_CYAN.gamma_multiply(0.55)));
                    let init = self.profile.name.chars().next().unwrap_or('P').to_ascii_uppercase().to_string();
                    ui.painter().text(
                        r.center(),
                        egui::Align2::CENTER_CENTER,
                        init,
                        egui::FontId::proportional(24.0),
                        RAY_CYAN,
                    );
                }
                ui.add_space(8.0);
                ui.vertical(|ui| {
                    ui.horizontal_wrapped(|ui| {
                        ui.label(egui::RichText::new("Nickname").small().color(TEXT_MUTED));
                        ui.add(egui::TextEdit::singleline(&mut self.profile_name_edit).desired_width(156.0));
                        if theme::secondary_button(ui, "Save").clicked() {
                            match self.profile.set_name(&self.profile_name_edit) {
                                Ok(()) => {
                                    let _ = self.profile.save(&self.data_dir);
                                    self.status_info = Some("Profile name updated.".to_string());
                                }
                                Err(e) => self.status_error = Some(e.to_string()),
                            }
                        }
                        if theme::secondary_button(ui, "Avatar…").clicked() {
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
                        ui.add_space(4.0);
                        ui.horizontal_wrapped(|ui| {
                            theme::status_pill(ui, &id.friend_code, RAY_CYAN, false);
                            if theme::secondary_button(ui, "Copy Code").clicked() {
                                ctx.copy_text(id.friend_code.clone());
                                self.status_info = Some("Copied NX18 Friend Code.".to_string());
                            }
                            if theme::secondary_button(ui, "Copy Invite Link").clicked() {
                                ctx.copy_text(build_friend_link(id));
                                self.status_info = Some("Copied nx18beam://friend invite link.".to_string());
                            }
                            if self.profile.linked_to_mac {
                                theme::status_pill(
                                    ui,
                                    &format!("Linked: {}", self.profile.linked_mac_name.as_deref().unwrap_or("Mac")),
                                    STATUS_GREEN,
                                    true,
                                );
                            } else {
                                theme::status_pill(ui, "Standalone Identity", TEXT_MUTED, false);
                            }
                        });
                    }
                });
            });
            theme::card_divider(ui);
            ui.horizontal_wrapped(|ui| {
                ui.add(
                    egui::TextEdit::singleline(&mut self.add_friend_input)
                        .hint_text("Add friend: NX-XXXX-XXXX-XXXX or nx18beam://friend link")
                        .desired_width(340.0),
                );
                if theme::primary_button(ui, "Add Friend", RAY_CORAL, Some(NavIcon::Friends), Vec2::new(118.0, 30.0))
                    .clicked()
                {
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
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if theme::secondary_button(ui, "New Standalone Code").clicked() {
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
        });

        ui.add_space(12.0);
        ui.columns(2, |cols| {
            theme::section_card(&mut cols[0], Some("FRIENDS"), |ui| {
                egui::ScrollArea::vertical()
                    .id_salt("ray_friends_list")
                    .max_height(320.0)
                    .show(ui, |ui| {
                        let list = self.social.state.friends.clone();
                        if list.is_empty() {
                            ui.label(egui::RichText::new("No friends added yet.").color(TEXT_MUTED));
                        }
                        for (i, f) in list.into_iter().enumerate() {
                            if i > 0 {
                                theme::card_divider(ui);
                            }
                            let dot_col = match f.presence {
                                FriendPresence::InGame => RAY_CYAN,
                                FriendPresence::Online => STATUS_GREEN,
                                FriendPresence::Offline => TEXT_DIM,
                            };
                            let sel = self.selected_friend_code.as_deref() == Some(f.friend_code.as_str());
                            ui.horizontal(|ui| {
                                let (dr, _) = ui.allocate_exact_size(Vec2::splat(10.0), egui::Sense::hover());
                                ui.painter().circle_filled(dr.center(), 4.2, dot_col);
                                ui.vertical(|ui| {
                                    ui.spacing_mut().item_spacing.y = 1.0;
                                    if ui
                                        .selectable_label(sel, egui::RichText::new(&f.display_name).strong().color(TEXT_PRIMARY))
                                        .clicked()
                                    {
                                        self.selected_friend_code = Some(f.friend_code.clone());
                                    }
                                    let sub = f
                                        .current_game_name
                                        .clone()
                                        .unwrap_or_else(|| f.friend_code.clone());
                                    ui.label(egui::RichText::new(sub).small().color(if f.current_game_name.is_some() { RAY_CYAN } else { TEXT_MUTED }));
                                });
                                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                    if f.state == FriendState::PendingIncoming {
                                        if theme::primary_button(ui, "Accept", RAY_CYAN, None, Vec2::new(72.0, 26.0)).clicked() {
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
                                    }
                                });
                            });
                        }
                    });
            });

            theme::section_card(&mut cols[1], Some("END-TO-END ENCRYPTED CHAT"), |ui| {
                if let Some(code) = self.selected_friend_code.clone() {
                    let friend_name = self
                        .social
                        .state
                        .friends
                        .iter()
                        .find(|f| f.friend_code.eq_ignore_ascii_case(&code))
                        .map(|f| f.display_name.clone())
                        .unwrap_or_else(|| code.clone());
                    ui.horizontal(|ui| {
                        ui.label(egui::RichText::new(&friend_name).strong().color(TEXT_PRIMARY));
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            theme::status_pill(ui, "ChaCha20-Poly1305", STATUS_GREEN, false);
                        });
                    });
                    theme::card_divider(ui);
                    egui::ScrollArea::vertical()
                        .id_salt("ray_chat_msgs")
                        .max_height(236.0)
                        .stick_to_bottom(true)
                        .show(ui, |ui| {
                            let mut any = false;
                            for m in self
                                .social
                                .state
                                .messages
                                .iter()
                                .filter(|m| m.conversation_id.eq_ignore_ascii_case(&code))
                            {
                                any = true;
                                let mine = my_id
                                    .as_ref()
                                    .map(|i| i.friend_code == m.sender_code)
                                    .unwrap_or(false);
                                ui.with_layout(
                                    if mine {
                                        egui::Layout::top_down(egui::Align::RIGHT)
                                    } else {
                                        egui::Layout::top_down(egui::Align::LEFT)
                                    },
                                    |ui| {
                                        egui::Frame::NONE
                                            .fill(if mine { RAY_CYAN.gamma_multiply(0.20) } else { BG_ELEVATED })
                                            .corner_radius(CornerRadius::same(12))
                                            .stroke(Stroke::new(
                                                1.0_f32,
                                                if mine { RAY_CYAN.gamma_multiply(0.45) } else { BORDER_SUBTLE },
                                            ))
                                            .inner_margin(Margin::symmetric(11, 7))
                                            .show(ui, |ui| {
                                                ui.label(
                                                    egui::RichText::new(&m.body)
                                                        .color(if mine { Color32::WHITE } else { TEXT_PRIMARY }),
                                                );
                                            });
                                    },
                                );
                                ui.add_space(4.0);
                            }
                            if !any {
                                ui.label(egui::RichText::new("No messages yet. Say hello!").small().color(TEXT_MUTED));
                            }
                        });
                    ui.add_space(8.0);
                    let mut send_now = false;
                    ui.horizontal(|ui| {
                        let resp = ui.add(
                            egui::TextEdit::singleline(&mut self.chat_draft)
                                .hint_text("Type an encrypted message…")
                                .desired_width((ui.available_width() - 90.0).max(140.0)),
                        );
                        if resp.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)) {
                            send_now = true;
                        }
                        if theme::primary_button(ui, "Send", RAY_CYAN, None, Vec2::new(76.0, 30.0)).clicked() {
                            send_now = true;
                        }
                    });
                    if send_now && !self.chat_draft.trim().is_empty() {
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
                } else {
                    ui.vertical_centered(|ui| {
                        ui.add_space(48.0);
                        ui.label(
                            egui::RichText::new("Select a friend on the left to start an encrypted chat.")
                                .color(TEXT_MUTED),
                        );
                        ui.add_space(48.0);
                    });
                }
            });
        });
    }

    fn render_settings_tab(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        theme::section_card(ui, Some("KEYS & VIRTUAL CART DEFAULTS"), |ui| {
            theme::setting_row(
                ui,
                "prod.keys File",
                "Used locally to decrypt NSP/XCI packages (key contents are never logged or sent)",
                |ui| {
                    if theme::secondary_button(ui, "Choose prod.keys…").clicked() {
                        if let Some(p) = rfd::FileDialog::new().add_filter("Keys", &["keys"]).pick_file() {
                            self.settings.prod_keys_path = Some(p.to_string_lossy().into_owned());
                            self.settings.save();
                        }
                    }
                    if self.settings.valid_keys_path().is_some() {
                        theme::status_pill(ui, "Configured", STATUS_GREEN, true);
                    } else {
                        theme::status_pill(ui, "Not Set", STATUS_AMBER, true);
                    }
                },
            );
            theme::card_divider(ui);
            theme::setting_row(
                ui,
                "Default Build Mode",
                "Applied automatically when launching NX18 Ray",
                |ui| {
                    if theme::segmented_pills(
                        ui,
                        "ray_default_build_mode",
                        &mut self.settings.default_playable_mode,
                        &[(true, "Playable Code + Data"), (false, "Data-Only")],
                    ) {
                        self.build_mode = if self.settings.default_playable_mode {
                            BuildMode::PlayableCodeAndData
                        } else {
                            BuildMode::DataOnly
                        };
                        self.settings.save();
                    }
                },
            );
            theme::card_divider(ui);
            theme::setting_row(
                ui,
                "Default Zstd Compression",
                "Enable Zstd archive compression by default for new Virtual Cart builds",
                |ui| {
                    if theme::ios_toggle(ui, &mut self.settings.default_compress_zstd).changed() {
                        self.compress_zstd = self.settings.default_compress_zstd;
                        self.settings.save();
                    }
                },
            );
        });

        ui.add_space(14.0);
        theme::section_card(ui, Some("BEAM STREAM & VIDEO DECODER"), |ui| {
            let dec_sub = if let Some(p) = video_dec::resolve_ffmpeg_path() {
                format!("Resolved: {}", p.display())
            } else {
                "Install FFmpeg (e.g. via WinGet) to unlock HEVC 10-bit & AV1".to_string()
            };
            theme::setting_row(ui, "Video Decoder Backend", &dec_sub, |ui| {
                if self.has_ffmpeg {
                    theme::status_pill(ui, "FFmpeg · HEVC 10-bit / AV1", RAY_CYAN, true);
                } else {
                    theme::status_pill(ui, "Built-in OpenH264", STATUS_AMBER, true);
                }
            });
            theme::card_divider(ui);
            theme::setting_row(
                ui,
                "HDR10 Streaming",
                "Stream in 10-bit HDR10 (BT.2020 PQ) when using HEVC/AV1. Leave off for SDR displays.",
                |ui| {
                    if theme::ios_toggle(ui, &mut self.settings.stream_hdr).changed() {
                        self.settings.save();
                    }
                },
            );
            theme::card_divider(ui);
            theme::setting_row(
                ui,
                "Mute Mac Speakers While Streaming",
                "Routes stereo game audio exclusively to this desktop client",
                |ui| {
                    if theme::ios_toggle(ui, &mut self.settings.stream_mute_mac_audio).changed() {
                        self.settings.save();
                    }
                },
            );
            theme::card_divider(ui);
            theme::setting_row(
                ui,
                "In-Stream HUD Bar",
                "Hidden during gameplay — double-click/tap the top edge, press Esc, or press L3 + R3 (or − and +) on your controller to show or hide.",
                |_ui| {},
            );
        });

        ui.add_space(14.0);
        theme::section_card(ui, Some("SOCIAL RELAY & DIAGNOSTICS"), |ui| {
            theme::setting_row(
                ui,
                "Social Relay URL",
                "Encrypted relay used for presence and E2EE friend messages",
                |ui| {
                    if theme::secondary_button(ui, "Save").clicked() {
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
                    ui.add(egui::TextEdit::singleline(&mut self.settings.social_relay_url).desired_width(300.0));
                },
            );
            theme::card_divider(ui);
            let data_str = self.data_dir.display().to_string();
            theme::setting_row(ui, "Data Directory", &data_str, |ui| {
                if theme::secondary_button(ui, "Copy Path").clicked() {
                    ctx.copy_text(data_str.clone());
                    self.status_info = Some("Copied data directory path.".to_string());
                }
            });
            theme::card_divider(ui);
            theme::setting_row(
                ui,
                "Discord Tester Report",
                "Copies a sanitized environment & error summary (redacts paths, IPs, and tokens)",
                |ui| {
                    if theme::primary_button(ui, "Copy Report", RAY_CYAN, None, Vec2::new(118.0, 30.0)).clicked() {
                        let platform = format!("{} {}", std::env::consts::OS, std::env::consts::ARCH);
                        let codec_summary = format!(
                            "{} (preferred: {})",
                            if self.has_ffmpeg { "FFmpeg (HEVC 10-bit/AV1/H.264)" } else { "OpenH264 (H.264)" },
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
                        ctx.copy_text(report);
                        self.status_info = Some("Copied sanitized Discord tester report to clipboard.".to_string());
                    }
                },
            );
        });

        ui.add_space(10.0);
        ui.label(
            egui::RichText::new(
                "Virtual Carts created by NX18 Ray are N18C-sealed exclusively for NX18 X3 on Apple Silicon (macOS M1–M5, iPad M3+, iPhone/iPad mini A20 / A20 Pro).",
            )
            .small()
            .color(TEXT_DIM),
        );
    }

    fn render_sidebar(&mut self, ctx: &egui::Context) {
        egui::SidePanel::left("ray_sidebar")
            .exact_width(244.0)
            .resizable(false)
            .frame(
                egui::Frame::NONE
                    .fill(BG_SIDEBAR)
                    .inner_margin(Margin::symmetric(14, 14)),
            )
            .show(ctx, |ui| {
                // Draw subtle 1 px right divider along the sidebar edge
                let panel_rect = ui.max_rect().expand2(Vec2::new(14.0, 14.0));
                ui.painter().line_segment(
                    [
                        egui::pos2(panel_rect.right(), panel_rect.top()),
                        egui::pos2(panel_rect.right(), panel_rect.bottom()),
                    ],
                    Stroke::new(1.0_f32, BORDER_SUBTLE),
                );

                // Brand header using the actual transparent Ray emblem + NX [18] / RAY logo graphic
                ui.horizontal(|ui| {
                    ui.spacing_mut().item_spacing.x = 10.0;
                    if let Some(tex) = &self.emblem_tex {
                        ui.image((tex.id(), Vec2::splat(44.0)));
                    }
                    if let Some(title_tex) = &self.title_logo_tex {
                        ui.image((title_tex.id(), Vec2::new(116.0, 63.0)));
                    }
                });

                ui.add_space(10.0);
                theme::sidebar_group_label(ui, "STREAMING");
                let stream_sub = match &self.mac_client {
                    Some(cli) => cli.config.mac_name.clone(),
                    None => "Pair Mac or join party".to_string(),
                };
                let stream_badge = self.mac_client.as_ref().map(|cli| {
                    if cli.using_remote.load(std::sync::atomic::Ordering::Relaxed) {
                        "WAN"
                    } else {
                        "LAN"
                    }
                });
                if theme::sidebar_nav_item(
                    ui,
                    self.tab == ActiveTab::Stream,
                    RAY_CYAN,
                    NavIcon::Stream,
                    "Beam Stream",
                    &stream_sub,
                    stream_badge,
                )
                .clicked()
                {
                    self.tab = ActiveTab::Stream;
                }

                theme::sidebar_group_label(ui, "VIRTUAL CARTS");
                let queue_badge = (!self.queue.is_empty()).then(|| self.queue.len().to_string());
                if theme::sidebar_nav_item(
                    ui,
                    self.tab == ActiveTab::Carts,
                    RAY_CORAL,
                    NavIcon::Carts,
                    "Virtual Carts",
                    "Build, enrich & verify .nx",
                    queue_badge.as_deref(),
                )
                .clicked()
                {
                    self.tab = ActiveTab::Carts;
                }
                let srv_sub = if let Some(srv) = &self.server_handle {
                    format!("Port {} · {} cart(s)", srv.port, srv.game_count())
                } else {
                    "LAN Beam Link host".to_string()
                };
                let srv_badge = self.server_handle.is_some().then_some("LIVE");
                if theme::sidebar_nav_item(
                    ui,
                    self.tab == ActiveTab::Server,
                    RAY_CYAN,
                    NavIcon::Server,
                    "Cart Server",
                    &srv_sub,
                    srv_badge,
                )
                .clicked()
                {
                    self.tab = ActiveTab::Server;
                }

                theme::sidebar_group_label(ui, "COMMUNITY & SYSTEM");
                let pending_reqs = self
                    .social
                    .state
                    .friends
                    .iter()
                    .filter(|f| f.state == FriendState::PendingIncoming)
                    .count();
                let social_badge = (pending_reqs > 0).then(|| pending_reqs.to_string());
                if theme::sidebar_nav_item(
                    ui,
                    self.tab == ActiveTab::Social,
                    RAY_CYAN,
                    NavIcon::Friends,
                    "Friends & Profile",
                    "Identity & E2EE chat",
                    social_badge.as_deref(),
                )
                .clicked()
                {
                    self.tab = ActiveTab::Social;
                }
                if theme::sidebar_nav_item(
                    ui,
                    self.tab == ActiveTab::Settings,
                    RAY_CORAL,
                    NavIcon::Settings,
                    "Settings",
                    "Keys, decoder & relay",
                    None,
                )
                .clicked()
                {
                    self.tab = ActiveTab::Settings;
                }

                // Bottom pinned profile & decoder status footer
                ui.with_layout(egui::Layout::bottom_up(egui::Align::LEFT), |ui| {
                    ui.horizontal(|ui| {
                        let (r, _) = ui.allocate_exact_size(Vec2::splat(8.0), egui::Sense::hover());
                        ui.painter().circle_filled(
                            r.center(),
                            3.5,
                            if self.has_ffmpeg { STATUS_GREEN } else { STATUS_AMBER },
                        );
                        ui.label(
                            egui::RichText::new(if self.has_ffmpeg {
                                "FFmpeg · HEVC 10-bit ready"
                            } else {
                                "OpenH264 fallback (H.264)"
                            })
                            .size(11.0)
                            .color(TEXT_MUTED),
                        );
                    });
                    ui.add_space(6.0);
                    let card_resp = egui::Frame::NONE
                        .fill(BG_CARD)
                        .corner_radius(CornerRadius::same(10))
                        .stroke(Stroke::new(1.0_f32, BORDER_SUBTLE))
                        .inner_margin(Margin::symmetric(10, 8))
                        .show(ui, |ui| {
                            ui.set_width(ui.available_width());
                            ui.horizontal(|ui| {
                                if let Some(tex) = &self.avatar_tex {
                                    ui.image((tex.id(), Vec2::splat(30.0)));
                                } else {
                                    let (ar, _) = ui.allocate_exact_size(Vec2::splat(30.0), egui::Sense::hover());
                                    ui.painter().circle_filled(ar.center(), 15.0, RAY_CYAN.gamma_multiply(0.18));
                                    let ch = self.profile.name.chars().next().unwrap_or('P').to_ascii_uppercase().to_string();
                                    ui.painter().text(
                                        ar.center(),
                                        egui::Align2::CENTER_CENTER,
                                        ch,
                                        egui::FontId::proportional(13.0),
                                        RAY_CYAN,
                                    );
                                }
                                ui.vertical(|ui| {
                                    ui.spacing_mut().item_spacing.y = 0.0;
                                    ui.add(
                                        egui::Label::new(
                                            egui::RichText::new(&self.profile.name)
                                                .strong()
                                                .size(12.5)
                                                .color(TEXT_PRIMARY),
                                        )
                                        .truncate(),
                                    );
                                    ui.label(
                                        egui::RichText::new(if self.profile.linked_to_mac {
                                            "Linked to Mac Beam"
                                        } else {
                                            "Standalone Profile"
                                        })
                                        .size(10.5)
                                        .color(TEXT_MUTED),
                                    );
                                });
                            });
                        })
                        .response
                        .interact(egui::Sense::click())
                        .on_hover_cursor(egui::CursorIcon::PointingHand);
                    if card_resp.clicked() {
                        self.tab = ActiveTab::Social;
                    }
                });
            });
    }

    fn render_detail_header_bar(&mut self, ctx: &egui::Context) {
        egui::TopBottomPanel::top("ray_detail_header")
            .frame(
                egui::Frame::NONE
                    .fill(BG_HEADER)
                    .inner_margin(Margin::symmetric(20, 12)),
            )
            .show(ctx, |ui| {
                let rect = ui.max_rect().expand2(Vec2::new(20.0, 12.0));
                ui.painter().line_segment(
                    [
                        egui::pos2(rect.left(), rect.bottom()),
                        egui::pos2(rect.right(), rect.bottom()),
                    ],
                    Stroke::new(1.0_f32, BORDER_SUBTLE),
                );

                match self.tab {
                    ActiveTab::Stream => {
                        let sub = match &self.mac_client {
                            Some(cli) => format!("Connected to {} · low-latency HEVC / AV1 stream", cli.config.mac_name),
                            None => "Pair with Mac NX 18 Beam or join a GameShare party".to_string(),
                        };
                        let mut do_refresh = false;
                        let mut do_unpair = false;
                        let is_paired = self.mac_client.is_some();
                        let is_remote = self
                            .mac_client
                            .as_ref()
                            .map(|c| c.using_remote.load(std::sync::atomic::Ordering::Relaxed))
                            .unwrap_or(false);
                        theme::detail_header(ui, NavIcon::Stream, RAY_CYAN, "Beam Stream", &sub, |ui| {
                            if is_paired {
                                if theme::secondary_button(ui, "Unpair").clicked() {
                                    do_unpair = true;
                                }
                                if theme::secondary_button(ui, "Refresh").clicked() {
                                    do_refresh = true;
                                }
                                let gs_label = if self.show_gameshare_drawer { "Hide Party" } else { "Join Party" };
                                if theme::secondary_button(ui, gs_label).clicked() {
                                    self.show_gameshare_drawer = !self.show_gameshare_drawer;
                                }
                                theme::status_pill(
                                    ui,
                                    if is_remote { "WAN Tunnel" } else { "LAN Direct" },
                                    if is_remote { RAY_CORAL } else { STATUS_GREEN },
                                    true,
                                );
                            }
                        });
                        if do_refresh {
                            if let Some(cli) = self.mac_client.clone() {
                                self.refresh_mac_games(cli, ctx.clone());
                            }
                        }
                        if do_unpair {
                            PairedMacConfig::clear(&self.data_dir);
                            self.mac_client = None;
                            self.mac_games.clear();
                        }
                    }
                    ActiveTab::Carts => {
                        let qlen = self.queue.len();
                        let batch_lbl = if qlen > 0 { format!("Batch ({qlen})") } else { "Batch".to_string() };
                        theme::detail_header(
                            ui,
                            NavIcon::Carts,
                            RAY_CORAL,
                            "Virtual Carts & Tools",
                            &format!("N18C-sealed .nx Virtual Carts for NX18 X3 · chain {DMSH_CHAIN}"),
                            |ui| {
                                theme::segmented_pills(
                                    ui,
                                    "ray_cart_subtabs",
                                    &mut self.cart_tab,
                                    &[
                                        (CartSubTab::Build, "Build"),
                                        (CartSubTab::Batch, batch_lbl.as_str()),
                                        (CartSubTab::Inspect, "Inspect & Enrich"),
                                        (CartSubTab::Tools, "Tools & Split"),
                                    ],
                                );
                            },
                        );
                    }
                    ActiveTab::Server => {
                        let running = self.server_handle.is_some();
                        theme::detail_header(
                            ui,
                            NavIcon::Server,
                            RAY_CYAN,
                            "Beam Link Cart Server",
                            "Serve sealed .nx Virtual Carts over LAN to Apple Silicon NX 18 Beam",
                            |ui| {
                                theme::status_pill(
                                    ui,
                                    if running { "Server Running" } else { "Stopped" },
                                    if running { STATUS_GREEN } else { TEXT_MUTED },
                                    true,
                                );
                            },
                        );
                    }
                    ActiveTab::Social => {
                        let mut do_sync = false;
                        let mut do_refresh = false;
                        let has_mac = self.mac_client.is_some();
                        theme::detail_header(
                            ui,
                            NavIcon::Friends,
                            RAY_CYAN,
                            "Friends & Profile",
                            "NX18 player identity, presence, and end-to-end encrypted chat",
                            |ui| {
                                if theme::secondary_button(ui, "Refresh Relay").clicked() {
                                    do_refresh = true;
                                }
                                if has_mac
                                    && theme::primary_button(
                                        ui,
                                        "Sync from Mac",
                                        RAY_CYAN,
                                        Some(NavIcon::Link),
                                        Vec2::new(132.0, 30.0),
                                    )
                                    .clicked()
                                {
                                    do_sync = true;
                                }
                            },
                        );
                        if do_sync {
                            if let Some(cli) = self.mac_client.clone() {
                                let mac_name = cli.config.mac_name.clone();
                                let tx = self.tx.clone();
                                let ctx_c = ctx.clone();
                                self.busy_label = Some("Syncing profile from paired Mac…".to_string());
                                self.busy_frac = 0.0;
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
                        if do_refresh {
                            let mut soc = self.social.clone();
                            let name = self.profile.name.clone();
                            let tx = self.tx.clone();
                            let ctx_c = ctx.clone();
                            self.social_op_gen = self.social_op_gen.wrapping_add(1);
                            let gen = self.social_op_gen;
                            self.busy_label = Some("Syncing with relay…".to_string());
                            self.busy_frac = 0.0;
                            thread::spawn(move || {
                                let res = soc
                                    .refresh_from_relay(&name)
                                    .map(|m| (soc.state, Some(m), false, false))
                                    .map_err(|e| format!("{e:#}"));
                                let _ = tx.send(WorkerMsg::SocialOpDone(gen, res));
                                ctx_c.request_repaint();
                            });
                        }
                    }
                    ActiveTab::Settings => {
                        theme::detail_header(
                            ui,
                            NavIcon::Settings,
                            RAY_CORAL,
                            "Settings",
                            &format!("NX18 Ray v{} · Windows & Linux Companion", env!("CARGO_PKG_VERSION")),
                            |_ui| {},
                        );
                    }
                }
            });
    }
}

impl eframe::App for RayApp {
    fn on_exit(&mut self, gl: Option<&eframe::glow::Context>) {
        self.stop_active_stream(None);
        if let Some(gl) = gl {
            if let Ok(mut pfx) = self.gpu_postfx.lock() {
                pfx.destroy(gl);
            }
        }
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

        // Paint continuous soft ambient twilight + cyan/coral gradient behind all frosted panels.
        let bg_painter = ctx.layer_painter(egui::LayerId::background());
        theme::paint_ambient_backdrop(&bg_painter, ctx.screen_rect());

        self.render_sidebar(ctx);
        self.render_detail_header_bar(ctx);

        egui::CentralPanel::default()
            .frame(egui::Frame::NONE.fill(Color32::TRANSPARENT).inner_margin(Margin::same(20)))
            .show(ctx, |ui| {
                // Global active-job progress card with live elapsed timer, ETA, and collapsible log
                if let Some(label) = self.busy_label.clone() {
                    ctx.request_repaint_after(Duration::from_secs(1));
                    let elapsed_secs = self
                        .busy_started_at
                        .map(|t| t.elapsed().as_secs_f32())
                        .unwrap_or(0.0);
                    let el_u = elapsed_secs as u64;
                    let elapsed_str = format!("{:02}:{:02}", el_u / 60, el_u % 60);
                    let eta_str = if elapsed_secs >= 4.0 && self.busy_frac >= 0.04 && self.busy_frac < 0.985 {
                        let rem = (elapsed_secs * (1.0 - self.busy_frac) / self.busy_frac) as u64;
                        if rem >= 1 && rem < 6 * 3600 {
                            Some(format!("~{:02}:{:02} left", rem / 60, rem % 60))
                        } else {
                            None
                        }
                    } else {
                        None
                    };
                    let mut parts = label.splitn(2, " · ");
                    let headline = parts.next().unwrap_or(&label);
                    let metrics_tail = parts.next();

                    egui::Frame::NONE
                        .fill(BG_CARD)
                        .corner_radius(CornerRadius::same(10))
                        .stroke(Stroke::new(1.0_f32, RAY_CYAN.gamma_multiply(0.45)))
                        .inner_margin(Margin::symmetric(14, 10))
                        .show(ui, |ui| {
                            ui.vertical(|ui| {
                                ui.horizontal(|ui| {
                                    ui.spinner();
                                    ui.label(egui::RichText::new(headline).strong().color(TEXT_PRIMARY));
                                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                        let pct = (self.busy_frac.clamp(0.0, 1.0) * 100.0).round() as u32;
                                        ui.label(egui::RichText::new(format!("{pct}%")).monospace().strong().color(RAY_CYAN));
                                        let frac = (self.busy_frac > 0.0).then_some(self.busy_frac);
                                        theme::gradient_progress_bar(ui, frac, 200.0, 6.0);
                                    });
                                });
                                ui.add_space(4.0);
                                ui.horizontal(|ui| {
                                    if let Some(tail) = metrics_tail {
                                        ui.label(egui::RichText::new(tail).monospace().small().color(RAY_CYAN));
                                    }
                                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                        if !self.busy_log.is_empty() {
                                            let btn_lbl = if self.show_busy_details { "Hide Details" } else { "Details" };
                                            if ui.small_button(btn_lbl).clicked() {
                                                self.show_busy_details = !self.show_busy_details;
                                            }
                                        }
                                        let time_text = match eta_str {
                                            Some(ref e) => format!("{elapsed_str} · {e}"),
                                            None => format!("{elapsed_str} elapsed"),
                                        };
                                        ui.label(egui::RichText::new(time_text).monospace().small().color(TEXT_MUTED));
                                    });
                                });
                                if self.show_busy_details && !self.busy_log.is_empty() {
                                    ui.add_space(4.0);
                                    egui::ScrollArea::vertical()
                                        .max_height(110.0)
                                        .stick_to_bottom(true)
                                        .show(ui, |ui| {
                                            for entry in &self.busy_log {
                                                ui.label(egui::RichText::new(entry).monospace().small().color(TEXT_MUTED));
                                            }
                                        });
                                }
                            });
                        });
                    ui.add_space(10.0);
                }

                // Dismissible toast card
                if let Some(err) = self.status_error.clone() {
                    egui::Frame::NONE
                        .fill(RAY_CORAL.gamma_multiply(0.14))
                        .corner_radius(CornerRadius::same(10))
                        .stroke(Stroke::new(1.0_f32, RAY_CORAL.gamma_multiply(0.50)))
                        .inner_margin(Margin::symmetric(12, 8))
                        .show(ui, |ui| {
                            ui.horizontal(|ui| {
                                let (ir, _) = ui.allocate_exact_size(Vec2::splat(16.0), egui::Sense::hover());
                                theme::paint_icon(ui.painter(), ir, NavIcon::Alert, RAY_CORAL);
                                ui.label(egui::RichText::new(err).color(Color32::WHITE));
                                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                    if ui.small_button("Dismiss").clicked() {
                                        self.status_error = None;
                                    }
                                });
                            });
                        });
                    ui.add_space(10.0);
                } else if let Some(info) = self.status_info.clone() {
                    egui::Frame::NONE
                        .fill(RAY_CYAN.gamma_multiply(0.12))
                        .corner_radius(CornerRadius::same(10))
                        .stroke(Stroke::new(1.0_f32, RAY_CYAN.gamma_multiply(0.45)))
                        .inner_margin(Margin::symmetric(12, 8))
                        .show(ui, |ui| {
                            ui.horizontal(|ui| {
                                let (ir, _) = ui.allocate_exact_size(Vec2::splat(16.0), egui::Sense::hover());
                                theme::paint_icon(ui.painter(), ir, NavIcon::Check, RAY_CYAN);
                                ui.label(egui::RichText::new(info).color(TEXT_PRIMARY));
                                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                    if ui.small_button("Dismiss").clicked() {
                                        self.status_info = None;
                                    }
                                });
                            });
                        });
                    ui.add_space(10.0);
                }

                egui::ScrollArea::vertical()
                    .auto_shrink([false, false])
                    .show(ui, |ui| match self.tab {
                        ActiveTab::Stream => self.render_stream_tab(ui, ctx),
                        ActiveTab::Carts => self.render_carts_tab(ui, ctx),
                        ActiveTab::Server => self.render_server_tab(ui, ctx),
                        ActiveTab::Social => self.render_social_tab(ui, ctx),
                        ActiveTab::Settings => self.render_settings_tab(ui, ctx),
                    });
            });
    }
}

impl RayApp {
    fn spawn_scan(&mut self, paths: Vec<PathBuf>, ctx: egui::Context) {
        self.busy_label = Some("Scanning Switch packages…".to_string());
        self.busy_frac = 0.0;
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

/// Loads a transparent game logo, trims empty alpha margins so every game's logo renders at
/// uniform visual scale, and lifts pure-black silhouette logos so they stay crisp on dark glass.
fn load_trimmed_logo_texture(ctx: &egui::Context, name: &str, bytes: &[u8]) -> Option<egui::TextureHandle> {
    let img = image::load_from_memory(bytes).ok()?.to_rgba8();
    let (w, h) = img.dimensions();
    if w == 0 || h == 0 {
        return None;
    }
    let mut min_x = w;
    let mut min_y = h;
    let mut max_x = 0u32;
    let mut max_y = 0u32;
    let mut lum_sum = 0.0f64;
    let mut lum_cnt = 0u64;
    for y in 0..h {
        for x in 0..w {
            let p = img.get_pixel(x, y);
            if p[3] > 12 {
                if x < min_x { min_x = x; }
                if y < min_y { min_y = y; }
                if x > max_x { max_x = x; }
                if y > max_y { max_y = y; }
            }
            if p[3] > 64 {
                lum_sum += 0.2126 * p[0] as f64 + 0.7152 * p[1] as f64 + 0.0722 * p[2] as f64;
                lum_cnt += 1;
            }
        }
    }
    if min_x > max_x || min_y > max_y {
        return None;
    }
    let cw = (max_x - min_x + 1) as usize;
    let ch = (max_y - min_y + 1) as usize;
    let lift_dark = lum_cnt > 0 && (lum_sum / lum_cnt as f64) < 28.0;
    let mut cropped = Vec::with_capacity(cw * ch * 4);
    for y in min_y..=max_y {
        for x in min_x..=max_x {
            let p = *img.get_pixel(x, y);
            if lift_dark && p[3] > 0 {
                cropped.extend_from_slice(&[236, 241, 248, p[3]]);
            } else {
                cropped.extend_from_slice(&p.0);
            }
        }
    }
    let color = egui::ColorImage::from_rgba_unmultiplied([cw, ch], &cropped);
    Some(ctx.load_texture(name, color, egui::TextureOptions::LINEAR))
}

fn load_window_icon() -> Option<egui::IconData> {
    let img = image::load_from_memory(RAY_WINICON_BYTES).ok()?.to_rgba8();
    let (w, h) = img.dimensions();
    Some(egui::IconData {
        rgba: img.into_raw(),
        width: w,
        height: h,
    })
}

pub fn run_gui(initial_target: Option<String>) -> anyhow::Result<()> {
    let mut vp = egui::ViewportBuilder::default()
        .with_app_id("org.nx18.ray")
        .with_title("NX18 Ray")
        .with_inner_size([1180.0, 760.0])
        .with_min_inner_size([900.0, 600.0]);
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
