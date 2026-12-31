//! Low-latency Android NDK AAudio output via dynamic `dlopen("libaaudio.so")` +
//! wait-free 128-byte cache-padded SPSC ring + in-process Rust Opus decoding.
//! Compiles as a clean no-op stub on non-Android hosts so workspace `cargo test` passes everywhere.

#[cfg(target_os = "android")]
mod imp {
    use opus_decoder::OpusDecoder;
    use std::cell::UnsafeCell;
    use std::ffi::c_void;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::{Arc, Mutex};

    const SAMPLE_RATE: i32 = 48_000;
    const CHANNELS: i32 = 2;
    const AAUDIO_FORMAT_PCM_I16: i32 = 1;
    const AAUDIO_PERFORMANCE_MODE_LOW_LATENCY: i32 = 12;
    const AAUDIO_USAGE_GAME: i32 = 14;
    const AAUDIO_CALLBACK_RESULT_CONTINUE: i32 = 0;

    const RING_CAP: usize = 32_768;
    const RING_MASK: usize = RING_CAP - 1;
    const RING_MAX_BACKLOG: usize = 7_680; // ~80 ms @ 48 kHz stereo

    #[repr(align(128))]
    struct PaddedAtomic(AtomicUsize);

    struct SpscRing {
        buf: Box<[UnsafeCell<i16>]>,
        wr: PaddedAtomic,
        rd: PaddedAtomic,
    }
    unsafe impl Send for SpscRing {}
    unsafe impl Sync for SpscRing {}

    impl SpscRing {
        fn new() -> Self {
            let mut v = Vec::with_capacity(RING_CAP);
            for _ in 0..RING_CAP {
                v.push(UnsafeCell::new(0));
            }
            Self {
                buf: v.into_boxed_slice(),
                wr: PaddedAtomic(AtomicUsize::new(0)),
                rd: PaddedAtomic(AtomicUsize::new(0)),
            }
        }

        fn push(&self, samples: &[i16]) {
            let even = samples.len() & !1;
            if even == 0 {
                return;
            }
            let mut w = self.wr.0.load(Ordering::Relaxed);
            let r = self.rd.0.load(Ordering::Acquire);
            let mut used = w.wrapping_sub(r);
            let slice = if even >= RING_MAX_BACKLOG {
                let _ = self.rd.0.compare_exchange(
                    r,
                    w,
                    Ordering::AcqRel,
                    Ordering::Relaxed,
                );
                used = 0;
                &samples[even - RING_MAX_BACKLOG..even]
            } else {
                if used + even > RING_MAX_BACKLOG {
                    let adv = ((used + even).saturating_sub(RING_MAX_BACKLOG) & !1).min(used & !1);
                    let _ = self.rd.0.compare_exchange(
                        r,
                        r.wrapping_add(adv),
                        Ordering::AcqRel,
                        Ordering::Relaxed,
                    );
                    used = used.saturating_sub(adv);
                }
                &samples[..even]
            };
            let take = slice.len().min(RING_CAP.saturating_sub(used) & !1);
            for &s in &slice[..take] {
                unsafe {
                    *self.buf[w & RING_MASK].get() = s;
                }
                w = w.wrapping_add(1);
            }
            self.wr.0.store(w, Ordering::Release);
        }

        fn pop_into(&self, dst: &mut [i16]) {
            let r0 = self.rd.0.load(Ordering::Relaxed);
            let w = self.wr.0.load(Ordering::Acquire);
            let avail = w.wrapping_sub(r0) & !1;
            let take = (dst.len() & !1).min(avail);
            for i in 0..take {
                dst[i] = unsafe { *self.buf[r0.wrapping_add(i) & RING_MASK].get() };
            }
            for s in &mut dst[take..] {
                *s = 0;
            }
            if take > 0 {
                self.rd.0.store(r0.wrapping_add(take), Ordering::Release);
            }
        }
    }

    type DataCb = extern "C" fn(*mut c_void, *mut c_void, *mut c_void, i32) -> i32;
    type CreateBuilderFn = unsafe extern "C" fn(*mut *mut c_void) -> i32;
    type DeleteBuilderFn = unsafe extern "C" fn(*mut c_void) -> i32;
    type SetI32Fn = unsafe extern "C" fn(*mut c_void, i32);
    type SetDataCbFn = unsafe extern "C" fn(*mut c_void, DataCb, *mut c_void);
    type OpenStreamFn = unsafe extern "C" fn(*mut c_void, *mut *mut c_void) -> i32;
    type StreamOpFn = unsafe extern "C" fn(*mut c_void) -> i32;

    extern "C" fn aaudio_data_cb(
        _stream: *mut c_void,
        user_data: *mut c_void,
        audio_data: *mut c_void,
        num_frames: i32,
    ) -> i32 {
        if user_data.is_null() || audio_data.is_null() || num_frames <= 0 {
            return AAUDIO_CALLBACK_RESULT_CONTINUE;
        }
        unsafe {
            let ring = &*(user_data as *const SpscRing);
            let dst = std::slice::from_raw_parts_mut(audio_data as *mut i16, (num_frames as usize) * 2);
            ring.pop_into(dst);
        }
        AAUDIO_CALLBACK_RESULT_CONTINUE
    }

    pub struct NativeAAudio {
        stream: *mut c_void,
        ring: Arc<SpscRing>,
        opus: Mutex<Option<OpusDecoder>>,
        request_stop: StreamOpFn,
        close_stream: StreamOpFn,
        dl: *mut c_void,
        active: AtomicBool,
    }

    unsafe impl Send for NativeAAudio {}
    unsafe impl Sync for NativeAAudio {}

    impl NativeAAudio {
        pub fn start() -> Option<Self> {
            unsafe {
                let dl = libc::dlopen(c"libaaudio.so".as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL);
                if dl.is_null() {
                    return None;
                }
                macro_rules! sym {
                    ($name:literal, $ty:ty) => {{
                        let p = libc::dlsym(dl, $name.as_ptr());
                        if p.is_null() {
                            libc::dlclose(dl);
                            return None;
                        }
                        std::mem::transmute::<*mut c_void, $ty>(p)
                    }};
                }
                let create_builder = sym!(c"AAudio_createStreamBuilder", CreateBuilderFn);
                let delete_builder = sym!(c"AAudioStreamBuilder_delete", DeleteBuilderFn);
                let set_format = sym!(c"AAudioStreamBuilder_setFormat", SetI32Fn);
                let set_ch = sym!(c"AAudioStreamBuilder_setChannelCount", SetI32Fn);
                let set_rate = sym!(c"AAudioStreamBuilder_setSampleRate", SetI32Fn);
                let set_perf = sym!(c"AAudioStreamBuilder_setPerformanceMode", SetI32Fn);
                let set_usage = sym!(c"AAudioStreamBuilder_setUsage", SetI32Fn);
                let set_cb = sym!(c"AAudioStreamBuilder_setDataCallback", SetDataCbFn);
                let open_stream = sym!(c"AAudioStreamBuilder_openStream", OpenStreamFn);
                let request_start = sym!(c"AAudioStream_requestStart", StreamOpFn);
                let request_stop = sym!(c"AAudioStream_requestStop", StreamOpFn);
                let close_stream = sym!(c"AAudioStream_close", StreamOpFn);

                let mut builder: *mut c_void = std::ptr::null_mut();
                if create_builder(&mut builder) != 0 || builder.is_null() {
                    libc::dlclose(dl);
                    return None;
                }
                let ring = Arc::new(SpscRing::new());
                set_format(builder, AAUDIO_FORMAT_PCM_I16);
                set_ch(builder, CHANNELS);
                set_rate(builder, SAMPLE_RATE);
                set_perf(builder, AAUDIO_PERFORMANCE_MODE_LOW_LATENCY);
                set_usage(builder, AAUDIO_USAGE_GAME);
                set_cb(builder, aaudio_data_cb, Arc::as_ptr(&ring) as *mut c_void);

                let mut stream: *mut c_void = std::ptr::null_mut();
                let rc = open_stream(builder, &mut stream);
                delete_builder(builder);
                if rc != 0 || stream.is_null() {
                    libc::dlclose(dl);
                    return None;
                }
                if request_start(stream) != 0 {
                    close_stream(stream);
                    libc::dlclose(dl);
                    return None;
                }
                let opus = OpusDecoder::new(SAMPLE_RATE as u32, CHANNELS as usize).ok();
                Some(Self {
                    stream,
                    ring,
                    opus: Mutex::new(opus),
                    request_stop,
                    close_stream,
                    dl,
                    active: AtomicBool::new(true),
                })
            }
        }

        pub fn is_active(&self) -> bool {
            self.active.load(Ordering::Relaxed)
        }

        pub fn push_opus_or_pcm(&self, is_pcm: bool, data: &[u8]) {
            if is_pcm {
                let mut pcm = Vec::with_capacity(data.len() / 2);
                for ch in data.chunks_exact(2) {
                    pcm.push(i16::from_le_bytes([ch[0], ch[1]]));
                }
                self.ring.push(&pcm);
                return;
            }
            if let Ok(mut g) = self.opus.lock() {
                if let Some(dec) = g.as_mut() {
                    let mut pcm = [0i16; 5760 * 2];
                    if let Ok(frames) = dec.decode(data, &mut pcm, false) {
                        let total = (frames * 2).min(pcm.len());
                        self.ring.push(&pcm[..total]);
                    }
                }
            }
        }
    }

    impl Drop for NativeAAudio {
        fn drop(&mut self) {
            self.active.store(false, Ordering::Release);
            unsafe {
                (self.request_stop)(self.stream);
                (self.close_stream)(self.stream);
                libc::dlclose(self.dl);
            }
        }
    }
}

#[cfg(not(target_os = "android"))]
mod imp {
    pub struct NativeAAudio;
    impl NativeAAudio {
        pub fn start() -> Option<Self> {
            None
        }
        pub fn is_active(&self) -> bool {
            false
        }
        pub fn push_opus_or_pcm(&self, _is_pcm: bool, _data: &[u8]) {}
    }
}

pub use imp::NativeAAudio;
