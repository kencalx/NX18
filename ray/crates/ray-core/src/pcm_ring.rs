//! Wait-free 128-byte cache-padded single-producer single-consumer (SPSC) ring buffer
//! for interleaved 48 kHz stereo PCM16 audio, shared between desktop (`cpal`) and
//! Android (`AAudio`) stream audio outputs.
//!
//! Safety invariant: `write_pos` is written exclusively by the producer thread and
//! `read_pos` is written exclusively by the consumer audio-callback thread (including
//! drift/backlog trimming), guaranteeing zero data races and zero mutex locks on the
//! real-time audio thread.

use std::cell::UnsafeCell;
use std::sync::atomic::{AtomicUsize, Ordering};

pub const STREAM_SAMPLE_RATE: u32 = 48_000;
pub const STREAM_CHANNELS: usize = 2;
/// Power-of-two capacity: 32,768 interleaved i16 samples = 16,384 stereo frames (~341 ms).
pub const RING_CAP: usize = 32_768;
const RING_MASK: usize = RING_CAP - 1;
/// Trim drift above ~80 ms @ 48 kHz stereo (7,680 interleaved i16 samples).
pub const RING_MAX_BACKLOG: usize = 7_680;

#[repr(align(128))]
struct PaddedAtomicUsize(AtomicUsize);

/// Wait-free SPSC ring buffer for interleaved stereo PCM16.
pub struct SpscPcmRing {
    buf: Box<[UnsafeCell<i16>]>,
    write_pos: PaddedAtomicUsize,
    read_pos: PaddedAtomicUsize,
}

unsafe impl Send for SpscPcmRing {}
unsafe impl Sync for SpscPcmRing {}

impl Default for SpscPcmRing {
    fn default() -> Self {
        Self::new()
    }
}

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

    /// Producer-only write of interleaved stereo PCM16 samples.
    pub fn push_interleaved(&self, samples: &[i16]) {
        let even = samples.len() & !1;
        if even == 0 {
            return;
        }
        let mut wr = self.write_pos.0.load(Ordering::Relaxed);
        let rd = self.read_pos.0.load(Ordering::Acquire);
        let used = wr.wrapping_sub(rd);
        let free = RING_CAP.saturating_sub(used) & !1;
        let slice = if even > RING_MAX_BACKLOG {
            // Incoming batch alone exceeds drift cap: keep only the newest tail.
            &samples[even - RING_MAX_BACKLOG..even]
        } else {
            &samples[..even]
        };
        let take = slice.len().min(free);
        for &s in &slice[..take] {
            unsafe {
                *self.buf[wr & RING_MASK].get() = s;
            }
            wr = wr.wrapping_add(1);
        }
        self.write_pos.0.store(wr, Ordering::Release);
    }

    /// Consumer-only pop of one stereo `(left, right)` sample pair with consumer-side drift trimming.
    #[inline]
    pub fn pop_stereo_pair(&self) -> (i16, i16) {
        let mut rd = self.read_pos.0.load(Ordering::Relaxed);
        let wr = self.write_pos.0.load(Ordering::Acquire);
        let mut avail = wr.wrapping_sub(rd);
        let mut trimmed = false;
        if avail > RING_MAX_BACKLOG {
            let drop_n = (avail - RING_MAX_BACKLOG / 2) & !1;
            rd = rd.wrapping_add(drop_n);
            avail = avail.wrapping_sub(drop_n);
            trimmed = drop_n > 0;
        }
        if avail < 2 {
            if trimmed {
                self.read_pos.0.store(rd, Ordering::Release);
            }
            return (0, 0);
        }
        let l = unsafe { *self.buf[rd & RING_MASK].get() };
        let r = unsafe { *self.buf[rd.wrapping_add(1) & RING_MASK].get() };
        self.read_pos.0.store(rd.wrapping_add(2), Ordering::Release);
        (l, r)
    }

    /// Consumer-only bulk pop into an interleaved stereo buffer (zero-filling on underrun)
    /// with consumer-side drift trimming.
    pub fn pop_into(&self, dst: &mut [i16]) {
        let mut rd = self.read_pos.0.load(Ordering::Relaxed);
        let wr = self.write_pos.0.load(Ordering::Acquire);
        let mut avail = wr.wrapping_sub(rd) & !1;
        let mut trimmed = false;
        if avail > RING_MAX_BACKLOG {
            let drop_n = (avail - RING_MAX_BACKLOG / 2) & !1;
            rd = rd.wrapping_add(drop_n);
            avail -= drop_n;
            trimmed = drop_n > 0;
        }
        let take = (dst.len() & !1).min(avail);
        for (i, slot) in dst.iter_mut().take(take).enumerate() {
            *slot = unsafe { *self.buf[rd.wrapping_add(i) & RING_MASK].get() };
        }
        for s in &mut dst[take..] {
            *s = 0;
        }
        if take > 0 || trimmed {
            self.read_pos.0.store(rd.wrapping_add(take), Ordering::Release);
        }
    }

    pub fn len(&self) -> usize {
        let wr = self.write_pos.0.load(Ordering::Acquire);
        let rd = self.read_pos.0.load(Ordering::Acquire);
        wr.wrapping_sub(rd)
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicBool;
    use std::sync::Arc;

    #[test]
    fn wraparound_drift_trim_and_bulk_pop() {
        let ring = SpscPcmRing::new();
        assert!(ring.is_empty());

        // Single oversized batch keeps only the newest RING_MAX_BACKLOG tail.
        let batch: Vec<i16> = (0..10_000i16).collect();
        ring.push_interleaved(&batch);
        assert!(ring.len() <= RING_MAX_BACKLOG);
        let first = ring.pop_stereo_pair();
        assert_eq!(first.0 + 1, first.1);

        // Drain via pop_into and verify trailing silence fill.
        let mut dst = vec![-1i16; RING_MAX_BACKLOG + 16];
        ring.pop_into(&mut dst);
        assert!(ring.is_empty());
        assert!(dst[RING_MAX_BACKLOG..].iter().all(|&s| s == 0));

        // Multi-batch backlog accumulates safely and consumer trims on pop.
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
    fn concurrent_producer_consumer_preserves_stereo_alignment() {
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
