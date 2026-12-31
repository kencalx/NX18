package org.nx18.ray

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.os.Looper
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.view.Surface
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean

object AndroidCodecProbe {
    fun hasHardwareDecoder(mime: String): Boolean {
        val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
        return list.codecInfos.any { info ->
            !info.isEncoder &&
                info.supportedTypes.any { it.equals(mime, ignoreCase = true) } &&
                (if (Build.VERSION.SDK_INT >= 29) info.isHardwareAccelerated else !info.name.contains("sw", ignoreCase = true))
        }
    }

    fun preferredCodec(): String = when {
        hasHardwareDecoder(MediaFormat.MIMETYPE_VIDEO_AV1) -> "av1"
        hasHardwareDecoder(MediaFormat.MIMETYPE_VIDEO_HEVC) -> "hevc"
        else -> "h264"
    }
}

class AndroidStreamPlayer(private val context: Context) : SensorEventListener {
    private val running = AtomicBoolean(false)
    private var videoThread: Thread? = null
    private var audioThread: Thread? = null
    private var inputThread: Thread? = null
    private val videoCodecLock = Any()
    private val opusCodecLock = Any()
    private var videoCodec: MediaCodec? = null
    private var opusCodec: MediaCodec? = null
    private var audioTrack: AudioTrack? = null
    private var currentCodecId = 0
    private var streamWidth = 1920
    private var streamHeight = 1080

    @Volatile var buttonsMask: Long = 0L
    @Volatile var lx: Int = 0
    @Volatile var ly: Int = 0
    @Volatile var rx: Int = 0
    @Volatile var ry: Int = 0
    @Volatile var touchFloats: FloatArray? = null
    @Volatile var latestStatsJson: String = "{}"
    @Volatile var latestDecodeMs: Float = 0f
    @Volatile var decodedFps: Int = 0

    private val sensorManager = context.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    @Volatile private var accelSnapshot: FloatArray? = null
    @Volatile private var gyroSnapshot: FloatArray? = null

    fun start(surface: Surface, width: Int, height: Int, codecName: String) {
        stop()
        running.set(true)

        sensorManager.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)?.let {
            sensorManager.registerListener(this, it, 5000)
        }
        sensorManager.getDefaultSensor(Sensor.TYPE_GYROSCOPE)?.let {
            sensorManager.registerListener(this, it, 5000)
        }

        val (codecId, mime) = when (codecName.lowercase()) {
            "av1" -> 3 to MediaFormat.MIMETYPE_VIDEO_AV1
            "hevc", "hevc10" -> 2 to MediaFormat.MIMETYPE_VIDEO_HEVC
            else -> 1 to MediaFormat.MIMETYPE_VIDEO_AVC
        }
        streamWidth = width.coerceAtLeast(16)
        streamHeight = height.coerceAtLeast(16)
        currentCodecId = codecId
        latestDecodeMs = 0f
        decodedFps = 0
        configureVideoDecoder(mime, streamWidth, streamHeight, surface)
        try { RayBridge.requestIdr() } catch (_: Throwable) {}
        val useNativeAudio = try { RayBridge.setNativeAudioActive(true) } catch (_: Throwable) { false }
        if (!useNativeAudio) {
            configureAudioOutput()
        }

        videoThread = Thread({ runVideoLoop(surface) }, "nx18-ray-vid").apply { start() }
        if (!useNativeAudio) {
            audioThread = Thread({ runAudioLoop() }, "nx18-ray-aud").apply { start() }
        }
        inputThread = Thread({ runInputAndHapticsLoop() }, "nx18-ray-inp").apply { start() }
    }

    private fun configureVideoDecoder(mime: String, width: Int, height: Int, surface: Surface) {
        synchronized(videoCodecLock) {
            try {
                videoCodec?.stop()
                videoCodec?.release()
            } catch (_: Exception) {}
            val fmt = MediaFormat.createVideoFormat(mime, width.coerceAtLeast(16), height.coerceAtLeast(16))
            if (Build.VERSION.SDK_INT >= 30) {
                fmt.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            fmt.setInteger(MediaFormat.KEY_PRIORITY, 0)
            fmt.setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt())
            // Vendor 0-frame-delay low-latency decode hints (ignored harmlessly if unsupported by SoC)
            fmt.setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
            fmt.setInteger("vendor.hisi-ext-low-latency-video-dec.video-scene-for-low-latency-req", 1)
            fmt.setInteger("vendor.rtc-ext-dec-low-latency.enable", 1)
            val mc = MediaCodec.createDecoderByType(mime)
            mc.configure(fmt, surface, null, 0)
            mc.start()
            videoCodec = mc
        }
        try {
            RayBridge.requestStreamIdr()
        } catch (_: Throwable) {}
    }

    private fun configureAudioOutput() {
        val minBuf = AudioTrack.getMinBufferSize(
            48_000,
            AudioFormat.CHANNEL_OUT_STEREO,
            AudioFormat.ENCODING_PCM_16BIT
        )
        val track = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_GAME)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                    .build()
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setSampleRate(48_000)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .build()
            )
            .setBufferSizeInBytes(maxOf(minBuf, 4800 * 4))
            .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
            .build()
        track.play()
        audioTrack = track

        try {
            val fmt = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, 48_000, 2)
            // Standard 19-byte OpusHead CSD-0 (48 kHz stereo)
            val opusHead = byteArrayOf(
                'O'.code.toByte(), 'p'.code.toByte(), 'u'.code.toByte(), 's'.code.toByte(),
                'H'.code.toByte(), 'e'.code.toByte(), 'a'.code.toByte(), 'd'.code.toByte(),
                1, 2, 0, 0,
                0x80.toByte(), 0xBB.toByte(), 0, 0,
                0, 0, 0
            )
            val zero8 = ByteArray(8)
            fmt.setByteBuffer("csd-0", ByteBuffer.wrap(opusHead))
            fmt.setByteBuffer("csd-1", ByteBuffer.wrap(zero8))
            fmt.setByteBuffer("csd-2", ByteBuffer.wrap(zero8))
            val dec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
            dec.configure(fmt, null, null, 0)
            dec.start()
            synchronized(opusCodecLock) {
                opusCodec = dec
            }
        } catch (_: Exception) {
            synchronized(opusCodecLock) {
                opusCodec = null
            }
        }
    }

    private fun runVideoLoop(surface: Surface) {
        val info = MediaCodec.BufferInfo()
        val ptsRing = LongArray(32) { Long.MIN_VALUE }
        val submitNsRing = LongArray(32)
        var ringCursor = 0
        var fpsWindowStartNs = System.nanoTime()
        var fpsCounter = 0

        while (running.get()) {
            val pkt = RayBridge.pollVideoFrame()
            var drainedAny = false
            var codecFault = false

            if (pkt != null && pkt.size > 6) {
                val codecId = pkt[0].toInt() and 0xFF
                val frameFlags = pkt[1].toInt() and 0xFF
                val ptsUs = ByteBuffer.wrap(pkt, 2, 4).order(ByteOrder.LITTLE_ENDIAN).int.toLong() and 0xFFFF_FFFFL
                if (codecId != currentCodecId && codecId in 1..3) {
                    currentCodecId = codecId
                    val mime = when (codecId) {
                        3 -> MediaFormat.MIMETYPE_VIDEO_AV1
                        2 -> MediaFormat.MIMETYPE_VIDEO_HEVC
                        else -> MediaFormat.MIMETYPE_VIDEO_AVC
                    }
                    try {
                        configureVideoDecoder(mime, streamWidth, streamHeight, surface)
                    } catch (_: Exception) {}
                }
                synchronized(videoCodecLock) {
                    val mc = videoCodec
                    if (mc != null && running.get()) {
                        try {
                            val important = frameFlags == 2 || frameFlags == 1
                            var inIdx = mc.dequeueInputBuffer(8_000)
                            if (inIdx < 0 && important) {
                                val deadline = System.nanoTime() + 50_000_000L
                                while (inIdx < 0 && running.get() && System.nanoTime() < deadline) {
                                    inIdx = mc.dequeueInputBuffer(8_000)
                                }
                            }
                            if (inIdx >= 0) {
                                val inBuf = mc.getInputBuffer(inIdx)
                                val payloadLen = pkt.size - 6
                                if (inBuf != null && payloadLen <= inBuf.capacity()) {
                                    inBuf.clear()
                                    inBuf.put(pkt, 6, payloadLen)
                                    val flags = when (frameFlags) {
                                        2 -> MediaCodec.BUFFER_FLAG_CODEC_CONFIG
                                        1 -> MediaCodec.BUFFER_FLAG_KEY_FRAME
                                        else -> 0
                                    }
                                    if (frameFlags != 2) {
                                        ptsRing[ringCursor] = ptsUs
                                        submitNsRing[ringCursor] = System.nanoTime()
                                        ringCursor = (ringCursor + 1) and 31
                                    }
                                    mc.queueInputBuffer(inIdx, 0, payloadLen, ptsUs, flags)
                                }
                            }
                        } catch (_: MediaCodec.CodecException) {
                            codecFault = true
                        } catch (_: Exception) {}
                    }
                }
            }

            // Unconditionally drain ready decoded output frames on every pass so
            // hardware-decoded frames render immediately without waiting for the next packet.
            synchronized(videoCodecLock) {
                val mc = videoCodec
                if (mc != null && running.get() && !codecFault) {
                    try {
                        var outIdx = mc.dequeueOutputBuffer(info, 0)
                        while (outIdx >= 0) {
                            drainedAny = true
                            val nowNs = System.nanoTime()
                            var decodeUs = 2_000L
                            val targetPts = info.presentationTimeUs
                            for (i in 0 until 32) {
                                if (ptsRing[i] == targetPts) {
                                    decodeUs = ((nowNs - submitNsRing[i]) / 1000L).coerceIn(100L, 200_000L)
                                    ptsRing[i] = Long.MIN_VALUE
                                    break
                                }
                            }
                            val decMs = decodeUs / 1000f
                            latestDecodeMs = if (latestDecodeMs <= 0.01f) decMs else latestDecodeMs * 0.8f + decMs * 0.2f
                            fpsCounter++
                            val elapsedNs = nowNs - fpsWindowStartNs
                            if (elapsedNs >= 1_000_000_000L) {
                                decodedFps = ((fpsCounter * 1_000_000_000L) / elapsedNs).toInt()
                                fpsCounter = 0
                                fpsWindowStartNs = nowNs
                            }
                            RayBridge.noteFrameDecoded(decodeUs)
                            mc.releaseOutputBuffer(outIdx, true)
                            outIdx = mc.dequeueOutputBuffer(info, 0)
                        }
                    } catch (_: MediaCodec.CodecException) {
                        codecFault = true
                    } catch (_: Exception) {}
                }
            }

            if (codecFault && running.get()) {
                val mime = when (currentCodecId) {
                    3 -> MediaFormat.MIMETYPE_VIDEO_AV1
                    2 -> MediaFormat.MIMETYPE_VIDEO_HEVC
                    else -> MediaFormat.MIMETYPE_VIDEO_AVC
                }
                try {
                    configureVideoDecoder(mime, streamWidth, streamHeight, surface)
                } catch (_: Exception) {}
            } else if (pkt == null && !drainedAny) {
                Thread.sleep(1)
            }
        }
    }

    private fun runAudioLoop() {
        val info = MediaCodec.BufferInfo()
        while (running.get()) {
            val pkt = RayBridge.pollAudioPacket()
            if (pkt != null && pkt.size > 5) {
                val isPcm = pkt[0].toInt() != 0
                val ptsUs = ByteBuffer.wrap(pkt, 1, 4).order(ByteOrder.LITTLE_ENDIAN).int.toLong() and 0xFFFF_FFFFL
                if (isPcm) {
                    audioTrack?.write(pkt, 5, pkt.size - 5)
                } else {
                    synchronized(opusCodecLock) {
                        val dec = opusCodec
                        if (dec != null && running.get()) {
                            try {
                                val inIdx = dec.dequeueInputBuffer(5_000)
                                if (inIdx >= 0) {
                                    val payloadLen = pkt.size - 5
                                    val inBuf = dec.getInputBuffer(inIdx)
                                    if (inBuf != null && payloadLen <= inBuf.capacity()) {
                                        inBuf.clear()
                                        inBuf.put(pkt, 5, payloadLen)
                                        dec.queueInputBuffer(inIdx, 0, payloadLen, ptsUs, 0)
                                    }
                                }
                                var outIdx = dec.dequeueOutputBuffer(info, 0)
                                while (outIdx >= 0) {
                                    val outBuf = dec.getOutputBuffer(outIdx)
                                    if (outBuf != null && info.size > 0) {
                                        val pcm = ByteArray(info.size)
                                        outBuf.position(info.offset)
                                        outBuf.get(pcm)
                                        audioTrack?.write(pcm, 0, pcm.size)
                                    }
                                    dec.releaseOutputBuffer(outIdx, false)
                                    outIdx = dec.dequeueOutputBuffer(info, 0)
                                }
                            } catch (_: Exception) {}
                        }
                    }
                }
            } else {
                Thread.sleep(3)
            }
        }
    }

    private fun runInputAndHapticsLoop() {
        var tick = 0
        while (running.get()) {
            val acc = accelSnapshot
            val gyr = gyroSnapshot
            val motion = if (acc != null || gyr != null) floatArrayOf(
                acc?.get(0) ?: 0f, acc?.get(1) ?: 0f, acc?.get(2) ?: 0f,
                gyr?.get(0) ?: 0f, gyr?.get(1) ?: 0f, gyr?.get(2) ?: 0f
            ) else null
            RayBridge.sendInputState(buttonsMask, lx, ly, rx, ry, motion, touchFloats)

            val hJson = RayBridge.pollHapticsJson()
            if (hJson != null) {
                playHaptics(hJson)
            }
            if (++tick % 30 == 0) {
                latestStatsJson = RayBridge.getStreamStatsJson()
            }
            Thread.sleep(16)
        }
    }

    private fun playHaptics(json: String) {
        try {
            val obj = JSONObject(json)
            val lowArr = obj.getJSONArray("amp_low")
            val highArr = obj.getJSONArray("amp_high")
            val amp = maxOf(
                lowArr.getDouble(0), lowArr.getDouble(1),
                highArr.getDouble(0), highArr.getDouble(1)
            ).toFloat()
            if (amp <= 0.05f) return
            val vAmp = (amp.coerceIn(0f, 1f) * 255f).toInt().coerceIn(1, 255)
            val vibrator: Vibrator? = if (Build.VERSION.SDK_INT >= 31) {
                (context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager)?.defaultVibrator
            } else {
                @Suppress("DEPRECATION")
                context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
            }
            vibrator?.vibrate(VibrationEffect.createOneShot(60, vAmp))
        } catch (_: Exception) {}
    }

    override fun onSensorChanged(event: SensorEvent) {
        when (event.sensor.type) {
            Sensor.TYPE_ACCELEROMETER -> {
                accelSnapshot = floatArrayOf(event.values[0], event.values[1], event.values[2])
            }
            Sensor.TYPE_GYROSCOPE -> {
                gyroSnapshot = floatArrayOf(event.values[0], event.values[1], event.values[2])
            }
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}

    fun stop() {
        try { RayBridge.setNativeAudioActive(false) } catch (_: Throwable) {}
        if (!running.getAndSet(false)) return
        sensorManager.unregisterListener(this)
        val vt = videoThread
        val at = audioThread
        val it = inputThread
        videoThread = null
        audioThread = null
        inputThread = null
        val track = audioTrack
        audioTrack = null
        val cleanup = Runnable {
            try {
                track?.pause()
                track?.flush()
                track?.stop()
            } catch (_: Exception) {}
            vt?.join(500)
            at?.join(500)
            it?.join(500)
            synchronized(videoCodecLock) {
                try { videoCodec?.stop(); videoCodec?.release() } catch (_: Exception) {}
                videoCodec = null
            }
            synchronized(opusCodecLock) {
                try { opusCodec?.stop(); opusCodec?.release() } catch (_: Exception) {}
                opusCodec = null
            }
            try { track?.release() } catch (_: Exception) {}
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            Thread(cleanup, "nx18-stream-stop").start()
        } else {
            cleanup.run()
        }
    }
}
