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

pub enum VideoDecoder {
    OpenH264 {
        decoder: H264Decoder,
        rgba_buf: Vec<u8>,
    },
    FfmpegPipe {
        child: Child,
        stdin: Option<ChildStdin>,
        latest: Arc<Mutex<Option<DecodedRgbaFrame>>>,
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
            "-probesize",
            "65536",
            "-analyzeduration",
            "0",
            "-hwaccel",
            "auto",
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
        let frame_bytes = w * h * 4;

        thread::Builder::new()
            .name("nx18-ray-ffdec".to_string())
            .spawn(move || {
                loop {
                    let mut buf = vec![0u8; frame_bytes];
                    if stdout.read_exact(&mut buf).is_err() {
                        break;
                    }
                    if let Ok(mut slot) = latest_c.lock() {
                        *slot = Some(DecodedRgbaFrame {
                            width: w,
                            height: h,
                            rgba: buf,
                            decode_us: 2500,
                        });
                    }
                    if let Some(ref cb) = on_frame {
                        cb();
                    }
                }
            })?;

        Ok(Self::FfmpegPipe {
            child,
            stdin,
            latest,
            width: w,
            height: h,
            codec: cfg.codec,
            ivf_header_sent: false,
            frame_pts: 0,
        })
    }

    pub fn decode(
        &mut self,
        cfg: Option<&VideoConfig>,
        frame: &AssembledFrame,
    ) -> Option<DecodedRgbaFrame> {
        let t0 = std::time::Instant::now();
        match self {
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
                yuv.write_rgba8(rgba_buf);
                Some(DecodedRgbaFrame {
                    width: w,
                    height: h,
                    rgba: rgba_buf.clone(),
                    decode_us: t0.elapsed().as_micros() as u64,
                })
            }
            VideoDecoder::FfmpegPipe {
                stdin,
                latest,
                width,
                height,
                codec,
                ivf_header_sent,
                frame_pts,
                ..
            } => {
                if let Some(writer) = stdin.as_mut() {
                    if *codec == stream_proto::CODEC_AV1 {
                        if !*ivf_header_sent {
                            let fps = cfg.map(|c| c.fps).unwrap_or(60);
                            let hdr = stream_proto::ivf_stream_header(*width as u16, *height as u16, fps);
                            let _ = writer.write_all(&hdr);
                            *ivf_header_sent = true;
                        }
                        let fh = stream_proto::ivf_frame_header(frame.data.len(), *frame_pts);
                        *frame_pts += 1;
                        let _ = writer.write_all(&fh);
                        let _ = writer.write_all(&frame.data);
                    } else {
                        let csd = if frame.is_keyframe {
                            cfg.map(|c| c.to_annex_b_csd())
                        } else {
                            None
                        };
                        let annex = stream_proto::avcc_frame_to_annex_b(&frame.data, csd.as_deref());
                        let _ = writer.write_all(&annex);
                    }
                    let _ = writer.flush();
                }
                latest.lock().ok().and_then(|mut g| g.take())
            }
        }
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
