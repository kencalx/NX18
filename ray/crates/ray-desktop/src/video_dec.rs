//! Tiered low-latency desktop video decoder:
//! - Tier 1 (preferred when `ffmpeg` is available on PATH): zero-delay FFmpeg pipe
//!   supporting **AV1** (via 0-delay IVF framing), **HEVC 10-bit / HEVC**, and **H.264**
//!   with hardware acceleration (`-hwaccel auto -fflags nobuffer -flags low_delay`).
//! - Tier 2 (guaranteed zero-install built-in fallback): in-process Cisco OpenH264
//!   decoding 1080p60 YUV420p -> RGBA with zero external dependencies.

use nx18_ray_core::stream_proto::{self, AssembledFrame, VideoConfig};
use openh264::decoder::Decoder as H264Decoder;
use openh264::formats::YUVSource;
use std::io::{Read, Write};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

#[derive(Debug, Clone)]
pub struct DecodedRgbaFrame {
    pub width: usize,
    pub height: usize,
    pub rgba: Vec<u8>,
    pub decode_us: u64,
}

pub fn ffmpeg_available() -> bool {
    Command::new("ffmpeg")
        .arg("-version")
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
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
        _ => "av1", // Prefer AV1 to save bandwidth when FFmpeg is installed
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HwaccelTier {
    Preferred,
    Auto,
    Software,
}

impl HwaccelTier {
    fn preferred_arg() -> &'static str {
        if cfg!(target_os = "windows") {
            "d3d11va"
        } else if cfg!(target_os = "linux") {
            "vaapi"
        } else if cfg!(target_os = "macos") {
            "videotoolbox"
        } else {
            "auto"
        }
    }

    fn hwaccel_arg(self) -> Option<&'static str> {
        match self {
            HwaccelTier::Preferred => Some(Self::preferred_arg()),
            HwaccelTier::Auto => Some("auto"),
            HwaccelTier::Software => None,
        }
    }

    fn next(self) -> Option<Self> {
        match self {
            HwaccelTier::Preferred => {
                if Self::preferred_arg() == "auto" {
                    Some(HwaccelTier::Software)
                } else {
                    Some(HwaccelTier::Auto)
                }
            }
            HwaccelTier::Auto => Some(HwaccelTier::Software),
            HwaccelTier::Software => None,
        }
    }
}

pub enum VideoDecoder {
    OpenH264 {
        decoder: H264Decoder,
        rgba_buf: Vec<u8>,
    },
    FfmpegPipe {
        child: Child,
        stdin: Option<ChildStdin>,
        exited: Arc<AtomicBool>,
        latest: Arc<Mutex<Option<DecodedRgbaFrame>>>,
        on_frame: Option<Arc<dyn Fn() + Send + Sync>>,
        cfg_snapshot: VideoConfig,
        hwaccel_tier: HwaccelTier,
        last_keyframe: Option<AssembledFrame>,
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
        on_frame: Option<Arc<dyn Fn() + Send + Sync>>,
    ) -> anyhow::Result<Self> {
        let needs_ffmpeg = cfg.codec != stream_proto::CODEC_H264;
        if allow_ffmpeg {
            match Self::spawn_ffmpeg(cfg, on_frame) {
                Ok(dec) => return Ok(dec),
                Err(_) if !needs_ffmpeg => {}
                Err(e) => return Err(e),
            }
        }
        if needs_ffmpeg {
            anyhow::bail!("Codec {} requires ffmpeg on PATH.", cfg.codec_label());
        }
        let decoder = H264Decoder::new().map_err(|e| anyhow::anyhow!("OpenH264 init: {e:?}"))?;
        Ok(Self::OpenH264 {
            decoder,
            rgba_buf: Vec::new(),
        })
    }

    fn spawn_ffmpeg(
        cfg: &VideoConfig,
        on_frame: Option<Arc<dyn Fn() + Send + Sync>>,
    ) -> anyhow::Result<Self> {
        let mut tier = Some(HwaccelTier::Preferred);
        let mut last_err = anyhow::anyhow!("ffmpeg spawn failed");
        while let Some(t) = tier {
            match Self::spawn_ffmpeg_tier(cfg, t, on_frame.clone()) {
                Ok(dec) => return Ok(dec),
                Err(e) => {
                    last_err = e;
                    tier = t.next();
                }
            }
        }
        Err(last_err)
    }

    fn spawn_ffmpeg_tier(
        cfg: &VideoConfig,
        tier: HwaccelTier,
        on_frame: Option<Arc<dyn Fn() + Send + Sync>>,
    ) -> anyhow::Result<Self> {
        let (fmt, codec_arg) = match cfg.codec {
            stream_proto::CODEC_AV1 => ("ivf", "av1"),
            stream_proto::CODEC_HEVC => ("hevc", "hevc"),
            _ => ("h264", "h264"),
        };
        let w = cfg.width.max(16) as usize;
        let h = cfg.height.max(16) as usize;
        let scale_vf = format!("scale={w}:{h}");
        let mut cmd = Command::new("ffmpeg");
        cmd.args([
            "-hide_banner",
            "-loglevel",
            "error",
            "-fflags",
            "nobuffer",
            "-flags",
            "low_delay",
            "-threads",
            "2",
            "-thread_type",
            "slice",
            "-probesize",
            "65536",
            "-analyzeduration",
            "0",
        ]);
        if let Some(hw) = tier.hwaccel_arg() {
            cmd.args(["-hwaccel", hw]);
        }
        cmd.args([
            "-f",
            fmt,
            "-c:v",
            codec_arg,
            "-i",
            "pipe:0",
            "-vf",
            &scale_vf,
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgba",
            "-fps_mode",
            "passthrough",
            "pipe:1",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());

        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }

        let mut child = cmd.spawn()?;
        let stdin = child.stdin.take();
        let mut stdout = child.stdout.take().ok_or_else(|| anyhow::anyhow!("ffmpeg stdout missing"))?;
        let latest = Arc::new(Mutex::new(None));
        let latest_c = Arc::clone(&latest);
        let exited = Arc::new(AtomicBool::new(false));
        let exited_c = Arc::clone(&exited);
        let on_frame_c = on_frame.clone();
        let frame_bytes = w * h * 4;

        thread::Builder::new()
            .name("nx18-ray-ffdec".to_string())
            .spawn(move || {
                // 2-buffer swap pool avoids ~500 MB/s of per-frame heap allocations at 1080p60.
                let mut spare = vec![0u8; frame_bytes];
                loop {
                    if spare.len() != frame_bytes {
                        spare.resize(frame_bytes, 0);
                    }
                    if stdout.read_exact(&mut spare).is_err() {
                        break;
                    }
                    if let Ok(mut slot) = latest_c.lock() {
                        let recycled = slot.replace(DecodedRgbaFrame {
                            width: w,
                            height: h,
                            rgba: std::mem::take(&mut spare),
                            decode_us: 2500,
                        });
                        if let Some(prev) = recycled {
                            spare = prev.rgba;
                        }
                    }
                    if let Some(ref cb) = on_frame_c {
                        cb();
                    }
                }
                exited_c.store(true, Ordering::Release);
            })?;

        Ok(Self::FfmpegPipe {
            child,
            stdin,
            exited,
            latest,
            on_frame,
            cfg_snapshot: cfg.clone(),
            hwaccel_tier: tier,
            last_keyframe: None,
            width: w,
            height: h,
            codec: cfg.codec,
            ivf_header_sent: false,
            frame_pts: 0,
        })
    }

    fn try_runtime_fallback(&mut self, cfg: Option<&VideoConfig>) -> Option<Option<AssembledFrame>> {
        let (next_tier, eff_cfg, on_frame, cached_kf) = match self {
            VideoDecoder::FfmpegPipe {
                hwaccel_tier,
                cfg_snapshot,
                on_frame,
                last_keyframe,
                ..
            } => (
                hwaccel_tier.next(),
                cfg.cloned().unwrap_or_else(|| cfg_snapshot.clone()),
                on_frame.clone(),
                last_keyframe.clone(),
            ),
            VideoDecoder::OpenH264 { .. } => return None,
        };

        let mut tier = next_tier;
        while let Some(t) = tier {
            if let Ok(mut dec) = Self::spawn_ffmpeg_tier(&eff_cfg, t, on_frame.clone()) {
                if let VideoDecoder::FfmpegPipe { last_keyframe, .. } = &mut dec {
                    *last_keyframe = cached_kf.clone();
                }
                *self = dec;
                return Some(cached_kf);
            }
            tier = t.next();
        }

        if eff_cfg.codec == stream_proto::CODEC_H264 {
            if let Ok(decoder) = H264Decoder::new() {
                *self = VideoDecoder::OpenH264 {
                    decoder,
                    rgba_buf: Vec::new(),
                };
                return Some(cached_kf);
            }
        }
        None
    }

    pub fn decode(
        &mut self,
        cfg: Option<&VideoConfig>,
        frame: &AssembledFrame,
    ) -> Option<DecodedRgbaFrame> {
        self.decode_with_depth(cfg, frame, 0)
    }

    fn decode_with_depth(
        &mut self,
        cfg: Option<&VideoConfig>,
        frame: &AssembledFrame,
        depth: u8,
    ) -> Option<DecodedRgbaFrame> {
        let t0 = std::time::Instant::now();
        let mut need_fallback = false;
        let result = match self {
            VideoDecoder::OpenH264 { decoder, rgba_buf } => {
                let csd = if frame.is_keyframe {
                    cfg.map(|c| c.to_annex_b_csd())
                } else {
                    None
                };
                let annex = stream_proto::avcc_frame_to_annex_b(&frame.data, csd.as_deref());
                let yuv = decoder.decode(&annex).ok()??;
                let (w, h) = yuv.dimensions();
                if w == 0 || h == 0 {
                    return None;
                }
                rgba_buf.resize(w * h * 4, 255);
                write_yuv420_to_rgba_quad(yuv.y(), yuv.u(), yuv.v(), yuv.strides(), w, h, rgba_buf);
                Some(DecodedRgbaFrame {
                    width: w,
                    height: h,
                    rgba: rgba_buf.clone(),
                    decode_us: t0.elapsed().as_micros() as u64,
                })
            }
            VideoDecoder::FfmpegPipe {
                child,
                stdin,
                exited,
                latest,
                last_keyframe,
                width,
                height,
                codec,
                ivf_header_sent,
                frame_pts,
                ..
            } => {
                if frame.is_keyframe {
                    *last_keyframe = Some(frame.clone());
                }
                let mut pipe_dead = stdin.is_none()
                    || exited.load(Ordering::Acquire)
                    || matches!(child.try_wait(), Ok(Some(_)));
                if !pipe_dead {
                    if let Some(writer) = stdin.as_mut() {
                        let write_ok = if *codec == stream_proto::CODEC_AV1 {
                            let mut ok = true;
                            if !*ivf_header_sent {
                                let fps = cfg.map(|c| c.fps).unwrap_or(60);
                                let hdr = stream_proto::ivf_stream_header(*width as u16, *height as u16, fps);
                                ok = writer.write_all(&hdr).is_ok();
                                if ok {
                                    *ivf_header_sent = true;
                                }
                            }
                            if ok {
                                let fh = stream_proto::ivf_frame_header(frame.data.len(), *frame_pts);
                                *frame_pts += 1;
                                ok = writer.write_all(&fh).is_ok() && writer.write_all(&frame.data).is_ok();
                            }
                            ok
                        } else {
                            let csd = if frame.is_keyframe {
                                cfg.map(|c| c.to_annex_b_csd())
                            } else {
                                None
                            };
                            let annex = stream_proto::avcc_frame_to_annex_b(&frame.data, csd.as_deref());
                            writer.write_all(&annex).is_ok()
                        };
                        if !write_ok || writer.flush().is_err() {
                            *stdin = None;
                            pipe_dead = true;
                        }
                    }
                }
                if pipe_dead && depth < 3 {
                    need_fallback = true;
                }
                latest.lock().ok().and_then(|mut g| g.take())
            }
        };
        if need_fallback {
            if let Some(cached_kf) = self.try_runtime_fallback(cfg) {
                if !frame.is_keyframe {
                    if let Some(ref kf) = cached_kf {
                        let _ = self.decode_with_depth(cfg, kf, depth + 1);
                    }
                }
                return self.decode_with_depth(cfg, frame, depth + 1);
            }
        }
        result
    }
}

impl Drop for VideoDecoder {
    fn drop(&mut self) {
        if let VideoDecoder::FfmpegPipe { child, stdin, .. } = self {
            stdin.take();
            let _ = child.kill();
            let _ = child.wait();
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

    #[test]
    fn hwaccel_tier_progression_reaches_software() {
        let mut t = HwaccelTier::Preferred;
        let mut seen = vec![t];
        while let Some(next) = t.next() {
            seen.push(next);
            t = next;
        }
        assert_eq!(*seen.last().unwrap(), HwaccelTier::Software);
        assert!(HwaccelTier::Software.hwaccel_arg().is_none());
    }

    #[test]
    fn dead_software_ffmpeg_pipe_h264_falls_back_to_openh264() {
        let child = Command::new("true")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn exited process");
        let cfg = VideoConfig {
            codec: stream_proto::CODEC_H264,
            width: 640,
            height: 360,
            fps: 60,
            flags: 0,
            param_sets: Vec::new(),
        };
        let mut dec = VideoDecoder::FfmpegPipe {
            child,
            stdin: None,
            exited: Arc::new(AtomicBool::new(true)),
            latest: Arc::new(Mutex::new(None)),
            on_frame: None,
            cfg_snapshot: cfg.clone(),
            hwaccel_tier: HwaccelTier::Software,
            last_keyframe: None,
            width: 640,
            height: 360,
            codec: stream_proto::CODEC_H264,
            ivf_header_sent: false,
            frame_pts: 0,
        };
        let frame = AssembledFrame {
            frame_id: 1,
            pts_us: 0,
            is_keyframe: true,
            data: Vec::new(),
        };
        let _ = dec.decode(Some(&cfg), &frame);
        assert!(
            matches!(dec, VideoDecoder::OpenH264 { .. }),
            "dead Software FfmpegPipe for H.264 must fall back to OpenH264"
        );
    }
}
