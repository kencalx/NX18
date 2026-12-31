//! Low-latency Android NDK AAudio output via dynamic `dlopen("libaaudio.so")` +
//! wait-free 128-byte cache-padded SPSC ring + in-process Rust Opus decoding.
//! Compiles as a clean no-op stub on non-Android hosts so workspace `cargo test` passes everywhere.

#[cfg(target_os = "android")]
mod imp {
    use nx18_ray_core::pcm_ring::{SpscPcmRing, STREAM_CHANNELS, STREAM_SAMPLE_RATE};
    use opus_decoder::OpusDecoder;
    use std::ffi::c_void;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Mutex};

    const SAMPLE_RATE: i32 = STREAM_SAMPLE_RATE as i32;
    const CHANNELS: i32 = STREAM_CHANNELS as i32;
    const AAUDIO_FORMAT_PCM_I16: i32 = 1;
    const AAUDIO_PERFORMANCE_MODE_LOW_LATENCY: i32 = 12;
    const AAUDIO_USAGE_GAME: i32 = 14;
    const AAUDIO_CALLBACK_RESULT_CONTINUE: i32 = 0;

    type DataCb = extern "C" fn(*mut c_void, *mut c_void, *mut c_void, i32) -> i32;
    type ErrorCb = extern "C" fn(*mut c_void, *mut c_void, i32);
    type CreateBuilderFn = unsafe extern "C" fn(*mut *mut c_void) -> i32;
    type DeleteBuilderFn = unsafe extern "C" fn(*mut c_void) -> i32;
    type SetI32Fn = unsafe extern "C" fn(*mut c_void, i32);
    type SetDataCbFn = unsafe extern "C" fn(*mut c_void, DataCb, *mut c_void);
    type SetErrorCbFn = unsafe extern "C" fn(*mut c_void, ErrorCb, *mut c_void);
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
            let ring = &*(user_data as *const SpscPcmRing);
            let dst = std::slice::from_raw_parts_mut(audio_data as *mut i16, (num_frames as usize) * 2);
            ring.pop_into(dst);
        }
        AAUDIO_CALLBACK_RESULT_CONTINUE
    }

    extern "C" fn aaudio_error_cb(
        _stream: *mut c_void,
        user_data: *mut c_void,
        _error: i32,
    ) {
        if !user_data.is_null() {
            unsafe {
                let active = &*(user_data as *const AtomicBool);
                active.store(false, Ordering::Release);
            }
        }
    }

    pub struct NativeAAudio {
        stream: *mut c_void,
        _ring: Arc<SpscPcmRing>,
        ring_ref: Arc<SpscPcmRing>,
        opus: Mutex<OpusDecoder>,
        request_stop: StreamOpFn,
        close_stream: StreamOpFn,
        dl: *mut c_void,
        active: Arc<AtomicBool>,
    }

    unsafe impl Send for NativeAAudio {}
    unsafe impl Sync for NativeAAudio {}

    impl NativeAAudio {
        pub fn start() -> Option<Self> {
            // Require a working Opus decoder before claiming native AAudio output;
            // returning None lets AndroidStreamPlayer fall back to Kotlin AudioTrack + MediaCodec Opus.
            let opus = OpusDecoder::new(SAMPLE_RATE as u32, CHANNELS as usize).ok()?;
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
                let set_err_cb = sym!(c"AAudioStreamBuilder_setErrorCallback", SetErrorCbFn);
                let open_stream = sym!(c"AAudioStreamBuilder_openStream", OpenStreamFn);
                let request_start = sym!(c"AAudioStream_requestStart", StreamOpFn);
                let request_stop = sym!(c"AAudioStream_requestStop", StreamOpFn);
                let close_stream = sym!(c"AAudioStream_close", StreamOpFn);

                let mut builder: *mut c_void = std::ptr::null_mut();
                if create_builder(&mut builder) != 0 || builder.is_null() {
                    libc::dlclose(dl);
                    return None;
                }
                let ring = Arc::new(SpscPcmRing::new());
                let active = Arc::new(AtomicBool::new(true));
                set_format(builder, AAUDIO_FORMAT_PCM_I16);
                set_ch(builder, CHANNELS);
                set_rate(builder, SAMPLE_RATE);
                set_perf(builder, AAUDIO_PERFORMANCE_MODE_LOW_LATENCY);
                set_usage(builder, AAUDIO_USAGE_GAME);
                set_cb(builder, aaudio_data_cb, Arc::as_ptr(&ring) as *mut c_void);
                set_err_cb(builder, aaudio_error_cb, Arc::as_ptr(&active) as *mut c_void);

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
                Some(Self {
                    stream,
                    ring_ref: Arc::clone(&ring),
                    _ring: ring,
                    opus: Mutex::new(opus),
                    request_stop,
                    close_stream,
                    dl,
                    active,
                })
            }
        }

        pub fn is_active(&self) -> bool {
            self.active.load(Ordering::Acquire)
        }

        pub fn push_opus_or_pcm(&self, is_pcm: bool, data: &[u8]) {
            if is_pcm {
                let mut pcm = Vec::with_capacity(data.len() / 2);
                for ch in data.chunks_exact(2) {
                    pcm.push(i16::from_le_bytes([ch[0], ch[1]]));
                }
                self.ring_ref.push_interleaved(&pcm);
                return;
            }
            if let Ok(mut dec) = self.opus.lock() {
                let mut pcm = [0i16; 5760 * 2];
                if let Ok(frames) = dec.decode(data, &mut pcm, false) {
                    let total = (frames * 2).min(pcm.len());
                    self.ring_ref.push_interleaved(&pcm[..total]);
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
