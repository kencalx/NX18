//! Low-latency stereo 48 kHz desktop audio output (`cpal` WASAPI / ALSA / PipeWire)
//! with a wait-free 128-byte cache-padded SPSC ring buffer (zero mutex locks inside the
//! real-time audio callback) and pure-Rust RFC 8251 Opus decoding (`opus-decoder`).

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use opus_decoder::OpusDecoder;
use std::cell::UnsafeCell;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

const STREAM_SAMPLE_RATE: u32 = 48_000;
const STREAM_CHANNELS: usize = 2;
/// Power-of-two capacity: 32768 interleaved i16 samples = 16384 stereo frames (~341 ms).
const RING_CAP: usize = 32_768;
const RING_MASK: usize = RING_CAP - 1;
/// Trim drift above ~80 ms @ 48 kHz stereo (7680 interleaved i16 samples).
const RING_MAX_BACKLOG: usize = 7_680;
/// Maximum Opus frame size at 48 kHz (120 ms * 48 samples/ms = 5760 frames/ch).
const OPUS_MAX_FRAME_SAMPLES: usize = 5760;

#[repr(align(128))]
struct PaddedAtomicUsize(AtomicUsize);

/// Wait-free single-producer single-consumer ring buffer for interleaved stereo PCM16.
pub struct SpscPcmRing {
    buf: Box<[UnsafeCell<i16>]>,
    write_pos: PaddedAtomicUsize,
    read_pos: PaddedAtomicUsize,
}

unsafe impl Send for SpscPcmRing {}
unsafe impl Sync for SpscPcmRing {}

impl SpscPcmRing {
    pub fn new() -> Self {
        let mut v = Vec::with_capacity(RING_CAP);
        for _ in 0..RING_CAP {
            v.push(UnsafeCell::new(0));
        }
        Self {
            buf: v.into_boxed_slice(),
            write_pos: PaddedAtomicUsize(AtomicUsize::new(0)),
            read_pos: PaddedAtomicUsize(AtomicUsize::new(0)),
        }
    }

    pub fn push_interleaved(&self, samples: &[i16]) {
        let even = samples.len() & !1;
        if even == 0 {
            return;
        }
        let mut wr = self.write_pos.0.load(Ordering::Relaxed);
        let rd = self.read_pos.0.load(Ordering::Acquire);
        let mut used = wr.wrapping_sub(rd);
        let slice = if even >= RING_MAX_BACKLOG {
            // Incoming batch alone exceeds drift cap: drop queued backlog and keep newest tail.
            let _ = self.read_pos.0.compare_exchange(
                rd,
                wr,
                Ordering::AcqRel,
                Ordering::Relaxed,
            );
            used = 0;
            &samples[even - RING_MAX_BACKLOG..even]
        } else {
            if used + even > RING_MAX_BACKLOG {
                let skip = (used + even).saturating_sub(RING_MAX_BACKLOG) & !1;
                let max_skip = used & !1;
                let advance = skip.min(max_skip);
                let _ = self.read_pos.0.compare_exchange(
                    rd,
                    rd.wrapping_add(advance),
                    Ordering::AcqRel,
                    Ordering::Relaxed,
                );
                used = used.saturating_sub(advance);
            }
            &samples[..even]
        };
        let free = RING_CAP.saturating_sub(used);
        let take = slice.len().min(free & !1);
        for &s in &slice[..take] {
            unsafe {
                *self.buf[wr & RING_MASK].get() = s;
            }
            wr = wr.wrapping_add(1);
        }
        self.write_pos.0.store(wr, Ordering::Release);
    }

    #[inline]
    pub fn pop_sample(&self) -> i16 {
        let rd = self.read_pos.0.load(Ordering::Relaxed);
        let wr = self.write_pos.0.load(Ordering::Acquire);
        if rd == wr {
            return 0;
        }
        let s = unsafe { *self.buf[rd & RING_MASK].get() };
        self.read_pos.0.store(rd.wrapping_add(1), Ordering::Release);
        s
    }

    #[inline]
    pub fn pop_stereo_pair(&self) -> (i16, i16) {
        let rd = self.read_pos.0.load(Ordering::Relaxed);
        let wr = self.write_pos.0.load(Ordering::Acquire);
        if wr.wrapping_sub(rd) < 2 {
            return (0, 0);
        }
        let l = unsafe { *self.buf[rd & RING_MASK].get() };
        let r = unsafe { *self.buf[rd.wrapping_add(1) & RING_MASK].get() };
        self.read_pos.0.store(rd.wrapping_add(2), Ordering::Release);
        (l, r)
    }

    #[cfg(test)]
    pub fn len(&self) -> usize {
        let wr = self.write_pos.0.load(Ordering::Acquire);
        let rd = self.read_pos.0.load(Ordering::Acquire);
        wr.wrapping_sub(rd)
    }
}

#[derive(Clone)]
pub struct AudioSink {
    ring: Arc<SpscPcmRing>,
    opus: Arc<Mutex<Option<OpusDecoder>>>,
}

impl AudioSink {
    pub fn push_samples_interleaved(&self, samples: &[i16]) {
        self.ring.push_interleaved(samples);
    }

    pub fn push_pcm16_interleaved(&self, bytes: &[u8]) {
        if bytes.len() < 4 {
            return;
        }
        let mut tmp = Vec::with_capacity(bytes.len() / 2);
        for chunk in bytes.chunks_exact(2) {
            tmp.push(i16::from_le_bytes([chunk[0], chunk[1]]));
        }
        self.ring.push_interleaved(&tmp);
    }

    pub fn push_opus_packet(&self, packet: &[u8]) {
        if packet.is_empty() {
            return;
        }
        let mut dec_guard = match self.opus.lock() {
            Ok(x) => x,
            Err(_) => return,
        };
        let Some(dec) = dec_guard.as_mut() else {
            return;
        };
        let mut pcm = [0i16; OPUS_MAX_FRAME_SAMPLES * STREAM_CHANNELS];
        if let Ok(samples_per_ch) = dec.decode(packet, &mut pcm, false) {
            let total = (samples_per_ch * STREAM_CHANNELS).min(pcm.len());
            self.ring.push_interleaved(&pcm[..total]);
        }
    }
}

pub struct AudioOutput {
    sink: AudioSink,
    _stream: Option<cpal::Stream>,
}

impl AudioOutput {
    pub fn start() -> Self {
        let ring = Arc::new(SpscPcmRing::new());
        let opus = Arc::new(Mutex::new(
            OpusDecoder::new(STREAM_SAMPLE_RATE, STREAM_CHANNELS).ok(),
        ));
        let stream = Self::open_stream(Arc::clone(&ring)).ok();
        Self {
            sink: AudioSink { ring, opus },
            _stream: stream,
        }
    }

    pub fn sink(&self) -> AudioSink {
        self.sink.clone()
    }

    fn select_output_config(dev: &cpal::Device) -> anyhow::Result<cpal::SupportedStreamConfig> {
        if let Ok(ranges) = dev.supported_output_configs() {
            let mut best_f32: Option<cpal::SupportedStreamConfig> = None;
            let mut best_i16: Option<cpal::SupportedStreamConfig> = None;
            for r in ranges {
                if r.channels() == STREAM_CHANNELS as u16
                    && r.min_sample_rate().0 <= STREAM_SAMPLE_RATE
                    && r.max_sample_rate().0 >= STREAM_SAMPLE_RATE
                {
                    let cand = r.with_sample_rate(cpal::SampleRate(STREAM_SAMPLE_RATE));
                    match cand.sample_format() {
                        cpal::SampleFormat::F32 if best_f32.is_none() => best_f32 = Some(cand),
                        cpal::SampleFormat::I16 if best_i16.is_none() => best_i16 = Some(cand),
                        _ => {}
                    }
                }
            }
            if let Some(cfg) = best_f32.or(best_i16) {
                return Ok(cfg);
            }
        }
        Ok(dev.default_output_config()?)
    }

    fn open_stream(ring: Arc<SpscPcmRing>) -> anyhow::Result<cpal::Stream> {
        let host = cpal::default_host();
        let dev = host
            .default_output_device()
            .ok_or_else(|| anyhow::anyhow!("No audio output device"))?;
        let cfg = Self::select_output_config(&dev)?;
        let channels = cfg.channels() as usize;
        let out_rate = cfg.sample_rate().0.max(1);
        let rate_step = STREAM_SAMPLE_RATE as f64 / out_rate as f64;
        let err_fn = |_err| {};

        let mut base_cfg: cpal::StreamConfig = cfg.clone().into();
        // Prefer 5 ms (240 frames @ 48 kHz) fixed buffer; fall back to device default if rejected.
        let mut try_cfg = base_cfg.clone();
        try_cfg.buffer_size = cpal::BufferSize::Fixed(240);

        let build = |sc: &cpal::StreamConfig, r: Arc<SpscPcmRing>| -> anyhow::Result<cpal::Stream> {
            let mut frac = 0.0f64;
            let mut cur_l: i16 = 0;
            let mut cur_r: i16 = 0;
            let mut have_sample = false;
            match cfg.sample_format() {
                cpal::SampleFormat::F32 => Ok(dev.build_output_stream(
                    sc,
                    move |data: &mut [f32], _| {
                        let frames = data.len() / channels.max(1);
                        for f in 0..frames {
                            let (l_i16, r_i16) = if out_rate == STREAM_SAMPLE_RATE {
                                r.pop_stereo_pair()
                            } else {
                                if !have_sample {
                                    let p = r.pop_stereo_pair();
                                    cur_l = p.0;
                                    cur_r = p.1;
                                    have_sample = true;
                                }
                                let pair = (cur_l, cur_r);
                                frac += rate_step;
                                while frac >= 1.0 {
                                    frac -= 1.0;
                                    let p = r.pop_stereo_pair();
                                    cur_l = p.0;
                                    cur_r = p.1;
                                }
                                pair
                            };
                            let l = l_i16 as f32 / 32768.0;
                            let r_s = r_i16 as f32 / 32768.0;
                            if channels >= 2 {
                                data[f * channels] = l;
                                data[f * channels + 1] = r_s;
                                for c in 2..channels {
                                    data[f * channels + c] = 0.0;
                                }
                            } else {
                                data[f] = (l + r_s) * 0.5;
                            }
                        }
                    },
                    err_fn,
                    None,
                )?),
                cpal::SampleFormat::I16 => Ok(dev.build_output_stream(
                    sc,
                    move |data: &mut [i16], _| {
                        let frames = data.len() / channels.max(1);
                        for f in 0..frames {
                            let (l, r_s) = if out_rate == STREAM_SAMPLE_RATE {
                                r.pop_stereo_pair()
                            } else {
                                if !have_sample {
                                    let p = r.pop_stereo_pair();
                                    cur_l = p.0;
                                    cur_r = p.1;
                                    have_sample = true;
                                }
                                let pair = (cur_l, cur_r);
                                frac += rate_step;
                                while frac >= 1.0 {
                                    frac -= 1.0;
                                    let p = r.pop_stereo_pair();
                                    cur_l = p.0;
                                    cur_r = p.1;
                                }
                                pair
                            };
                            if channels >= 2 {
                                data[f * channels] = l;
                                data[f * channels + 1] = r_s;
                            } else {
                                data[f] = ((l as i32 + r_s as i32) / 2) as i16;
                            }
                        }
                    },
                    err_fn,
                    None,
                )?),
                _ => anyhow::bail!("Unsupported output sample format"),
            }
        };

        let stream = match build(&try_cfg, Arc::clone(&ring)) {
            Ok(s) => s,
            Err(_) => {
                base_cfg.buffer_size = cpal::BufferSize::Default;
                build(&base_cfg, ring)?
            }
        };
        stream.play()?;
        Ok(stream)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opus_decoder_initializes_48k_stereo() {
        let dec = OpusDecoder::new(STREAM_SAMPLE_RATE, STREAM_CHANNELS);
        assert!(dec.is_ok(), "OpusDecoder::new(48000, 2) must succeed");
    }

    #[test]
    fn spsc_ring_wraparound_and_drift_trim() {
        let ring = SpscPcmRing::new();
        // Push more than RING_MAX_BACKLOG to verify drift trim caps backlog.
        let batch: Vec<i16> = (0..10_000i16).collect();
        ring.push_interleaved(&batch);
        assert!(ring.len() <= RING_MAX_BACKLOG);
        let first = ring.pop_stereo_pair();
        assert_eq!(first.0 + 1, first.1);
        // Drain to empty.
        while ring.len() >= 2 {
            let _ = ring.pop_stereo_pair();
        }
        assert_eq!(ring.pop_stereo_pair(), (0, 0));
        // Wrap around RING_CAP boundary.
        let small: Vec<i16> = (0..512i16).collect();
        for _ in 0..80 {
            ring.push_interleaved(&small);
            for _ in 0..256 {
                let _ = ring.pop_stereo_pair();
            }
        }
        ring.push_interleaved(&[42, -42, 100, -100]);
        assert_eq!(ring.pop_stereo_pair(), (42, -42));
        assert_eq!(ring.pop_stereo_pair(), (100, -100));
    }
}
