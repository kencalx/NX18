//! Low-latency stereo 48 kHz desktop audio output (`cpal` WASAPI / ALSA / PipeWire)
//! with 100 ms cushion ring buffer matching iOS `BeamPCM16Ring` and pure-Rust
//! RFC 8251 Opus decoding (`opus-decoder`).

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use opus_decoder::OpusDecoder;
use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

const STREAM_SAMPLE_RATE: u32 = 48_000;
const STREAM_CHANNELS: usize = 2;
/// Maximum Opus frame size at 48 kHz (120 ms * 48 samples/ms = 5760 frames/ch).
const OPUS_MAX_FRAME_SAMPLES: usize = 5760;

#[derive(Clone)]
pub struct AudioSink {
    ring: Arc<Mutex<VecDeque<i16>>>,
    opus: Arc<Mutex<Option<OpusDecoder>>>,
}

impl AudioSink {
    pub fn push_samples_interleaved(&self, samples: &[i16]) {
        if samples.len() < 2 {
            return;
        }
        let mut g = match self.ring.lock() {
            Ok(x) => x,
            Err(_) => return,
        };
        let even = samples.len() & !1;
        g.extend(&samples[..even]);
        // Cap backlog at ~250 ms @ 48 kHz stereo (24000 samples)
        while g.len() > 24_000 {
            g.pop_front();
            g.pop_front();
        }
    }

    pub fn push_pcm16_interleaved(&self, bytes: &[u8]) {
        if bytes.len() < 4 {
            return;
        }
        let mut g = match self.ring.lock() {
            Ok(x) => x,
            Err(_) => return,
        };
        for chunk in bytes.chunks_exact(2) {
            g.push_back(i16::from_le_bytes([chunk[0], chunk[1]]));
        }
        // Cap backlog at ~250 ms @ 48 kHz stereo (24000 samples)
        while g.len() > 24_000 {
            g.pop_front();
            g.pop_front();
        }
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
            self.push_samples_interleaved(&pcm[..total]);
        }
    }
}

pub struct AudioOutput {
    sink: AudioSink,
    _stream: Option<cpal::Stream>,
}

impl AudioOutput {
    pub fn start() -> Self {
        let ring = Arc::new(Mutex::new(VecDeque::<i16>::with_capacity(16384 * 2)));
        let opus = Arc::new(Mutex::new(OpusDecoder::new(STREAM_SAMPLE_RATE, STREAM_CHANNELS).ok()));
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

    fn open_stream(ring: Arc<Mutex<VecDeque<i16>>>) -> anyhow::Result<cpal::Stream> {
        let host = cpal::default_host();
        let dev = host
            .default_output_device()
            .ok_or_else(|| anyhow::anyhow!("No audio output device"))?;
        let cfg = Self::select_output_config(&dev)?;
        let channels = cfg.channels() as usize;
        let out_rate = cfg.sample_rate().0.max(1);
        let rate_step = STREAM_SAMPLE_RATE as f64 / out_rate as f64;
        let err_fn = |_err| {};

        let mut frac = 0.0f64;
        let mut cur_l: i16 = 0;
        let mut cur_r: i16 = 0;
        let mut have_sample = false;

        let stream = match cfg.sample_format() {
            cpal::SampleFormat::F32 => dev.build_output_stream(
                &cfg.into(),
                move |data: &mut [f32], _| {
                    let mut g = ring.lock().unwrap();
                    let frames = data.len() / channels.max(1);
                    for f in 0..frames {
                        let (l_i16, r_i16) = if out_rate == STREAM_SAMPLE_RATE {
                            (g.pop_front().unwrap_or(0), g.pop_front().unwrap_or(0))
                        } else {
                            if !have_sample {
                                cur_l = g.pop_front().unwrap_or(0);
                                cur_r = g.pop_front().unwrap_or(0);
                                have_sample = true;
                            }
                            let pair = (cur_l, cur_r);
                            frac += rate_step;
                            while frac >= 1.0 {
                                frac -= 1.0;
                                cur_l = g.pop_front().unwrap_or(0);
                                cur_r = g.pop_front().unwrap_or(0);
                            }
                            pair
                        };
                        let l = l_i16 as f32 / 32768.0;
                        let r = r_i16 as f32 / 32768.0;
                        if channels >= 2 {
                            data[f * channels] = l;
                            data[f * channels + 1] = r;
                            for c in 2..channels {
                                data[f * channels + c] = 0.0;
                            }
                        } else {
                            data[f] = (l + r) * 0.5;
                        }
                    }
                },
                err_fn,
                None,
            )?,
            cpal::SampleFormat::I16 => dev.build_output_stream(
                &cfg.into(),
                move |data: &mut [i16], _| {
                    let mut g = ring.lock().unwrap();
                    let frames = data.len() / channels.max(1);
                    for f in 0..frames {
                        let (l, r) = if out_rate == STREAM_SAMPLE_RATE {
                            (g.pop_front().unwrap_or(0), g.pop_front().unwrap_or(0))
                        } else {
                            if !have_sample {
                                cur_l = g.pop_front().unwrap_or(0);
                                cur_r = g.pop_front().unwrap_or(0);
                                have_sample = true;
                            }
                            let pair = (cur_l, cur_r);
                            frac += rate_step;
                            while frac >= 1.0 {
                                frac -= 1.0;
                                cur_l = g.pop_front().unwrap_or(0);
                                cur_r = g.pop_front().unwrap_or(0);
                            }
                            pair
                        };
                        if channels >= 2 {
                            data[f * channels] = l;
                            data[f * channels + 1] = r;
                        } else {
                            data[f] = ((l as i32 + r as i32) / 2) as i16;
                        }
                    }
                },
                err_fn,
                None,
            )?,
            _ => anyhow::bail!("Unsupported output sample format"),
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
}
