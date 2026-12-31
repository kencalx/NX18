//! Low-latency stereo 48 kHz desktop audio output (`cpal` WASAPI / ALSA / PipeWire)
//! with a wait-free 128-byte cache-padded SPSC ring buffer (zero mutex locks inside the
//! real-time audio callback) and pure-Rust RFC 8251 Opus decoding (`opus-decoder`).

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use nx18_ray_core::pcm_ring::{SpscPcmRing, STREAM_CHANNELS, STREAM_SAMPLE_RATE};
use opus_decoder::OpusDecoder;
use std::sync::{Arc, Mutex};

/// Maximum Opus frame size at 48 kHz (120 ms * 48 samples/ms = 5760 frames/ch).
const OPUS_MAX_FRAME_SAMPLES: usize = 5760;

#[derive(Clone)]
pub struct AudioSink {
    ring: Arc<SpscPcmRing>,
    opus: Arc<Mutex<Option<OpusDecoder>>>,
}

impl AudioSink {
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
    use nx18_ray_core::pcm_ring::RING_MAX_BACKLOG;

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

        // Multi-batch backlog accumulates without producer touching read_pos,
        // and consumer trims drift back to <= RING_MAX_BACKLOG / 2 on pop.
        let chunk: Vec<i16> = (0..2_000i16).collect();
        for _ in 0..6 {
            ring.push_interleaved(&chunk);
        }
        assert!(ring.len() > RING_MAX_BACKLOG);
        let pair = ring.pop_stereo_pair();
        assert_eq!(pair.0 + 1, pair.1);
        assert!(ring.len() <= RING_MAX_BACKLOG / 2);
    }

    #[test]
    fn spsc_ring_concurrent_producer_consumer_preserves_stereo_alignment() {
        use std::sync::atomic::{AtomicBool, Ordering};
        let ring = Arc::new(SpscPcmRing::new());
        let prod = Arc::clone(&ring);
        let done = Arc::new(AtomicBool::new(false));
        let done_p = Arc::clone(&done);
        let t = std::thread::spawn(move || {
            let mut batch = vec![0i16; 960];
            for iter in 0..200i16 {
                for i in (0..batch.len()).step_by(2) {
                    let v = iter.wrapping_mul(17).wrapping_add(i as i16);
                    batch[i] = v;
                    batch[i + 1] = v.wrapping_neg();
                }
                prod.push_interleaved(&batch);
            }
            done_p.store(true, Ordering::Release);
        });
        while !done.load(Ordering::Acquire) || ring.len() >= 2 {
            let (l, r) = ring.pop_stereo_pair();
            if l != 0 || r != 0 {
                assert_eq!(l.wrapping_neg(), r, "stereo pair corrupted: ({l}, {r})");
            }
        }
        t.join().unwrap();
    }
}
