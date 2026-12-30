//! Streamlined native Linux GUI for NX18 Builder (`eframe` / `egui`, Wayland + X11).
//! Focused strictly on building, batch-queueing, and inspecting NX18-exclusive `N18C`
//! Virtual Carts (.nx) for NX18 X3 on macOS and iOS.

use crate::beam_link::{self, BeamLinkHandle};
use crate::pipeline::{
    self, BuildJob, BuildMode, BuildReport, DetectedGame, ExtraMediaSpec, DMSH_CHAIN,
};
use crate::settings::BuilderSettings;
use eframe::egui;
use nx18_ios_core::nx_format::{EnrichNxResult, NxInspection};
use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::mpsc::{self, Receiver};
use std::thread;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ActiveTab {
    Build,
    Batch,
    Inspect,
    BeamLink,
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
    EnrichProgress { step: String, frac: f32 },
    EnrichDone(Result<EnrichNxResult, String>),
}

pub struct BuilderApp {
    settings: BuilderSettings,
    tab: ActiveTab,

    // Build Cart tab state
    detected_games: Vec<DetectedGame>,
    selected_game_idx: usize,
    selected_update_idx: Option<usize>, // None = Base only, Some(i) = updates[i]
    selected_dlc_indices: HashSet<usize>,
    build_mode: BuildMode,
    compress_zstd: bool,
    extras: ExtraMediaSpec,
    out_path: String,
    icon_texture: Option<egui::TextureHandle>,
    icon_loaded_for_tid: String,
    last_report: Option<BuildReport>,
    status_error: Option<String>,
    status_info: Option<String>,

    // Batch queue tab state
    queue: Vec<QueueItem>,
    batch_running: bool,

    // Inspect & Update tab state
    inspect_path: Option<PathBuf>,
    inspection: Option<NxInspection>,
    enrich_updates: Vec<PathBuf>,
    enrich_dlcs: Vec<PathBuf>,
    enrich_extras: ExtraMediaSpec,
    last_enrich: Option<EnrichNxResult>,

    // Async background worker state
    busy_label: Option<String>,
    busy_frac: f32,
    rx: Option<Receiver<WorkerMsg>>,
    initial_files: Vec<PathBuf>,

    // Beam Link LAN server state
    beam_link_dir: String,
    beam_link_port: String,
    beam_link_server: Option<BeamLinkHandle>,
}

impl BuilderApp {
    pub fn new(cc: &eframe::CreationContext<'_>, initial_files: Vec<PathBuf>) -> Self {
        apply_nx18_theme(&cc.egui_ctx);
        let settings = BuilderSettings::load();
        let build_mode = if settings.default_playable_mode {
            BuildMode::PlayableCodeAndData
        } else {
            BuildMode::DataOnly
        };
        let compress_zstd = settings.default_compress_zstd;
        let beam_link_dir = settings.last_output_dir.clone().unwrap_or_default();
        Self {
            settings,
            tab: ActiveTab::Build,
            detected_games: Vec::new(),
            selected_game_idx: 0,
            selected_update_idx: None,
            selected_dlc_indices: HashSet::new(),
            build_mode,
            compress_zstd,
            extras: ExtraMediaSpec::default(),
            out_path: String::new(),
            icon_texture: None,
            icon_loaded_for_tid: String::new(),
            last_report: None,
            status_error: None,
            status_info: None,
            queue: Vec::new(),
            batch_running: false,
            inspect_path: None,
            inspection: None,
            enrich_updates: Vec::new(),
            enrich_dlcs: Vec::new(),
            enrich_extras: ExtraMediaSpec::default(),
            last_enrich: None,
            busy_label: None,
            busy_frac: 0.0,
            rx: None,
            initial_files,
            beam_link_dir,
            beam_link_port: "4818".to_string(),
            beam_link_server: None,
        }
    }

    fn is_busy(&self) -> bool {
        self.rx.is_some() || self.batch_running
    }

    fn select_game(&mut self, idx: usize) {
        self.selected_game_idx = idx;
        self.selected_update_idx = None;
        self.selected_dlc_indices.clear();
        self.icon_loaded_for_tid.clear();
        self.icon_texture = None;
        self.last_report = None;

        if let Some(g) = self.detected_games.get(idx) {
            if !g.updates.is_empty() {
                self.selected_update_idx = Some(g.updates.len() - 1);
            }
            for i in 0..g.dlcs.len() {
                self.selected_dlc_indices.insert(i);
            }
            let stem = pipeline::sanitize_filename(&g.name);
            let default_dir = self
                .settings
                .last_output_dir
                .as_deref()
                .map(PathBuf::from)
                .filter(|p| p.is_dir())
                .or_else(|| {
                    g.base
                        .as_ref()
                        .or_else(|| g.updates.first())
                        .and_then(|e| PathBuf::from(&e.path).parent().map(PathBuf::from))
                })
                .unwrap_or_else(|| PathBuf::from("."));
            self.out_path = default_dir
                .join(format!("{stem}.nx"))
                .to_string_lossy()
                .into_owned();
        }
    }

    fn start_scan(&mut self, paths: Vec<PathBuf>, ctx: &egui::Context) {
        if paths.is_empty() || self.is_busy() {
            return;
        }
        // If user dropped a single `.nx` file on any tab, jump straight to Inspect!
        if paths.len() == 1
            && paths[0]
                .extension()
                .and_then(|e| e.to_str())
                .map(|s| s.eq_ignore_ascii_case("nx"))
                .unwrap_or(false)
        {
            self.tab = ActiveTab::Inspect;
            self.start_inspect(paths[0].clone(), false, ctx);
            return;
        }

        self.status_error = None;
        self.status_info = None;
        self.busy_label = Some("Scanning Switch game packages…".to_string());
        self.busy_frac = 0.0;
        let keys = self.settings.valid_keys_path();
        let (tx, rx) = mpsc::channel();
        self.rx = Some(rx);
        let ctx_c = ctx.clone();

        thread::spawn(move || {
            let res = pipeline::scan_sources(&paths, keys.as_deref())
                .map_err(|e| format!("{e:#}"));
            let _ = tx.send(WorkerMsg::ScanDone(res));
            ctx_c.request_repaint();
        });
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
            prod_keys_path: self.settings.valid_keys_path(),
            out_nx_path: PathBuf::from(self.out_path.trim()),
            mode: self.build_mode,
            compress_zstd: self.compress_zstd,
            extras: self.extras.clone(),
        })
    }

    fn start_build(&mut self, job: BuildJob, ctx: &egui::Context) {
        if self.is_busy() {
            return;
        }
        if let Some(p) = job.out_nx_path.parent() {
            if p.is_dir() {
                self.settings.last_output_dir = Some(p.to_string_lossy().into_owned());
                self.settings.save();
            }
        }
        self.status_error = None;
        self.status_info = None;
        self.last_report = None;
        self.busy_label = Some("Preparing NX18 Virtual Cart…".to_string());
        self.busy_frac = 0.0;
        let (tx, rx) = mpsc::channel();
        self.rx = Some(rx);
        let ctx_c = ctx.clone();

        thread::spawn(move || {
            let res = pipeline::build_virtual_cart(&job, |step, frac| {
                let _ = tx.send(WorkerMsg::BuildProgress {
                    step: step.to_string(),
                    frac,
                });
                ctx_c.request_repaint();
            })
            .map_err(|e| format!("{e:#}"));
            let _ = tx.send(WorkerMsg::BuildDone(res));
            ctx_c.request_repaint();
        });
    }

    fn start_batch_queue(&mut self, ctx: &egui::Context) {
        if self.is_busy() {
            return;
        }
        let jobs: Vec<(usize, BuildJob)> = self
            .queue
            .iter()
            .enumerate()
            .filter(|(_, item)| matches!(item.status, QueueStatus::Pending | QueueStatus::Failed(_)))
            .map(|(i, item)| (i, item.job.clone()))
            .collect();
        if jobs.is_empty() {
            return;
        }
        self.batch_running = true;
        self.status_error = None;
        self.status_info = None;
        let (tx, rx) = mpsc::channel();
        self.rx = Some(rx);
        let ctx_c = ctx.clone();

        thread::spawn(move || {
            for (idx, job) in jobs {
                let tx_p = tx.clone();
                let ctx_p = ctx_c.clone();
                let res = pipeline::build_virtual_cart(&job, move |step, frac| {
                    let _ = tx_p.send(WorkerMsg::BatchProgress {
                        idx,
                        step: step.to_string(),
                        frac,
                    });
                    ctx_p.request_repaint();
                })
                .map_err(|e| format!("{e:#}"));
                let _ = tx.send(WorkerMsg::BatchItemDone { idx, result: res });
                ctx_c.request_repaint();
            }
            let _ = tx.send(WorkerMsg::BatchFinished);
            ctx_c.request_repaint();
        });
    }

    fn start_inspect(&mut self, path: PathBuf, full_verify: bool, ctx: &egui::Context) {
        if self.is_busy() {
            return;
        }
        self.inspect_path = Some(path.clone());
        self.status_error = None;
        self.status_info = None;
        self.busy_label = Some(if full_verify {
            "Verifying all CRC-32C slices & SHA-256 hashes…".to_string()
        } else {
            "Inspecting NX18 Virtual Cart…".to_string()
        });
        self.busy_frac = 0.0;
        let (tx, rx) = mpsc::channel();
        self.rx = Some(rx);
        let ctx_c = ctx.clone();

        thread::spawn(move || {
            let res = pipeline::inspect_cart(&path, full_verify).map_err(|e| format!("{e:#}"));
            let _ = tx.send(WorkerMsg::InspectDone(res));
            ctx_c.request_repaint();
        });
    }

    fn start_enrich(&mut self, ctx: &egui::Context) {
        if self.is_busy() {
            return;
        }
        let Some(cart) = self.inspect_path.clone() else {
            return;
        };
        self.status_error = None;
        self.status_info = None;
        self.last_enrich = None;
        self.busy_label = Some("Updating NX18 Virtual Cart…".to_string());
        self.busy_frac = 0.0;
        let updates = self.enrich_updates.clone();
        let dlcs = self.enrich_dlcs.clone();
        let extras = self.enrich_extras.clone();
        let keys = self.settings.valid_keys_path();
        let compress = self.compress_zstd;
        let (tx, rx) = mpsc::channel();
        self.rx = Some(rx);
        let ctx_c = ctx.clone();

        thread::spawn(move || {
            let res = pipeline::enrich_cart(
                &cart,
                &updates,
                &dlcs,
                keys.as_deref(),
                &extras,
                compress,
                |step, frac| {
                    let _ = tx.send(WorkerMsg::EnrichProgress {
                        step: step.to_string(),
                        frac,
                    });
                    ctx_c.request_repaint();
                },
            )
            .map_err(|e| format!("{e:#}"));
            let _ = tx.send(WorkerMsg::EnrichDone(res));
            ctx_c.request_repaint();
        });
    }

    fn poll_worker(&mut self, ctx: &egui::Context) {
        let mut finished = false;
        let mut disconnected = false;
        let mut reinspect = None;
        let mut msgs = Vec::new();
        if let Some(ref rx) = self.rx {
            loop {
                match rx.try_recv() {
                    Ok(msg) => msgs.push(msg),
                    Err(mpsc::TryRecvError::Empty) => break,
                    Err(mpsc::TryRecvError::Disconnected) => {
                        disconnected = true;
                        break;
                    }
                }
            }
        }
        for msg in msgs {
            match msg {
                    WorkerMsg::ScanDone(res) => {
                        finished = true;
                        match res {
                            Ok(games) => {
                                self.detected_games = games;
                                if !self.detected_games.is_empty() {
                                    self.select_game(0);
                                    self.status_info = Some(format!(
                                        "Detected {} title(s). Ready to build NX18-Exclusive Virtual Cart.",
                                        self.detected_games.len()
                                    ));
                                } else {
                                    self.status_error = Some("No Switch titles detected in selected files.".to_string());
                                }
                            }
                            Err(e) => self.status_error = Some(e),
                        }
                    }
                    WorkerMsg::BuildProgress { step, frac } => {
                        self.busy_label = Some(step);
                        self.busy_frac = frac;
                    }
                    WorkerMsg::BuildDone(res) => {
                        finished = true;
                        match res {
                            Ok(rep) => {
                                self.status_info = Some(format!(
                                    "Built N18C NX18-Exclusive Virtual Cart: {} ({})",
                                    rep.out_nx_path,
                                    pipeline::format_bytes(rep.archive_size)
                                ));
                                self.last_report = Some(rep);
                            }
                            Err(e) => self.status_error = Some(e),
                        }
                    }
                    WorkerMsg::BatchProgress { idx, step, frac } => {
                        if let Some(item) = self.queue.get_mut(idx) {
                            item.status = QueueStatus::Building { step, frac };
                        }
                    }
                    WorkerMsg::BatchItemDone { idx, result } => {
                        if let Some(item) = self.queue.get_mut(idx) {
                            item.status = match result {
                                Ok(r) => QueueStatus::Done(r),
                                Err(e) => QueueStatus::Failed(e),
                            };
                        }
                    }
                    WorkerMsg::BatchFinished => {
                        finished = true;
                        self.batch_running = false;
                    }
                    WorkerMsg::InspectDone(res) => {
                        finished = true;
                        match res {
                            Ok(info) => {
                                if info.verified_integrity {
                                    self.status_info = Some(
                                        "Integrity verification PASSED (all CRC-32C slices & SHA-256 hashes valid)."
                                            .to_string(),
                                    );
                                }
                                self.inspection = Some(info);
                            }
                            Err(e) => self.status_error = Some(e),
                        }
                    }
                    WorkerMsg::EnrichProgress { step, frac } => {
                        self.busy_label = Some(step);
                        self.busy_frac = frac;
                    }
                    WorkerMsg::EnrichDone(res) => {
                        finished = true;
                        match res {
                            Ok(r) => {
                                self.status_info = Some(format!(
                                    "Updated Virtual Cart to N18C generation {} ({}).",
                                    r.generation,
                                    pipeline::format_bytes(r.archive_size)
                                ));
                                self.last_enrich = Some(r);
                                self.enrich_updates.clear();
                                self.enrich_dlcs.clear();
                                self.enrich_extras = ExtraMediaSpec::default();
                                reinspect = self.inspect_path.clone();
                            }
                            Err(e) => self.status_error = Some(e),
                        }
                    }
                }
            }
        if disconnected && !finished {
            finished = true;
            self.batch_running = false;
            if self.status_error.is_none() {
                self.status_error = Some("Background worker disconnected unexpectedly.".to_string());
            }
        }
        if finished {
            self.rx = None;
            self.busy_label = None;
            self.busy_frac = 0.0;
        }
        if let Some(p) = reinspect {
            self.start_inspect(p, false, ctx);
        }
    }

    fn ensure_icon_texture(&mut self, ctx: &egui::Context) {
        let Some(g) = self.detected_games.get(self.selected_game_idx) else {
            return;
        };
        if self.icon_loaded_for_tid == g.title_id {
            return;
        }
        self.icon_loaded_for_tid = g.title_id.clone();
        self.icon_texture = None;
        if let Some(ref raw) = g.icon_bytes {
            if let Ok(img) = image::load_from_memory(raw) {
                let rgba = img.to_rgba8();
                let size = [rgba.width() as usize, rgba.height() as usize];
                let color_img = egui::ColorImage::from_rgba_unmultiplied(size, rgba.as_raw());
                self.icon_texture = Some(ctx.load_texture(
                    format!("icon_{}", g.title_id),
                    color_img,
                    egui::TextureOptions::LINEAR,
                ));
            }
        }
    }

    fn ui_top_bar(&mut self, ui: &mut egui::Ui) {
        ui.horizontal(|ui| {
            ui.vertical(|ui| {
                ui.label(
                    egui::RichText::new("NX18 Builder for Linux")
                        .size(20.0)
                        .strong()
                        .color(egui::Color32::from_rgb(235, 240, 255)),
                );
                ui.label(
                    egui::RichText::new(format!(
                        "NX18-Exclusive Virtual Carts (N18C) for NX18 X3 on macOS & iOS · Chain {} · {} profiles embedded",
                        DMSH_CHAIN,
                        pipeline::bundled_profile_count()
                    ))
                    .size(11.5)
                    .color(egui::Color32::from_rgb(150, 162, 188)),
                );
            });

            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                let has_keys = self.settings.valid_keys_path().is_some();
                if ui.button(if has_keys { "Change prod.keys…" } else { "Select prod.keys…" }).clicked() {
                    if let Some(p) = rfd::FileDialog::new()
                        .set_title("Select Switch prod.keys")
                        .add_filter("Key Files", &["keys", "txt"])
                        .pick_file()
                    {
                        self.settings.prod_keys_path = Some(p.to_string_lossy().into_owned());
                        self.settings.save();
                    }
                }
                let (pill_text, pill_color) = if has_keys {
                    ("prod.keys Ready", egui::Color32::from_rgb(72, 200, 128))
                } else {
                    ("prod.keys Not Set", egui::Color32::from_rgb(235, 175, 70))
                };
                ui.label(egui::RichText::new(pill_text).strong().color(pill_color));
            });
        });

        ui.add_space(6.0);
        ui.horizontal(|ui| {
            ui.selectable_value(&mut self.tab, ActiveTab::Build, "  Build Virtual Cart  ");
            ui.selectable_value(
                &mut self.tab,
                ActiveTab::Batch,
                format!("  Batch Queue ({})  ", self.queue.len()),
            );
            ui.selectable_value(&mut self.tab, ActiveTab::Inspect, "  Inspect & Update  ");
            ui.selectable_value(&mut self.tab, ActiveTab::BeamLink, "  Beam Link (iOS)  ");
        });
    }

    fn ui_build_tab(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        self.ensure_icon_texture(ctx);

        // Source drop & picker bar
        egui::Frame::group(ui.style())
            .fill(egui::Color32::from_rgb(26, 30, 42))
            .corner_radius(8.0)
            .inner_margin(12.0)
            .show(ui, |ui| {
                ui.horizontal(|ui| {
                    ui.label(
                        egui::RichText::new("Drop game files or a folder here (.nsp, .xci, .nsz, .xcz, .nup, or Dump Folder)")
                            .color(egui::Color32::from_rgb(190, 200, 224)),
                    );
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        let enabled = !self.is_busy();
                        if ui.add_enabled(enabled, egui::Button::new("Add Folder…")).clicked() {
                            if let Some(dir) = rfd::FileDialog::new()
                                .set_title("Select Game Folder or Dump Folder")
                                .pick_folder()
                            {
                                self.start_scan(vec![dir], ctx);
                            }
                        }
                        if ui.add_enabled(enabled, egui::Button::new("Add Game Files…")).clicked() {
                            if let Some(files) = rfd::FileDialog::new()
                                .set_title("Select Switch Game Files")
                                .add_filter("Switch Packages", &["nsp", "xci", "nsz", "xcz", "nup"])
                                .pick_files()
                            {
                                self.start_scan(files, ctx);
                            }
                        }
                    });
                });
            });

        ui.add_space(10.0);

        if self.detected_games.is_empty() {
            ui.vertical_centered(|ui| {
                ui.add_space(44.0);
                ui.label(
                    egui::RichText::new("No game loaded yet")
                        .size(17.0)
                        .color(egui::Color32::from_rgb(175, 185, 208)),
                );
                ui.add_space(6.0);
                ui.label(
                    egui::RichText::new(
                        "Drag & drop Switch 1 or Switch 2 game files onto this window to build an NX18-exclusive .nx Virtual Cart for your Mac, iPad, or iPhone.",
                    )
                    .color(egui::Color32::from_rgb(130, 140, 165)),
                );
            });
            return;
        }

        // Multiple detected titles picker
        if self.detected_games.len() > 1 {
            ui.horizontal(|ui| {
                ui.label("Detected Title:");
                let mut picked = self.selected_game_idx;
                egui::ComboBox::from_id_salt("title_picker")
                    .selected_text(format!(
                        "{} [{}]",
                        self.detected_games[picked].name,
                        self.detected_games[picked].title_id
                    ))
                    .show_ui(ui, |ui| {
                        for (i, g) in self.detected_games.iter().enumerate() {
                            ui.selectable_value(&mut picked, i, format!("{} [{}]", g.name, g.title_id));
                        }
                    });
                if picked != self.selected_game_idx {
                    self.select_game(picked);
                }
            });
            ui.add_space(6.0);
        }

        let game = &self.detected_games[self.selected_game_idx];

        // Game header card
        egui::Frame::group(ui.style())
            .fill(egui::Color32::from_rgb(24, 28, 38))
            .corner_radius(8.0)
            .inner_margin(12.0)
            .show(ui, |ui| {
                ui.horizontal(|ui| {
                    if let Some(ref tex) = self.icon_texture {
                        ui.add(egui::Image::new((tex.id(), egui::vec2(76.0, 76.0))).corner_radius(10.0));
                        ui.add_space(8.0);
                    }
                    ui.vertical(|ui| {
                        ui.label(egui::RichText::new(&game.name).size(18.0).strong());
                        if !game.publisher.is_empty() {
                            ui.label(
                                egui::RichText::new(&game.publisher)
                                    .color(egui::Color32::from_rgb(160, 170, 195)),
                            );
                        }
                        ui.horizontal(|ui| {
                            ui.label(
                                egui::RichText::new(format!("Title ID: {}", game.title_id))
                                    .monospace()
                                    .color(egui::Color32::from_rgb(155, 195, 255)),
                            );
                            ui.separator();
                            let plat_col = if game.is_switch2 {
                                egui::Color32::from_rgb(240, 96, 110)
                            } else {
                                egui::Color32::from_rgb(110, 185, 255)
                            };
                            ui.label(
                                egui::RichText::new(if game.is_switch2 { "Switch 2" } else { "Switch 1" })
                                    .strong()
                                    .color(plat_col),
                            );
                            ui.separator();
                            ui.label(
                                egui::RichText::new(if game.has_known_profile {
                                    "NX18 Profile Matched"
                                } else {
                                    "Generic NX18 Profile"
                                })
                                .color(if game.has_known_profile {
                                    egui::Color32::from_rgb(80, 210, 135)
                                } else {
                                    egui::Color32::from_rgb(180, 185, 200)
                                }),
                            );
                        });
                    });
                });

                if !game.warnings.is_empty() {
                    ui.add_space(6.0);
                    for w in &game.warnings {
                        ui.label(
                            egui::RichText::new(format!("Warning: {w}"))
                                .size(11.5)
                                .color(egui::Color32::from_rgb(245, 190, 90)),
                        );
                    }
                }
            });

        ui.add_space(8.0);

        // Packages & Options two-column area
        ui.columns(2, |cols| {
            // Left: Base / Update / DLC selection
            cols[0].group(|ui| {
                ui.label(egui::RichText::new("Included Content").strong());
                ui.add_space(4.0);
                if let Some(ref b) = game.base {
                    ui.label(format!("Base: {} ({})", b.file_name, pipeline::format_bytes(b.file_size)));
                } else {
                    ui.label("Base: Standalone Update / Dump");
                }

                if !game.updates.is_empty() {
                    ui.add_space(4.0);
                    ui.horizontal(|ui| {
                        ui.label("Update:");
                        let cur_label = match self.selected_update_idx {
                            None => "None (Base only)".to_string(),
                            Some(i) => {
                                let u = &game.updates[i];
                                format!(
                                    "v{} ({})",
                                    u.version,
                                    u.display_version.as_deref().unwrap_or(&u.file_name)
                                )
                            }
                        };
                        egui::ComboBox::from_id_salt("update_picker")
                            .selected_text(cur_label)
                            .show_ui(ui, |ui| {
                                if game.base.is_some() {
                                    ui.selectable_value(&mut self.selected_update_idx, None, "None (Base only)");
                                }
                                for (i, u) in game.updates.iter().enumerate() {
                                    let lbl = format!(
                                        "v{} — {} ({})",
                                        u.version,
                                        u.display_version.as_deref().unwrap_or(""),
                                        pipeline::format_bytes(u.file_size)
                                    );
                                    ui.selectable_value(&mut self.selected_update_idx, Some(i), lbl);
                                }
                            });
                    });
                }

                if !game.dlcs.is_empty() {
                    ui.add_space(6.0);
                    ui.horizontal(|ui| {
                        ui.label(format!("DLCs ({}/{} selected):", self.selected_dlc_indices.len(), game.dlcs.len()));
                        if ui.small_button("All").clicked() {
                            for i in 0..game.dlcs.len() {
                                self.selected_dlc_indices.insert(i);
                            }
                        }
                        if ui.small_button("None").clicked() {
                            self.selected_dlc_indices.clear();
                        }
                    });
                    egui::ScrollArea::vertical().max_height(110.0).show(ui, |ui| {
                        for (i, d) in game.dlcs.iter().enumerate() {
                            let mut checked = self.selected_dlc_indices.contains(&i);
                            if ui
                                .checkbox(
                                    &mut checked,
                                    format!("{} ({})", d.title_id, pipeline::format_bytes(d.file_size)),
                                )
                                .changed()
                            {
                                if checked {
                                    self.selected_dlc_indices.insert(i);
                                } else {
                                    self.selected_dlc_indices.remove(&i);
                                }
                            }
                        }
                    });
                }
            });

            // Right: Mode, Compression & Optional Media/Cheats
            cols[1].group(|ui| {
                ui.label(egui::RichText::new("Virtual Cart Options").strong());
                ui.add_space(4.0);
                if ui
                    .radio_value(
                        &mut self.build_mode,
                        BuildMode::PlayableCodeAndData,
                        "Playable Code + Data (Recommended)",
                    )
                    .changed()
                {
                    self.settings.default_playable_mode = true;
                    self.settings.save();
                }
                ui.label(
                    egui::RichText::new(
                        "  Includes rewritten AArch64 NSOs/NROs & NX18 profile for Mac/iOS (shaders compile on Apple device).",
                    )
                    .size(11.0)
                    .color(egui::Color32::from_rgb(145, 155, 178)),
                );
                if ui
                    .radio_value(&mut self.build_mode, BuildMode::DataOnly, "Data-Only (Fast Pack)")
                    .changed()
                {
                    self.settings.default_playable_mode = false;
                    self.settings.save();
                }
                ui.add_space(4.0);
                if ui
                    .checkbox(&mut self.compress_zstd, "Zstd block compression + SHA-256 dedup")
                    .changed()
                {
                    self.settings.default_compress_zstd = self.compress_zstd;
                    self.settings.save();
                }
                ui.label(
                    egui::RichText::new("Seal: N18C (NX18-Exclusive · Mac & iOS only)")
                        .size(11.5)
                        .color(egui::Color32::from_rgb(120, 210, 165)),
                );

                ui.add_space(4.0);
                egui::CollapsingHeader::new("Optional Artwork & Cheats").show(ui, |ui| {
                    ui.horizontal(|ui| {
                        if ui.small_button("Key Art…").clicked() {
                            if let Some(p) = rfd::FileDialog::new()
                                .add_filter("Images", &["jpg", "jpeg", "png"])
                                .pick_file()
                            {
                                self.extras.art_path = Some(p);
                            }
                        }
                        if ui.small_button("Logo…").clicked() {
                            if let Some(p) = rfd::FileDialog::new()
                                .add_filter("PNG", &["png"])
                                .pick_file()
                            {
                                self.extras.logo_path = Some(p);
                            }
                        }
                        if ui.small_button("Cheats…").clicked() {
                            if let Some(files) = rfd::FileDialog::new()
                                .add_filter("Cheat Text", &["txt"])
                                .pick_files()
                            {
                                self.extras.cheat_files = files;
                            }
                        }
                        if !self.extras.is_empty() && ui.small_button("Clear").clicked() {
                            self.extras = ExtraMediaSpec::default();
                        }
                    });
                    if !self.extras.is_empty() {
                        ui.label(
                            egui::RichText::new(format!(
                                "Staged: art={} logo={} cheats={}",
                                self.extras.art_path.is_some(),
                                self.extras.logo_path.is_some(),
                                self.extras.cheat_files.len()
                            ))
                            .size(11.0),
                        );
                    }
                });
            });
        });

        ui.add_space(8.0);

        // Output path + Build buttons
        ui.horizontal(|ui| {
            ui.label("Output .nx:");
            ui.add(egui::TextEdit::singleline(&mut self.out_path).desired_width(ui.available_width() - 100.0));
            if ui.button("Browse…").clicked() {
                let default_name = PathBuf::from(&self.out_path)
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("game.nx")
                    .to_string();
                if let Some(p) = rfd::FileDialog::new()
                    .set_file_name(&default_name)
                    .add_filter("NX18 Virtual Cart", &["nx"])
                    .save_file()
                {
                    self.out_path = p.to_string_lossy().into_owned();
                }
            }
        });

        ui.add_space(8.0);
        let keys_missing = game.requires_keys && self.settings.valid_keys_path().is_none();
        let queue_label = format!("{} [{}]", game.name, game.title_id);
        let added_msg = format!("Added {} to Batch Queue.", game.name);
        let can_build = !self.is_busy() && !keys_missing && !self.out_path.trim().is_empty();

        ui.horizontal(|ui| {
            let build_btn = egui::Button::new(
                egui::RichText::new("  Build NX18 Virtual Cart  ")
                    .strong()
                    .size(14.0),
            )
            .fill(egui::Color32::from_rgb(62, 108, 224));
            if ui.add_enabled(can_build, build_btn).clicked() {
                if let Some(job) = self.current_build_job() {
                    self.start_build(job, ctx);
                }
            }
            if ui.add_enabled(can_build, egui::Button::new("Add to Batch Queue")).clicked() {
                if let Some(job) = self.current_build_job() {
                    self.queue.push(QueueItem {
                        label: queue_label,
                        job,
                        status: QueueStatus::Pending,
                    });
                    self.status_info = Some(added_msg);
                }
            }
            if keys_missing {
                ui.label(
                    egui::RichText::new("Select prod.keys in the top-right bar to decrypt NSP/XCI/NSZ/XCZ.")
                        .color(egui::Color32::from_rgb(245, 185, 80)),
                );
            }
        });

        if let Some(ref rep) = self.last_report {
            ui.add_space(8.0);
            egui::Frame::group(ui.style())
                .fill(egui::Color32::from_rgb(22, 42, 34))
                .corner_radius(6.0)
                .inner_margin(10.0)
                .show(ui, |ui| {
                    ui.label(
                        egui::RichText::new("Virtual Cart Ready for NX18 X3 (macOS & iOS)")
                            .strong()
                            .color(egui::Color32::from_rgb(100, 230, 155)),
                    );
                    ui.label(format!(
                        "Size: {} (logical {}, dedup saved {}) · {} version(s), {} DLC(s) · Patched NSOs: {}, NROs: {} · Seal: N18C",
                        pipeline::format_bytes(rep.archive_size),
                        pipeline::format_bytes(rep.logical_total_bytes),
                        pipeline::format_bytes(rep.dedup_saved_bytes),
                        rep.version_count,
                        rep.dlc_count,
                        rep.patched_modules.len(),
                        rep.rewritten_nros,
                    ));
                });
        }
    }

    fn ui_batch_tab(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        ui.horizontal(|ui| {
            let can_start = !self.is_busy()
                && self
                    .queue
                    .iter()
                    .any(|q| matches!(q.status, QueueStatus::Pending | QueueStatus::Failed(_)));
            if ui
                .add_enabled(
                    can_start,
                    egui::Button::new(egui::RichText::new("Start Queue").strong())
                        .fill(egui::Color32::from_rgb(62, 108, 224)),
                )
                .clicked()
            {
                self.start_batch_queue(ctx);
            }
            if ui
                .add_enabled(!self.is_busy() && !self.queue.is_empty(), egui::Button::new("Clear Completed"))
                .clicked()
            {
                self.queue.retain(|q| !matches!(q.status, QueueStatus::Done(_)));
            }
            if ui
                .add_enabled(!self.is_busy() && !self.queue.is_empty(), egui::Button::new("Clear All"))
                .clicked()
            {
                self.queue.clear();
            }
        });
        ui.add_space(8.0);

        if self.queue.is_empty() {
            ui.label(
                egui::RichText::new("No games queued. Load a game in the Build tab and click \"Add to Batch Queue\".")
                    .color(egui::Color32::from_rgb(145, 155, 180)),
            );
            return;
        }

        egui::ScrollArea::vertical().show(ui, |ui| {
            let mut remove_idx = None;
            for (i, item) in self.queue.iter().enumerate() {
                egui::Frame::group(ui.style())
                    .fill(egui::Color32::from_rgb(24, 28, 38))
                    .corner_radius(6.0)
                    .inner_margin(8.0)
                    .show(ui, |ui| {
                        ui.horizontal(|ui| {
                            ui.label(egui::RichText::new(&item.label).strong());
                            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                if !self.is_busy() && ui.small_button("Remove").clicked() {
                                    remove_idx = Some(i);
                                }
                                match &item.status {
                                    QueueStatus::Pending => {
                                        ui.label("Pending");
                                    }
                                    QueueStatus::Building { step, frac } => {
                                        ui.label(format!("{step} ({:.0}%)", frac * 100.0));
                                    }
                                    QueueStatus::Done(rep) => {
                                        ui.label(
                                            egui::RichText::new(format!(
                                                "Done ({})",
                                                pipeline::format_bytes(rep.archive_size)
                                            ))
                                            .color(egui::Color32::from_rgb(95, 225, 145)),
                                        );
                                    }
                                    QueueStatus::Failed(err) => {
                                        ui.label(
                                            egui::RichText::new(format!("Failed: {err}"))
                                                .color(egui::Color32::from_rgb(245, 110, 110)),
                                        );
                                    }
                                }
                            });
                        });
                        ui.label(
                            egui::RichText::new(format!("-> {}", item.job.out_nx_path.display()))
                                .size(11.0)
                                .color(egui::Color32::from_rgb(140, 150, 172)),
                        );
                    });
                ui.add_space(4.0);
            }
            if let Some(idx) = remove_idx {
                self.queue.remove(idx);
            }
        });
    }

    fn ui_inspect_tab(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        ui.horizontal(|ui| {
            let enabled = !self.is_busy();
            if ui.add_enabled(enabled, egui::Button::new("Open Virtual Cart (.nx)…")).clicked() {
                if let Some(p) = rfd::FileDialog::new()
                    .set_title("Open NX18 Virtual Cart")
                    .add_filter("NX18 Virtual Cart", &["nx"])
                    .pick_file()
                {
                    self.start_inspect(p, false, ctx);
                }
            }
            if let Some(p) = self.inspect_path.clone() {
                if ui
                    .add_enabled(enabled, egui::Button::new("Verify All Blocks (CRC-32C + SHA-256)"))
                    .clicked()
                {
                    self.start_inspect(p, true, ctx);
                }
            }
        });

        ui.add_space(8.0);
        let Some(info) = self.inspection.clone() else {
            ui.label(
                egui::RichText::new("Drop any .nx Virtual Cart onto this window or click \"Open Virtual Cart\" to inspect, verify integrity, or add Updates/DLCs/Artwork.")
                    .color(egui::Color32::from_rgb(145, 155, 180)),
            );
            return;
        };

        egui::Frame::group(ui.style())
            .fill(egui::Color32::from_rgb(24, 28, 38))
            .corner_radius(8.0)
            .inner_margin(12.0)
            .show(ui, |ui| {
                ui.horizontal(|ui| {
                    let (seal_text, seal_col) = if info.is_nx18_sealed {
                        ("NX18-Exclusive Seal (N18C)", egui::Color32::from_rgb(85, 225, 145))
                    } else {
                        ("Legacy Unsealed (NXAR) — Enrich to upgrade to N18C", egui::Color32::from_rgb(245, 185, 85))
                    };
                    ui.label(egui::RichText::new(seal_text).strong().color(seal_col));
                    ui.separator();
                    ui.label(format!("Format v{} · Generation {}", info.format_version, info.generation));
                });
                ui.label(format!(
                    "Archive Size: {} | Logical Data: {} | Unique Blocks: {} | Integrity: {}",
                    pipeline::format_bytes(info.archive_size),
                    pipeline::format_bytes(info.total_logical_bytes),
                    info.unique_blocks,
                    if info.verified_integrity { "Full CRC-32C + SHA-256 Verified" } else { "Metadata Verified" }
                ));
                ui.add_space(6.0);
                for app in &info.applications {
                    ui.label(
                        egui::RichText::new(format!(
                            "{} [{}] ({})",
                            app.name,
                            app.title_id,
                            if app.is_switch2 { "Switch 2" } else { "Switch 1" }
                        ))
                        .strong(),
                    );
                    for v in &app.versions {
                        ui.label(format!(
                            "  • {} v{} ({}) — {}",
                            v.snapshot_type,
                            v.version,
                            v.display_version,
                            pipeline::format_bytes(v.logical_size)
                        ));
                    }
                    if !app.dlcs.is_empty() {
                        ui.label(format!("  • {} DLC snapshot(s) embedded", app.dlcs.len()));
                    }
                }
                if let Some(ref p) = info.playable_payload {
                    ui.add_space(6.0);
                    ui.label(
                        egui::RichText::new(format!(
                            "NX18 Playable Payload: chain={} · {} version(s) · {} media file(s) · {} cheat(s)",
                            p.dmsh_chain,
                            p.versions.len(),
                            p.media_files.len(),
                            p.cheat_files.len()
                        ))
                        .color(egui::Color32::from_rgb(155, 195, 255)),
                    );
                }
            });

        ui.add_space(8.0);
        egui::Frame::group(ui.style())
            .fill(egui::Color32::from_rgb(24, 28, 38))
            .corner_radius(8.0)
            .inner_margin(10.0)
            .show(ui, |ui| {
                ui.label(egui::RichText::new("Update / Enrich Existing Virtual Cart").strong());
                ui.add_space(4.0);
                ui.horizontal(|ui| {
                    if ui.button("Add Update…").clicked() {
                        if let Some(files) = rfd::FileDialog::new()
                            .add_filter("Switch Packages", &["nsp", "xci", "nsz", "xcz"])
                            .pick_files()
                        {
                            self.enrich_updates.extend(files);
                        }
                    }
                    if ui.button("Add DLC…").clicked() {
                        if let Some(files) = rfd::FileDialog::new()
                            .add_filter("Switch Packages", &["nsp", "xci", "nsz", "xcz"])
                            .pick_files()
                        {
                            self.enrich_dlcs.extend(files);
                        }
                    }
                    if ui.button("Add Art…").clicked() {
                        if let Some(p) = rfd::FileDialog::new()
                            .add_filter("Images", &["jpg", "jpeg", "png"])
                            .pick_file()
                        {
                            self.enrich_extras.art_path = Some(p);
                        }
                    }
                    if ui.button("Add Cheats…").clicked() {
                        if let Some(files) = rfd::FileDialog::new()
                            .add_filter("Cheats", &["txt"])
                            .pick_files()
                        {
                            self.enrich_extras.cheat_files.extend(files);
                        }
                    }
                });
                ui.label(format!(
                    "Pending changes: {} update(s), {} DLC(s), extras={}",
                    self.enrich_updates.len(),
                    self.enrich_dlcs.len(),
                    !self.enrich_extras.is_empty()
                ));
                let has_pending = !self.enrich_updates.is_empty()
                    || !self.enrich_dlcs.is_empty()
                    || !self.enrich_extras.is_empty()
                    || !info.is_nx18_sealed;
                if ui
                    .add_enabled(
                        !self.is_busy() && has_pending,
                        egui::Button::new("Apply Updates & Seal as N18C"),
                    )
                    .clicked()
                {
                    self.start_enrich(ctx);
                }
            });
    }
}

impl eframe::App for BuilderApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        self.poll_worker(ctx);

        if !self.initial_files.is_empty() && !self.is_busy() {
            let files = std::mem::take(&mut self.initial_files);
            self.start_scan(files, ctx);
        }

        // Global Drag-and-Drop handling
        let dropped: Vec<PathBuf> = ctx.input(|i| {
            i.raw
                .dropped_files
                .iter()
                .filter_map(|f| f.path.clone())
                .collect()
        });
        if !dropped.is_empty() && !self.is_busy() {
            self.start_scan(dropped, ctx);
        }

        egui::TopBottomPanel::top("top_bar")
            .frame(egui::Frame::new().fill(egui::Color32::from_rgb(17, 20, 28)).inner_margin(12.0))
            .show(ctx, |ui| {
                self.ui_top_bar(ui);
            });

        egui::TopBottomPanel::bottom("status_bar")
            .frame(egui::Frame::new().fill(egui::Color32::from_rgb(17, 20, 28)).inner_margin(10.0))
            .show(ctx, |ui| {
                if let Some(ref label) = self.busy_label {
                    ui.horizontal(|ui| {
                        ui.spinner();
                        ui.label(label);
                        ui.add(
                            egui::ProgressBar::new(self.busy_frac.clamp(0.0, 1.0))
                                .show_percentage()
                                .animate(true),
                        );
                    });
                } else if let Some(ref err) = self.status_error {
                    ui.label(egui::RichText::new(err).color(egui::Color32::from_rgb(245, 110, 110)));
                } else if let Some(ref info) = self.status_info {
                    ui.label(egui::RichText::new(info).color(egui::Color32::from_rgb(120, 220, 160)));
                } else {
                    ui.label(
                        egui::RichText::new(
                            "Ready · Virtual Carts built here are exclusively sealed (N18C) for NX18 X3 on macOS & iOS.",
                        )
                        .size(11.5)
                        .color(egui::Color32::from_rgb(128, 138, 162)),
                    );
                }
            });

        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(egui::Color32::from_rgb(20, 23, 32)).inner_margin(14.0))
            .show(ctx, |ui| {
                egui::ScrollArea::vertical().show(ui, |ui| match self.tab {
                    ActiveTab::Build => self.ui_build_tab(ui, ctx),
                    ActiveTab::Batch => self.ui_batch_tab(ui, ctx),
                    ActiveTab::Inspect => self.ui_inspect_tab(ui, ctx),
                    ActiveTab::BeamLink => self.ui_beam_link_tab(ui),
                });
            });
    }
}

impl BuilderApp {
    fn ui_beam_link_tab(&mut self, ui: &mut egui::Ui) {
        ui.heading("Beam Link — Send Virtual Carts to iOS over Wi-Fi");
        ui.label("Serve sealed N18C Virtual Carts (.nx) straight to NX 18 Beam on iPhone or iPad.");
        ui.add_space(10.0);

        ui.horizontal(|ui| {
            ui.label("Carts folder:");
            ui.text_edit_singleline(&mut self.beam_link_dir);
            if ui.button("Choose…").clicked() {
                if let Some(p) = rfd::FileDialog::new().pick_folder() {
                    self.beam_link_dir = p.to_string_lossy().into_owned();
                }
            }
        });
        ui.horizontal(|ui| {
            ui.label("Port:");
            ui.add(egui::TextEdit::singleline(&mut self.beam_link_port).desired_width(80.0));
        });
        ui.add_space(8.0);

        if self.beam_link_server.is_some() {
            let mut stop_clicked = false;
            if let Some(ref handle) = self.beam_link_server {
                ui.group(|ui| {
                    ui.label(
                        egui::RichText::new(format!(
                            "Listening on http://{}:{} · {} sealed N18C cart(s)",
                            handle.local_ip,
                            handle.port,
                            handle.game_count()
                        ))
                        .strong()
                        .color(egui::Color32::from_rgb(85, 225, 145)),
                    );
                    ui.label(
                        egui::RichText::new(format!("Pairing Code: {}", handle.pairing_code()))
                            .size(22.0)
                            .strong(),
                    );
                    let uri = handle.pairing_uri();
                    ui.horizontal(|ui| {
                        ui.label("Deep Link:");
                        ui.monospace(&uri);
                        if ui.button("Copy Link").clicked() {
                            ui.ctx().copy_text(uri);
                        }
                    });
                    ui.horizontal(|ui| {
                        if ui.button("Refresh Carts").clicked() {
                            let _ = handle.refresh_catalog();
                        }
                        if ui.button("Stop Server").clicked() {
                            stop_clicked = true;
                        }
                    });
                });
            }
            if stop_clicked {
                if let Some(mut handle) = self.beam_link_server.take() {
                    handle.stop();
                }
            }
        } else if ui.button("Start Beam Link Server").clicked() {
            let dir = PathBuf::from(self.beam_link_dir.trim());
            let port = self.beam_link_port.trim().parse::<u16>().unwrap_or(4818);
            match beam_link::start_server(dir, port) {
                Ok(h) => {
                    self.status_error = None;
                    self.status_info = Some(format!(
                        "Beam Link listening on {}:{}",
                        h.local_ip, h.port
                    ));
                    self.beam_link_server = Some(h);
                }
                Err(e) => {
                    self.status_error = Some(format!("Beam Link failed: {e}"));
                }
            }
        }
    }
}

fn apply_nx18_theme(ctx: &egui::Context) {
    let mut visuals = egui::Visuals::dark();
    visuals.window_fill = egui::Color32::from_rgb(20, 23, 32);
    visuals.panel_fill = egui::Color32::from_rgb(20, 23, 32);
    visuals.selection.bg_fill = egui::Color32::from_rgb(62, 108, 224);
    visuals.widgets.inactive.bg_fill = egui::Color32::from_rgb(34, 40, 56);
    visuals.widgets.hovered.bg_fill = egui::Color32::from_rgb(46, 54, 76);
    ctx.set_visuals(visuals);
}

pub fn run_gui(initial_files: Vec<PathBuf>) -> anyhow::Result<()> {
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_inner_size([980.0, 680.0])
            .with_min_inner_size([760.0, 520.0])
            .with_drag_and_drop(true)
            .with_app_id("com.nx18.builder")
            .with_title("NX18 Builder for Linux"),
        ..Default::default()
    };
    eframe::run_native(
        "NX18 Builder for Linux",
        options,
        Box::new(move |cc| Ok(Box::new(BuilderApp::new(cc, initial_files)))),
    )
    .map_err(|e| anyhow::anyhow!("GUI launch failed: {e}"))
}
