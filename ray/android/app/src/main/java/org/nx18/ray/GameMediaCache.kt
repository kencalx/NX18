package org.nx18.ray

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.util.Base64
import android.util.LruCache
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import java.util.Collections

object GameMediaCache {
    private const val MAX_ART_CACHE_BYTES = 24 * 1024 * 1024
    private const val MAX_LOGO_CACHE_BYTES = 8 * 1024 * 1024

    private val artCache = object : LruCache<String, ImageBitmap>(MAX_ART_CACHE_BYTES) {
        override fun sizeOf(key: String, value: ImageBitmap): Int =
            (value.width.toLong() * value.height.toLong() * 4L).coerceIn(1L, Int.MAX_VALUE.toLong()).toInt()
    }
    private val logoCache = object : LruCache<String, ImageBitmap>(MAX_LOGO_CACHE_BYTES) {
        override fun sizeOf(key: String, value: ImageBitmap): Int =
            (value.width.toLong() * value.height.toLong() * 4L).coerceIn(1L, Int.MAX_VALUE.toLong()).toInt()
    }
    private val missingArt = Collections.synchronizedSet(HashSet<String>())
    private val missingLogo = Collections.synchronizedSet(HashSet<String>())

    fun clearAll() {
        artCache.evictAll()
        logoCache.evictAll()
        missingArt.clear()
        missingLogo.clear()
    }

    fun getCachedArt(titleId: String): ImageBitmap? = artCache.get(titleId)
    fun getCachedLogo(titleId: String): ImageBitmap? = logoCache.get(titleId)

    fun loadArtSync(titleId: String): ImageBitmap? {
        artCache.get(titleId)?.let { return it }
        if (missingArt.contains(titleId)) return null
        val bytes = try {
            RayBridge.fetchMacGameArt(titleId)
        } catch (_: Throwable) {
            ByteArray(0)
        }
        if (bytes.isEmpty()) {
            missingArt.add(titleId)
            return null
        }
        val bmp = try {
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.asImageBitmap()
        } catch (_: Throwable) {
            null
        }
        if (bmp != null) {
            artCache.put(titleId, bmp)
        } else {
            missingArt.add(titleId)
        }
        return bmp
    }

    fun loadLogoSync(titleId: String): ImageBitmap? {
        logoCache.get(titleId)?.let { return it }
        if (missingLogo.contains(titleId)) return null
        val bytes = try {
            RayBridge.fetchMacGameLogo(titleId)
        } catch (_: Throwable) {
            ByteArray(0)
        }
        if (bytes.isEmpty()) {
            missingLogo.add(titleId)
            return null
        }
        val bmp = decodeTrimmedLogo(bytes)
        if (bmp != null) {
            logoCache.put(titleId, bmp)
        } else {
            missingLogo.add(titleId)
        }
        return bmp
    }

    /**
     * Trims empty transparent margins so wide/padded game logos fill card slots cleanly,
     * and lifts near-black silhouette logos (< 28 avg luminance) to crisp off-white
     * so they stay legible on dark glass cards.
     */
    fun decodeTrimmedLogo(bytes: ByteArray): ImageBitmap? {
        val opts = BitmapFactory.Options().apply {
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        val src = try {
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
        } catch (_: Throwable) {
            null
        } ?: return null

        val w = src.width
        val h = src.height
        if (w <= 0 || h <= 0) return null

        val pixels = IntArray(w * h)
        src.getPixels(pixels, 0, w, 0, 0, w, h)

        var minX = w
        var minY = h
        var maxX = -1
        var maxY = -1
        var lumSum = 0.0
        var visCount = 0

        for (y in 0 until h) {
            val rowOff = y * w
            for (x in 0 until w) {
                val px = pixels[rowOff + x]
                val a = (px ushr 24) and 0xFF
                if (a > 12) {
                    if (x < minX) minX = x
                    if (x > maxX) maxX = x
                    if (y < minY) minY = y
                    if (y > maxY) maxY = y
                }
                if (a >= 64) {
                    val r = (px ushr 16) and 0xFF
                    val g = (px ushr 8) and 0xFF
                    val b = px and 0xFF
                    lumSum += 0.299 * r + 0.587 * g + 0.114 * b
                    visCount++
                }
            }
        }

        if (maxX < minX || maxY < minY) {
            return src.asImageBitmap()
        }

        val cw = (maxX - minX + 1).coerceAtLeast(1)
        val ch = (maxY - minY + 1).coerceAtLeast(1)
        val outPixels = IntArray(cw * ch)
        val liftDark = visCount > 0 && (lumSum / visCount) < 28.0

        for (y in 0 until ch) {
            val srcRow = (minY + y) * w + minX
            val dstRow = y * cw
            for (x in 0 until cw) {
                val px = pixels[srcRow + x]
                if (liftDark) {
                    val a = (px ushr 24) and 0xFF
                    outPixels[dstRow + x] = if (a > 0) {
                        (a shl 24) or (236 shl 16) or (241 shl 8) or 248
                    } else {
                        0
                    }
                } else {
                    outPixels[dstRow + x] = px
                }
            }
        }

        val outBmp = Bitmap.createBitmap(cw, ch, Bitmap.Config.ARGB_8888)
        outBmp.setPixels(outPixels, 0, cw, 0, 0, cw, ch)
        if (outBmp !== src) {
            src.recycle()
        }
        return outBmp.asImageBitmap()
    }
}

fun normalizeVersionLabel(raw: String): String {
    val stripped = raw.trim().trimStart('v', 'V').trim()
    return if (stripped.isEmpty()) "" else "v$stripped"
}

fun decodeBase64Avatar(b64: String?): ImageBitmap? {
    if (b64.isNullOrBlank()) return null
    return try {
        val raw = Base64.decode(b64, Base64.DEFAULT)
        BitmapFactory.decodeByteArray(raw, 0, raw.size)?.asImageBitmap()
    } catch (_: Throwable) {
        null
    }
}

class RayPrefs(context: Context) {
    private val sp = context.getSharedPreferences("nx18_ray_prefs", Context.MODE_PRIVATE)

    var codec: String
        get() = sp.getString("codec", "auto") ?: "auto"
        set(v) { sp.edit().putString("codec", v).apply() }

    var resHeight: Int
        get() = sp.getInt("res_height", 1080)
        set(v) { sp.edit().putInt("res_height", v).apply() }

    val resWidth: Int
        get() = if (resHeight <= 720) 1280 else 1920

    var fps: Int
        get() = sp.getInt("fps", 60)
        set(v) { sp.edit().putInt("fps", v).apply() }

    var bitrateKbps: Int
        get() = sp.getInt("bitrate_kbps", 12000)
        set(v) { sp.edit().putInt("bitrate_kbps", v).apply() }

    var muteMac: Boolean
        get() = sp.getBoolean("mute_mac", true)
        set(v) { sp.edit().putBoolean("mute_mac", v).apply() }

    var hdr10: Boolean
        get() = sp.getBoolean("hdr10", false)
        set(v) { sp.edit().putBoolean("hdr10", v).apply() }

    var autoShowPad: Boolean
        get() = sp.getBoolean("auto_show_pad", false)
        set(v) { sp.edit().putBoolean("auto_show_pad", v).apply() }

    var dualScreenEnabled: Boolean
        get() = sp.getBoolean("dual_screen_enabled", true)
        set(v) { sp.edit().putBoolean("dual_screen_enabled", v).apply() }

    var swapDualScreens: Boolean
        get() = sp.getBoolean("swap_dual_screens", false)
        set(v) { sp.edit().putBoolean("swap_dual_screens", v).apply() }

    var trackpadRelativeMode: Boolean
        get() = sp.getBoolean("trackpad_relative_mode", false)
        set(v) { sp.edit().putBoolean("trackpad_relative_mode", v).apply() }

    var gyroAimEnabled: Boolean
        get() = sp.getBoolean("gyro_aim_enabled", true)
        set(v) { sp.edit().putBoolean("gyro_aim_enabled", v).apply() }

    var lastMacHost: String
        get() = sp.getString("last_mac_host", "") ?: ""
        set(v) { sp.edit().putString("last_mac_host", v).apply() }

    var lastPartyHost: String
        get() = sp.getString("last_party_host", "") ?: ""
        set(v) { sp.edit().putString("last_party_host", v).apply() }

    fun resolveCodec(): String =
        if (codec == "auto") AndroidCodecProbe.preferredCodec() else codec

    fun effectiveHdr(): Boolean =
        hdr10 && resolveCodec() != "h264"
}
