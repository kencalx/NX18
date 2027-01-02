//! Tiered low-latency desktop video decoder with WinGet/system FFmpeg auto-discovery,
//! dedicated non-blocking async decode thread (`AsyncVideoPipeline`), and an adaptive
//! vsync-paced jitter buffer (`DecodedFrameQueue`):
//! - Tier 1 (preferred when `ffmpeg` is discovered): zero-delay slice-threaded FFmpeg pipe
//!   supporting **HEVC 10-bit / HEVC**, **AV1** (0-delay IVF + `libdav1d`), and **H.264**
//!   without `-fflags nobuffer` (which drops probed initial IDR keyframes in FFmpeg 9.1).
//! - Tier 2 (guaranteed zero-install built-in fallback): in-process Cisco OpenH264
//!   decoding YUV420p -> RGBA with zero external dependencies.

use eframe::egui;
use nx18_ray_core::stream_proto::{self, AssembledFrame, VideoConfig};
use openh264::decoder::Decoder as H264Decoder;
use openh264::formats::YUVSource;
use std::collections::VecDeque;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

/// Spec-compliant Annex-B Filler Data NALU (>= 1024 B so `raw_read_packet` returns immediately)
/// followed by the next access unit's Access Unit Delimiter (AUD) so `hevc_parser` / `h264_parser`
/// emits the completed frame without waiting for subsequent network packets.
const ANNEX_B_FLUSH_FILLER_LEN: usize = 1024;

fn append_annex_b_flush(buf: &mut Vec<u8>, codec: u8) {
    if codec == stream_proto::CODEC_HEVC {
        // HEVC FD_NUT (nal_unit_type = 38 -> 0x4C, 0x01) + 0xFF payload + RBSP stop bit 0x80
        // followed by HEVC AUD_NUT (nal_unit_type = 35 -> 0x46, 0x01, pic_type = 0x50).
        buf.extend_from_slice(&[0, 0, 0, 1, 0x4C, 0x01]);
        buf.resize(buf.len() + ANNEX_B_FLUSH_FILLER_LEN, 0xFF);
        buf.push(0x80);
        buf.extend_from_slice(&[0, 0, 0, 1, 0x46, 0x01, 0x50]);
    } else {
        // H.264 Filler Data (nal_unit_type = 12 -> 0x0C) + 0xFF payload + RBSP stop bit 0x80
        // followed by H.264 AUD (nal_unit_type = 9 -> 0x09, primary_pic_type = 0xF0).
        buf.extend_from_slice(&[0, 0, 0, 1, 0x0C]);
        buf.resize(buf.len() + ANNEX_B_FLUSH_FILLER_LEN, 0xFF);
        buf.push(0x80);
        buf.extend_from_slice(&[0, 0, 0, 1, 0x09, 0xF0]);
    }
}

#[derive(Clone)]
pub struct DecodedVideoFrame {
    pub image: egui::ColorImage,
    #[allow(dead_code)]
    pub width: usize,
    #[allow(dead_code)]
    pub height: usize,
    pub decode_us: u64,
}

fn probe_ffmpeg_candidate(path: &Path) -> bool {
    let mut cmd = Command::new(path);
    cmd.arg("-version")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    cmd.status().map(|s| s.success()).unwrap_or(false)
}

fn discover_ffmpeg_uncached() -> Option<PathBuf> {
    if let Some(env_path) = std::env::var_os("NX18_FFMPEG_PATH") {
        let p = PathBuf::from(env_path);
        if p.is_file() && probe_ffmpeg_candidate(&p) {
            return Some(p);
        }
    }

    let bare = PathBuf::from("ffmpeg");
    if probe_ffmpeg_candidate(&bare) {
        return Some(bare);
    }

    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            let name = if cfg!(windows) { "ffmpeg.exe" } else { "ffmpeg" };
            let sib = dir.join(name);
            if sib.is_file() && probe_ffmpeg_candidate(&sib) {
                return Some(sib);
            }
        }
    }

    #[cfg(windows)]
    {
        let mut candidates: Vec<PathBuf> = Vec::new();
        if let Some(la) = std::env::var_os("LOCALAPPDATA") {
            let la_dir = PathBuf::from(la);
            candidates.push(la_dir.join("Microsoft").join("WinGet").join("Links").join("ffmpeg.exe"));

            let pkgs_dir = la_dir.join("Microsoft").join("WinGet").join("Packages");
            if let Ok(entries) = std::fs::read_dir(&pkgs_dir) {
                for entry in entries.flatten() {
                    let pkg_name = entry.file_name().to_string_lossy().to_ascii_lowercase();
                    if !pkg_name.contains("ffmpeg") {
                        continue;
                    }
                    let pkg_path = entry.path();
                    candidates.push(pkg_path.join("ffmpeg.exe"));
                    candidates.push(pkg_path.join("bin").join("ffmpeg.exe"));
                    if let Ok(sub_entries) = std::fs::read_dir(&pkg_path) {
                        for sub in sub_entries.flatten() {
                            let sp = sub.path();
                            if sp.is_dir() {
                                candidates.push(sp.join("bin").join("ffmpeg.exe"));
                                candidates.push(sp.join("ffmpeg.exe"));
                            }
                        }
                    }
                }
            }
        }
        if let Some(up) = std::env::var_os("USERPROFILE") {
            let up_dir = PathBuf::from(up);
            candidates.push(up_dir.join("scoop").join("shims").join("ffmpeg.exe"));
        }
        candidates.push(PathBuf::from(r"C:\ProgramData\chocolatey\bin\ffmpeg.exe"));
        candidates.push(PathBuf::from(r"C:\ffmpeg\bin\ffmpeg.exe"));
        candidates.push(PathBuf::from(r"C:\Program Files\ffmpeg\bin\ffmpeg.exe"));

        for c in candidates {
            if c.is_file() && probe_ffmpeg_candidate(&c) {
                return Some(c);
            }
        }
    }

    #[cfg(unix)]
    {
        let mut unix_cands: Vec<PathBuf> = Vec::new();
        if let Some(home) = std::env::var_os("HOME") {
            let h = PathBuf::from(home);
            unix_cands.push(h.join(".local").join("bin").join("ffmpeg"));
            unix_cands.push(h.join(".nix-profile").join("bin").join("ffmpeg"));
        }
        for p in [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg",
            "/snap/bin/ffmpeg",
            "/run/current-system/sw/bin/ffmpeg",
            "/var/lib/flatpak/exports/bin/ffmpeg",
        ] {
            unix_cands.push(PathBuf::from(p));
        }
        for pb in unix_cands {
            if pb.is_file() && probe_ffmpeg_candidate(&pb) {
                return Some(pb);
            }
        }
    }

    None
}

static FFMPEG_PATH: OnceLock<Option<PathBuf>> = OnceLock::new();

/// Resolves and caches the `ffmpeg` binary path across `PATH`, WinGet packages, Scoop,
/// Chocolatey, and standard system directories (never flashing a console window on Windows).
pub fn resolve_ffmpeg_path() -> Option<&'static PathBuf> {
    FFMPEG_PATH.get_or_init(discover_ffmpeg_uncached).as_ref()
}

pub fn ffmpeg_available() -> bool {
    resolve_ffmpeg_path().is_some()
}

/// Chooses the codec to request from Mac `NX 18 Beam` based on user choice and local decoder support.
pub fn negotiate_codec(user_choice: &str, has_ffmpeg: bool) -> &'static str {
    let c = user_choice.trim().to_ascii_lowercase();
    if !has_ffmpeg {
        // Without FFmpeg, use guaranteed built-in OpenH264 decoder.
        return "h264";
    }
    match c.as_str() {
        "av1" => "av1",
        "hevc10" => "hevc10",
        "hevc" => "hevc",
        "h264" => "h264",
        _ => "hevc10", // Prefer 10-bit HEVC Main10 (crisp gradients + ~20% better compression than 8-bit)
    }
}

struct JitterQueueState {
    ring: VecDeque<DecodedVideoFrame>,
    target_depth: usize,
    primed: bool,
    in_underrun: bool,
    first_arrival: Option<Instant>,
    last_arrival: Option<Instant>,
    next_due: Option<Instant>,
    underruns_in_window: u32,
    clean_windows: u32,
    last_adapt: Instant,
    latest_jitter_ms: f32,
    arrival_jitter_ring: [f32; 64],
    arrival_jitter_count: usize,
    arrival_jitter_cursor: usize,
    expected_fps: u16,
}

/// Adaptive jitter buffer and phase-locked vsync-paced display queue.
/// Uses a 64-sample sliding P95 arrival-jitter estimator so clean LAN streams relax to a
/// 1-frame target depth (-16.67 ms latency) while Wi-Fi bursts automatically add headroom.
pub struct DecodedFrameQueue {
    inner: Mutex<JitterQueueState>,
}

impl Default for DecodedFrameQueue {
    fn default() -> Self {
        Self::new()
    }
}

impl DecodedFrameQueue {
    const MAX_RING_CAP: usize = 12;
    const MIN_TARGET_DEPTH: usize = 1;
    const INITIAL_TARGET_DEPTH: usize = 2;
    const MAX_TARGET_DEPTH: usize = 5;

    pub fn new() -> Self {
        Self {
            inner: Mutex::new(JitterQueueState {
                ring: VecDeque::with_capacity(Self::MAX_RING_CAP),
                target_depth: Self::INITIAL_TARGET_DEPTH,
                primed: false,
                in_underrun: false,
                first_arrival: None,
                last_arrival: None,
                next_due: None,
                underruns_in_window: 0,
                clean_windows: 0,
                last_adapt: Instant::now(),
                latest_jitter_ms: 0.0,
                arrival_jitter_ring: [0.0; 64],
                arrival_jitter_count: 0,
                arrival_jitter_cursor: 0,
                expected_fps: 60,
            }),
        }
    }

    pub fn push(&self, frame: DecodedVideoFrame) {
        self.push_at(frame, Instant::now());
    }

    pub fn push_at(&self, frame: DecodedVideoFrame, now: Instant) {
        if let Ok(mut st) = self.inner.lock() {
            st.in_underrun = false;
            if let Some(prev) = st.last_arrival {
                let dt_ms = now.saturating_duration_since(prev).as_secs_f32() * 1000.0;
                let expected_ms = 1000.0 / st.expected_fps.clamp(30, 120) as f32;
                let dev_ms = (dt_ms - expected_ms).abs().min(250.0);
                let idx = st.arrival_jitter_cursor;
                st.arrival_jitter_ring[idx] = dev_ms;
                st.arrival_jitter_cursor = (idx + 1) % st.arrival_jitter_ring.len();
                if st.arrival_jitter_count < st.arrival_jitter_ring.len() {
                    st.arrival_jitter_count += 1;
                }
            }
            st.last_arrival = Some(now);
            if st.ring.is_empty() && !st.primed && st.first_arrival.is_none() {
                st.first_arrival = Some(now);
            }
            while st.ring.len() >= Self::MAX_RING_CAP {
                st.ring.pop_front();
            }
            st.ring.push_back(frame);
        }
    }

    pub fn clear(&self) {
        if let Ok(mut st) = self.inner.lock() {
            st.ring.clear();
            st.primed = false;
            st.in_underrun = false;
            st.first_arrival = None;
            st.last_arrival = None;
            st.next_due = None;
            st.arrival_jitter_ring = [0.0; 64];
            st.arrival_jitter_count = 0;
            st.arrival_jitter_cursor = 0;
        }
    }

    fn compute_p95_arrival_jitter_ms(st: &JitterQueueState) -> f32 {
        let n = st.arrival_jitter_count;
        if n == 0 {
            return 0.0;
        }
        let mut scratch = [0.0f32; 64];
        scratch[..n].copy_from_slice(&st.arrival_jitter_ring[..n]);
        scratch[..n].sort_by(|a, b| a.total_cmp(b));
        let idx = ((n - 1) * 95) / 100;
        scratch[idx]
    }

    #[cfg(test)]
    pub fn p95_arrival_jitter_ms(&self) -> f32 {
        self.inner
            .lock()
            .map(|st| Self::compute_p95_arrival_jitter_ms(&st))
            .unwrap_or(0.0)
    }

    pub fn update_network_jitter(&self, jitter_ms: f32, fps: u16) {
        self.update_network_jitter_at(jitter_ms, fps, Instant::now());
    }

    pub fn update_network_jitter_at(&self, jitter_ms: f32, fps: u16, now: Instant) {
        if let Ok(mut st) = self.inner.lock() {
            st.expected_fps = fps.clamp(30, 120);
            st.latest_jitter_ms = jitter_ms.max(0.0);
            if now.saturating_duration_since(st.last_adapt) < Duration::from_millis(1500) {
                return;
            }
            let period_ms = 1000.0 / st.expected_fps as f32;
            let p95_ms = Self::compute_p95_arrival_jitter_ms(&st);
            let effective_jitter = st.latest_jitter_ms.max(p95_ms);
            // Clean LAN (<4 ms combined jitter, zero underruns) relaxes target depth to 1 frame.
            let needed = if effective_jitter < 4.0 && st.underruns_in_window == 0 {
                Self::MIN_TARGET_DEPTH
            } else {
                ((effective_jitter / period_ms).ceil() as usize + 1)
                    .clamp(Self::INITIAL_TARGET_DEPTH, Self::MAX_TARGET_DEPTH)
            };
            if needed > st.target_depth || st.underruns_in_window > 0 {
                st.target_depth = needed
                    .max((st.target_depth + usize::from(st.underruns_in_window > 0)).min(Self::MAX_TARGET_DEPTH));
                st.clean_windows = 0;
            } else if needed < st.target_depth {
                st.clean_windows += 1;
                if st.clean_windows >= 3 {
                    st.target_depth = st.target_depth.saturating_sub(1).max(Self::MIN_TARGET_DEPTH);
                    st.clean_windows = 0;
                }
            }
            st.underruns_in_window = 0;
            st.last_adapt = now;
        }
    }

    pub fn snapshot_depths(&self) -> (usize, usize) {
        self.inner
            .lock()
            .map(|st| (st.ring.len(), st.target_depth))
            .unwrap_or((0, Self::INITIAL_TARGET_DEPTH))
    }

    /// Pops the next frame when its display interval is due, returning `(frame, next_repaint_delay)`.
    #[cfg(test)]
    pub fn pop_for_display(&self, now: Instant, fps: u16) -> (Option<DecodedVideoFrame>, Duration) {
        let (frame, _oversample_alpha, delay) = self.pop_for_display_paced(now, fps);
        (frame, delay)
    }

    /// Pops the next frame when due, returning `(frame, oversample_alpha, next_repaint_delay)`.
    /// Between decoded frames on high-refresh displays, `oversample_alpha` provides a gentle
    /// fractional-phase temporal blend weight (gated by the shader's static-HUD lock).
    pub fn pop_for_display_paced(&self, now: Instant, fps: u16) -> (Option<DecodedVideoFrame>, f32, Duration) {
        let base_period = Duration::from_secs_f64(1.0 / fps.clamp(30, 120) as f64);
        let Ok(mut st) = self.inner.lock() else {
            return (None, 0.0, base_period);
        };

        if !st.primed {
            if st.ring.is_empty() {
                return (None, 0.0, Duration::from_millis(4));
            }
            let prime_goal = st.target_depth.min(2);
            let waited_enough = st
                .first_arrival
                .map(|t| now.saturating_duration_since(t) >= Duration::from_millis(50))
                .unwrap_or(false);
            if st.ring.len() < prime_goal && !waited_enough {
                return (None, 0.0, Duration::from_millis(4));
            }
            st.primed = true;
        }

        if let Some(due) = st.next_due {
            if now + Duration::from_micros(750) < due {
                let wait = due.saturating_duration_since(now).max(Duration::from_millis(1));
                // Once frame_N is displayed at 100% (alpha = 0.0 on pop), never step backward
                // toward frame_{N-1} on intermediate refreshes.
                return (None, 0.0, wait);
            }
        }

        // Only drop an extra oldest frame if queue depth ran far ahead of target.
        if st.ring.len() > st.target_depth + 4 {
            let _ = st.ring.pop_front();
        }

        if let Some(frame) = st.ring.pop_front() {
            let step = if st.ring.len() > st.target_depth + 1 {
                base_period.mul_f64(0.90)
            } else {
                base_period
            };
            let next_due = match st.next_due {
                Some(due) if now <= due + base_period => due + step,
                _ => now + step,
            };
            st.next_due = Some(next_due);
            let wait = next_due
                .saturating_duration_since(now)
                .max(Duration::from_millis(1));
            (Some(frame), 0.0, wait)
        } else {
            // Transient empty queue: stay primed so the next decoded frame displays immediately.
            st.next_due = None;
            if !st.in_underrun {
                st.in_underrun = true;
                st.underruns_in_window += 1;
            }
            (None, 0.0, Duration::from_millis(4))
        }
    }
}

pub enum VideoDecoder {
    OpenH264 {
        decoder: H264Decoder,
        rgba_buf: Vec<u8>,
        frame_queue: Arc<DecodedFrameQueue>,
        on_frame: Option<Arc<dyn Fn(u64) + Send + Sync>>,
    },
    FfmpegPipe {
        child: Child,
        stdin: Option<ChildStdin>,
        stopping: Arc<AtomicBool>,
        in_flight_ts: Arc<Mutex<VecDeque<Instant>>>,
        width: usize,
        height: usize,
        codec: u8,
        ivf_header_sent: bool,
        frame_pts: u64,
    },
}

impl VideoDecoder {
    pub fn for_config(
        cfg: &VideoConfig,
        allow_ffmpeg: bool,
        frame_queue: Arc<DecodedFrameQueue>,
        on_frame: Option<Arc<dyn Fn(u64) + Send + Sync>>,
        on_error: Option<Arc<dyn Fn(String) + Send + Sync>>,
    ) -> anyhow::Result<Self> {
        let needs_ffmpeg = cfg.codec != stream_proto::CODEC_H264;
        if allow_ffmpeg {
            match Self::spawn_ffmpeg(cfg, Arc::clone(&frame_queue), on_frame.clone(), on_error) {
                Ok(dec) => return Ok(dec),
                Err(_) if !needs_ffmpeg => {}
                Err(e) => return Err(e),
            }
        }
        if needs_ffmpeg {
            anyhow::bail!("Codec {} requires ffmpeg.", cfg.codec_label());
        }
        let decoder = H264Decoder::new().map_err(|e| anyhow::anyhow!("OpenH264 init: {e:?}"))?;
        Ok(Self::OpenH264 {
            decoder,
            rgba_buf: Vec::new(),
            frame_queue,
            on_frame,
        })
    }

    fn spawn_ffmpeg(
        cfg: &VideoConfig,
        frame_queue: Arc<DecodedFrameQueue>,
        on_frame: Option<Arc<dyn Fn(u64) + Send + Sync>>,
        on_error: Option<Arc<dyn Fn(String) + Send + Sync>>,
    ) -> anyhow::Result<Self> {
        let ff_path = resolve_ffmpeg_path()
            .ok_or_else(|| anyhow::anyhow!("ffmpeg executable not found"))?;
        let w = cfg.width.max(16) as usize;
        let h = cfg.height.max(16) as usize;
        let scale_vf = format!("scale={w}:{h}:flags=fast_bilinear");

        // Do NOT pass `-fflags nobuffer` (drops probed initial IDR on pipe:0 in FFmpeg 9.1)
        // and do NOT pass `-hwaccel d3d11va`/`auto` (adds multi-frame hwdownload lag or
        // fails with 0 output frames on DXVA2 + software scale).
        let mut args: Vec<String> = vec![
            "-hide_banner".into(),
            "-loglevel".into(),
            "error".into(),
            "-flags".into(),
            "+low_delay".into(),
            "-flags2".into(),
            "+fast".into(),
            "-threads".into(),
            "4".into(),
            "-thread_type".into(),
            "slice".into(),
            "-probesize".into(),
            "32".into(),
            "-analyzeduration".into(),
            "0".into(),
            "-fpsprobesize".into(),
            "0".into(),
        ];

        match cfg.codec {
            stream_proto::CODEC_AV1 => {
                // Omit `-c:v av1` (hardware-only stub on FFmpeg 9.1) so FFmpeg auto-selects
                // software `libdav1d`, and omit `-avioflags direct` so IVF reads stay intact.
                args.extend(["-f".into(), "ivf".into(), "-i".into(), "pipe:0".into()]);
            }
            stream_proto::CODEC_HEVC => {
                args.extend([
                    "-avioflags".into(),
                    "direct".into(),
                    "-f".into(),
                    "hevc".into(),
                    "-c:v".into(),
                    "hevc".into(),
                    "-i".into(),
                    "pipe:0".into(),
                ]);
            }
            _ => {
                args.extend([
                    "-avioflags".into(),
                    "direct".into(),
                    "-f".into(),
                    "h264".into(),
                    "-c:v".into(),
                    "h264".into(),
                    "-i".into(),
                    "pipe:0".into(),
                ]);
            }
        }

        args.extend([
            "-vf".into(),
            scale_vf,
            "-f".into(),
            "rawvideo".into(),
            "-pix_fmt".into(),
            "rgba".into(),
            "-fps_mode".into(),
            "passthrough".into(),
            "pipe:1".into(),
        ]);

        let mut cmd = Command::new(ff_path);
        cmd.args(&args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }

        let mut child = cmd.spawn()?;
        let stdin = child.stdin.take();
        let mut stdout = child.stdout.take().ok_or_else(|| anyhow::anyhow!("ffmpeg stdout missing"))?;
        let stderr_pipe = child.stderr.take();
        let stopping = Arc::new(AtomicBool::new(false));
        let stopping_c = Arc::clone(&stopping);
        let in_flight_ts: Arc<Mutex<VecDeque<Instant>>> = Arc::new(Mutex::new(VecDeque::with_capacity(16)));
        let in_flight_c = Arc::clone(&in_flight_ts);
        let stderr_tail: Arc<Mutex<String>> = Arc::new(Mutex::new(String::new()));
        let stderr_tail_w = Arc::clone(&stderr_tail);
        let stderr_tail_r = Arc::clone(&stderr_tail);
        let codec_label = cfg.codec_label().to_string();
        let frame_bytes = w * h * 4;

        if let Some(mut err_r) = stderr_pipe {
            let _ = thread::Builder::new()
                .name("nx18-ray-fferr".to_string())
                .spawn(move || {
                    let mut buf = [0u8; 512];
                    while let Ok(n) = err_r.read(&mut buf) {
                        if n == 0 {
                            break;
                        }
                        if let Ok(mut acc) = stderr_tail_w.lock() {
                            acc.push_str(&String::from_utf8_lossy(&buf[..n]));
                            if acc.len() > 512 {
                                let keep_from = acc.len() - 512;
                                let mut cut = keep_from;
                                while cut < acc.len() && !acc.is_char_boundary(cut) {
                                    cut += 1;
                                }
                                acc.drain(..cut);
                            }
                        }
                    }
                });
        }

        thread::Builder::new()
            .name("nx18-ray-ffdec".to_string())
            .spawn(move || {
                // Single persistent scratch buffer for pipe reads; ColorImage is built off the UI thread.
                let mut rgba_scratch = vec![0u8; frame_bytes];
                let mut decoded_any = false;
                loop {
                    if stdout.read_exact(&mut rgba_scratch).is_err() {
                        break;
                    }
                    decoded_any = true;
                    let decode_us = in_flight_c
                        .lock()
                        .ok()
                        .and_then(|mut q| q.pop_front())
                        .map(|ts| (ts.elapsed().as_micros() as u64).clamp(1, 500_000))
                        .unwrap_or(2500);
                    let image = egui::ColorImage::from_rgba_unmultiplied([w, h], &rgba_scratch);
                    frame_queue.push(DecodedVideoFrame {
                        image,
                        width: w,
                        height: h,
                        decode_us,
                    });
                    if let Some(ref cb) = on_frame {
                        cb(decode_us);
                    }
                }
                if !stopping_c.load(Ordering::Acquire) {
                    thread::sleep(Duration::from_millis(30));
                    let detail = stderr_tail_r
                        .lock()
                        .map(|s| s.trim().to_string())
                        .unwrap_or_default();
                    if !decoded_any || !detail.is_empty() {
                        if let Some(ref err_cb) = on_error {
                            let msg = if detail.is_empty() {
                                format!("FFmpeg {codec_label} decoder exited unexpectedly.")
                            } else {
                                format!("FFmpeg {codec_label} decoder error: {detail}")
                            };
                            err_cb(msg);
                        }
                    }
                }
            })?;

        Ok(Self::FfmpegPipe {
            child,
            stdin,
            stopping,
            in_flight_ts,
            width: w,
            height: h,
            codec: cfg.codec,
            ivf_header_sent: false,
            frame_pts: 0,
        })
    }

    pub fn decode(&mut self, cfg: Option<&VideoConfig>, frame: &AssembledFrame) {
        let t0 = Instant::now();
        match self {
            VideoDecoder::OpenH264 {
                decoder,
                rgba_buf,
                frame_queue,
                on_frame,
            } => {
                let csd = if frame.is_keyframe {
                    cfg.map(|c| c.to_annex_b_csd())
                } else {
                    None
                };
                let annex = stream_proto::avcc_frame_to_annex_b(&frame.data, csd.as_deref());
                let Some(yuv) = decoder.decode(&annex).ok().flatten() else {
                    return;
                };
                let (w, h) = yuv.dimensions();
                if w == 0 || h == 0 {
                    return;
                }
                rgba_buf.resize(w * h * 4, 255);
                write_yuv420_to_rgba_quad(yuv.y(), yuv.u(), yuv.v(), yuv.strides(), w, h, rgba_buf);
                let decode_us = (t0.elapsed().as_micros() as u64).max(1);
                let image = egui::ColorImage::from_rgba_unmultiplied([w, h], rgba_buf);
                frame_queue.push(DecodedVideoFrame {
                    image,
                    width: w,
                    height: h,
                    decode_us,
                });
                if let Some(ref cb) = on_frame {
                    cb(decode_us);
                }
            }
            VideoDecoder::FfmpegPipe {
                stdin,
                in_flight_ts,
                width,
                height,
                codec,
                ivf_header_sent,
                frame_pts,
                ..
            } => {
                if let Some(writer) = stdin.as_mut() {
                    if let Ok(mut q) = in_flight_ts.lock() {
                        while q.len() >= 2 {
                            q.pop_front();
                        }
                        q.push_back(t0);
                    }
                    let write_ok = if *codec == stream_proto::CODEC_AV1 {
                        let extra = if !*ivf_header_sent { 32 } else { 0 };
                        let mut packet = Vec::with_capacity(extra + 12 + frame.data.len());
                        if !*ivf_header_sent {
                            let fps = cfg.map(|c| c.fps).unwrap_or(60);
                            let hdr = stream_proto::ivf_stream_header(*width as u16, *height as u16, fps);
                            packet.extend_from_slice(&hdr);
                            *ivf_header_sent = true;
                        }
                        let fh = stream_proto::ivf_frame_header(frame.data.len(), *frame_pts);
                        *frame_pts += 1;
                        packet.extend_from_slice(&fh);
                        packet.extend_from_slice(&frame.data);
                        writer.write_all(&packet).is_ok()
                    } else {
                        let csd = if frame.is_keyframe {
                            cfg.map(|c| c.to_annex_b_csd())
                        } else {
                            None
                        };
                        let mut annex = stream_proto::avcc_frame_to_annex_b(&frame.data, csd.as_deref());
                        append_annex_b_flush(&mut annex, *codec);
                        writer.write_all(&annex).is_ok()
                    };
                    if !write_ok || writer.flush().is_err() {
                        *stdin = None;
                    }
                }
            }
        }
    }
}

impl Drop for VideoDecoder {
    fn drop(&mut self) {
        if let VideoDecoder::FfmpegPipe {
            child,
            stdin,
            stopping,
            ..
        } = self
        {
            stopping.store(true, Ordering::Release);
            stdin.take();
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

enum VideoJob {
    Config(VideoConfig),
    Frame {
        config: Option<VideoConfig>,
        frame: AssembledFrame,
    },
}

struct VideoMailbox {
    queue: VecDeque<VideoJob>,
    stop: bool,
}

/// Decouples UDP packet reception from FFmpeg process spawning and video decoding so
/// `nx18-ray-stream-udp` never stalls `sock.recv()` during keyframe bursts.
pub struct AsyncVideoPipeline {
    mailbox: Arc<(Mutex<VideoMailbox>, Condvar)>,
    worker: Mutex<Option<JoinHandle<()>>>,
}

impl AsyncVideoPipeline {
    pub fn start(
        allow_ffmpeg: bool,
        frame_queue: Arc<DecodedFrameQueue>,
        on_frame: Option<Arc<dyn Fn(u64) + Send + Sync>>,
        on_error: Option<Arc<dyn Fn(String) + Send + Sync>>,
    ) -> Self {
        let mailbox = Arc::new((
            Mutex::new(VideoMailbox {
                queue: VecDeque::with_capacity(16),
                stop: false,
            }),
            Condvar::new(),
        ));
        let mb_c = Arc::clone(&mailbox);
        let handle = thread::Builder::new()
            .name("nx18-ray-vdec-in".to_string())
            .spawn(move || {
                let mut cur_cfg: Option<VideoConfig> = None;
                let mut decoder: Option<VideoDecoder> = None;
                loop {
                    let job = {
                        let (lk, cv) = &*mb_c;
                        let mut g = match lk.lock() {
                            Ok(x) => x,
                            Err(_) => break,
                        };
                        while g.queue.is_empty() && !g.stop {
                            g = match cv.wait(g) {
                                Ok(x) => x,
                                Err(_) => return,
                            };
                        }
                        if g.stop {
                            break;
                        }
                        g.queue.pop_front()
                    };
                    let Some(job) = job else {
                        continue;
                    };
                    match job {
                        VideoJob::Config(vc) => {
                            if cur_cfg.as_ref() == Some(&vc) && decoder.is_some() {
                                continue;
                            }
                            // Drop old decoder before spawning new one on resolution/codec shift.
                            decoder = None;
                            frame_queue.clear();
                            match VideoDecoder::for_config(
                                &vc,
                                allow_ffmpeg,
                                Arc::clone(&frame_queue),
                                on_frame.clone(),
                                on_error.clone(),
                            ) {
                                Ok(d) => {
                                    cur_cfg = Some(vc);
                                    decoder = Some(d);
                                }
                                Err(_) => {
                                    if let Some(ref err_cb) = on_error {
                                        err_cb(format!(
                                            "No decoder available for {} — install ffmpeg to enable HEVC 10-bit/AV1.",
                                            vc.codec_label()
                                        ));
                                    }
                                }
                            }
                        }
                        VideoJob::Frame { config, frame } => {
                            if let Some(vc) = config.as_ref() {
                                if decoder.is_none() || cur_cfg.as_ref() != Some(vc) {
                                    decoder = None;
                                    frame_queue.clear();
                                    if let Ok(d) = VideoDecoder::for_config(
                                        vc,
                                        allow_ffmpeg,
                                        Arc::clone(&frame_queue),
                                        on_frame.clone(),
                                        on_error.clone(),
                                    ) {
                                        cur_cfg = Some(vc.clone());
                                        decoder = Some(d);
                                    }
                                }
                            }
                            if let Some(dec) = decoder.as_mut() {
                                dec.decode(config.as_ref().or(cur_cfg.as_ref()), &frame);
                            }
                        }
                    }
                }
            })
            .ok();
        Self {
            mailbox,
            worker: Mutex::new(handle),
        }
    }

    pub fn submit_config(&self, vc: VideoConfig) {
        let (lk, cv) = &*self.mailbox;
        if let Ok(mut g) = lk.lock() {
            if g.stop {
                return;
            }
            g.queue.push_back(VideoJob::Config(vc));
            cv.notify_one();
        }
    }

    pub fn submit_frame(&self, config: Option<VideoConfig>, frame: AssembledFrame) {
        let (lk, cv) = &*self.mailbox;
        if let Ok(mut g) = lk.lock() {
            if g.stop {
                return;
            }
            if frame.is_keyframe {
                // Jump straight to the newest keyframe by dropping stale queued P-frames.
                g.queue.retain(|j| matches!(j, VideoJob::Config(_)));
            } else {
                while g.queue.len() >= 24 {
                    if let Some(pos) = g.queue.iter().position(|j| matches!(j, VideoJob::Frame { .. })) {
                        g.queue.remove(pos);
                    } else {
                        break;
                    }
                }
            }
            g.queue.push_back(VideoJob::Frame { config, frame });
            cv.notify_one();
        }
    }
}

impl Drop for AsyncVideoPipeline {
    fn drop(&mut self) {
        let (lk, cv) = &*self.mailbox;
        if let Ok(mut g) = lk.lock() {
            g.stop = true;
            g.queue.clear();
            cv.notify_all();
        }
        if let Ok(mut w) = self.worker.lock() {
            if let Some(h) = w.take() {
                let _ = h.join();
            }
        }
    }
}

/// Fast 2x2 quad YUV420p -> RGBA conversion (4x fewer chroma lookups than per-pixel).
fn write_yuv420_to_rgba_quad(
    y_plane: &[u8],
    u_plane: &[u8],
    v_plane: &[u8],
    strides: (usize, usize, usize),
    w: usize,
    h: usize,
    out: &mut [u8],
) {
    let (sy, su, sv) = strides;
    let mut row = 0usize;
    while row + 1 < h {
        let y0 = row * sy;
        let y1 = (row + 1) * sy;
        let u0 = (row / 2) * su;
        let v0 = (row / 2) * sv;
        let o0 = row * w * 4;
        let o1 = (row + 1) * w * 4;
        let mut col = 0usize;
        while col + 1 < w {
            let cx = col / 2;
            let u = u_plane[u0 + cx] as i32 - 128;
            let v = v_plane[v0 + cx] as i32 - 128;
            let rv = (359 * v) >> 8;
            let guv = (88 * u + 183 * v) >> 8;
            let bu = (454 * u) >> 8;

            for (yo, oo) in [
                (y0 + col, o0 + col * 4),
                (y0 + col + 1, o0 + (col + 1) * 4),
                (y1 + col, o1 + col * 4),
                (y1 + col + 1, o1 + (col + 1) * 4),
            ] {
                let y = y_plane[yo] as i32;
                out[oo] = (y + rv).clamp(0, 255) as u8;
                out[oo + 1] = (y - guv).clamp(0, 255) as u8;
                out[oo + 2] = (y + bu).clamp(0, 255) as u8;
                out[oo + 3] = 255;
            }
            col += 2;
        }
        if w % 2 == 1 {
            let cx = ((w - 1) / 2).min(su.saturating_sub(1)).min(sv.saturating_sub(1));
            let u = u_plane[u0 + cx] as i32 - 128;
            let v = v_plane[v0 + cx] as i32 - 128;
            let rv = (359 * v) >> 8;
            let guv = (88 * u + 183 * v) >> 8;
            let bu = (454 * u) >> 8;
            for (yo, oo) in [(y0 + w - 1, o0 + (w - 1) * 4), (y1 + w - 1, o1 + (w - 1) * 4)] {
                let y = y_plane[yo] as i32;
                out[oo] = (y + rv).clamp(0, 255) as u8;
                out[oo + 1] = (y - guv).clamp(0, 255) as u8;
                out[oo + 2] = (y + bu).clamp(0, 255) as u8;
                out[oo + 3] = 255;
            }
        }
        row += 2;
    }
    if h % 2 == 1 {
        let last_row = h - 1;
        let y0 = last_row * sy;
        let u0 = (last_row / 2) * su;
        let v0 = (last_row / 2) * sv;
        let o0 = last_row * w * 4;
        for col in 0..w {
            let cx = (col / 2).min(su.saturating_sub(1)).min(sv.saturating_sub(1));
            let u = u_plane[u0 + cx] as i32 - 128;
            let v = v_plane[v0 + cx] as i32 - 128;
            let rv = (359 * v) >> 8;
            let guv = (88 * u + 183 * v) >> 8;
            let bu = (454 * u) >> 8;
            let y = y_plane[y0 + col] as i32;
            let oo = o0 + col * 4;
            out[oo] = (y + rv).clamp(0, 255) as u8;
            out[oo + 1] = (y - guv).clamp(0, 255) as u8;
            out[oo + 2] = (y + bu).clamp(0, 255) as u8;
            out[oo + 3] = 255;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;

    #[test]
    fn negotiate_codec_selects_hevc10_with_ffmpeg_and_h264_without() {
        assert_eq!(negotiate_codec("auto", true), "hevc10");
        assert_eq!(negotiate_codec("", true), "hevc10");
        assert_eq!(negotiate_codec("av1", true), "av1");
        assert_eq!(negotiate_codec("hevc10", true), "hevc10");
        assert_eq!(negotiate_codec("hevc", true), "hevc");
        assert_eq!(negotiate_codec("h264", true), "h264");
        assert_eq!(negotiate_codec("auto", false), "h264");
        assert_eq!(negotiate_codec("hevc10", false), "h264");
        assert_eq!(negotiate_codec("av1", false), "h264");
    }

    #[test]
    fn jitter_queue_primes_and_paces_frames_smoothly() {
        let q = DecodedFrameQueue::new();
        let mk = |v: u8| DecodedVideoFrame {
            image: egui::ColorImage::from_rgba_unmultiplied(
                [2, 2],
                &[v, v, v, 255, v, v, v, 255, v, v, v, 255, v, v, v, 255],
            ),
            width: 2,
            height: 2,
            decode_us: 2000,
        };
        let t0 = Instant::now();
        // Frame 1 alone waits to prime to depth 2 (< 80ms)
        q.push(mk(1));
        assert!(q.pop_for_display(t0, 60).0.is_none());
        // Frame 2 completes prime -> Frame 1 pops immediately
        q.push(mk(2));
        q.push(mk(3));
        let (f1, delay1) = q.pop_for_display(t0, 60);
        assert_eq!(f1.expect("frame 1").image.pixels[0].r(), 1);
        assert!(delay1 >= Duration::from_millis(12));
        // Too soon (2ms later) -> paced, does not skip Frame 2
        assert!(q.pop_for_display(t0 + Duration::from_millis(2), 60).0.is_none());
        // At 17ms -> Frame 2 pops cleanly
        let (f2, _) = q.pop_for_display(t0 + Duration::from_millis(17), 60);
        assert_eq!(f2.expect("frame 2").image.pixels[0].r(), 2);

        // Steady-state 60 fps over 120 frames must stay phase-locked with zero underruns or depth inflation.
        let mut t = t0 + Duration::from_millis(17);
        for step in 0..120u32 {
            q.push(mk(((step % 200) + 10) as u8));
            t += Duration::from_micros(16_667);
            let (popped, _) = q.pop_for_display(t, 60);
            assert!(popped.is_some(), "unexpected underrun at steady-state frame {step}");
        }
        let (_depth, target) = q.snapshot_depths();
        assert_eq!(target, 2, "steady-state 60 fps must not ratchet target_depth");
    }

    fn annex_b_au_to_hvcc(au: &[u8]) -> Vec<u8> {
        let mut starts: Vec<(usize, usize)> = Vec::new();
        let mut i = 0usize;
        while i + 3 <= au.len() {
            if i + 4 <= au.len() && au[i..i + 4] == [0, 0, 0, 1] {
                starts.push((i, 4));
                i += 4;
            } else if au[i..i + 3] == [0, 0, 1] {
                starts.push((i, 3));
                i += 3;
            } else {
                i += 1;
            }
        }
        let mut out = Vec::with_capacity(au.len() + 8);
        for idx in 0..starts.len() {
            let (pos, sc_len) = starts[idx];
            let nalu_start = pos + sc_len;
            let nalu_end = if idx + 1 < starts.len() { starts[idx + 1].0 } else { au.len() };
            let nalu = &au[nalu_start..nalu_end];
            if !nalu.is_empty() {
                out.extend_from_slice(&(nalu.len() as u32).to_be_bytes());
                out.extend_from_slice(nalu);
            }
        }
        out
    }

    fn split_hevc_aus(raw: &[u8]) -> Vec<Vec<u8>> {
        let aud = [0u8, 0, 0, 1, 0x46, 0x01];
        let mut idxs = Vec::new();
        let mut pos = 0usize;
        while pos + aud.len() <= raw.len() {
            if let Some(rel) = raw[pos..].windows(aud.len()).position(|w| w == aud) {
                idxs.push(pos + rel);
                pos += rel + aud.len();
            } else {
                break;
            }
        }
        let mut out = Vec::new();
        for i in 0..idxs.len() {
            let s = if i == 0 { 0 } else { idxs[i] };
            let e = if i + 1 < idxs.len() { idxs[i + 1] } else { raw.len() };
            let mut chunk = &raw[s..e];
            if chunk.starts_with(&aud) && chunk.len() > 7 {
                chunk = &chunk[7..];
            }
            out.push(chunk.to_vec());
        }
        out
    }

    #[test]
    fn ffmpeg_live_hevc_main_and_main10_decode_via_async_pipeline() {
        let Some(ff) = resolve_ffmpeg_path() else {
            return;
        };
        for (pix_fmt, profile, color, expect_rgb) in [
            ("yuv420p", "main", "color=c=black:s=1920x1080:r=60", None),
            ("yuv420p10le", "main10", "color=c=blue:s=1920x1080:r=60", Some((0u8, 0u8, 255u8))),
        ] {
            let gen = Command::new(ff)
                .args([
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-f",
                    "lavfi",
                    "-i",
                    color,
                    "-frames:v",
                    "12",
                    "-pix_fmt",
                    pix_fmt,
                    "-c:v",
                    "libx265",
                    "-profile:v",
                    profile,
                    "-x265-params",
                    "bframes=0:keyint=60:repeat-headers=1:aud=1",
                    "-f",
                    "hevc",
                    "pipe:1",
                ])
                .output()
                .expect("spawn ffmpeg encoder");
            assert!(gen.status.success(), "libx265 encode failed for {profile}");
            let aus: Vec<Vec<u8>> = split_hevc_aus(&gen.stdout)
                .into_iter()
                .map(|au| annex_b_au_to_hvcc(&au))
                .filter(|v| !v.is_empty())
                .collect();
            assert!(aus.len() >= 10, "expected >=10 HVCC HEVC AUs for {profile}, got {}", aus.len());

            let cfg = VideoConfig {
                codec: stream_proto::CODEC_HEVC,
                width: 1920,
                height: 1080,
                fps: 60,
                flags: if profile == "main10" { stream_proto::FLAG_10BIT as u8 } else { 0 },
                param_sets: Vec::new(),
            };
            let frame_queue = Arc::new(DecodedFrameQueue::new());
            let decoded_count = Arc::new(AtomicUsize::new(0));
            let decoded_count_c = Arc::clone(&decoded_count);
            let err_msg: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
            let err_msg_c = Arc::clone(&err_msg);

            let pipe = AsyncVideoPipeline::start(
                true,
                Arc::clone(&frame_queue),
                Some(Arc::new(move |us| {
                    assert!(us > 0, "decode_us must be > 0");
                    decoded_count_c.fetch_add(1, Ordering::Relaxed);
                })),
                Some(Arc::new(move |e| {
                    if let Ok(mut g) = err_msg_c.lock() {
                        *g = Some(e);
                    }
                })),
            );
            pipe.submit_config(cfg.clone());

            for (idx, au) in aus.iter().enumerate() {
                pipe.submit_frame(
                    Some(cfg.clone()),
                    AssembledFrame {
                        frame_id: (idx + 1) as u32,
                        pts_us: (idx as u32) * 16_667,
                        is_keyframe: idx == 0,
                        data: au.clone(),
                    },
                );
            }

            let deadline = Instant::now() + Duration::from_millis(1500);
            while Instant::now() < deadline && decoded_count.load(Ordering::Relaxed) < 8 {
                thread::sleep(Duration::from_millis(5));
            }
            let err = err_msg.lock().ok().and_then(|g| g.clone());
            assert!(err.is_none(), "unexpected decoder error for {profile}: {err:?}");
            assert!(
                decoded_count.load(Ordering::Relaxed) >= 8,
                "expected >=8 live HVCC frames decoded for {profile} while stdin remained open, got {}",
                decoded_count.load(Ordering::Relaxed)
            );
            let (first_frame, _) = frame_queue.pop_for_display(Instant::now() + Duration::from_millis(100), 60);
            let f = first_frame.expect("first decoded ColorImage frame");
            assert_eq!(f.width, 1920);
            assert_eq!(f.height, 1080);
            assert_eq!(f.image.pixels.len(), 1920 * 1080);
            assert!(f.decode_us > 0);
            if let Some((er, eg, eb)) = expect_rgb {
                let px = f.image.pixels[540 * 1920 + 960];
                assert!(
                    px.r().abs_diff(er) <= 25 && px.g().abs_diff(eg) <= 25 && px.b().abs_diff(eb) <= 25,
                    "unexpected pixel ({},{},{}) for {profile}",
                    px.r(),
                    px.g(),
                    px.b()
                );
            }
        }
    }

    #[test]
    fn ffmpeg_live_av1_ivf_decodes_without_closing_stdin() {
        let Some(ff) = resolve_ffmpeg_path() else {
            return;
        };
        let gen = Command::new(ff)
            .args([
                "-hide_banner",
                "-loglevel",
                "error",
                "-f",
                "lavfi",
                "-i",
                "color=c=green:s=1920x1080:r=60",
                "-frames:v",
                "5",
                "-c:v",
                "libsvtav1",
                "-preset",
                "12",
                "-g",
                "60",
                "-f",
                "ivf",
                "pipe:1",
            ])
            .output()
            .expect("spawn ffmpeg AV1 encoder");
        if !gen.status.success() || gen.stdout.len() <= 32 {
            return;
        }
        let mut pkts = Vec::new();
        let mut pos = 32usize;
        while pos + 12 <= gen.stdout.len() {
            let sz = u32::from_le_bytes(gen.stdout[pos..pos + 4].try_into().unwrap()) as usize;
            pos += 12;
            if pos + sz > gen.stdout.len() {
                break;
            }
            pkts.push(gen.stdout[pos..pos + sz].to_vec());
            pos += sz;
        }
        assert!(pkts.len() >= 3);

        let cfg = VideoConfig {
            codec: stream_proto::CODEC_AV1,
            width: 1920,
            height: 1080,
            fps: 60,
            flags: 0,
            param_sets: Vec::new(),
        };
        let frame_queue = Arc::new(DecodedFrameQueue::new());
        let decoded_count = Arc::new(AtomicUsize::new(0));
        let decoded_count_c = Arc::clone(&decoded_count);
        let err_msg: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
        let err_msg_c = Arc::clone(&err_msg);
        let mut dec = VideoDecoder::for_config(
            &cfg,
            true,
            Arc::clone(&frame_queue),
            Some(Arc::new(move |_| {
                decoded_count_c.fetch_add(1, Ordering::Relaxed);
            })),
            Some(Arc::new(move |e| {
                if let Ok(mut g) = err_msg_c.lock() {
                    *g = Some(e);
                }
            })),
        )
        .expect("spawn ffmpeg AV1 decoder");

        for (idx, pkt) in pkts.iter().enumerate() {
            let frame = AssembledFrame {
                frame_id: (idx + 1) as u32,
                pts_us: (idx as u32) * 16_667,
                is_keyframe: idx == 0,
                data: pkt.clone(),
            };
            dec.decode(Some(&cfg), &frame);
            if decoded_count.load(Ordering::Relaxed) >= 2 {
                break;
            }
            thread::sleep(Duration::from_millis(25));
        }
        let deadline = Instant::now() + Duration::from_millis(500);
        while Instant::now() < deadline && decoded_count.load(Ordering::Relaxed) < 2 {
            thread::sleep(Duration::from_millis(5));
        }
        let err = err_msg.lock().ok().and_then(|g| g.clone());
        assert!(err.is_none(), "unexpected AV1 decoder error: {err:?}");
        assert!(decoded_count.load(Ordering::Relaxed) >= 2, "no live AV1 frames decoded");
        let (decoded, _) = frame_queue.pop_for_display(Instant::now() + Duration::from_millis(100), 60);
        let f = decoded.expect("AV1 decoded frame");
        assert_eq!(f.width, 1920);
        assert_eq!(f.height, 1080);
        assert!(f.decode_us > 0);
    }

    #[test]
    fn pacer_relaxes_to_depth_one_on_clean_lan_and_bumps_on_jitter_spike() {
        let q = DecodedFrameQueue::new();
        let t0 = Instant::now();
        let dummy = || DecodedVideoFrame {
            image: egui::ColorImage::new([2, 2], egui::Color32::BLACK),
            width: 2,
            height: 2,
            decode_us: 500,
        };
        // Feed 20 clean 60 fps frames (~16.67 ms apart)
        for i in 0..20u64 {
            q.push_at(dummy(), t0 + Duration::from_micros(i * 16_667));
        }
        assert!(q.p95_arrival_jitter_ms() < 1.0);
        // 3 clean adaptation windows relax target_depth from 2 -> 1
        for w in 1..=3u64 {
            q.update_network_jitter_at(0.5, 60, t0 + Duration::from_secs(w * 2));
        }
        assert_eq!(q.snapshot_depths().1, 1, "clean LAN should relax to 1-frame queue depth");

        // Jitter spike immediately raises target depth >= 2
        q.update_network_jitter_at(22.0, 60, t0 + Duration::from_secs(8));
        assert!(q.snapshot_depths().1 >= 2, "jitter spike must restore buffer headroom");
    }

    #[test]
    fn pacer_oversample_alpha_never_steps_backward_after_pop() {
        let q = DecodedFrameQueue::new();
        let t0 = Instant::now();
        let dummy = || DecodedVideoFrame {
            image: egui::ColorImage::new([2, 2], egui::Color32::WHITE),
            width: 2,
            height: 2,
            decode_us: 500,
        };
        q.push_at(dummy(), t0);
        q.push_at(dummy(), t0 + Duration::from_millis(16));
        let (first, alpha0, _) = q.pop_for_display_paced(t0 + Duration::from_millis(16), 60);
        assert!(first.is_some());
        assert_eq!(alpha0, 0.0);

        // Intermediate high-refresh repaints before next_due must never raise alpha > 0
        // (which would blend backward toward frame_{N-1} after showing 100% frame_N).
        for ms in [20u64, 24, 28, 30] {
            let (mid, alpha, _) = q.pop_for_display_paced(t0 + Duration::from_millis(ms), 60);
            assert!(mid.is_none());
            assert_eq!(
                alpha, 0.0,
                "intermediate repaint at +{ms}ms must not step backward toward previous frame"
            );
        }
    }
}
