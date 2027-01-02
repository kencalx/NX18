package org.nx18.ray

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.hardware.display.DisplayManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.PerformanceHintManager
import android.os.PowerManager
import android.os.Process
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.util.Log
import android.view.Choreographer
import android.view.Display
import android.view.Surface
import androidx.annotation.RequiresApi
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.ArrayDeque
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

object AndroidCodecProbe {
    fun hasHardwareDecoder(mime: String): Boolean {
        val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
        return list.codecInfos.any { info ->
            !info.isEncoder &&
                info.supportedTypes.any { it.equals(mime, ignoreCase = true) } &&
                (if (Build.VERSION.SDK_INT >= 29) info.isHardwareAccelerated else !info.name.contains("sw", ignoreCase = true))
        }
    }

    private fun hasHardwareMain10(mime: String, profiles: IntArray): Boolean {
        val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
        return list.codecInfos.any { info ->
            if (info.isEncoder) return@any false
            val isHw = if (Build.VERSION.SDK_INT >= 29) {
                info.isHardwareAccelerated
            } else {
                !info.name.contains("sw", ignoreCase = true)
            }
            if (!isHw) return@any false
            val matchedType = info.supportedTypes.firstOrNull { it.equals(mime, ignoreCase = true) }
                ?: return@any false
            val caps = try {
                info.getCapabilitiesForType(matchedType)
            } catch (_: Exception) {
                return@any false
            }
            caps.profileLevels.any { pl -> profiles.any { it == pl.profile } }
        }
    }

    fun supportsHdr10(context: Context): Boolean {
        val dm = context.getSystemService(Context.DISPLAY_SERVICE) as? DisplayManager ?: return false
        val display = dm.getDisplay(Display.DEFAULT_DISPLAY) ?: return false
        val hdrTypes = display.hdrCapabilities?.supportedHdrTypes ?: return false
        if (!hdrTypes.contains(Display.HdrCapabilities.HDR_TYPE_HDR10)) return false

        val hevcProfiles = intArrayOf(
            MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10,
            MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10,
            MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10Plus
        )
        val av1Profiles = intArrayOf(
            MediaCodecInfo.CodecProfileLevel.AV1ProfileMain10,
            MediaCodecInfo.CodecProfileLevel.AV1ProfileMain10HDR10
        )
        return hasHardwareMain10(MediaFormat.MIMETYPE_VIDEO_HEVC, hevcProfiles) ||
            hasHardwareMain10(MediaFormat.MIMETYPE_VIDEO_AV1, av1Profiles)
    }

    fun preferredCodec(): String = when {
        hasHardwareDecoder(MediaFormat.MIMETYPE_VIDEO_AV1) -> "av1"
        hasHardwareDecoder(MediaFormat.MIMETYPE_VIDEO_HEVC) -> "hevc"
        else -> "h264"
    }
}

class AndroidStreamPlayer(private val context: Context) : SensorEventListener {
    private class PacketSlot(
        var codecId: Int = 0,
        var flagsKind: Int = 0, // 0 = delta, 1 = keyframe, 2 = CSD
        var is10Bit: Boolean = false,
        var isHdr: Boolean = false,
        var ptsUs: Long = 0L,
        var len: Int = 0,
        var cpuWorkNs: Long = 0L,
        var data: ByteArray = ByteArray(16384)
    ) {
        fun ensureCapacity(needed: Int) {
            if (data.size < needed) {
                var cap = data.size.coerceAtLeast(16384)
                while (cap < needed) cap *= 2
                data = ByteArray(cap)
            }
        }
    }

    private class DecodedSlot(
        val codecGen: Int,
        val index: Int,
        val ptsUs: Long
    )

    private class DecoderAttempt(
        val label: String,
        val useHdr: Boolean,
        val lowLatency: Boolean,
        val codecName: String? = null
    )

    @RequiresApi(Build.VERSION_CODES.S)
    private object AdpfApi31 {
        fun createSession(context: Context, tids: IntArray, targetWorkDurationNs: Long): Any? {
            val mgr = context.getSystemService(PerformanceHintManager::class.java) ?: return null
            return mgr.createHintSession(tids, targetWorkDurationNs)
        }

        fun reportActualWorkDuration(session: Any, workNs: Long) {
            (session as? PerformanceHintManager.Session)?.reportActualWorkDuration(workNs)
        }

        fun updateTargetWorkDuration(session: Any, targetNs: Long) {
            (session as? PerformanceHintManager.Session)?.updateTargetWorkDuration(targetNs)
        }

        fun closeSession(session: Any) {
            (session as? PerformanceHintManager.Session)?.close()
        }
    }

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    private object AdpfApi34 {
        fun setThreads(session: Any, tids: IntArray) {
            (session as? PerformanceHintManager.Session)?.setThreads(tids)
        }
    }

    private val running = AtomicBoolean(false)
    private val sessionGenCounter = AtomicLong(0L)
    @Volatile private var activeSessionGen: Long = 0L
    private val cleanupLock = Any()
    private var pendingCleanupThread: Thread? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    private fun isSessionActive(gen: Long): Boolean = running.get() && activeSessionGen == gen

    private var videoRxThread: Thread? = null
    private var codecThread: HandlerThread? = null
    private var codecHandler: Handler? = null
    private var audioThread: Thread? = null
    private var inputThread: Thread? = null

    private var wifiLock: WifiManager.WifiLock? = null
    @Volatile private var activeSurface: Surface? = null

    // ADPF PerformanceHintManager session (API 31+, isolated behind AdpfApi31/AdpfApi34) & thermal headroom (API 30+)
    private val adpfLock = Any()
    private var adpfSession: Any? = null
    private var adpfTargetNs: Long = 0L
    private val adpfTids = LinkedHashSet<Int>(4)
    private var lastThermalPollMs = 0L

    private val videoCodecLock = Any()
    private val opusCodecLock = Any()
    private val audioTrackLock = Any()
    private val pacerLock = Any()
    private val fpsLock = Any()
    private val padLock = Any()
    private val padMasks = LongArray(4) // 0 = physical keys, 1 = physical axes/hat/triggers, 2 = virtual overlay, 3 = companion deck / turbo / shake

    private var videoCodec: MediaCodec? = null
    private var videoCodecSessionGen: Long = 0L
    private var opusCodec: MediaCodec? = null
    private var opusCodecSessionGen: Long = 0L
    private var audioTrack: AudioTrack? = null
    private var audioTrackSessionGen: Long = 0L

    private var currentCodecId = 0
    // Packet-signaled HDR flag vs actual configured MediaCodec HDR mode (plus per-codec/resolution
    // fallback latch so an unconsumed HDR CSD never loops reconfigure after HDR -> SDR fallback).
    private var signaledStreamHdr = false
    private var configuredDecoderHdr = false
    private var hdrFallbackToSdr = false
    private var allowHdr = false
    @Volatile private var streamWidth = 1920
    @Volatile private var streamHeight = 1080
    @Volatile private var streamFps = 60

    // Protected by pacerLock
    private var pacerSessionGen: Long = 0L
    private val freeSlots = ArrayDeque<PacketSlot>(48)
    private val compressedQueue = ArrayDeque<PacketSlot>(48)
    private val availableInputs = ArrayDeque<Int>(16)
    private val decodedRing = ArrayDeque<DecodedSlot>(8)
    private var activeCodecGen = 0
    private var inFlightDecodes = 0
    private var lastSubmitNs = 0L
    private var drainScheduled = false
    private var lastCsdSlot: PacketSlot? = null

    // Adaptive jitter pacer state (protected by pacerLock)
    private var targetDepth = INITIAL_TARGET_DEPTH
    private var isPrimed = false
    private var firstArrivalNs = 0L
    private var nextDueNs = 0L
    private var underrunsInWindow = 0
    private var cleanWindows = 0
    private var lastAdaptNs = 0L
    private var latestJitterMs = 0f

    // 64-sample sliding P95 arrival-jitter ring (protected by pacerLock; zero hot-path allocs)
    private val arrivalJitterRing = FloatArray(JITTER_WINDOW)
    private val p95Scratch = FloatArray(JITTER_WINDOW)
    private var arrivalJitterCount = 0
    private var arrivalJitterCursor = 0
    private var lastDecodedArrivalNs = 0L

    // Decode latency & CPU work rings (protected by pacerLock)
    private val ptsRing = LongArray(64) { Long.MIN_VALUE }
    private val submitNsRing = LongArray(64)
    private val cpuWorkNsRing = LongArray(64)
    private var ringCursor = 0

    // Presented FPS tracking (protected by fpsLock)
    private var fpsWindowStartNs = 0L
    private var fpsCounter = 0

    @Volatile var buttonsMask: Long = 0L
    @Volatile var lx: Int = 0
    @Volatile var ly: Int = 0
    @Volatile var rx: Int = 0
    @Volatile var ry: Int = 0
    @Volatile var touchFloats: FloatArray? = null
    @Volatile var motionEnabled: Boolean = true

    private fun recomputeButtonsLocked(): Long =
        padMasks[0] or padMasks[1] or padMasks[2] or padMasks[3]

    fun updatePhysicalKey(bit: Long, down: Boolean): Long {
        synchronized(padLock) {
            padMasks[0] = if (down) padMasks[0] or bit else padMasks[0] and bit.inv()
            buttonsMask = recomputeButtonsLocked()
            return padMasks[0]
        }
    }

    fun clearPhysicalKeyBits(bits: Long) {
        synchronized(padLock) {
            padMasks[0] = padMasks[0] and bits.inv()
            buttonsMask = recomputeButtonsLocked()
        }
    }

    fun updatePhysicalMotion(newLx: Int, newLy: Int, newRx: Int, newRy: Int, motionMask: Long) {
        lx = newLx
        ly = newLy
        rx = newRx
        ry = newRy
        synchronized(padLock) {
            padMasks[1] = motionMask
            buttonsMask = recomputeButtonsLocked()
        }
    }

    fun updateOverlayButton(bit: Long, down: Boolean) {
        synchronized(padLock) {
            padMasks[2] = if (down) padMasks[2] or bit else padMasks[2] and bit.inv()
            buttonsMask = recomputeButtonsLocked()
        }
    }

    fun updateCompanionButton(bit: Long, down: Boolean) {
        synchronized(padLock) {
            padMasks[3] = if (down) padMasks[3] or bit else padMasks[3] and bit.inv()
            buttonsMask = recomputeButtonsLocked()
        }
    }

    fun clearCompanionButtons() {
        synchronized(padLock) {
            padMasks[3] = 0L
            buttonsMask = recomputeButtonsLocked()
        }
    }

    fun requestKeyframe() {
        try {
            RayBridge.requestStreamIdr()
        } catch (_: Throwable) {}
    }

    fun stopIfSurface(surface: Surface) {
        if (activeSurface === surface) {
            stop()
        }
    }
    @Volatile var latestStatsJson: String = "{}"
    @Volatile var codecError: String? = null
    @Volatile var onHdrStateChanged: ((Boolean) -> Unit)? = null
    @Volatile var latestDecodeMs: Float = 0f
    @Volatile var decodedFps: Int = 0
    @Volatile var queueDepth: Int = 0
    @Volatile var targetQueueDepth: Int = INITIAL_TARGET_DEPTH
    @Volatile var thermalHeadroom: Float = 0f

    private val sensorManager = context.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    @Volatile private var accelSnapshot: FloatArray? = null
    @Volatile private var gyroSnapshot: FloatArray? = null

    private val drainRunnable = Runnable { drainCodecInputs() }

    private val frameCallback = object : Choreographer.FrameCallback {
        override fun doFrame(frameTimeNanos: Long) {
            if (!running.get()) return
            onVsyncTick(frameTimeNanos)
            if (running.get()) {
                Choreographer.getInstance().postFrameCallback(this)
            }
        }
    }

    fun start(
        surface: Surface,
        width: Int,
        height: Int,
        codecName: String,
        fps: Int = 60,
        allowHdr: Boolean = false,
        initialStreamHdr: Boolean = false
    ) {
        stopInternal(runInline = true)
        val myGen = sessionGenCounter.incrementAndGet()
        activeSessionGen = myGen
        running.set(true)

        activeSurface = surface
        streamWidth = width.coerceAtLeast(16)
        streamHeight = height.coerceAtLeast(16)
        streamFps = fps.coerceIn(30, 120)
        this.allowHdr = allowHdr
        signaledStreamHdr = initialStreamHdr
        configuredDecoderHdr = initialStreamHdr
        hdrFallbackToSdr = false

        latestDecodeMs = 0f
        codecError = null
        decodedFps = 0
        queueDepth = 0
        targetQueueDepth = INITIAL_TARGET_DEPTH
        thermalHeadroom = 0f
        lastThermalPollMs = 0L
        synchronized(adpfLock) {
            adpfTids.clear()
            adpfTargetNs = 0L
        }
        synchronized(padLock) {
            padMasks.fill(0L)
            buttonsMask = 0L
        }
        lx = 0
        ly = 0
        rx = 0
        ry = 0
        touchFloats = null

        synchronized(pacerLock) {
            pacerSessionGen = myGen
            freeSlots.clear()
            compressedQueue.clear()
            availableInputs.clear()
            decodedRing.clear()
            lastCsdSlot = null
            inFlightDecodes = 0
            lastSubmitNs = 0L
            drainScheduled = false
            targetDepth = INITIAL_TARGET_DEPTH
            isPrimed = false
            firstArrivalNs = 0L
            nextDueNs = 0L
            underrunsInWindow = 0
            cleanWindows = 0
            lastAdaptNs = System.nanoTime()
            latestJitterMs = 0f
            arrivalJitterRing.fill(0f)
            arrivalJitterCount = 0
            arrivalJitterCursor = 0
            lastDecodedArrivalNs = 0L
            ptsRing.fill(Long.MIN_VALUE)
            cpuWorkNsRing.fill(0L)
            ringCursor = 0
            for (i in 0 until 48) {
                freeSlots.addLast(PacketSlot())
            }
        }

        // Acquire low-latency Wi-Fi lock to prevent ~80-100ms power-save / scan spikes
        try {
            val wm = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            if (wm != null) {
                val lock = wm.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "nx18:ray-stream").apply {
                    setReferenceCounted(false)
                    acquire()
                }
                wifiLock = lock
            }
        } catch (_: Exception) {}

        if (Build.VERSION.SDK_INT >= 30) {
            try {
                surface.setFrameRate(streamFps.toFloat(), Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE)
            } catch (_: Exception) {}
        }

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
        currentCodecId = codecId

        val ct = HandlerThread("nx18-ray-codec", Process.THREAD_PRIORITY_URGENT_DISPLAY).apply { start() }
        val ch = Handler(ct.looper)
        codecThread = ct
        codecHandler = ch
        ch.post {
            if (!isSessionActive(myGen)) return@post
            registerAdpfTid(Process.myTid(), myGen)
            val initHdr = synchronized(pacerLock) { signaledStreamHdr && !hdrFallbackToSdr }
            configureVideoDecoderOnCodecThread(mime, streamWidth, streamHeight, surface, initHdr, myGen)
        }

        try { RayBridge.requestStreamIdr() } catch (_: Throwable) {}
        val useNativeAudio = try { RayBridge.setNativeAudioActive(true) } catch (_: Throwable) { false }
        if (!useNativeAudio) {
            configureAudioOutput(myGen)
        }

        synchronized(fpsLock) {
            fpsWindowStartNs = System.nanoTime()
            fpsCounter = 0
        }
        mainHandler.post {
            if (isSessionActive(myGen)) {
                Choreographer.getInstance().removeFrameCallback(frameCallback)
                Choreographer.getInstance().postFrameCallback(frameCallback)
            }
        }

        videoRxThread = Thread({ runVideoRxLoop(myGen) }, "nx18-ray-vid-rx").apply { start() }
        if (!useNativeAudio) {
            audioThread = Thread({ runAudioLoop(myGen) }, "nx18-ray-aud").apply { start() }
        }
        inputThread = Thread({ runInputAndHapticsLoop(myGen) }, "nx18-ray-inp").apply { start() }
    }

    private fun mimeForCodecId(codecId: Int): String = when (codecId) {
        3 -> MediaFormat.MIMETYPE_VIDEO_AV1
        2 -> MediaFormat.MIMETYPE_VIDEO_HEVC
        else -> MediaFormat.MIMETYPE_VIDEO_AVC
    }

    private fun requeueCachedCsdLocked(sessionGen: Long) {
        if (!isSessionActive(sessionGen)) return
        val csd = lastCsdSlot ?: return
        val next = compressedQueue.peekFirst()
        if (csd.codecId == currentCodecId && (next == null || next.flagsKind != 2)) {
            val copy = if (freeSlots.isNotEmpty()) freeSlots.removeFirst() else PacketSlot()
            copy.codecId = csd.codecId
            copy.flagsKind = 2
            copy.is10Bit = csd.is10Bit
            copy.isHdr = csd.isHdr
            copy.ptsUs = 0L
            copy.len = csd.len
            copy.cpuWorkNs = 0L
            copy.ensureCapacity(csd.len)
            System.arraycopy(csd.data, 0, copy.data, 0, csd.len)
            compressedQueue.addFirst(copy)
        }
    }

    private fun configureVideoDecoderOnCodecThread(
        mime: String,
        width: Int,
        height: Int,
        surface: Surface,
        streamIsHdr: Boolean,
        sessionGen: Long
    ) {
        if (!isSessionActive(sessionGen)) return
        val ch = codecHandler ?: return
        val newGen: Int
        synchronized(pacerLock) {
            if (!isSessionActive(sessionGen)) return
            activeCodecGen++
            newGen = activeCodecGen
            availableInputs.clear()
            decodedRing.clear()
            inFlightDecodes = 0
            lastSubmitNs = 0L
            ptsRing.fill(Long.MIN_VALUE)
            cpuWorkNsRing.fill(0L)
        }
        synchronized(videoCodecLock) {
            if (!isSessionActive(sessionGen)) return
            try {
                videoCodec?.stop()
                videoCodec?.release()
            } catch (_: Exception) {}
            videoCodec = null
            videoCodecSessionGen = 0L
            if (!isSessionActive(sessionGen)) return
            val callback = object : MediaCodec.Callback() {
                override fun onInputBufferAvailable(codec: MediaCodec, index: Int) {
                    if (!isSessionActive(sessionGen)) return
                    val isCurrent = synchronized(pacerLock) {
                        if (!isSessionActive(sessionGen) || newGen != activeCodecGen) return@synchronized false
                        availableInputs.addLast(index)
                        true
                    }
                    if (isCurrent) {
                        drainCodecInputs()
                    }
                }

                override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
                    val cbStartNs = System.nanoTime()
                    if (!isSessionActive(sessionGen)) {
                        try { codec.releaseOutputBuffer(index, false) } catch (_: Exception) {}
                        return
                    }
                    if ((info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) {
                        try { codec.releaseOutputBuffer(index, false) } catch (_: Exception) {}
                        return
                    }
                    val nowNs = System.nanoTime()
                    var decodeUs = 2_000L
                    var frameCpuWorkNs = 0L
                    synchronized(pacerLock) {
                        if (!isSessionActive(sessionGen) || newGen != activeCodecGen) {
                            try { codec.releaseOutputBuffer(index, false) } catch (_: Exception) {}
                            return
                        }
                        if (inFlightDecodes > 0) inFlightDecodes--
                        val targetPts = info.presentationTimeUs
                        for (i in 0 until 64) {
                            if (ptsRing[i] == targetPts) {
                                decodeUs = ((nowNs - submitNsRing[i]) / 1000L).coerceIn(100L, 200_000L)
                                frameCpuWorkNs = cpuWorkNsRing[i]
                                ptsRing[i] = Long.MIN_VALUE
                                cpuWorkNsRing[i] = 0L
                                break
                            }
                        }
                        val decMs = decodeUs / 1000f
                        latestDecodeMs = if (latestDecodeMs <= 0.01f) decMs else latestDecodeMs * 0.8f + decMs * 0.2f
                        if (lastDecodedArrivalNs > 0L) {
                            val dtMs = (nowNs - lastDecodedArrivalNs) / 1_000_000f
                            val expectedMs = 1000f / streamFps.coerceIn(30, 120)
                            val devMs = kotlin.math.abs(dtMs - expectedMs).coerceAtMost(250f)
                            arrivalJitterRing[arrivalJitterCursor] = devMs
                            arrivalJitterCursor = (arrivalJitterCursor + 1) % JITTER_WINDOW
                            if (arrivalJitterCount < JITTER_WINDOW) arrivalJitterCount++
                        }
                        lastDecodedArrivalNs = nowNs
                        if (decodedRing.isEmpty() && !isPrimed && firstArrivalNs == 0L) {
                            firstArrivalNs = nowNs
                        }
                        decodedRing.addLast(DecodedSlot(newGen, index, targetPts))
                        while (decodedRing.size > 6) {
                            val drop = decodedRing.removeFirst()
                            try { codec.releaseOutputBuffer(drop.index, false) } catch (_: Exception) {}
                        }
                        queueDepth = decodedRing.size + compressedQueue.size
                    }
                    RayBridge.noteFrameDecoded(decodeUs)
                    val totalCpuWorkNs = frameCpuWorkNs + (System.nanoTime() - cbStartNs).coerceAtLeast(0L)
                    reportAdpfWorkDurationNs(totalCpuWorkNs, sessionGen)
                }

                override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
                    Log.e(TAG, "MediaCodec error for $mime: ${e.diagnosticInfo}", e)
                    if (!isSessionActive(sessionGen)) return
                    val recoverParams = synchronized(pacerLock) {
                        if (isSessionActive(sessionGen) && newGen == activeCodecGen) {
                            mimeForCodecId(currentCodecId) to (signaledStreamHdr && !hdrFallbackToSdr)
                        } else {
                            null
                        }
                    }
                    if (recoverParams != null) {
                        val surf = activeSurface ?: return
                        configureVideoDecoderOnCodecThread(
                            recoverParams.first,
                            streamWidth,
                            streamHeight,
                            surf,
                            recoverParams.second,
                            sessionGen
                        )
                        synchronized(pacerLock) {
                            requeueCachedCsdLocked(sessionGen)
                        }
                    }
                }

                override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {}
            }

            fun buildFormat(useHdr: Boolean, useLowLatencyHints: Boolean): MediaFormat {
                val fmt = MediaFormat.createVideoFormat(mime, width.coerceAtLeast(16), height.coerceAtLeast(16))
                if (useLowLatencyHints) {
                    if (Build.VERSION.SDK_INT >= 30) {
                        fmt.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                    }
                    fmt.setInteger(MediaFormat.KEY_PRIORITY, 0)
                    fmt.setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt())
                    // Vendor 0-frame-delay low-latency decode hints (ignored harmlessly if unsupported by SoC)
                    fmt.setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
                    fmt.setInteger("vendor.hisi-ext-low-latency-video-dec.video-scene-for-low-latency-req", 1)
                    fmt.setInteger("vendor.rtc-ext-dec-low-latency.enable", 1)
                    fmt.setInteger("vendor.mtk.ext.video.decoder.lowlatency", 1)
                }
                if (useHdr) {
                    fmt.setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT2020)
                    fmt.setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_ST2084)
                    fmt.setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
                    if (!allowHdr && Build.VERSION.SDK_INT >= 31) {
                        fmt.setInteger(MediaFormat.KEY_COLOR_TRANSFER_REQUEST, MediaFormat.COLOR_TRANSFER_SDR_VIDEO)
                    }
                } else {
                    fmt.setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT709)
                    fmt.setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_SDR_VIDEO)
                    fmt.setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
                }
                return fmt
            }

            fun findSoftwareDecoderName(): String? {
                val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
                return list.codecInfos.firstOrNull { info ->
                    if (info.isEncoder) return@firstOrNull false
                    if (!info.supportedTypes.any { it.equals(mime, ignoreCase = true) }) return@firstOrNull false
                    if (Build.VERSION.SDK_INT >= 29) info.isSoftwareOnly
                    else info.name.contains("sw", ignoreCase = true) || info.name.contains("google", ignoreCase = true)
                }?.name
            }

            val tryHdr = synchronized(pacerLock) { streamIsHdr && !hdrFallbackToSdr }
            val attempts = mutableListOf<DecoderAttempt>()
            if (tryHdr) {
                attempts.add(DecoderAttempt("hdr+ll", true, true))
                attempts.add(DecoderAttempt("hdr", true, false))
            }
            attempts.add(DecoderAttempt("sdr+ll", false, true))
            attempts.add(DecoderAttempt("sdr", false, false))
            findSoftwareDecoderName()?.let { swName ->
                attempts.add(DecoderAttempt("sw:$swName", false, false, swName))
            }

            var lastErr: Exception? = null
            var started = false
            for (attempt in attempts) {
                var mc: MediaCodec? = null
                try {
                    mc = if (attempt.codecName != null) {
                        MediaCodec.createByCodecName(attempt.codecName)
                    } else {
                        MediaCodec.createDecoderByType(mime)
                    }
                    mc.setCallback(callback, ch)
                    mc.configure(buildFormat(attempt.useHdr, attempt.lowLatency), surface, null, 0)
                    mc.start()
                    videoCodec = mc
                    videoCodecSessionGen = sessionGen
                    val hdrChanged = synchronized(pacerLock) {
                        val changed = configuredDecoderHdr != attempt.useHdr
                        configuredDecoderHdr = attempt.useHdr
                        if (streamIsHdr && !attempt.useHdr) {
                            hdrFallbackToSdr = true
                        } else if (!streamIsHdr) {
                            hdrFallbackToSdr = false
                        }
                        changed
                    }
                    codecError = null
                    started = true
                    if (hdrChanged) {
                        onHdrStateChanged?.invoke(attempt.useHdr)
                    }
                    if (attempt.label != attempts.first().label) {
                        Log.w(TAG, "Video decoder $mime (${width}x${height}) fell back to ${attempt.label}")
                    }
                    break
                } catch (e: Exception) {
                    lastErr = e
                    Log.w(TAG, "Decoder $mime (${width}x${height}) attempt '${attempt.label}' failed: ${e.message}")
                    try { mc?.release() } catch (_: Exception) {}
                }
            }

            if (!started) {
                val detail = lastErr?.message?.takeIf { it.isNotBlank() } ?: (lastErr?.javaClass?.simpleName ?: "unknown error")
                val msg = "Video decoder failed for $mime (${width}x${height}): $detail"
                Log.e(TAG, msg, lastErr)
                codecError = msg
                return
            }
        }
        try {
            RayBridge.requestStreamIdr()
        } catch (_: Throwable) {}
    }

    private fun registerAdpfTid(tid: Int, gen: Long) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S || tid <= 0 || !isSessionActive(gen)) return
        synchronized(adpfLock) {
            if (!isSessionActive(gen) || !adpfTids.add(tid)) return
            val tids = adpfTids.toIntArray()
            val targetNs = 1_000_000_000L / streamFps.coerceIn(30, 120)
            try {
                val existing = adpfSession
                if (existing != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    AdpfApi34.setThreads(existing, tids)
                    if (adpfTargetNs != targetNs) {
                        AdpfApi31.updateTargetWorkDuration(existing, targetNs)
                        adpfTargetNs = targetNs
                    }
                    return
                }
                if (existing != null) {
                    AdpfApi31.closeSession(existing)
                }
                adpfSession = null
                adpfTargetNs = 0L
                val created = AdpfApi31.createSession(context, tids, targetNs)
                if (created != null) {
                    adpfSession = created
                    adpfTargetNs = targetNs
                }
            } catch (_: Throwable) {}
        }
    }

    private fun updateStreamFps(newFps: Int, gen: Long) {
        val clamped = newFps.coerceIn(30, 120)
        if (!isSessionActive(gen) || clamped == streamFps) return
        streamFps = clamped
        val targetNs = 1_000_000_000L / clamped
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            synchronized(adpfLock) {
                if (isSessionActive(gen) && adpfTargetNs != targetNs) {
                    adpfTargetNs = targetNs
                    val session = adpfSession
                    if (session != null) {
                        try {
                            AdpfApi31.updateTargetWorkDuration(session, targetNs)
                        } catch (_: Throwable) {}
                    }
                }
            }
        }
        val surf = activeSurface
        if (surf != null && Build.VERSION.SDK_INT >= 30) {
            try {
                surf.setFrameRate(clamped.toFloat(), Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE)
            } catch (_: Exception) {}
        }
    }

    private fun reportAdpfWorkDurationNs(workNs: Long, gen: Long) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S || !isSessionActive(gen)) return
        val clamped = workNs.coerceIn(10_000L, 100_000_000L)
        synchronized(adpfLock) {
            if (!isSessionActive(gen)) return
            val session = adpfSession ?: return
            try {
                AdpfApi31.reportActualWorkDuration(session, clamped)
            } catch (_: Throwable) {}
        }
    }

    private fun closeAdpfSession() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
        synchronized(adpfLock) {
            val session = adpfSession
            adpfSession = null
            adpfTargetNs = 0L
            adpfTids.clear()
            if (session != null) {
                try {
                    AdpfApi31.closeSession(session)
                } catch (_: Throwable) {}
            }
        }
    }

    private fun runVideoRxLoop(sessionGen: Long) {
        try {
            Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY)
        } catch (_: Throwable) {}
        registerAdpfTid(Process.myTid(), sessionGen)

        var directBuf = ByteBuffer.allocateDirect(512 * 1024).order(ByteOrder.LITTLE_ENDIAN)

        while (isSessionActive(sessionGen)) {
            val n = try {
                RayBridge.waitVideoFrameInto(directBuf, 12)
            } catch (_: Throwable) {
                0
            }
            if (!isSessionActive(sessionGen)) break
            if (n < 0) {
                val needed = -n
                if (needed in 7..(8 * 1024 * 1024)) {
                    var cap = directBuf.capacity().coerceAtLeast(512 * 1024)
                    while (cap < needed) cap *= 2
                    directBuf = ByteBuffer.allocateDirect(cap).order(ByteOrder.LITTLE_ENDIAN)
                }
                continue
            }
            if (n <= 6) continue

            val rxWorkStartNs = System.nanoTime()
            directBuf.position(0)
            val codecId = directBuf.get(0).toInt() and 0xFF
            val rawFlags = directBuf.get(1).toInt() and 0xFF
            val flagsKind = rawFlags and 0x03
            val is10Bit = (rawFlags and 0x04) != 0
            val isHdr = (rawFlags and 0x08) != 0
            val ptsUs = directBuf.getInt(2).toLong() and 0xFFFF_FFFFL
            val payloadLen = n - 6

            var evictedFrame = false
            var shouldSchedule = false
            synchronized(pacerLock) {
                if (!isSessionActive(sessionGen)) return
                val slot: PacketSlot = if (freeSlots.isNotEmpty()) {
                    freeSlots.removeFirst()
                } else {
                    val dropPos = compressedQueue.firstOrNull { it.flagsKind == 0 }
                        ?: compressedQueue.firstOrNull { it.flagsKind != 2 }
                        ?: compressedQueue.firstOrNull()
                    if (dropPos != null) {
                        if (dropPos.flagsKind != 2) evictedFrame = true
                        compressedQueue.remove(dropPos)
                        dropPos
                    } else {
                        PacketSlot()
                    }
                }
                slot.codecId = codecId
                slot.flagsKind = flagsKind
                slot.is10Bit = is10Bit
                slot.isHdr = isHdr
                slot.ptsUs = ptsUs
                slot.len = payloadLen
                slot.ensureCapacity(payloadLen)
                directBuf.position(6)
                directBuf.get(slot.data, 0, payloadLen)
                slot.cpuWorkNs = (System.nanoTime() - rxWorkStartNs).coerceAtLeast(0L)

                if (flagsKind == 2) {
                    val csdCopy = lastCsdSlot ?: PacketSlot()
                    csdCopy.codecId = codecId
                    csdCopy.flagsKind = 2
                    csdCopy.is10Bit = is10Bit
                    csdCopy.isHdr = isHdr
                    csdCopy.ptsUs = ptsUs
                    csdCopy.len = payloadLen
                    csdCopy.ensureCapacity(payloadLen)
                    System.arraycopy(slot.data, 0, csdCopy.data, 0, payloadLen)
                    lastCsdSlot = csdCopy
                }

                compressedQueue.addLast(slot)
                while (compressedQueue.size > 48) {
                    val victim = compressedQueue.firstOrNull { it.flagsKind == 0 }
                        ?: compressedQueue.firstOrNull { it.flagsKind != 2 }
                        ?: compressedQueue.firstOrNull()
                    if (victim != null) {
                        if (victim.flagsKind != 2) evictedFrame = true
                        compressedQueue.remove(victim)
                        freeSlots.addLast(victim)
                    } else {
                        break
                    }
                }
                queueDepth = decodedRing.size + compressedQueue.size
                if (!drainScheduled) {
                    drainScheduled = true
                    shouldSchedule = true
                }
            }
            if (evictedFrame) {
                try { RayBridge.requestStreamIdr() } catch (_: Throwable) {}
            }
            if (shouldSchedule) {
                codecHandler?.post(drainRunnable)
            }
        }
    }

    private fun scheduleCodecDrain() {
        val schedule = synchronized(pacerLock) {
            if (!drainScheduled && running.get()) {
                drainScheduled = true
                true
            } else {
                false
            }
        }
        if (schedule) {
            codecHandler?.post(drainRunnable)
        }
    }

    private fun drainCodecInputs() {
        val sessionGen = activeSessionGen
        synchronized(pacerLock) { drainScheduled = false }
        if (!isSessionActive(sessionGen)) return

        while (isSessionActive(sessionGen)) {
            val nowNs = System.nanoTime()
            var reconfigMime: String? = null
            var reconfigHdr = false
            var slotToQueue: PacketSlot? = null
            var inputIdx = -1
            var queueGen = 0

            synchronized(pacerLock) {
                if (!isSessionActive(sessionGen)) return
                // Safety decay so a swallowed frame from a vendor decoder never stalls input feeding forever
                if (inFlightDecodes > 0 && lastSubmitNs > 0L && (nowNs - lastSubmitNs) > 30_000_000L) {
                    inFlightDecodes = 0
                }
                val head = compressedQueue.peekFirst() ?: return
                val pktIsHdr = head.isHdr
                val codecChanged = head.codecId in 1..3 && head.codecId != currentCodecId
                val hdrModeChanged = head.flagsKind == 2 && pktIsHdr != signaledStreamHdr
                if (codecChanged || hdrModeChanged) {
                    if (codecChanged) {
                        currentCodecId = head.codecId
                        hdrFallbackToSdr = false
                    }
                    if (hdrModeChanged) {
                        signaledStreamHdr = pktIsHdr
                        if (!pktIsHdr) {
                            hdrFallbackToSdr = false
                        }
                    }
                    reconfigMime = mimeForCodecId(currentCodecId)
                    reconfigHdr = signaledStreamHdr && !hdrFallbackToSdr
                } else {
                    if (head.flagsKind != 2 && (decodedRing.size + inFlightDecodes) >= 3) {
                        return
                    }
                    if (availableInputs.isEmpty()) return
                    slotToQueue = compressedQueue.removeFirst()
                    inputIdx = availableInputs.removeFirst()
                    queueGen = activeCodecGen
                }
            }

            if (reconfigMime != null) {
                val surf = activeSurface ?: return
                configureVideoDecoderOnCodecThread(reconfigMime!!, streamWidth, streamHeight, surf, reconfigHdr, sessionGen)
                // Re-queue cached CSD immediately if next packet is not already a CSD
                synchronized(pacerLock) {
                    requeueCachedCsdLocked(sessionGen)
                }
                continue
            }

            val slot = slotToQueue ?: return
            var queued = false
            var codecFault = false
            val submitWorkStartNs = System.nanoTime()
            synchronized(videoCodecLock) {
                val mc = videoCodec
                val isCurrent = synchronized(pacerLock) {
                    isSessionActive(sessionGen) && queueGen == activeCodecGen
                }
                if (mc != null && isCurrent) {
                    try {
                        val inBuf = mc.getInputBuffer(inputIdx)
                        if (inBuf != null && slot.len <= inBuf.capacity()) {
                            inBuf.clear()
                            inBuf.put(slot.data, 0, slot.len)
                            val flags = when (slot.flagsKind) {
                                2 -> MediaCodec.BUFFER_FLAG_CODEC_CONFIG
                                1 -> MediaCodec.BUFFER_FLAG_KEY_FRAME
                                else -> 0
                            }
                            var recordedRingIdx = -1
                            if (slot.flagsKind != 2) {
                                synchronized(pacerLock) {
                                    recordedRingIdx = ringCursor
                                    ptsRing[recordedRingIdx] = slot.ptsUs
                                    submitNsRing[recordedRingIdx] = System.nanoTime()
                                    cpuWorkNsRing[recordedRingIdx] = slot.cpuWorkNs
                                    ringCursor = (ringCursor + 1) and 63
                                    inFlightDecodes++
                                    lastSubmitNs = System.nanoTime()
                                }
                            }
                            mc.queueInputBuffer(inputIdx, 0, slot.len, slot.ptsUs, flags)
                            if (recordedRingIdx >= 0) {
                                val submitWorkNs = (System.nanoTime() - submitWorkStartNs).coerceAtLeast(0L)
                                synchronized(pacerLock) {
                                    if (ptsRing[recordedRingIdx] == slot.ptsUs) {
                                        cpuWorkNsRing[recordedRingIdx] = slot.cpuWorkNs + submitWorkNs
                                    }
                                }
                            }
                            queued = true
                        }
                    } catch (_: MediaCodec.CodecException) {
                        codecFault = true
                    } catch (_: Exception) {}
                }
            }
            synchronized(pacerLock) {
                if (!queued && isSessionActive(sessionGen) && queueGen == activeCodecGen) {
                    availableInputs.addLast(inputIdx)
                }
                freeSlots.addLast(slot)
                queueDepth = decodedRing.size + compressedQueue.size
            }
            if (codecFault && isSessionActive(sessionGen)) {
                val surf = activeSurface ?: return
                val (faultMime, faultHdr) = synchronized(pacerLock) {
                    mimeForCodecId(currentCodecId) to (signaledStreamHdr && !hdrFallbackToSdr)
                }
                configureVideoDecoderOnCodecThread(
                    faultMime,
                    streamWidth,
                    streamHeight,
                    surf,
                    faultHdr,
                    sessionGen
                )
                synchronized(pacerLock) {
                    requeueCachedCsdLocked(sessionGen)
                }
                return
            }
        }
    }

    private fun onVsyncTick(frameTimeNanos: Long) {
        val basePeriodNs = 1_000_000_000L / streamFps.coerceIn(30, 120)
        var renderSlot: DecodedSlot? = null
        var renderTsNs = frameTimeNanos
        var dropSlot: DecodedSlot? = null
        var needDrain = false

        synchronized(pacerLock) {
            val totalQueued = decodedRing.size + compressedQueue.size
            queueDepth = totalQueued
            targetQueueDepth = targetDepth

            if (!isPrimed) {
                if (decodedRing.isEmpty()) {
                    if (compressedQueue.isNotEmpty()) needDrain = true
                    return@synchronized
                }
                val primeGoal = minOf(2, targetDepth)
                val waitedEnough = firstArrivalNs > 0L && (frameTimeNanos - firstArrivalNs) >= 45_000_000L
                if (totalQueued < primeGoal && !waitedEnough) {
                    needDrain = true
                    return@synchronized
                }
                isPrimed = true
            }

            if (nextDueNs > 0L && (frameTimeNanos + 2_800_000L) < nextDueNs) {
                return@synchronized
            }

            if (decodedRing.isEmpty()) {
                underrunsInWindow++
                nextDueNs = 0L
                if (compressedQueue.isEmpty()) {
                    isPrimed = false
                    firstArrivalNs = 0L
                } else {
                    needDrain = true
                }
                return@synchronized
            }

            if (totalQueued > targetDepth + 6 && decodedRing.size >= 2) {
                dropSlot = decodedRing.removeFirst()
            }
            renderSlot = decodedRing.removeFirst()
            // Pin SurfaceFlinger release timestamp to exact VSync phase when ahead within 1 frame period
            renderTsNs = if (nextDueNs > frameTimeNanos && (nextDueNs - frameTimeNanos) <= basePeriodNs) {
                nextDueNs
            } else {
                frameTimeNanos
            }

            val stepNs = if (totalQueued > targetDepth + 2) {
                (basePeriodNs * 9L) / 10L
            } else {
                basePeriodNs
            }
            nextDueNs = if (nextDueNs > 0L && frameTimeNanos <= nextDueNs + basePeriodNs) {
                nextDueNs + stepNs
            } else {
                frameTimeNanos + stepNs
            }
            queueDepth = decodedRing.size + compressedQueue.size
            needDrain = compressedQueue.isNotEmpty()
        }

        if (dropSlot != null || renderSlot != null) {
            synchronized(videoCodecLock) {
                val mc = videoCodec
                if (mc != null && running.get()) {
                    dropSlot?.let { d ->
                        val ok = synchronized(pacerLock) { d.codecGen == activeCodecGen }
                        if (ok) {
                            try { mc.releaseOutputBuffer(d.index, false) } catch (_: Exception) {}
                        }
                    }
                    renderSlot?.let { r ->
                        val ok = synchronized(pacerLock) { r.codecGen == activeCodecGen }
                        if (ok) {
                            try {
                                mc.releaseOutputBuffer(r.index, renderTsNs)
                                synchronized(fpsLock) {
                                    fpsCounter++
                                    val elapsedNs = frameTimeNanos - fpsWindowStartNs
                                    if (elapsedNs >= 1_000_000_000L) {
                                        decodedFps = ((fpsCounter * 1_000_000_000L) / elapsedNs).toInt()
                                        fpsCounter = 0
                                        fpsWindowStartNs = frameTimeNanos
                                    }
                                }
                            } catch (_: Exception) {}
                        }
                    }
                }
            }
        }

        if (needDrain) {
            scheduleCodecDrain()
        }
    }

    private fun computeP95ArrivalJitterMsLocked(): Float {
        val n = arrivalJitterCount
        if (n <= 0) return 0f
        System.arraycopy(arrivalJitterRing, 0, p95Scratch, 0, n)
        java.util.Arrays.sort(p95Scratch, 0, n)
        val idx = ((n - 1) * 95) / 100
        return p95Scratch[idx]
    }

    private fun updateNetworkJitter(jitterMs: Float) {
        val nowNs = System.nanoTime()
        synchronized(pacerLock) {
            latestJitterMs = jitterMs.coerceAtLeast(0f)
            if ((nowNs - lastAdaptNs) < 1_500_000_000L) return
            val periodMs = 1000f / streamFps.coerceIn(30, 120)
            val thermalExtra = if (thermalHeadroom >= 0.95f) 1 else 0
            val p95ArrivalMs = computeP95ArrivalJitterMsLocked()
            val effectiveJitterMs = maxOf(latestJitterMs, p95ArrivalMs)
            // Relax to 1-frame queue depth on clean LAN (<4 ms P95 jitter, no underruns, no thermal throttling)
            val needed = if (effectiveJitterMs < 4.0f && thermalExtra == 0 && underrunsInWindow == 0) {
                MIN_TARGET_DEPTH
            } else {
                (kotlin.math.ceil(effectiveJitterMs / periodMs).toInt() + 1 + thermalExtra)
                    .coerceIn(INITIAL_TARGET_DEPTH, MAX_TARGET_DEPTH)
            }
            if (needed > targetDepth || underrunsInWindow > 0) {
                val bump = if (underrunsInWindow > 0) (targetDepth + 1).coerceAtMost(MAX_TARGET_DEPTH) else targetDepth
                targetDepth = maxOf(needed, bump)
                cleanWindows = 0
            } else if (needed < targetDepth) {
                cleanWindows++
                if (cleanWindows >= 3) {
                    targetDepth = (targetDepth - 1).coerceAtLeast(MIN_TARGET_DEPTH)
                    cleanWindows = 0
                }
            }
            underrunsInWindow = 0
            lastAdaptNs = nowNs
            targetQueueDepth = targetDepth
        }
    }

    private fun configureAudioOutput(sessionGen: Long) {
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
        synchronized(audioTrackLock) {
            if (isSessionActive(sessionGen)) {
                track.play()
                audioTrack = track
                audioTrackSessionGen = sessionGen
            } else {
                try { track.release() } catch (_: Exception) {}
                return
            }
        }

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
                if (isSessionActive(sessionGen)) {
                    opusCodec = dec
                    opusCodecSessionGen = sessionGen
                } else {
                    try { dec.stop(); dec.release() } catch (_: Exception) {}
                }
            }
        } catch (_: Exception) {
            synchronized(opusCodecLock) {
                opusCodec = null
                opusCodecSessionGen = 0L
            }
        }
    }

    private fun runAudioLoop(sessionGen: Long) {
        val info = MediaCodec.BufferInfo()
        val decodedPcm = ArrayList<ByteArray>(2)
        while (isSessionActive(sessionGen)) {
            val pkt = RayBridge.pollAudioPacket()
            if (pkt != null && pkt.size > 5) {
                val isPcm = pkt[0].toInt() != 0
                val ptsUs = ByteBuffer.wrap(pkt, 1, 4).order(ByteOrder.LITTLE_ENDIAN).int.toLong() and 0xFFFF_FFFFL
                if (isPcm) {
                    synchronized(audioTrackLock) {
                        if (isSessionActive(sessionGen) && audioTrackSessionGen == sessionGen) {
                            try { audioTrack?.write(pkt, 5, pkt.size - 5) } catch (_: Exception) {}
                        }
                    }
                } else {
                    decodedPcm.clear()
                    synchronized(opusCodecLock) {
                        val dec = opusCodec
                        if (dec != null && isSessionActive(sessionGen) && opusCodecSessionGen == sessionGen) {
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
                                        decodedPcm.add(pcm)
                                    }
                                    dec.releaseOutputBuffer(outIdx, false)
                                    outIdx = dec.dequeueOutputBuffer(info, 0)
                                }
                            } catch (_: Exception) {}
                        }
                    }
                    if (decodedPcm.isNotEmpty()) {
                        synchronized(audioTrackLock) {
                            if (isSessionActive(sessionGen) && audioTrackSessionGen == sessionGen) {
                                for (pcm in decodedPcm) {
                                    try { audioTrack?.write(pcm, 0, pcm.size) } catch (_: Exception) {}
                                }
                            }
                        }
                    }
                }
            } else {
                Thread.sleep(3)
            }
        }
    }

    private fun runInputAndHapticsLoop(sessionGen: Long) {
        try {
            Process.setThreadPriority(Process.THREAD_PRIORITY_DISPLAY)
        } catch (_: Throwable) {}
        registerAdpfTid(Process.myTid(), sessionGen)
        val powerMgr = if (Build.VERSION.SDK_INT >= 30) {
            context.getSystemService(Context.POWER_SERVICE) as? PowerManager
        } else {
            null
        }
        val motionBuf = FloatArray(6)
        var tick = 0
        while (isSessionActive(sessionGen)) {
            val acc = accelSnapshot
            val gyr = gyroSnapshot
            val motion: FloatArray? = if (motionEnabled && (acc != null || gyr != null)) {
                motionBuf[0] = acc?.get(0) ?: 0f
                motionBuf[1] = acc?.get(1) ?: 0f
                motionBuf[2] = acc?.get(2) ?: 0f
                motionBuf[3] = gyr?.get(0) ?: 0f
                motionBuf[4] = gyr?.get(1) ?: 0f
                motionBuf[5] = gyr?.get(2) ?: 0f
                motionBuf
            } else {
                null
            }
            RayBridge.sendInputState(buttonsMask, lx, ly, rx, ry, motion, touchFloats)

            val hJson = RayBridge.pollHapticsJson()
            if (hJson != null) {
                playHaptics(hJson)
            }
            if (++tick % 62 == 0) {
                if (powerMgr != null && Build.VERSION.SDK_INT >= 30) {
                    val nowMs = System.currentTimeMillis()
                    if (nowMs - lastThermalPollMs >= 2000L) {
                        lastThermalPollMs = nowMs
                        try {
                            val hr = powerMgr.getThermalHeadroom(5)
                            if (!hr.isNaN() && hr >= 0f) {
                                thermalHeadroom = hr
                            }
                        } catch (_: Throwable) {}
                    }
                }
                val statsJson = RayBridge.getStreamStatsJson()
                val decErr = codecError
                val hr = thermalHeadroom
                latestStatsJson = if (decErr != null || hr > 0f) {
                    try {
                        val obj = JSONObject(statsJson)
                        if (decErr != null && (obj.isNull("error") || obj.optString("error").isBlank())) {
                            obj.put("error", decErr)
                        }
                        if (hr > 0f) {
                            obj.put("thermal_headroom", hr.toDouble())
                        }
                        obj.toString()
                    } catch (_: Exception) {
                        if (decErr != null) JSONObject().put("error", decErr).toString() else statsJson
                    }
                } else {
                    statsJson
                }
                try {
                    val statsObj = JSONObject(statsJson)
                    val jit = statsObj.optDouble("jitter_ms", 0.0).toFloat()
                    updateNetworkJitter(jit)
                    val reportedW = statsObj.optInt("width", 0)
                    val reportedH = statsObj.optInt("height", 0)
                    if (reportedW >= 16 && reportedH >= 16 && (reportedW != streamWidth || reportedH != streamHeight)) {
                        streamWidth = reportedW
                        streamHeight = reportedH
                        synchronized(pacerLock) {
                            hdrFallbackToSdr = false
                        }
                    }
                    val reportedFps = statsObj.optInt("fps", 0)
                    if (reportedFps in 30..120 && reportedFps != streamFps) {
                        updateStreamFps(reportedFps, sessionGen)
                    }
                } catch (_: Exception) {}
            }
            Thread.sleep(8)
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

    private fun awaitPendingCleanup() {
        val prev = synchronized(cleanupLock) { pendingCleanupThread }
        if (prev != null && prev !== Thread.currentThread()) {
            try {
                prev.join(CLEANUP_JOIN_TIMEOUT_MS)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }
    }

    fun stop() {
        stopInternal(runInline = false)
    }

    private fun stopInternal(runInline: Boolean) {
        synchronized(padLock) {
            padMasks.fill(0L)
            buttonsMask = 0L
        }
        lx = 0
        ly = 0
        rx = 0
        ry = 0
        touchFloats = null
        try { RayBridge.setNativeAudioActive(false) } catch (_: Throwable) {}
        val stoppingGen = activeSessionGen
        activeSessionGen = 0L
        if (!running.getAndSet(false)) {
            if (runInline) {
                awaitPendingCleanup()
            }
            return
        }
        closeAdpfSession()
        thermalHeadroom = 0f
        try { RayBridge.wakeVideoWaiters() } catch (_: Throwable) {}
        sensorManager.unregisterListener(this)

        mainHandler.post {
            Choreographer.getInstance().removeFrameCallback(frameCallback)
        }

        val surf = activeSurface
        activeSurface = null
        if (surf != null && Build.VERSION.SDK_INT >= 30) {
            try {
                surf.setFrameRate(0f, Surface.FRAME_RATE_COMPATIBILITY_DEFAULT)
            } catch (_: Exception) {}
        }

        val wl = wifiLock
        wifiLock = null
        try {
            if (wl != null && wl.isHeld) wl.release()
        } catch (_: Exception) {}

        val vt = videoRxThread
        val ct = codecThread
        val ch = codecHandler
        val at = audioThread
        val it = inputThread
        videoRxThread = null
        codecThread = null
        codecHandler = null
        audioThread = null
        inputThread = null
        val prevCleanup = synchronized(cleanupLock) { pendingCleanupThread }
        val cleanup = Runnable {
            if (prevCleanup != null && prevCleanup !== Thread.currentThread()) {
                try {
                    prevCleanup.join(CLEANUP_JOIN_TIMEOUT_MS)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                }
            }
            val trackToRelease: AudioTrack? = synchronized(audioTrackLock) {
                if (audioTrackSessionGen == stoppingGen) {
                    val t = audioTrack
                    audioTrack = null
                    audioTrackSessionGen = 0L
                    try {
                        t?.pause()
                        t?.flush()
                        t?.stop()
                    } catch (_: Exception) {}
                    t
                } else {
                    null
                }
            }
            vt?.join(500)
            at?.join(500)
            it?.join(500)
            ch?.removeCallbacksAndMessages(null)
            ct?.quitSafely()
            ct?.join(500)
            synchronized(videoCodecLock) {
                if (videoCodecSessionGen == stoppingGen) {
                    try { videoCodec?.stop(); videoCodec?.release() } catch (_: Exception) {}
                    videoCodec = null
                    videoCodecSessionGen = 0L
                }
            }
            synchronized(opusCodecLock) {
                if (opusCodecSessionGen == stoppingGen) {
                    try { opusCodec?.stop(); opusCodec?.release() } catch (_: Exception) {}
                    opusCodec = null
                    opusCodecSessionGen = 0L
                }
            }
            synchronized(pacerLock) {
                if (pacerSessionGen == stoppingGen) {
                    activeCodecGen++
                    availableInputs.clear()
                    decodedRing.clear()
                    compressedQueue.clear()
                    freeSlots.clear()
                    lastCsdSlot = null
                    pacerSessionGen = 0L
                }
            }
            try { trackToRelease?.release() } catch (_: Exception) {}
            synchronized(cleanupLock) {
                if (pendingCleanupThread === Thread.currentThread()) {
                    pendingCleanupThread = null
                }
            }
        }
        if (!runInline && Looper.myLooper() == Looper.getMainLooper()) {
            val t = Thread(cleanup, "nx18-stream-stop")
            synchronized(cleanupLock) {
                pendingCleanupThread = t
            }
            t.start()
        } else {
            cleanup.run()
        }
    }

    private companion object {
        const val TAG = "NX18Ray"
        const val JITTER_WINDOW = 64
        const val MIN_TARGET_DEPTH = 1
        const val INITIAL_TARGET_DEPTH = 2
        const val MAX_TARGET_DEPTH = 8
        const val CLEANUP_JOIN_TIMEOUT_MS = 3000L
    }
}
