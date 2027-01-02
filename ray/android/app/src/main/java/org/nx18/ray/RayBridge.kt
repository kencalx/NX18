package org.nx18.ray

object RayBridge {
    init {
        System.loadLibrary("nx18_ray_jni")
    }

    external fun initCore(filesDir: String): String

    // Profile & Social
    external fun getProfileJson(): String
    external fun setProfileName(name: String): String
    external fun setProfileAvatar(bytes: ByteArray): String
    external fun syncProfileWithMac(): String
    external fun resetStandaloneIdentity(): String
    external fun getFriendsSnapshotJson(): String
    external fun refreshSocialNow(): String
    external fun addFriend(codeOrLink: String): String
    external fun acceptFriend(code: String): String
    external fun sendChatMessage(friendCode: String, text: String): String

    // Beam Link Client (Mac)
    external fun pairWithMac(host: String, port: Int, code: String, deviceName: String): String
    external fun getMacStatusJson(): String
    external fun unpairMac(): String
    external fun listMacGamesJson(): String
    external fun fetchMacGameArt(titleId: String): ByteArray
    external fun fetchMacGameLogo(titleId: String): ByteArray

    // Beam Stream v1
    external fun startStreamSession(
        titleId: String,
        width: Int,
        height: Int,
        fps: Int,
        bitrateKbps: Int,
        codec: String,
        hdr: Int,
        muteMac: Int
    ): String
    external fun joinGameShareParty(
        host: String,
        port: Int,
        joinCode: String,
        deviceName: String
    ): String
    external fun getSanitizedTesterReportJson(
        codecSummary: String,
        extraNotes: String,
        logTail: String
    ): String
    external fun pollVideoFrame(): ByteArray?
    external fun waitVideoFrameInto(directBuf: java.nio.ByteBuffer, timeoutMs: Int): Int
    external fun getVideoQueueDepth(): Int
    external fun wakeVideoWaiters()
    external fun noteFrameDecoded(decodeUs: Long)
    external fun requestStreamIdr()
    external fun pollAudioPacket(): ByteArray?
    external fun isNativeAAudioActive(): Boolean
    external fun setNativeAudioActive(active: Boolean): Boolean
    @Deprecated("Use requestStreamIdr()", ReplaceWith("requestStreamIdr()"))
    external fun requestIdr()
    external fun pollHapticsJson(): String?
    external fun sendInputState(
        buttons: Long,
        lx: Int,
        ly: Int,
        rx: Int,
        ry: Int,
        motionFloats: FloatArray?,
        touchFloats: FloatArray?
    )
    external fun getStreamStatsJson(): String
    external fun stopStreamSession(): String

    // Virtual Carts & Local Beam Link Server
    external fun inspectNxJson(nxPath: String): String
    external fun buildVirtualCartJson(specJson: String): String
    external fun getBuildProgressJson(): String
    external fun startLocalCartServer(cartDir: String, port: Int): String
    external fun stopLocalCartServer(): String
}
