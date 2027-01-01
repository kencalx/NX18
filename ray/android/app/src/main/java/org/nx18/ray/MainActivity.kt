package org.nx18.ray

import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.pm.ActivityInfo
import android.media.MediaFormat
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.WindowManager
import androidx.activity.SystemBarStyle
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.concurrent.Callable
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.roundToInt

private val streamLifecycleExec = Executors.newSingleThreadExecutor { r ->
    Thread(r, "nx18-stream-lifecycle").apply { isDaemon = true }
}
private val streamSessionActive = AtomicBoolean(false)
private val streamSessionGen = AtomicLong(0L)

private fun startStreamSessionSerialized(block: () -> String): String {
    val myGen = streamSessionGen.incrementAndGet()
    return streamLifecycleExec.submit(Callable {
        val raw = block()
        val ok = try {
            JSONObject(raw).optBoolean("ok")
        } catch (_: Throwable) {
            false
        }
        if (ok && streamSessionGen.get() == myGen) {
            streamSessionActive.set(true)
        } else if (ok) {
            // A stop was requested while start was in flight; tear down immediately.
            try {
                RayBridge.stopStreamSession()
            } catch (_: Throwable) {}
        }
        raw
    }).get()
}

private fun stopStreamSessionSerialized() {
    streamSessionGen.incrementAndGet()
    if (!streamSessionActive.getAndSet(false)) return
    streamLifecycleExec.execute {
        try {
            RayBridge.stopStreamSession()
        } catch (_: Throwable) {}
    }
}

private fun extractFriendLink(intent: Intent?): String? {
    val data = intent?.data ?: return null
    val scheme = data.scheme?.lowercase()
    val host = data.host?.lowercase()
    return if (scheme == "nx18beam" && host == "friend") data.toString() else null
}

private fun extractNxUri(context: Context, intent: Intent?): Uri? {
    if (intent == null) return null
    val action = intent.action
    if (action != Intent.ACTION_VIEW && action != Intent.ACTION_SEND) return null
    val data = intent.data ?: return null
    val scheme = data.scheme?.lowercase() ?: return null
    if (scheme != "file" && scheme != "content") return null
    val pathLooksNx = data.path?.lowercase()?.endsWith(".nx") == true
    val nameLooksNx = queryDisplayName(context, data, "").lowercase().endsWith(".nx")
    return if (pathLooksNx || nameLooksNx) data else null
}

private tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findActivity()
    else -> null
}

internal fun copyToClipboard(context: Context, label: String, text: String) {
    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
    cm.setPrimaryClip(ClipData.newPlainText(label, text))
}

private fun queryDisplayName(context: Context, uri: Uri, fallback: String): String {
    var name: String? = null
    try {
        context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0) name = cursor.getString(idx)
            }
        }
    } catch (_: Exception) {}
    val sanitized = (name ?: fallback)
        .replace(Regex("[^A-Za-z0-9._-]"), "_")
        .trim('_')
    return if (sanitized.isNotEmpty()) sanitized else fallback
}

private fun stageUriToCache(context: Context, uri: Uri, subdir: String, fallback: String): String? {
    return try {
        val fileName = queryDisplayName(context, uri, fallback)
        val pickDir = File(context.cacheDir, subdir).apply { mkdirs() }
        pickDir.listFiles()?.forEach { old ->
            if (old.isFile && old.name != fileName) {
                old.delete()
            }
        }
        val dst = File(pickDir, fileName)
        val copied = context.contentResolver.openInputStream(uri)?.use { inp ->
            dst.outputStream().use { inp.copyTo(it) }
        } != null
        if (copied) dst.absolutePath else null
    } catch (_: Exception) {
        null
    }
}

@Composable
internal fun rayTextFieldColors() = OutlinedTextFieldDefaults.colors(
    focusedTextColor = TextPrimary,
    unfocusedTextColor = TextPrimary,
    focusedContainerColor = GlassInput,
    unfocusedContainerColor = GlassInput,
    focusedBorderColor = RayCyan,
    unfocusedBorderColor = BorderSubtle,
    focusedLabelColor = RayCyan,
    unfocusedLabelColor = TextMuted,
    cursorColor = RayCyan
)

class MainActivity : androidx.activity.ComponentActivity() {
    private val pendingFriendLink = mutableStateOf<String?>(null)
    private val pendingNxUri = mutableStateOf<Uri?>(null)
    @Volatile private var activeStreamPlayer: AndroidStreamPlayer? = null
    @Volatile private var streamHudToggle: (() -> Unit)? = null
    @Volatile private var preGamePadNav: ((Int, Boolean) -> Unit)? = null
    private var hudComboLatched = false
    private var preGameAxisLatched = false

    fun attachStreamSession(player: AndroidStreamPlayer, onToggleHud: () -> Unit) {
        hudComboLatched = false
        activeStreamPlayer = player
        streamHudToggle = onToggleHud
    }

    fun detachStreamSession(player: AndroidStreamPlayer) {
        if (activeStreamPlayer === player) {
            activeStreamPlayer = null
            streamHudToggle = null
            hudComboLatched = false
        }
    }

    fun attachPreGamePadNav(handler: (Int, Boolean) -> Unit) {
        preGameAxisLatched = false
        preGamePadNav = handler
    }

    fun detachPreGamePadNav() {
        preGamePadNav = null
        preGameAxisLatched = false
    }

    internal fun dispatchSecondaryMotionEvent(ev: MotionEvent): Boolean = handleMotionEvent(ev)

    internal fun dispatchSecondaryKeyEvent(event: KeyEvent): Boolean = handleKeyEvent(event)

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        window.decorView.defaultFocusHighlightEnabled = false
        enableEdgeToEdge(
            statusBarStyle = SystemBarStyle.dark(android.graphics.Color.TRANSPARENT),
            navigationBarStyle = SystemBarStyle.dark(android.graphics.Color.TRANSPARENT)
        )
        RayBridge.initCore(filesDir.absolutePath)
        pendingFriendLink.value = extractFriendLink(intent)
        pendingNxUri.value = extractNxUri(this, intent)
        setContent {
            MaterialTheme(
                colorScheme = darkColorScheme(
                    primary = RayCyan,
                    secondary = RayCoral,
                    background = BgTwilightBottom,
                    surface = GlassSurface,
                    onBackground = TextPrimary,
                    onSurface = TextPrimary,
                    onPrimary = Color(0xFF06101B),
                    onSecondary = Color.White
                )
            ) {
                Box(modifier = Modifier.fillMaxSize()) {
                    RayAmbientBackdrop()
                    RayRootScreen(
                        friendLink = pendingFriendLink.value,
                        onFriendLinkConsumed = { pendingFriendLink.value = null },
                        nxUri = pendingNxUri.value,
                        onNxUriConsumed = { pendingNxUri.value = null }
                    )
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        extractFriendLink(intent)?.let { link ->
            pendingFriendLink.value = link
        }
        extractNxUri(this, intent)?.let { uri ->
            pendingNxUri.value = uri
        }
    }

    private fun handleMotionEvent(ev: MotionEvent): Boolean {
        val player = activeStreamPlayer
        val isPad = isGamepadMotionEvent(ev)
        if (player != null) {
            if (isPad && ev.action == MotionEvent.ACTION_MOVE) {
                fun applyDeadzone(v: Float): Int {
                    return if (abs(v) < 0.08f) 0 else (v.coerceIn(-1f, 1f) * 32767f).toInt()
                }
                val newLx = applyDeadzone(ev.getAxisValue(MotionEvent.AXIS_X))
                val newLy = applyDeadzone(-ev.getAxisValue(MotionEvent.AXIS_Y))
                val newRx = applyDeadzone(ev.getAxisValue(MotionEvent.AXIS_Z))
                val newRy = applyDeadzone(-ev.getAxisValue(MotionEvent.AXIS_RZ))

                val zl = maxOf(
                    ev.getAxisValue(MotionEvent.AXIS_LTRIGGER),
                    ev.getAxisValue(MotionEvent.AXIS_BRAKE)
                ) > 0.25f
                val zr = maxOf(
                    ev.getAxisValue(MotionEvent.AXIS_RTRIGGER),
                    ev.getAxisValue(MotionEvent.AXIS_GAS)
                ) > 0.25f
                val hatX = ev.getAxisValue(MotionEvent.AXIS_HAT_X)
                val hatY = ev.getAxisValue(MotionEvent.AXIS_HAT_Y)

                var mask = 0L
                if (zl) mask = mask or (1L shl 8)
                if (zr) mask = mask or (1L shl 9)
                if (hatX < -0.5f) mask = mask or (1L shl 12)
                if (hatY < -0.5f) mask = mask or (1L shl 13)
                if (hatX > 0.5f) mask = mask or (1L shl 14)
                if (hatY > 0.5f) mask = mask or (1L shl 15)
                player.updatePhysicalMotion(newLx, newLy, newRx, newRy, mask)
                return true
            }
        } else if (isPad && ev.action == MotionEvent.ACTION_MOVE) {
            val nav = preGamePadNav
            if (nav != null) {
                val hatX = ev.getAxisValue(MotionEvent.AXIS_HAT_X)
                val stickX = ev.getAxisValue(MotionEvent.AXIS_X)
                val axisX = if (abs(hatX) > 0.5f) hatX else stickX
                if (axisX < -0.55f) {
                    if (!preGameAxisLatched) {
                        preGameAxisLatched = true
                        nav(-1, false)
                    }
                    return true
                } else if (axisX > 0.55f) {
                    if (!preGameAxisLatched) {
                        preGameAxisLatched = true
                        nav(1, false)
                    }
                    return true
                } else if (abs(axisX) < 0.25f) {
                    preGameAxisLatched = false
                }
            }
        }
        return false
    }

    override fun dispatchGenericMotionEvent(ev: MotionEvent): Boolean {
        if (handleMotionEvent(ev)) return true
        return super.dispatchGenericMotionEvent(ev)
    }

    private fun handleKeyEvent(event: KeyEvent): Boolean {
        val player = activeStreamPlayer
        if (player != null) {
            if (event.keyCode == KeyEvent.KEYCODE_BUTTON_MODE) {
                if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) {
                    streamHudToggle?.invoke()
                }
                return true
            }
            val isNintendoPad = event.device?.vendorId == 0x057e
            val bit: Long = when (event.keyCode) {
                // Match dm/host/pad_apple.h: Nintendo pads map label-for-label; all others map by Switch position.
                KeyEvent.KEYCODE_BUTTON_A -> if (isNintendoPad) 1L shl 0 else 1L shl 1
                KeyEvent.KEYCODE_BUTTON_B -> if (isNintendoPad) 1L shl 1 else 1L shl 0
                KeyEvent.KEYCODE_BUTTON_X -> if (isNintendoPad) 1L shl 2 else 1L shl 3
                KeyEvent.KEYCODE_BUTTON_Y -> if (isNintendoPad) 1L shl 3 else 1L shl 2
                KeyEvent.KEYCODE_BUTTON_THUMBL -> 1L shl 4
                KeyEvent.KEYCODE_BUTTON_THUMBR -> 1L shl 5
                KeyEvent.KEYCODE_BUTTON_L1 -> 1L shl 6
                KeyEvent.KEYCODE_BUTTON_R1 -> 1L shl 7
                KeyEvent.KEYCODE_BUTTON_L2 -> 1L shl 8
                KeyEvent.KEYCODE_BUTTON_R2 -> 1L shl 9
                KeyEvent.KEYCODE_BUTTON_START -> 1L shl 10
                KeyEvent.KEYCODE_BUTTON_SELECT -> 1L shl 11
                KeyEvent.KEYCODE_DPAD_LEFT -> 1L shl 12
                KeyEvent.KEYCODE_DPAD_UP -> 1L shl 13
                KeyEvent.KEYCODE_DPAD_RIGHT -> 1L shl 14
                KeyEvent.KEYCODE_DPAD_DOWN -> 1L shl 15
                else -> 0L
            }
            if (bit != 0L && (event.action == KeyEvent.ACTION_DOWN || event.action == KeyEvent.ACTION_UP)) {
                val isDown = event.action == KeyEvent.ACTION_DOWN
                val held = player.updatePhysicalKey(bit, isDown)
                val comboL3R3 = (1L shl 4) or (1L shl 5)
                val comboSelStart = (1L shl 11) or (1L shl 10)
                val comboActive = (held and comboL3R3) == comboL3R3 ||
                    (held and comboSelStart) == comboSelStart
                if (comboActive) {
                    if (!hudComboLatched && isDown) {
                        hudComboLatched = true
                        player.clearPhysicalKeyBits(comboL3R3 or comboSelStart)
                        streamHudToggle?.invoke()
                    }
                } else {
                    hudComboLatched = false
                }
                return true
            }
        } else if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0 && isGamepadKeyEvent(event)) {
            val nav = preGamePadNav
            if (nav != null) {
                when (event.keyCode) {
                    KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_DPAD_UP -> {
                        nav(-1, false)
                        return true
                    }
                    KeyEvent.KEYCODE_DPAD_RIGHT, KeyEvent.KEYCODE_DPAD_DOWN -> {
                        nav(1, false)
                        return true
                    }
                    KeyEvent.KEYCODE_BUTTON_A, KeyEvent.KEYCODE_BUTTON_START -> {
                        nav(0, true)
                        return true
                    }
                }
            }
        }
        return false
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (handleKeyEvent(event)) return true
        return super.dispatchKeyEvent(event)
    }

    override fun onDestroy() {
        activeStreamPlayer = null
        streamHudToggle = null
        preGamePadNav = null
        stopStreamSessionSerialized()
        super.onDestroy()
    }
}

@Composable
fun RayRootScreen(
    friendLink: String?,
    onFriendLinkConsumed: () -> Unit,
    nxUri: Uri?,
    onNxUriConsumed: () -> Unit
) {
    val context = LocalContext.current
    val activity = context.findActivity() as? MainActivity
    val prefs = remember(context) { RayPrefs(context) }
    val secondaryDisplay = rememberSecondaryDisplay(activity)
    var dualScreenEnabled by remember { mutableStateOf(prefs.dualScreenEnabled) }
    var swapDualScreens by remember { mutableStateOf(prefs.swapDualScreens) }
    var blackoutActive by remember { mutableStateOf(false) }
    val dualLibraryState = remember { DualScreenLibraryState() }
    val dualActive = dualScreenEnabled && secondaryDisplay != null && activity != null

    val swapScreens: () -> Unit = {
        val next = !swapDualScreens
        swapDualScreens = next
        prefs.swapDualScreens = next
    }
    val setDualScreenEnabled: (Boolean) -> Unit = { enabled ->
        dualScreenEnabled = enabled
        prefs.dualScreenEnabled = enabled
        if (!enabled) blackoutActive = false
    }

    var selectedTab by remember {
        mutableStateOf(
            if (friendLink != null) RayTab.Friends
            else if (nxUri != null) RayTab.Carts
            else RayTab.Stream
        )
    }
    var activeStream by remember { mutableStateOf<JSONObject?>(null) }
    var currentFriendLink by remember { mutableStateOf(friendLink) }
    var currentNxUri by remember { mutableStateOf(nxUri) }
    val hwCodec = remember { AndroidCodecProbe.preferredCodec().uppercase() }

    LaunchedEffect(friendLink) {
        if (friendLink != null) {
            currentFriendLink = friendLink
            selectedTab = RayTab.Friends
            onFriendLinkConsumed()
        }
    }

    LaunchedEffect(nxUri) {
        if (nxUri != null) {
            currentNxUri = nxUri
            selectedTab = RayTab.Carts
            onNxUriConsumed()
        }
    }

    LaunchedEffect(activeStream) {
        if (activeStream != null) {
            streamSessionActive.set(true)
        } else {
            blackoutActive = false
        }
    }

    val closeStream = {
        blackoutActive = false
        activeStream = null
        stopStreamSessionSerialized()
    }

    if (activeStream != null) {
        val session = activeStream!!
        val streamPlayer = remember(session) { AndroidStreamPlayer(context) }
        LaunchedEffect(streamPlayer) {
            streamPlayer.motionEnabled = prefs.gyroAimEnabled
        }
        DisposableEffect(streamPlayer) {
            onDispose { streamPlayer.stop() }
        }
        BackHandler(enabled = true) { closeStream() }

        if (dualActive && secondaryDisplay != null && activity != null) {
            val streamContent: @Composable () -> Unit = {
                FullScreenStreamView(
                    session = session,
                    prefs = prefs,
                    player = streamPlayer,
                    dualCompanionActive = true,
                    onClose = closeStream
                )
            }
            val deckContent: @Composable () -> Unit = {
                DualScreenStreamDeck(
                    hostContext = context,
                    player = streamPlayer,
                    session = session,
                    prefs = prefs,
                    onSwapScreens = swapScreens,
                    onBlackoutChanged = { blackoutActive = it },
                    onClose = closeStream
                )
            }
            if (swapDualScreens) deckContent() else streamContent()
            RaySecondaryPresentationHost(
                activity = activity,
                display = secondaryDisplay,
                blackout = !swapDualScreens && blackoutActive
            ) {
                if (swapDualScreens) streamContent() else deckContent()
            }
        } else {
            FullScreenStreamView(
                session = session,
                prefs = prefs,
                player = streamPlayer,
                dualCompanionActive = false,
                onClose = closeStream
            )
        }
        return
    }

    DisposableEffect(activity, dualActive, selectedTab) {
        if (activity != null && dualActive && selectedTab == RayTab.Stream) {
            activity.attachPreGamePadNav { delta, launch ->
                if (launch) dualLibraryState.launchHighlighted()
                else if (delta != 0) dualLibraryState.cycleHighlight(delta)
            }
        } else {
            activity?.detachPreGamePadNav()
        }
        onDispose { activity?.detachPreGamePadNav() }
    }

    val consoleShell: @Composable () -> Unit = {
        BoxWithConstraints(modifier = Modifier.fillMaxSize()) {
            val isWide = maxWidth >= 640.dp
            if (isWide) {
                Row(modifier = Modifier.fillMaxSize()) {
                    // Split-rail frosted sidebar for tablets, foldables, and landscape handhelds
                    Column(
                        modifier = Modifier
                            .width(216.dp)
                            .fillMaxHeight()
                            .background(GlassSidebar)
                            .border(BorderStroke(1.dp, BorderSubtle))
                            .windowInsetsPadding(WindowInsets.systemBars.only(WindowInsetsSides.Vertical + WindowInsetsSides.Start))
                            .padding(horizontal = 14.dp, vertical = 16.dp)
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                            modifier = Modifier.padding(horizontal = 4.dp, vertical = 4.dp)
                        ) {
                            Image(
                                painter = painterResource(id = R.drawable.ic_ray_emblem),
                                contentDescription = "NX18 Ray Emblem",
                                contentScale = ContentScale.Fit,
                                modifier = Modifier.size(38.dp)
                            )
                            Image(
                                painter = painterResource(id = R.drawable.ic_ray_title_logo),
                                contentDescription = "NX18 Ray",
                                contentScale = ContentScale.Fit,
                                modifier = Modifier.height(42.dp)
                            )
                        }
                        Spacer(Modifier.height(18.dp))
                        Text(
                            text = "COMPANION",
                            color = TextMuted,
                            fontSize = 10.sp,
                            fontWeight = FontWeight.Bold,
                            letterSpacing = 1.1.sp,
                            modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp)
                        )
                        Spacer(Modifier.height(4.dp))
                        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            RayTab.entries.forEach { tab ->
                                val isSelected = selectedTab == tab
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(12.dp))
                                        .background(if (isSelected) RayCyan.copy(alpha = 0.16f) else Color.Transparent)
                                        .then(
                                            if (isSelected) {
                                                Modifier.border(1.dp, RayCyan.copy(alpha = 0.42f), RoundedCornerShape(12.dp))
                                            } else {
                                                Modifier
                                            }
                                        )
                                        .clickable { selectedTab = tab }
                                        .padding(horizontal = 12.dp, vertical = 11.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(12.dp)
                                ) {
                                    RayNavIcon(
                                        tab = tab,
                                        tint = if (isSelected) RayCyan else TextMuted,
                                        modifier = Modifier.size(20.dp)
                                    )
                                    Text(
                                        text = tab.label,
                                        color = if (isSelected) TextPrimary else TextSecondary,
                                        fontWeight = if (isSelected) FontWeight.Bold else FontWeight.Medium,
                                        fontSize = 14.sp
                                    )
                                }
                            }
                        }
                        Spacer(Modifier.weight(1f))
                        StatusPill(
                            label = "HW $hwCodec",
                            accent = RayCyan,
                            modifier = Modifier.padding(horizontal = 4.dp)
                        )
                    }

                    Box(
                        modifier = Modifier
                            .weight(1f)
                            .fillMaxHeight()
                            .windowInsetsPadding(WindowInsets.systemBars.only(WindowInsetsSides.Vertical + WindowInsetsSides.End))
                    ) {
                        RayTabContent(
                            tab = selectedTab,
                            context = context,
                            prefs = prefs,
                            currentFriendLink = currentFriendLink,
                            currentNxUri = currentNxUri,
                            dualActive = dualActive,
                            dualLibraryState = dualLibraryState,
                            secondaryDisplayConnected = secondaryDisplay != null,
                            dualScreenEnabled = dualScreenEnabled,
                            swapDualScreens = swapDualScreens,
                            onDualScreenEnabledChange = setDualScreenEnabled,
                            onSwapDualScreensChange = swapScreens,
                            onNxHandled = { currentNxUri = null },
                            onStreamStarted = { activeStream = it }
                        )
                    }
                }
            } else {
                Scaffold(
                    containerColor = Color.Transparent,
                    topBar = {
                        Surface(
                            color = GlassBar,
                            border = BorderStroke(1.dp, BorderSubtle),
                            tonalElevation = 0.dp
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .windowInsetsPadding(WindowInsets.statusBars)
                                    .padding(horizontal = 16.dp, vertical = 10.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Image(
                                    painter = painterResource(id = R.drawable.ic_ray_emblem),
                                    contentDescription = "NX18 Ray Emblem",
                                    contentScale = ContentScale.Fit,
                                    modifier = Modifier.size(34.dp)
                                )
                                Spacer(Modifier.width(10.dp))
                                Image(
                                    painter = painterResource(id = R.drawable.ic_ray_title_logo),
                                    contentDescription = "NX18 Ray",
                                    contentScale = ContentScale.Fit,
                                    modifier = Modifier.height(34.dp)
                                )
                                Spacer(Modifier.weight(1f))
                                StatusPill(
                                    label = "HW $hwCodec",
                                    accent = RayCyan
                                )
                            }
                        }
                    },
                    bottomBar = {
                        Surface(
                            color = GlassBar,
                            border = BorderStroke(1.dp, BorderSubtle),
                            tonalElevation = 0.dp
                        ) {
                            NavigationBar(
                                containerColor = Color.Transparent,
                                tonalElevation = 0.dp,
                                windowInsets = WindowInsets.navigationBars
                            ) {
                                RayTab.entries.forEach { tab ->
                                    val isSelected = selectedTab == tab
                                    NavigationBarItem(
                                        selected = isSelected,
                                        onClick = { selectedTab = tab },
                                        icon = {
                                            RayNavIcon(
                                                tab = tab,
                                                tint = if (isSelected) RayCyan else TextMuted,
                                                modifier = Modifier.size(22.dp)
                                            )
                                        },
                                        label = {
                                            Text(
                                                tab.label,
                                                fontSize = 11.sp,
                                                fontWeight = if (isSelected) FontWeight.Bold else FontWeight.Medium
                                            )
                                        },
                                        colors = NavigationBarItemDefaults.colors(
                                            selectedIconColor = RayCyan,
                                            selectedTextColor = TextPrimary,
                                            unselectedIconColor = TextMuted,
                                            unselectedTextColor = TextMuted,
                                            indicatorColor = RayCyan.copy(alpha = 0.16f)
                                        )
                                    )
                                }
                            }
                        }
                    }
                ) { inner ->
                    Box(modifier = Modifier.fillMaxSize().padding(inner)) {
                        RayTabContent(
                            tab = selectedTab,
                            context = context,
                            prefs = prefs,
                            currentFriendLink = currentFriendLink,
                            currentNxUri = currentNxUri,
                            dualActive = dualActive,
                            dualLibraryState = dualLibraryState,
                            secondaryDisplayConnected = secondaryDisplay != null,
                            dualScreenEnabled = dualScreenEnabled,
                            swapDualScreens = swapDualScreens,
                            onDualScreenEnabledChange = setDualScreenEnabled,
                            onSwapDualScreensChange = swapScreens,
                            onNxHandled = { currentNxUri = null },
                            onStreamStarted = { activeStream = it }
                        )
                    }
                }
            }
        }
    }

    if (dualActive && secondaryDisplay != null && activity != null) {
        val heroShowcase: @Composable () -> Unit = {
            DualScreenHeroShowcase(
                state = dualLibraryState,
                hwCodec = hwCodec,
                onSwapScreens = swapScreens,
                onDisableDualScreen = { setDualScreenEnabled(false) }
            )
        }
        val wrappedShell: @Composable () -> Unit = {
            Box(modifier = Modifier.fillMaxSize()) {
                RayAmbientBackdrop()
                consoleShell()
            }
        }
        if (swapDualScreens) heroShowcase() else wrappedShell()
        RaySecondaryPresentationHost(
            activity = activity,
            display = secondaryDisplay,
            blackout = false
        ) {
            if (swapDualScreens) wrappedShell() else heroShowcase()
        }
    } else {
        consoleShell()
    }
}

@Composable
private fun RayTabContent(
    tab: RayTab,
    context: Context,
    prefs: RayPrefs,
    currentFriendLink: String?,
    currentNxUri: Uri?,
    dualActive: Boolean,
    dualLibraryState: DualScreenLibraryState,
    secondaryDisplayConnected: Boolean,
    dualScreenEnabled: Boolean,
    swapDualScreens: Boolean,
    onDualScreenEnabledChange: (Boolean) -> Unit,
    onSwapDualScreensChange: () -> Unit,
    onNxHandled: () -> Unit,
    onStreamStarted: (JSONObject) -> Unit
) {
    when (tab) {
        RayTab.Stream -> StreamHubScreen(
            prefs = prefs,
            dualActive = dualActive,
            dualLibraryState = dualLibraryState,
            onStreamStarted = onStreamStarted
        )
        RayTab.Carts -> CartsToolsScreen(
            context = context,
            initialNxUri = currentNxUri,
            onNxHandled = onNxHandled
        )
        RayTab.Friends -> FriendsProfileScreen(
            context = context,
            initialFriendLink = currentFriendLink
        )
        RayTab.Settings -> SettingsScreen(
            context = context,
            prefs = prefs,
            secondaryDisplayConnected = secondaryDisplayConnected,
            dualScreenEnabled = dualScreenEnabled,
            swapDualScreens = swapDualScreens,
            onDualScreenEnabledChange = onDualScreenEnabledChange,
            onSwapDualScreensChange = onSwapDualScreensChange
        )
    }
}

private enum class StreamSubMode { Library, Party }

@Composable
private fun StreamHubScreen(
    prefs: RayPrefs,
    dualActive: Boolean,
    dualLibraryState: DualScreenLibraryState,
    onStreamStarted: (JSONObject) -> Unit
) {
    val scope = rememberCoroutineScope()
    var subMode by remember { mutableStateOf(StreamSubMode.Library) }
    var macStatus by remember { mutableStateOf(JSONObject()) }
    var games by remember { mutableStateOf<List<JSONObject>>(emptyList()) }
    var searchQuery by remember { mutableStateOf("") }
    var hostInput by remember { mutableStateOf(prefs.lastMacHost) }
    var portInput by remember { mutableStateOf("41818") }
    var codeInput by remember { mutableStateOf("") }
    var gsHostInput by remember { mutableStateOf(prefs.lastPartyHost) }
    var gsPortInput by remember { mutableStateOf("41818") }
    var gsCodeInput by remember { mutableStateOf("") }
    var selectedCodec by remember { mutableStateOf(prefs.codec) }
    var hdrEnabled by remember { mutableStateOf(prefs.hdr10) }
    var statusMsg by remember { mutableStateOf<String?>(null) }
    var statusIsError by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var loadingGames by remember { mutableStateOf(false) }

    fun refresh(clearMediaCache: Boolean = false) {
        scope.launch {
            if (clearMediaCache) GameMediaCache.clearAll()
            val st = withContext(Dispatchers.IO) {
                JSONObject(RayBridge.getMacStatusJson()).optJSONObject("data") ?: JSONObject()
            }
            macStatus = st
            if (st.optBoolean("paired")) {
                loadingGames = true
                val gResp = withContext(Dispatchers.IO) { JSONObject(RayBridge.listMacGamesJson()) }
                loadingGames = false
                if (gResp.optBoolean("ok")) {
                    val arr = gResp.optJSONArray("data") ?: JSONArray()
                    val list = mutableListOf<JSONObject>()
                    for (i in 0 until arr.length()) {
                        val obj = arr.getJSONObject(i)
                        if (obj.optBoolean("can_stream")) list.add(obj)
                    }
                    list.sortBy { it.optString("title").lowercase() }
                    games = list
                    statusMsg = null
                } else {
                    statusIsError = true
                    statusMsg = gResp.optString("error")
                }
            } else {
                games = emptyList()
            }
        }
    }

    LaunchedEffect(Unit) { refresh() }

    val filteredGames = remember(games, searchQuery) {
        val q = searchQuery.trim().lowercase()
        if (q.isEmpty()) games
        else games.filter {
            it.optString("title").lowercase().contains(q) ||
                it.optString("title_id").lowercase().contains(q)
        }
    }

    val launchGame: (JSONObject) -> Unit = { game ->
        val tid = game.optString("title_id")
        busy = true
        statusMsg = null
        scope.launch {
            val codec = prefs.resolveCodec()
            val res = withContext(Dispatchers.IO) {
                JSONObject(
                    startStreamSessionSerialized {
                        RayBridge.startStreamSession(
                            tid,
                            prefs.resWidth,
                            prefs.resHeight,
                            prefs.fps,
                            prefs.bitrateKbps,
                            codec,
                            if (prefs.effectiveHdr()) 1 else 0,
                            if (prefs.muteMac) 1 else 0
                        )
                    }
                )
            }
            busy = false
            if (res.optBoolean("ok")) {
                onStreamStarted(res.getJSONObject("data"))
            } else {
                statusIsError = true
                statusMsg = res.optString("error")
            }
        }
    }

    val resolvedCodecUpper = remember(selectedCodec) {
        (if (selectedCodec == "auto") AndroidCodecProbe.preferredCodec() else selectedCodec).uppercase()
    }
    val effectiveHdr = hdrEnabled && resolvedCodecUpper != "H264"

    LaunchedEffect(
        macStatus,
        filteredGames,
        busy,
        selectedCodec,
        hdrEnabled,
        prefs.resHeight,
        prefs.fps,
        prefs.bitrateKbps
    ) {
        dualLibraryState.paired = macStatus.optBoolean("paired")
        dualLibraryState.macName = macStatus.optString("mac_name", "Mac Beam")
        dualLibraryState.usingRemote = macStatus.optBoolean("using_remote")
        dualLibraryState.games = filteredGames
        dualLibraryState.busy = busy
        dualLibraryState.resHeight = prefs.resHeight
        dualLibraryState.fps = prefs.fps
        dualLibraryState.bitrateKbps = prefs.bitrateKbps
        dualLibraryState.codecLabel = resolvedCodecUpper
        dualLibraryState.hdrActive = effectiveHdr
        if (filteredGames.isNotEmpty()) {
            val curId = dualLibraryState.highlightedTitleId
            if (curId.isNullOrBlank() || filteredGames.none { it.optString("title_id") == curId }) {
                dualLibraryState.highlightedTitleId = filteredGames.first().optString("title_id")
            }
        }
    }

    SideEffect {
        dualLibraryState.onLaunchGame = launchGame
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(horizontal = 16.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        SegmentedPills(
            options = listOf(
                StreamSubMode.Library to "Game Library",
                StreamSubMode.Party to "Join Party (P2–P4)"
            ),
            selected = subMode,
            onSelect = { subMode = it },
            accent = if (subMode == StreamSubMode.Library) RayCyan else RayCoral,
            modifier = Modifier.fillMaxWidth()
        )

        statusMsg?.let { msg ->
            GlassCard(
                cornerRadius = 12.dp,
                containerColor = if (statusIsError) RayCoral.copy(alpha = 0.16f) else RayCyan.copy(alpha = 0.14f),
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 9.dp)
            ) {
                Text(
                    text = msg,
                    color = if (statusIsError) RayCoral else RayCyan,
                    fontSize = 12.sp,
                    fontWeight = FontWeight.Medium
                )
            }
        }

        if (subMode == StreamSubMode.Party) {
            LazyColumn(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                item {
                    GlassCard {
                        SectionHeader(
                            title = "Join GameShare Party (P2–P4)",
                            subtitle = "Connect directly to a host Mac's live GameShare party with its 6-character code.",
                            trailing = { StatusPill(label = "Multiplayer", accent = RayCoral, showDot = false) }
                        )
                        Spacer(Modifier.height(12.dp))
                        OutlinedTextField(
                            value = gsHostInput,
                            onValueChange = { gsHostInput = it },
                            label = { Text("Host Mac IP (e.g. 10.0.0.28)") },
                            singleLine = true,
                            colors = rayTextFieldColors(),
                            modifier = Modifier.fillMaxWidth()
                        )
                        Spacer(Modifier.height(8.dp))
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            OutlinedTextField(
                                value = gsPortInput,
                                onValueChange = { gsPortInput = it },
                                label = { Text("Port") },
                                singleLine = true,
                                colors = rayTextFieldColors(),
                                modifier = Modifier.weight(1f)
                            )
                            OutlinedTextField(
                                value = gsCodeInput,
                                onValueChange = { gsCodeInput = it.uppercase() },
                                label = { Text("6-Char Join Code") },
                                singleLine = true,
                                colors = rayTextFieldColors(),
                                modifier = Modifier.weight(1.6f)
                            )
                        }
                        Spacer(Modifier.height(12.dp))
                        RayPrimaryButton(
                            text = if (busy) "Joining Party…" else "Join Party Stream",
                            enabled = !busy && gsHostInput.isNotBlank() && gsCodeInput.isNotBlank(),
                            accent = RayCoral,
                            modifier = Modifier.fillMaxWidth(),
                            onClick = {
                                val host = gsHostInput.trim()
                                prefs.lastPartyHost = host
                                busy = true
                                statusMsg = null
                                scope.launch {
                                    val res = withContext(Dispatchers.IO) {
                                        JSONObject(
                                            startStreamSessionSerialized {
                                                RayBridge.joinGameShareParty(
                                                    host,
                                                    gsPortInput.toIntOrNull() ?: 41818,
                                                    gsCodeInput.trim(),
                                                    "NX18 Ray Android"
                                                )
                                            }
                                        )
                                    }
                                    busy = false
                                    if (res.optBoolean("ok")) {
                                        onStreamStarted(res.getJSONObject("data"))
                                    } else {
                                        statusIsError = true
                                        statusMsg = res.optString("error")
                                    }
                                }
                            }
                        )
                    }
                }
            }
        } else if (!macStatus.optBoolean("paired")) {
            LazyColumn(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                item {
                    GlassCard {
                        SectionHeader(
                            title = "Pair with Mac NX 18 Beam",
                            subtitle = "Enter your Mac LAN IP and the 6-digit code from Beam Sync settings. WAN / Cellular Remote Tunnel credentials are saved automatically."
                        )
                        Spacer(Modifier.height(12.dp))
                        OutlinedTextField(
                            value = hostInput,
                            onValueChange = { hostInput = it },
                            label = { Text("Mac IP (e.g. 10.0.0.28)") },
                            singleLine = true,
                            colors = rayTextFieldColors(),
                            modifier = Modifier.fillMaxWidth()
                        )
                        Spacer(Modifier.height(8.dp))
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            OutlinedTextField(
                                value = portInput,
                                onValueChange = { portInput = it },
                                label = { Text("Port") },
                                singleLine = true,
                                colors = rayTextFieldColors(),
                                modifier = Modifier.weight(1f)
                            )
                            OutlinedTextField(
                                value = codeInput,
                                onValueChange = { codeInput = it },
                                label = { Text("6-Digit Pairing Code") },
                                singleLine = true,
                                colors = rayTextFieldColors(),
                                modifier = Modifier.weight(1.6f)
                            )
                        }
                        Spacer(Modifier.height(12.dp))
                        RayPrimaryButton(
                            text = if (busy) "Pairing…" else "Pair Mac",
                            enabled = !busy && hostInput.isNotBlank() && codeInput.isNotBlank(),
                            modifier = Modifier.fillMaxWidth(),
                            onClick = {
                                val host = hostInput.trim()
                                prefs.lastMacHost = host
                                busy = true
                                statusMsg = null
                                scope.launch {
                                    val res = withContext(Dispatchers.IO) {
                                        JSONObject(
                                            RayBridge.pairWithMac(
                                                host,
                                                portInput.toIntOrNull() ?: 41818,
                                                codeInput.trim(),
                                                "NX18 Ray Android"
                                            )
                                        )
                                    }
                                    busy = false
                                    if (res.optBoolean("ok")) {
                                        val hasRemote = res.getJSONObject("data").optBoolean("has_remote")
                                        statusIsError = false
                                        statusMsg = "Paired with Mac! Remote WAN tunnel ready: ${if (hasRemote) "Yes" else "No"}"
                                        refresh(clearMediaCache = true)
                                    } else {
                                        statusIsError = true
                                        statusMsg = res.optString("error")
                                    }
                                }
                            }
                        )
                    }
                }
            }
        } else {
            // Paired Mac status bar + quick codec selector
            GlassCard(
                cornerRadius = 16.dp,
                contentPadding = PaddingValues(horizontal = 14.dp, vertical = 11.dp)
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            Text(
                                text = macStatus.optString("mac_name", "Mac Beam"),
                                color = TextPrimary,
                                fontWeight = FontWeight.Bold,
                                fontSize = 15.sp,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                            val isRemote = macStatus.optBoolean("using_remote")
                            StatusPill(
                                label = if (isRemote) "WAN Tunnel" else "LAN Direct",
                                accent = if (isRemote) RayCoral else RayEmerald
                            )
                        }
                        Spacer(Modifier.height(3.dp))
                        val resolvedCodec = if (selectedCodec == "auto") AndroidCodecProbe.preferredCodec() else selectedCodec
                        val hdrTag = if (hdrEnabled && resolvedCodec != "h264") "HDR10" else "SDR"
                        Text(
                            text = "${prefs.resHeight}p${prefs.fps} · ${prefs.bitrateKbps / 1000} Mbps · $hdrTag · ${games.size} streamable",
                            color = TextMuted,
                            fontSize = 11.sp,
                            fontFamily = FontFamily.Monospace
                        )
                    }
                    TextButton(
                        onClick = { refresh(clearMediaCache = true) },
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp)
                    ) {
                        Text("Refresh", color = RayCyan, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                    }
                    TextButton(
                        onClick = {
                            RayBridge.unpairMac()
                            GameMediaCache.clearAll()
                            games = emptyList()
                            refresh()
                        },
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp)
                    ) {
                        Text("Unpair", color = RayCoral, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                    }
                }
                Spacer(Modifier.height(8.dp))
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    SegmentedPills(
                        options = listOf(
                            "auto" to "Auto",
                            "av1" to "AV1",
                            "hevc" to "HEVC",
                            "h264" to "H.264"
                        ),
                        selected = selectedCodec,
                        onSelect = {
                            selectedCodec = it
                            prefs.codec = it
                        },
                        modifier = Modifier.weight(1f)
                    )
                    val resolvedCodec = if (selectedCodec == "auto") AndroidCodecProbe.preferredCodec() else selectedCodec
                    val hdrActive = hdrEnabled && resolvedCodec != "h264"
                    Box(
                        modifier = Modifier
                            .clip(RoundedCornerShape(11.dp))
                            .background(if (hdrActive) RayCoral.copy(alpha = 0.24f) else GlassInput)
                            .border(
                                1.dp,
                                if (hdrActive) RayCoral.copy(alpha = 0.65f) else BorderSubtle,
                                RoundedCornerShape(11.dp)
                            )
                            .clickable {
                                hdrEnabled = !hdrEnabled
                                prefs.hdr10 = hdrEnabled
                            }
                            .padding(horizontal = 10.dp, vertical = 8.dp)
                    ) {
                        Text(
                            text = if (hdrEnabled) "HDR On" else "HDR Off",
                            color = if (hdrActive) RayCoral else TextMuted,
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Bold
                        )
                    }
                }
            }

            if (games.size > 4) {
                OutlinedTextField(
                    value = searchQuery,
                    onValueChange = { searchQuery = it },
                    placeholder = { Text("Search streamable games…", color = TextMuted, fontSize = 13.sp) },
                    singleLine = true,
                    shape = RoundedCornerShape(14.dp),
                    colors = rayTextFieldColors(),
                    modifier = Modifier.fillMaxWidth()
                )
            }

            if (loadingGames && games.isEmpty()) {
                Box(modifier = Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        CircularProgressIndicator(color = RayCyan, strokeWidth = 2.5.dp, modifier = Modifier.size(30.dp))
                        Text("Loading Mac library…", color = TextMuted, fontSize = 13.sp)
                    }
                }
            } else if (filteredGames.isEmpty()) {
                Box(modifier = Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                    GlassCard(modifier = Modifier.fillMaxWidth()) {
                        Text(
                            text = if (games.isEmpty()) "No streamable games found on this Mac." else "No games match \"$searchQuery\".",
                            color = TextSecondary,
                            fontWeight = FontWeight.SemiBold,
                            fontSize = 14.sp
                        )
                        Spacer(Modifier.height(4.dp))
                        Text(
                            text = "Make sure Beam Sync is running on your Mac and your Virtual Carts are indexed.",
                            color = TextMuted,
                            fontSize = 12.sp
                        )
                    }
                }
            } else {
                LazyVerticalGrid(
                    columns = GridCells.Adaptive(minSize = 162.dp),
                    modifier = Modifier.weight(1f).fillMaxWidth(),
                    contentPadding = PaddingValues(bottom = 16.dp),
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    items(filteredGames, key = { it.optString("title_id") }) { game ->
                        val tid = game.optString("title_id")
                        val isHighlighted = dualActive && (
                            dualLibraryState.highlightedTitleId == tid ||
                                (dualLibraryState.highlightedTitleId == null && filteredGames.firstOrNull()?.optString("title_id") == tid)
                            )
                        UniformGameCard(
                            game = game,
                            fps = prefs.fps,
                            busy = busy,
                            isHighlighted = isHighlighted,
                            onSelect = { dualLibraryState.highlightedTitleId = tid },
                            onPlay = {
                                dualLibraryState.highlightedTitleId = tid
                                launchGame(game)
                            }
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun UniformGameCard(
    game: JSONObject,
    fps: Int,
    busy: Boolean,
    isHighlighted: Boolean = false,
    onSelect: (() -> Unit)? = null,
    onPlay: () -> Unit
) {
    val titleId = remember(game) { game.optString("title_id") }
    val title = remember(game) { game.optString("title", titleId) }
    val version = remember(game) { normalizeVersionLabel(game.optString("version", "")) }

    var coverArt by remember(titleId) { mutableStateOf<ImageBitmap?>(GameMediaCache.getCachedArt(titleId)) }
    var gameLogo by remember(titleId) { mutableStateOf<ImageBitmap?>(GameMediaCache.getCachedLogo(titleId)) }

    LaunchedEffect(titleId) {
        if (coverArt == null) {
            coverArt = withContext(Dispatchers.IO) { GameMediaCache.loadArtSync(titleId) }
        }
        if (gameLogo == null) {
            gameLogo = withContext(Dispatchers.IO) { GameMediaCache.loadLogoSync(titleId) }
        }
    }

    GlassCard(
        modifier = Modifier
            .fillMaxWidth()
            .height(248.dp)
            .then(
                if (isHighlighted) {
                    Modifier.border(2.dp, RayCyan.copy(alpha = 0.85f), RoundedCornerShape(16.dp))
                } else {
                    Modifier
                }
            )
            .then(
                if (onSelect != null) {
                    Modifier.clickable { onSelect() }
                } else {
                    Modifier
                }
            ),
        cornerRadius = 16.dp,
        contentPadding = PaddingValues(0.dp)
    ) {
        // 16:9 Cover Art Header (fixed 102.dp)
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .height(102.dp)
                .background(
                    Brush.linearGradient(
                        listOf(Color(0xFF14213A), Color(0xFF1D1730), Color(0xFF0E1524))
                    )
                )
        ) {
            val art = coverArt
            if (art != null) {
                Image(
                    bitmap = art,
                    contentDescription = title,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.fillMaxSize()
                )
            } else {
                Image(
                    painter = painterResource(id = R.drawable.ic_ray_emblem),
                    contentDescription = null,
                    contentScale = ContentScale.Fit,
                    alpha = 0.28f,
                    modifier = Modifier
                        .size(54.dp)
                        .align(Alignment.Center)
                )
            }

            // Bottom gradient scrim for clean visual transition into glass body
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(44.dp)
                    .align(Alignment.BottomCenter)
                    .background(
                        Brush.verticalGradient(
                            listOf(Color.Transparent, Color(0xD8111827))
                        )
                    )
            )

            // Top-right FPS pill
            Box(
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(7.dp)
                    .clip(RoundedCornerShape(8.dp))
                    .background(Color(0xB3090E18))
                    .border(1.dp, Color(0x33FFFFFF), RoundedCornerShape(8.dp))
                    .padding(horizontal = 7.dp, vertical = 2.dp)
            ) {
                Text(
                    text = "$fps FPS",
                    color = RayCyan,
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Bold,
                    fontFamily = FontFamily.Monospace
                )
            }
        }

        // Uniform Body: Fixed 52.dp Logo Slot + 24.dp Meta + Bottom-Pinned Play Button
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(horizontal = 11.dp, vertical = 9.dp)
        ) {
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(52.dp),
                contentAlignment = Alignment.Center
            ) {
                val logo = gameLogo
                if (logo != null) {
                    Image(
                        bitmap = logo,
                        contentDescription = title,
                        contentScale = ContentScale.Fit,
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(max = 46.dp)
                    )
                } else {
                    Text(
                        text = title,
                        color = TextPrimary,
                        fontWeight = FontWeight.Bold,
                        fontSize = 13.sp,
                        lineHeight = 16.sp,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        textAlign = TextAlign.Center
                    )
                }
            }

            Spacer(Modifier.height(4.dp))

            val metaLine = if (gameLogo != null) {
                if (version.isNotEmpty()) "$title · $version" else title
            } else {
                if (version.isNotEmpty()) "$version · ${titleId.takeLast(8)}" else titleId
            }
            Text(
                text = metaLine,
                color = TextMuted,
                fontSize = 10.sp,
                fontFamily = if (gameLogo != null) FontFamily.Default else FontFamily.Monospace,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                textAlign = TextAlign.Center,
                modifier = Modifier.fillMaxWidth()
            )

            Spacer(Modifier.weight(1f))

            RayPrimaryButton(
                text = "Play Stream",
                enabled = !busy,
                onClick = onPlay,
                modifier = Modifier
                    .fillMaxWidth()
                    .height(36.dp)
            )
        }
    }
}

@Composable
private fun FullScreenStreamView(
    session: JSONObject,
    prefs: RayPrefs,
    player: AndroidStreamPlayer,
    dualCompanionActive: Boolean,
    onClose: () -> Unit
) {
    val context = LocalContext.current
    val view = LocalView.current

    val initialW = remember(session) { session.optInt("width", 1920).coerceAtLeast(16) }
    val initialH = remember(session) { session.optInt("height", 1080).coerceAtLeast(16) }
    val sessionHdr = remember(session) { session.optBoolean("hdr", false) }
    val allowHdr = remember(prefs.hdr10) { prefs.hdr10 }
    var activeHdr by remember(sessionHdr) { mutableStateOf(sessionHdr) }
    var showPad by remember(dualCompanionActive) { mutableStateOf(if (dualCompanionActive) false else prefs.autoShowPad) }
    var hudVisible by remember { mutableStateOf(false) }

    val assignedPlayer = remember(session) { session.optInt("assigned_player", 0) }
    val joinCode = remember(session) { session.optString("join_code", "").takeIf { it.isNotBlank() } }

    val topTapTracker = remember {
        object {
            var lastTapMs = 0L
            var lastX = 0f
            var lastY = 0f
            var suppressTouchUntilUp = false

            fun onTopZoneTap(winX: Float, winY: Float, rootHeight: Int, density: Float): Boolean {
                val topZoneH = maxOf(rootHeight * 0.18f, 96f * density)
                if (winY > topZoneH) {
                    lastTapMs = 0L
                    return false
                }
                val nowMs = System.nanoTime() / 1_000_000L
                val isDouble = lastTapMs > 0L &&
                    (nowMs - lastTapMs) in 40L..360L &&
                    hypot(winX - lastX, winY - lastY) <= 72f * density
                if (isDouble) {
                    lastTapMs = 0L
                    return true
                }
                lastTapMs = nowMs
                lastX = winX
                lastY = winY
                return false
            }
        }
    }

    val window = remember(context) { context.findActivity()?.window }

    // Update window colorMode dynamically on mid-session HDR->SDR fallback without tearing down the stream.
    LaunchedEffect(window, allowHdr, activeHdr) {
        if (Build.VERSION.SDK_INT >= 26) {
            window?.colorMode = if (allowHdr && activeHdr) {
                ActivityInfo.COLOR_MODE_HDR
            } else {
                ActivityInfo.COLOR_MODE_DEFAULT
            }
        }
    }

    // Sticky immersive fullscreen + keep screen awake + Activity gamepad routing
    DisposableEffect(view, player) {
        val activity = context.findActivity() as? MainActivity
        player.onHdrStateChanged = { isHdr ->
            view.post { activeHdr = isHdr }
        }
        activity?.attachStreamSession(player) {
            view.post { hudVisible = !hudVisible }
        }
        val controller = window?.let { WindowCompat.getInsetsController(it, view) }
        window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        controller?.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        controller?.hide(WindowInsetsCompat.Type.systemBars())
        onDispose {
            player.onHdrStateChanged = null
            activity?.detachStreamSession(player)
            if (Build.VERSION.SDK_INT >= 26) {
                window?.colorMode = ActivityInfo.COLOR_MODE_DEFAULT
            }
            window?.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            controller?.show(WindowInsetsCompat.Type.systemBars())
        }
    }

    val streamAspect = (initialW.toFloat() / initialH.toFloat()).coerceIn(1.0f, 2.5f)

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black)
            .pointerInput(view) {
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false)
                    val density = view.resources.displayMetrics.density
                    if (topTapTracker.onTopZoneTap(down.position.x, down.position.y, view.height, density)) {
                        hudVisible = !hudVisible
                    }
                }
            },
        contentAlignment = Alignment.Center
    ) {
        AndroidView(
            modifier = Modifier
                .fillMaxSize()
                .aspectRatio(streamAspect, matchHeightConstraintsFirst = false),
            factory = { ctx ->
                SurfaceView(ctx).apply {
                    defaultFocusHighlightEnabled = false
                    isFocusable = true
                    isFocusableInTouchMode = true
                    post {
                        (parent as? android.view.View)?.defaultFocusHighlightEnabled = false
                        requestFocus()
                    }
                    holder.addCallback(object : SurfaceHolder.Callback {
                        override fun surfaceCreated(holder: SurfaceHolder) {
                            player.start(
                                holder.surface,
                                session.optInt("width", 1920),
                                session.optInt("height", 1080),
                                session.optString("codec", "h264"),
                                fps = session.optInt("fps", prefs.fps),
                                allowHdr = allowHdr,
                                initialStreamHdr = sessionHdr
                            )
                        }
                        override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}
                        override fun surfaceDestroyed(holder: SurfaceHolder) { player.stopIfSurface(holder.surface) }
                    })
                    val rootLoc = IntArray(2)
                    setOnTouchListener { v, ev ->
                        when (ev.actionMasked) {
                            MotionEvent.ACTION_DOWN -> {
                                topTapTracker.suppressTouchUntilUp = false
                                if (ev.pointerCount == 1) {
                                    view.getLocationOnScreen(rootLoc)
                                    val winX = ev.rawX - rootLoc[0]
                                    val winY = ev.rawY - rootLoc[1]
                                    val density = view.resources.displayMetrics.density
                                    if (topTapTracker.onTopZoneTap(winX, winY, view.height, density)) {
                                        topTapTracker.suppressTouchUntilUp = true
                                        player.touchFloats = null
                                        hudVisible = !hudVisible
                                        return@setOnTouchListener true
                                    }
                                }
                            }
                            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                                if (topTapTracker.suppressTouchUntilUp) {
                                    topTapTracker.suppressTouchUntilUp = false
                                    player.touchFloats = null
                                    return@setOnTouchListener true
                                }
                                player.touchFloats = null
                                return@setOnTouchListener true
                            }
                            else -> {
                                if (topTapTracker.suppressTouchUntilUp) {
                                    return@setOnTouchListener true
                                }
                            }
                        }
                        val w = v.width.coerceAtLeast(1).toFloat()
                        val h = v.height.coerceAtLeast(1).toFloat()
                        val count = ev.pointerCount.coerceAtMost(4)
                        val arr = FloatArray(count * 3)
                        for (i in 0 until count) {
                            arr[i * 3] = ev.getPointerId(i).toFloat()
                            arr[i * 3 + 1] = (ev.getX(i) / w).coerceIn(0f, 1f)
                            arr[i * 3 + 2] = (ev.getY(i) / h).coerceIn(0f, 1f)
                        }
                        player.touchFloats = arr
                        true
                    }
                }
            }
        )

        if (showPad) {
            VirtualGamepadOverlay(
                onButtonChange = { bit, pressed ->
                    player.updateOverlayButton(bit, pressed)
                },
                onLeftStick = { nx, ny ->
                    player.lx = (nx.coerceIn(-1f, 1f) * 32767f).toInt()
                    player.ly = (ny.coerceIn(-1f, 1f) * 32767f).toInt()
                },
                onRightStick = { nx, ny ->
                    player.rx = (nx.coerceIn(-1f, 1f) * 32767f).toInt()
                    player.ry = (ny.coerceIn(-1f, 1f) * 32767f).toInt()
                }
            )
        }

        StreamHudBar(
            player = player,
            session = session,
            assignedPlayer = assignedPlayer,
            joinCode = joinCode,
            hudVisible = hudVisible,
            showPad = showPad,
            onTogglePad = { showPad = !showPad },
            onHideHud = { hudVisible = false },
            onClose = onClose
        )
    }
}

@Composable
private fun BoxScope.StreamHudBar(
    player: AndroidStreamPlayer,
    session: JSONObject,
    assignedPlayer: Int,
    joinCode: String?,
    hudVisible: Boolean,
    showPad: Boolean,
    onTogglePad: () -> Unit,
    onHideHud: () -> Unit,
    onClose: () -> Unit
) {
    var streamW by remember(session) { mutableIntStateOf(session.optInt("width", 1920).coerceAtLeast(16)) }
    var streamH by remember(session) { mutableIntStateOf(session.optInt("height", 1080).coerceAtLeast(16)) }
    var codecLabel by remember(session) { mutableStateOf(session.optString("codec", "HEVC").uppercase()) }
    var liveFps by remember { mutableIntStateOf(session.optInt("fps", 60)) }
    var rttMs by remember { mutableDoubleStateOf(0.0) }
    var jitterMs by remember { mutableDoubleStateOf(0.0) }
    var lossPct by remember { mutableDoubleStateOf(0.0) }
    var fecRecovered by remember { mutableLongStateOf(0L) }
    var decMs by remember { mutableFloatStateOf(0f) }
    var qDepth by remember { mutableIntStateOf(0) }
    var qTarget by remember { mutableIntStateOf(2) }
    var isTunnel by remember { mutableStateOf(false) }
    var errorBanner by remember { mutableStateOf<String?>(null) }

    var showStats by remember { mutableStateOf(true) }

    LaunchedEffect(player, hudVisible) {
        while (true) {
            delay(if (hudVisible) 400L else 1000L)
            try {
                val st = JSONObject(player.latestStatsJson)
                val err = if (st.isNull("error")) null else st.optString("error").takeIf { it.isNotBlank() }
                errorBanner = err
                if (hudVisible) {
                    val w = st.optInt("width", 0)
                    val h = st.optInt("height", 0)
                    if (w > 16 && h > 16) {
                        streamW = w
                        streamH = h
                    }
                    val cl = st.optString("codec_label", "")
                    if (cl.isNotBlank()) codecLabel = cl
                    val measuredFps = player.decodedFps
                    liveFps = if (measuredFps > 0) measuredFps else st.optInt("fps", liveFps)
                    rttMs = st.optDouble("rtt_ms", 0.0)
                    jitterMs = st.optDouble("jitter_ms", 0.0)
                    lossPct = st.optDouble("loss_pct", 0.0)
                    fecRecovered = st.optLong("fec_recovered", 0L)
                    decMs = player.latestDecodeMs
                    qDepth = player.queueDepth
                    qTarget = player.targetQueueDepth
                    isTunnel = st.optBoolean("is_tunnel", false)
                }
            } catch (_: Exception) {}
        }
    }

    errorBanner?.let { err ->
        Box(
            modifier = Modifier
                .align(Alignment.TopCenter)
                .padding(top = 66.dp)
                .clip(RoundedCornerShape(12.dp))
                .background(Color(0xEE3C0E18))
                .border(1.dp, RayCoral.copy(alpha = 0.6f), RoundedCornerShape(12.dp))
                .padding(horizontal = 14.dp, vertical = 6.dp)
        ) {
            Text(err, color = RayCoral, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
        }
    }

    if (hudVisible) {
        // Sleek translucent Beam Stream floating pill HUD
        Row(
            modifier = Modifier
                .align(Alignment.TopCenter)
                .padding(top = 12.dp, start = 12.dp, end = 12.dp)
                .clip(RoundedCornerShape(999.dp))
                .background(Color(0xD80D121C))
                .border(1.dp, Color(0x2EFFFFFF), RoundedCornerShape(999.dp))
                .padding(horizontal = 10.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Box(
                modifier = Modifier
                    .clip(RoundedCornerShape(999.dp))
                    .background(RayCoral)
                    .clickable { onClose() }
                    .padding(horizontal = 12.dp, vertical = 6.dp)
            ) {
                Text("End Stream", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 11.sp)
            }

            Text(
                text = "P${assignedPlayer + 1}",
                color = if (assignedPlayer == 0) RayCyan else RayCoral,
                fontFamily = FontFamily.Monospace,
                fontWeight = FontWeight.Bold,
                fontSize = 11.sp
            )
            if (joinCode != null) {
                Text(
                    text = joinCode,
                    color = TextSecondary,
                    fontFamily = FontFamily.Monospace,
                    fontSize = 11.sp
                )
            }

            Text(
                text = "${streamW}×${streamH} · $codecLabel · $liveFps fps",
                color = TextPrimary,
                fontFamily = FontFamily.Monospace,
                fontSize = 11.sp,
                maxLines = 1
            )

            if (showStats) {
                val netTag = if (isTunnel) "WAN" else "LAN"
                Text(
                    text = "$netTag · RTT ${"%.1f".format(rttMs)}ms · Jit ${"%.0f".format(jitterMs)}ms · Q $qDepth/$qTarget · Dec ${"%.1f".format(decMs)}ms · Loss ${"%.1f".format(lossPct)}% · FEC $fecRecovered",
                    color = RayCyan,
                    fontFamily = FontFamily.Monospace,
                    fontSize = 10.sp,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false)
                )
            }

            HudToggleChip(label = "Stats", active = showStats, onClick = { showStats = !showStats })
            HudToggleChip(label = "Pad", active = showPad, onClick = onTogglePad)
            HudToggleChip(label = "Hide", active = false, onClick = onHideHud)
        }
    }
}

@Composable
private fun HudToggleChip(label: String, active: Boolean, onClick: () -> Unit) {
    Box(
        modifier = Modifier
            .clip(RoundedCornerShape(999.dp))
            .background(if (active) RayCyan.copy(alpha = 0.24f) else Color(0x33FFFFFF))
            .border(1.dp, if (active) RayCyan.copy(alpha = 0.65f) else Color(0x28FFFFFF), RoundedCornerShape(999.dp))
            .clickable { onClick() }
            .padding(horizontal = 9.dp, vertical = 5.dp)
    ) {
        Text(
            text = label,
            color = if (active) RayCyan else TextSecondary,
            fontSize = 10.sp,
            fontWeight = FontWeight.SemiBold
        )
    }
}

@Composable
private fun BoxScope.VirtualGamepadOverlay(
    onButtonChange: (Long, Boolean) -> Unit,
    onLeftStick: (Float, Float) -> Unit,
    onRightStick: (Float, Float) -> Unit
) {
    // Left cluster: ZL / L / - / L3 + Virtual Left Stick + Compact D-Pad
    Column(
        modifier = Modifier
            .align(Alignment.BottomStart)
            .padding(start = 18.dp, bottom = 16.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp),
        horizontalAlignment = Alignment.Start
    ) {
        Row(horizontalArrangement = Arrangement.spacedBy(7.dp)) {
            PadButton("ZL", 1L shl 8, 50.dp, 32.dp, onButtonChange)
            PadButton("L", 1L shl 6, 50.dp, 32.dp, onButtonChange)
            PadButton("−", 1L shl 11, 36.dp, 32.dp, onButtonChange)
            PadButton("L3", 1L shl 4, 38.dp, 32.dp, onButtonChange)
        }
        Row(
            verticalAlignment = Alignment.Bottom,
            horizontalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            VirtualThumbstick(
                label = "L",
                accent = RayCyan,
                onMove = onLeftStick
            )
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(3.dp)) {
                PadButton("▲", 1L shl 13, 38.dp, 38.dp, onButtonChange)
                Row(horizontalArrangement = Arrangement.spacedBy(32.dp)) {
                    PadButton("◀", 1L shl 12, 38.dp, 38.dp, onButtonChange)
                    PadButton("▶", 1L shl 14, 38.dp, 38.dp, onButtonChange)
                }
                PadButton("▼", 1L shl 15, 38.dp, 38.dp, onButtonChange)
            }
        }
    }

    // Right cluster: R3 / + / R / ZR + Virtual Right Stick + ABXY Diamond
    Column(
        modifier = Modifier
            .align(Alignment.BottomEnd)
            .padding(end = 18.dp, bottom = 16.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp),
        horizontalAlignment = Alignment.End
    ) {
        Row(horizontalArrangement = Arrangement.spacedBy(7.dp)) {
            PadButton("R3", 1L shl 5, 38.dp, 32.dp, onButtonChange)
            PadButton("+", 1L shl 10, 36.dp, 32.dp, onButtonChange)
            PadButton("R", 1L shl 7, 50.dp, 32.dp, onButtonChange)
            PadButton("ZR", 1L shl 9, 50.dp, 32.dp, onButtonChange)
        }
        Row(
            verticalAlignment = Alignment.Bottom,
            horizontalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            VirtualThumbstick(
                label = "R",
                accent = RayCoral,
                onMove = onRightStick
            )
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(3.dp)) {
                PadButton("X", 1L shl 2, 42.dp, 42.dp, onButtonChange, round = true)
                Row(horizontalArrangement = Arrangement.spacedBy(34.dp)) {
                    PadButton("Y", 1L shl 3, 42.dp, 42.dp, onButtonChange, round = true)
                    PadButton("A", 1L shl 0, 42.dp, 42.dp, onButtonChange, round = true, accent = RayCoral)
                }
                PadButton("B", 1L shl 1, 42.dp, 42.dp, onButtonChange, round = true)
            }
        }
    }
}

@Composable
private fun VirtualThumbstick(
    label: String,
    accent: Color,
    sizeDp: Dp = 104.dp,
    knobDp: Dp = 42.dp,
    onMove: (Float, Float) -> Unit
) {
    var knobOffset by remember { mutableStateOf(Offset.Zero) }
    var active by remember { mutableStateOf(false) }

    Box(
        modifier = Modifier
            .size(sizeDp)
            .clip(CircleShape)
            .background(Color(0x55101828))
            .border(1.5.dp, if (active) accent.copy(alpha = 0.85f) else Color(0x55FFFFFF), CircleShape)
            .pointerInput(label) {
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false)
                    active = true
                    val cx = size.width / 2f
                    val cy = size.height / 2f
                    val maxR = (minOf(size.width, size.height) / 2f) * 0.62f

                    fun update(pos: Offset) {
                        var dx = pos.x - cx
                        var dy = pos.y - cy
                        val dist = hypot(dx, dy)
                        if (dist > maxR && dist > 0.001f) {
                            dx = dx / dist * maxR
                            dy = dy / dist * maxR
                        }
                        knobOffset = Offset(dx, dy)
                        onMove((dx / maxR).coerceIn(-1f, 1f), (-dy / maxR).coerceIn(-1f, 1f))
                    }

                    update(down.position)
                    while (true) {
                        val ev = awaitPointerEvent()
                        val ch = ev.changes.firstOrNull { it.id == down.id } ?: break
                        if (!ch.pressed) break
                        update(ch.position)
                    }
                    active = false
                    knobOffset = Offset.Zero
                    onMove(0f, 0f)
                }
            },
        contentAlignment = Alignment.Center
    ) {
        Box(
            modifier = Modifier
                .offset { IntOffset(knobOffset.x.roundToInt(), knobOffset.y.roundToInt()) }
                .size(knobDp)
                .clip(CircleShape)
                .background(if (active) accent.copy(alpha = 0.55f) else Color(0x881B263B))
                .border(1.5.dp, if (active) accent else Color(0x88FFFFFF), CircleShape),
            contentAlignment = Alignment.Center
        ) {
            Text(label, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 12.sp)
        }
    }
}

@Composable
private fun PadButton(
    label: String,
    bit: Long,
    width: Dp,
    height: Dp,
    onButtonChange: (Long, Boolean) -> Unit,
    round: Boolean = false,
    accent: Color = RayCyan
) {
    var pressed by remember { mutableStateOf(false) }
    val shape = if (round) CircleShape else RoundedCornerShape(10.dp)
    Box(
        modifier = Modifier
            .size(width, height)
            .clip(shape)
            .background(if (pressed) accent.copy(alpha = 0.48f) else Color(0x66131823))
            .border(1.dp, if (pressed) accent else Color(0x77FFFFFF), shape)
            .pointerInput(bit) {
                awaitEachGesture {
                    awaitFirstDown(requireUnconsumed = false)
                    pressed = true
                    onButtonChange(bit, true)
                    waitForUpOrCancellation()
                    pressed = false
                    onButtonChange(bit, false)
                }
            },
        contentAlignment = Alignment.Center
    ) {
        Text(label, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 12.sp)
    }
}

@Composable
private fun CartsToolsScreen(
    context: Context,
    initialNxUri: Uri? = null,
    onNxHandled: () -> Unit = {}
) {
    val scope = rememberCoroutineScope()
    val cartsDir = remember { File(context.filesDir, "carts").apply { mkdirs() } }
    var serverInfo by remember { mutableStateOf<JSONObject?>(null) }
    var statusText by remember { mutableStateOf("Builds NX18-exclusive N18C Virtual Carts for Mac & iOS.") }
    var keysPath by remember { mutableStateOf<String?>(File(context.filesDir, "prod.keys").takeIf { it.isFile }?.absolutePath) }
    var basePath by remember { mutableStateOf<String?>(null) }
    var updatePath by remember { mutableStateOf<String?>(null) }
    var dlcPath by remember { mutableStateOf<String?>(null) }
    var playableMode by remember { mutableStateOf(true) }
    var compressZstd by remember { mutableStateOf(true) }
    var building by remember { mutableStateOf(false) }
    var buildFraction by remember { mutableFloatStateOf(0f) }
    var buildStep by remember { mutableStateOf("") }
    var builtCarts by remember { mutableStateOf<List<File>>(emptyList()) }
    var inspectedCart by remember { mutableStateOf<JSONObject?>(null) }

    LaunchedEffect(initialNxUri) {
        val uri = initialNxUri ?: return@LaunchedEffect
        statusText = "Inspecting Virtual Cart (.nx)…"
        val result = withContext(Dispatchers.IO) {
            try {
                val directFile = if (uri.scheme.equals("file", ignoreCase = true)) {
                    uri.path?.let { File(it) }?.takeIf { it.isFile && it.canRead() }
                } else null
                val targetFile = if (directFile != null) {
                    directFile
                } else {
                    stageUriToCache(context, uri, "opened_nx", "opened_cart.nx")?.let { File(it) }
                }
                if (targetFile == null) {
                    JSONObject().put("ok", false).put("error", "Could not read selected .nx file.")
                } else {
                    JSONObject(RayBridge.inspectNxJson(targetFile.absolutePath))
                        .put("file_name", targetFile.name)
                }
            } catch (e: Exception) {
                JSONObject().put("ok", false).put("error", e.message ?: "Failed to inspect .nx")
            }
        }
        if (result.optBoolean("ok")) {
            val data = result.optJSONObject("data") ?: JSONObject()
            data.put("file_name", result.optString("file_name", "cart.nx"))
            inspectedCart = data
            val sealed = if (data.optBoolean("is_nx18_sealed")) "N18C Sealed" else "Legacy NXAR"
            statusText = "Inspected ${data.optString("file_name")} ($sealed)."
        } else {
            statusText = "Inspect error: ${result.optString("error", "Unknown error")}"
        }
        onNxHandled()
    }

    fun reloadBuiltCarts() {
        builtCarts = cartsDir.listFiles()
            ?.filter { it.isFile && it.name.endsWith(".nx", ignoreCase = true) }
            ?.sortedByDescending { it.lastModified() }
            ?: emptyList()
    }

    LaunchedEffect(Unit) { reloadBuiltCarts() }

    LaunchedEffect(building) {
        if (building) {
            while (building) {
                val prog = withContext(Dispatchers.IO) {
                    try { JSONObject(RayBridge.getBuildProgressJson()) } catch (_: Exception) { JSONObject() }
                }
                buildFraction = prog.optDouble("fraction", buildFraction.toDouble()).toFloat().coerceIn(0f, 1f)
                val step = prog.optString("step", "")
                if (step.isNotBlank()) buildStep = step
                delay(150)
            }
        }
    }

    val keysPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) {
            scope.launch {
                val dst = File(context.filesDir, "prod.keys")
                val ok = withContext(Dispatchers.IO) {
                    try {
                        context.contentResolver.openInputStream(uri)?.use { inp ->
                            dst.outputStream().use { inp.copyTo(it) }
                        } != null
                    } catch (_: Exception) {
                        false
                    }
                }
                if (ok) {
                    keysPath = dst.absolutePath
                    statusText = "Imported prod.keys (contents never logged)."
                } else {
                    statusText = "Failed to import prod.keys."
                }
            }
        }
    }
    val basePicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) {
            scope.launch {
                statusText = "Staging base game package…"
                val staged = withContext(Dispatchers.IO) { stageUriToCache(context, uri, "picked_base", "base_pkg.nsp") }
                if (staged != null) {
                    basePath = staged
                    statusText = "Staged base: ${File(staged).name}"
                } else {
                    statusText = "Failed to stage selected base package."
                }
            }
        }
    }
    val updatePicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) {
            scope.launch {
                statusText = "Staging update package…"
                val staged = withContext(Dispatchers.IO) { stageUriToCache(context, uri, "picked_update", "update_pkg.nsp") }
                if (staged != null) {
                    updatePath = staged
                    statusText = "Staged update: ${File(staged).name}"
                } else {
                    statusText = "Failed to stage update package."
                }
            }
        }
    }
    val dlcPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) {
            scope.launch {
                statusText = "Staging DLC package…"
                val staged = withContext(Dispatchers.IO) { stageUriToCache(context, uri, "picked_dlc", "dlc_pkg.nsp") }
                if (staged != null) {
                    dlcPath = staged
                    statusText = "Staged DLC: ${File(staged).name}"
                } else {
                    statusText = "Failed to stage DLC package."
                }
            }
        }
    }

    LazyColumn(
        modifier = Modifier
            .fillMaxSize()
            .padding(horizontal = 16.dp, vertical = 12.dp),
        contentPadding = PaddingValues(bottom = 20.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        inspectedCart?.let { cart ->
            item {
                val apps = cart.optJSONArray("applications")
                val sealed = cart.optBoolean("is_nx18_sealed")
                val sealedLabel = if (sealed) "N18C Sealed" else "Legacy NXAR"
                GlassCard {
                    SectionHeader(
                        title = "Opened Virtual Cart: ${cart.optString("file_name", "cart.nx")}",
                        subtitle = "$sealedLabel · ${apps?.length() ?: 0} app(s)",
                        trailing = {
                            StatusPill(
                                label = sealedLabel,
                                accent = if (sealed) RayEmerald else RayCyan
                            )
                        }
                    )
                    if (apps != null && apps.length() > 0) {
                        val first = apps.optJSONObject(0)
                        if (first != null) {
                            Spacer(Modifier.height(6.dp))
                            Text(
                                "${first.optString("name", "Unknown")} [${first.optString("title_id", "")}]",
                                color = TextMuted,
                                fontSize = 12.sp,
                                fontFamily = FontFamily.Monospace
                            )
                        }
                    }
                }
            }
        }
        item {
            GlassCard {
                SectionHeader(
                    title = "N18C Virtual Cart Builder",
                    subtitle = statusText
                )
                Spacer(Modifier.height(12.dp))
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                    OutlinedButton(
                        onClick = { keysPicker.launch(arrayOf("*/*")) },
                        border = BorderStroke(1.dp, if (keysPath != null) RayEmerald.copy(alpha = 0.6f) else BorderSubtle),
                        modifier = Modifier.weight(1f)
                    ) {
                        Text(
                            if (keysPath != null) "prod.keys ✓" else "Import prod.keys",
                            color = if (keysPath != null) RayEmerald else TextPrimary,
                            fontSize = 12.sp,
                            maxLines = 1
                        )
                    }
                    OutlinedButton(
                        onClick = { basePicker.launch(arrayOf("*/*")) },
                        border = BorderStroke(1.dp, if (basePath != null) RayCyan.copy(alpha = 0.6f) else BorderSubtle),
                        modifier = Modifier.weight(1f)
                    ) {
                        Text(
                            if (basePath != null) "Base Ready ✓" else "Pick Base NSP/XCI",
                            color = if (basePath != null) RayCyan else TextPrimary,
                            fontSize = 12.sp,
                            maxLines = 1
                        )
                    }
                }
                Spacer(Modifier.height(8.dp))
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                    OutlinedButton(
                        onClick = { updatePicker.launch(arrayOf("*/*")) },
                        border = BorderStroke(1.dp, if (updatePath != null) RayCyan.copy(alpha = 0.5f) else BorderSubtle),
                        modifier = Modifier.weight(1f)
                    ) {
                        Text(
                            if (updatePath != null) "Update ✓" else "+ Update (Opt)",
                            color = if (updatePath != null) RayCyan else TextSecondary,
                            fontSize = 12.sp,
                            maxLines = 1
                        )
                    }
                    OutlinedButton(
                        onClick = { dlcPicker.launch(arrayOf("*/*")) },
                        border = BorderStroke(1.dp, if (dlcPath != null) RayCyan.copy(alpha = 0.5f) else BorderSubtle),
                        modifier = Modifier.weight(1f)
                    ) {
                        Text(
                            if (dlcPath != null) "DLC ✓" else "+ DLC (Opt)",
                            color = if (dlcPath != null) RayCyan else TextSecondary,
                            fontSize = 12.sp,
                            maxLines = 1
                        )
                    }
                }
                Spacer(Modifier.height(10.dp))
                SegmentedPills(
                    options = listOf(true to "Playable (Code + Data)", false to "Data-Only"),
                    selected = playableMode,
                    onSelect = { playableMode = it },
                    modifier = Modifier.fillMaxWidth()
                )
                Spacer(Modifier.height(8.dp))
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Zstd Compression", color = TextPrimary, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                        Text("Smaller .nx files with fast streaming decompression", color = TextMuted, fontSize = 11.sp)
                    }
                    Switch(
                        checked = compressZstd,
                        onCheckedChange = { compressZstd = it },
                        colors = SwitchDefaults.colors(checkedTrackColor = RayCyan, checkedThumbColor = Color(0xFF06101B))
                    )
                }

                if (building) {
                    Spacer(Modifier.height(10.dp))
                    GradientProgressBar(fraction = buildFraction)
                    Spacer(Modifier.height(6.dp))
                    Text(
                        text = if (buildStep.isNotBlank()) "${(buildFraction * 100).roundToInt()}% · $buildStep" else "Building Virtual Cart…",
                        color = RayCyan,
                        fontSize = 11.sp,
                        fontFamily = FontFamily.Monospace
                    )
                }

                Spacer(Modifier.height(12.dp))
                RayPrimaryButton(
                    text = if (building) "Building Virtual Cart…" else "Build N18C Virtual Cart (.nx)",
                    enabled = basePath != null && !building,
                    modifier = Modifier.fillMaxWidth(),
                    onClick = {
                        val bp = basePath ?: return@RayPrimaryButton
                        building = true
                        buildFraction = 0.02f
                        buildStep = "Starting build…"
                        scope.launch {
                            val baseStem = File(bp).nameWithoutExtension.take(28).ifBlank { "cart" }
                            val outPath = File(cartsDir, "${baseStem}_${System.currentTimeMillis() % 10000}.nx").absolutePath
                            val spec = JSONObject()
                                .put("base_path", bp)
                                .put("out_nx_path", outPath)
                                .put("playable_mode", playableMode)
                                .put("compress_zstd", compressZstd)
                            if (updatePath != null) spec.put("update_paths", JSONArray().put(updatePath))
                            if (dlcPath != null) spec.put("dlc_paths", JSONArray().put(dlcPath))
                            if (keysPath != null) spec.put("prod_keys_path", keysPath)
                            val res = withContext(Dispatchers.IO) { JSONObject(RayBridge.buildVirtualCartJson(spec.toString())) }
                            building = false
                            if (res.optBoolean("ok")) {
                                buildFraction = 1f
                                statusText = "Built N18C Virtual Cart: ${File(outPath).name}"
                                reloadBuiltCarts()
                            } else {
                                statusText = "Build error: ${res.optString("error")}"
                            }
                        }
                    }
                )
            }
        }

        item {
            GlassCard {
                SectionHeader(
                    title = "Beam Link LAN Cart Server",
                    subtitle = "Serve built .nx Virtual Carts from this Android device to your Mac, iPhone, or iPad.",
                    trailing = {
                        StatusPill(
                            label = if (serverInfo != null) "Live" else "Stopped",
                            accent = if (serverInfo != null) RayEmerald else TextMuted
                        )
                    }
                )
                Spacer(Modifier.height(10.dp))
                val info = serverInfo
                if (info != null) {
                    val endpoint = "http://${info.optString("ip")}:${info.optInt("port")}"
                    val code = info.optString("pairing_code")
                    GlassCard(
                        cornerRadius = 12.dp,
                        containerColor = GlassInput,
                        contentPadding = PaddingValues(12.dp)
                    ) {
                        Text(endpoint, color = RayCyan, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.Bold, fontSize = 13.sp)
                        Spacer(Modifier.height(4.dp))
                        Text("Pairing Code: $code · ${info.optInt("game_count")} cart(s)", color = TextSecondary, fontFamily = FontFamily.Monospace, fontSize = 12.sp)
                    }
                    Spacer(Modifier.height(10.dp))
                    RayPrimaryButton(
                        text = "Stop LAN Server",
                        accent = RayCoral,
                        modifier = Modifier.fillMaxWidth(),
                        onClick = {
                            scope.launch {
                                withContext(Dispatchers.IO) { RayBridge.stopLocalCartServer() }
                                serverInfo = null
                            }
                        }
                    )
                } else {
                    RayPrimaryButton(
                        text = "Start LAN Server",
                        modifier = Modifier.fillMaxWidth(),
                        onClick = {
                            scope.launch {
                                val res = withContext(Dispatchers.IO) {
                                    JSONObject(RayBridge.startLocalCartServer(cartsDir.absolutePath, 4818))
                                }
                                if (res.optBoolean("ok")) serverInfo = res.getJSONObject("data")
                                else statusText = res.optString("error")
                            }
                        }
                    )
                }
            }
        }

        if (builtCarts.isNotEmpty()) {
            item {
                GlassCard {
                    SectionHeader(
                        title = "Built Virtual Carts (${builtCarts.size})",
                        subtitle = "Stored locally and ready for Beam Link LAN transfer."
                    )
                    Spacer(Modifier.height(10.dp))
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        builtCarts.forEach { file ->
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(12.dp))
                                    .background(GlassInput)
                                    .border(1.dp, BorderSubtle, RoundedCornerShape(12.dp))
                                    .padding(horizontal = 12.dp, vertical = 9.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(file.name, color = TextPrimary, fontWeight = FontWeight.SemiBold, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    Text(formatBytes(file.length()), color = TextMuted, fontSize = 11.sp, fontFamily = FontFamily.Monospace)
                                }
                                TextButton(onClick = {
                                    scope.launch {
                                        val res = withContext(Dispatchers.IO) { JSONObject(RayBridge.inspectNxJson(file.absolutePath)) }
                                        statusText = if (res.optBoolean("ok")) {
                                            val d = res.getJSONObject("data")
                                            "Verified ${file.name}: ${d.optString("title", "OK")} (${d.optInt("block_count", 0)} blocks)"
                                        } else {
                                            "Verify failed: ${res.optString("error")}"
                                        }
                                    }
                                }) { Text("Verify", color = RayCyan, fontSize = 12.sp) }
                                TextButton(onClick = {
                                    file.delete()
                                    reloadBuiltCarts()
                                }) { Text("Delete", color = RayCoral, fontSize = 12.sp) }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun FriendsProfileScreen(
    context: Context,
    initialFriendLink: String?
) {
    val scope = rememberCoroutineScope()
    var profile by remember { mutableStateOf(JSONObject()) }
    var nameEdit by remember { mutableStateOf("") }
    var friendInput by remember { mutableStateOf(initialFriendLink ?: "") }
    var friends by remember { mutableStateOf<List<JSONObject>>(emptyList()) }
    var allMessages by remember { mutableStateOf<List<JSONObject>>(emptyList()) }
    var chatFriend by remember { mutableStateOf<JSONObject?>(null) }
    var chatDraft by remember { mutableStateOf("") }
    var msgText by remember { mutableStateOf<String?>(null) }

    fun reload() {
        scope.launch {
            val p = withContext(Dispatchers.IO) { JSONObject(RayBridge.getProfileJson()).optJSONObject("data") ?: JSONObject() }
            profile = p
            if (nameEdit.isEmpty()) nameEdit = p.optString("name", "Player")
            val snap = withContext(Dispatchers.IO) { JSONObject(RayBridge.getFriendsSnapshotJson()).optJSONObject("data") ?: JSONObject() }
            val arr = snap.optJSONArray("friends") ?: JSONArray()
            val out = mutableListOf<JSONObject>()
            for (i in 0 until arr.length()) out.add(arr.getJSONObject(i))
            friends = out
            val mArr = snap.optJSONArray("messages") ?: JSONArray()
            val mOut = mutableListOf<JSONObject>()
            for (i in 0 until mArr.length()) mOut.add(mArr.getJSONObject(i))
            allMessages = mOut
        }
    }

    val avatarPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) {
            scope.launch {
                val bytes = withContext(Dispatchers.IO) {
                    try {
                        context.contentResolver.openInputStream(uri)?.use { it.readBytes() }
                    } catch (_: Exception) {
                        null
                    }
                }
                if (bytes != null && bytes.isNotEmpty()) {
                    val res = withContext(Dispatchers.IO) { JSONObject(RayBridge.setProfileAvatar(bytes)) }
                    msgText = if (res.optBoolean("ok")) "Updated profile avatar." else res.optString("error")
                    reload()
                }
            }
        }
    }

    LaunchedEffect(initialFriendLink) {
        if (!initialFriendLink.isNullOrBlank()) {
            friendInput = initialFriendLink
        }
    }
    LaunchedEffect(Unit) { reload() }

    val avatarBitmap = remember(profile.optString("picture_base64")) {
        decodeBase64Avatar(profile.optString("picture_base64"))
    }
    val friendCode = profile.optString("friend_code", "—")
    val friendLink = profile.optString("friend_link", "")

    LazyColumn(
        modifier = Modifier
            .fillMaxSize()
            .padding(horizontal = 16.dp, vertical = 12.dp),
        contentPadding = PaddingValues(bottom = 20.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        msgText?.let { banner ->
            item {
                GlassCard(
                    cornerRadius = 12.dp,
                    containerColor = RayCyan.copy(alpha = 0.14f),
                    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 9.dp)
                ) {
                    Text(banner, color = RayCyan, fontSize = 12.sp, fontWeight = FontWeight.Medium)
                }
            }
        }

        item {
            GlassCard {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(14.dp)
                ) {
                    Box(
                        modifier = Modifier
                            .size(58.dp)
                            .clip(CircleShape)
                            .background(Brush.linearGradient(listOf(RayCyan, RayCoral)))
                            .border(2.dp, BorderTopLeft, CircleShape)
                            .clickable { avatarPicker.launch(arrayOf("image/*")) },
                        contentAlignment = Alignment.Center
                    ) {
                        if (avatarBitmap != null) {
                            Image(
                                bitmap = avatarBitmap,
                                contentDescription = "Profile Avatar",
                                contentScale = ContentScale.Crop,
                                modifier = Modifier.fillMaxSize()
                            )
                        } else {
                            val initial = profile.optString("name", "P").trim().take(1).uppercase().ifEmpty { "P" }
                            Text(initial, color = Color.White, fontWeight = FontWeight.ExtraBold, fontSize = 22.sp)
                        }
                    }

                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = profile.optString("name", "Player"),
                            color = TextPrimary,
                            fontWeight = FontWeight.Bold,
                            fontSize = 17.sp
                        )
                        Spacer(Modifier.height(2.dp))
                        Text(
                            text = friendCode,
                            color = RayCyan,
                            fontFamily = FontFamily.Monospace,
                            fontWeight = FontWeight.Bold,
                            fontSize = 12.sp
                        )
                        Text(
                            text = if (profile.optBoolean("linked_to_mac")) {
                                "Linked to ${profile.optString("linked_mac_name", "Mac")}"
                            } else {
                                "Tap avatar to change · Standalone identity"
                            },
                            color = TextMuted,
                            fontSize = 11.sp
                        )
                    }
                }

                Spacer(Modifier.height(10.dp))
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(
                        onClick = {
                            copyToClipboard(context, "NX18 Friend Code", friendCode)
                            msgText = "Copied Friend Code to clipboard."
                        },
                        border = BorderStroke(1.dp, BorderSubtle),
                        modifier = Modifier.weight(1f)
                    ) { Text("Copy Code", color = TextPrimary, fontSize = 12.sp) }
                    OutlinedButton(
                        onClick = {
                            if (friendLink.isNotBlank()) {
                                copyToClipboard(context, "NX18 Invite Link", friendLink)
                                msgText = "Copied nx18beam:// invite link."
                            }
                        },
                        enabled = friendLink.isNotBlank(),
                        border = BorderStroke(1.dp, BorderSubtle),
                        modifier = Modifier.weight(1f)
                    ) { Text("Copy Invite Link", color = RayCyan, fontSize = 12.sp) }
                }

                Spacer(Modifier.height(10.dp))
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    OutlinedTextField(
                        value = nameEdit,
                        onValueChange = { nameEdit = it },
                        label = { Text("Nickname") },
                        singleLine = true,
                        colors = rayTextFieldColors(),
                        modifier = Modifier.weight(1f)
                    )
                    RayPrimaryButton(
                        text = "Save",
                        onClick = {
                            val res = JSONObject(RayBridge.setProfileName(nameEdit))
                            msgText = if (res.optBoolean("ok")) "Saved nickname." else res.optString("error")
                            reload()
                        }
                    )
                }

                Spacer(Modifier.height(10.dp))
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    RayPrimaryButton(
                        text = "Link Mac Profile",
                        modifier = Modifier.weight(1f),
                        onClick = {
                            scope.launch {
                                val res = withContext(Dispatchers.IO) { JSONObject(RayBridge.syncProfileWithMac()) }
                                msgText = if (res.optBoolean("ok")) "Linked profile & keys with Mac!" else res.optString("error")
                                reload()
                            }
                        }
                    )
                    OutlinedButton(
                        onClick = {
                            scope.launch {
                                val res = withContext(Dispatchers.IO) { JSONObject(RayBridge.refreshSocialNow()) }
                                msgText = if (res.optBoolean("ok")) res.getJSONObject("data").optString("message") else res.optString("error")
                                reload()
                            }
                        },
                        border = BorderStroke(1.dp, BorderSubtle),
                        modifier = Modifier.weight(1f).height(40.dp)
                    ) { Text("Sync Relay", color = TextPrimary, fontSize = 13.sp) }
                }
            }
        }

        item {
            GlassCard(contentPadding = PaddingValues(14.dp)) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    OutlinedTextField(
                        value = friendInput,
                        onValueChange = { friendInput = it },
                        label = { Text("Add NX-XXXX-XXXX-XXXX or link") },
                        singleLine = true,
                        colors = rayTextFieldColors(),
                        modifier = Modifier.weight(1f)
                    )
                    RayPrimaryButton(
                        text = "Add",
                        enabled = friendInput.isNotBlank(),
                        onClick = {
                            scope.launch {
                                val res = withContext(Dispatchers.IO) { JSONObject(RayBridge.addFriend(friendInput)) }
                                msgText = if (res.optBoolean("ok")) {
                                    friendInput = ""
                                    "Friend request sent!"
                                } else {
                                    res.optString("error")
                                }
                                reload()
                            }
                        }
                    )
                }
            }
        }

        if (friends.isEmpty()) {
            item {
                GlassCard {
                    Text("No friends yet", color = TextSecondary, fontWeight = FontWeight.SemiBold, fontSize = 14.sp)
                    Spacer(Modifier.height(4.dp))
                    Text("Share your Friend Code or paste a friend's code above to start E2EE chat and see live presence.", color = TextMuted, fontSize = 12.sp)
                }
            }
        } else {
            items(friends, key = { it.optString("friendCode") }) { f ->
                val fCode = f.optString("friendCode")
                val fState = f.optString("state")
                val presence = f.optString("presence", "offline")
                val currentGame = f.optString("currentGameName", "")
                val unread = f.optInt("unreadCount", 0)
                val presenceColor = when (presence) {
                    "inGame" -> RayEmerald
                    "online" -> RayCyan
                    else -> TextMuted
                }
                val presenceText = when {
                    presence == "inGame" && currentGame.isNotBlank() -> "Playing $currentGame"
                    presence == "inGame" -> "In-Game"
                    presence == "online" -> "Online"
                    else -> "Offline"
                }

                GlassCard(cornerRadius = 15.dp, contentPadding = PaddingValues(13.dp)) {
                    Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Box(
                            modifier = Modifier
                                .size(10.dp)
                                .clip(CircleShape)
                                .background(presenceColor)
                        )
                        Spacer(Modifier.width(12.dp))
                        Column(modifier = Modifier.weight(1f)) {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                Text(f.optString("displayName", fCode), color = TextPrimary, fontWeight = FontWeight.SemiBold, fontSize = 14.sp)
                                if (unread > 0) {
                                    StatusPill(label = "$unread new", accent = RayCoral, showDot = false)
                                }
                            }
                            Text(
                                text = "$presenceText · $fCode",
                                color = if (presence == "inGame") RayEmerald else TextMuted,
                                fontSize = 11.sp,
                                fontFamily = FontFamily.Monospace,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                        if (fState == "pendingIncoming") {
                            RayPrimaryButton(
                                text = "Accept",
                                accent = RayEmerald,
                                onClick = {
                                    scope.launch {
                                        withContext(Dispatchers.IO) { RayBridge.acceptFriend(fCode) }
                                        reload()
                                    }
                                }
                            )
                        } else if (fState == "accepted") {
                            OutlinedButton(
                                onClick = { chatFriend = f },
                                border = BorderStroke(1.dp, RayCyan.copy(alpha = 0.5f))
                            ) { Text("Chat", color = RayCyan, fontSize = 12.sp) }
                        } else {
                            StatusPill(label = "Pending", accent = RayAmber, showDot = false)
                        }
                    }
                }
            }
        }
    }

    val activeFriend = chatFriend
    if (activeFriend != null) {
        val myCode = profile.optString("friend_code").uppercase()
        val peerCode = activeFriend.optString("friendCode").uppercase()
        val thread = remember(allMessages, peerCode) {
            allMessages.filter { it.optString("conversationID").uppercase() == peerCode }
        }
        AlertDialog(
            onDismissRequest = { chatFriend = null; chatDraft = "" },
            containerColor = GlassElevated,
            title = {
                Column {
                    Text(activeFriend.optString("displayName", peerCode), color = TextPrimary, fontWeight = FontWeight.Bold)
                    Text("E2EE · $peerCode", color = RayCyan, fontSize = 11.sp, fontFamily = FontFamily.Monospace)
                }
            },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (thread.isEmpty()) {
                        Text("No messages yet. Say hello!", color = TextMuted, fontSize = 12.sp)
                    } else {
                        LazyColumn(
                            modifier = Modifier.fillMaxWidth().heightIn(max = 260.dp),
                            verticalArrangement = Arrangement.spacedBy(6.dp)
                        ) {
                            items(thread) { m ->
                                val isMine = m.optString("senderCode").uppercase() == myCode
                                Box(
                                    modifier = Modifier.fillMaxWidth(),
                                    contentAlignment = if (isMine) Alignment.CenterEnd else Alignment.CenterStart
                                ) {
                                    Surface(
                                        color = if (isMine) RayCyan.copy(alpha = 0.22f) else GlassInput,
                                        shape = RoundedCornerShape(12.dp),
                                        border = BorderStroke(1.dp, if (isMine) RayCyan.copy(alpha = 0.4f) else BorderSubtle)
                                    ) {
                                        Text(
                                            m.optString("body"),
                                            color = TextPrimary,
                                            fontSize = 13.sp,
                                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp)
                                        )
                                    }
                                }
                            }
                        }
                    }
                    OutlinedTextField(
                        value = chatDraft,
                        onValueChange = { chatDraft = it },
                        label = { Text("Message") },
                        singleLine = true,
                        colors = rayTextFieldColors(),
                        modifier = Modifier.fillMaxWidth()
                    )
                }
            },
            confirmButton = {
                RayPrimaryButton(
                    text = "Send",
                    enabled = chatDraft.isNotBlank(),
                    onClick = {
                        val txt = chatDraft.trim()
                        if (txt.isNotEmpty()) {
                            scope.launch {
                                val res = withContext(Dispatchers.IO) {
                                    JSONObject(RayBridge.sendChatMessage(peerCode, txt))
                                }
                                if (res.optBoolean("ok")) {
                                    chatDraft = ""
                                    reload()
                                } else {
                                    msgText = res.optString("error")
                                }
                            }
                        }
                    }
                )
            },
            dismissButton = {
                TextButton(onClick = { chatFriend = null; chatDraft = "" }) {
                    Text("Close", color = TextSecondary)
                }
            }
        )
    }
}

@Composable
private fun SettingsScreen(
    context: Context,
    prefs: RayPrefs,
    secondaryDisplayConnected: Boolean,
    dualScreenEnabled: Boolean,
    swapDualScreens: Boolean,
    onDualScreenEnabledChange: (Boolean) -> Unit,
    onSwapDualScreensChange: () -> Unit
) {
    val scope = rememberCoroutineScope()
    val hasAv1 = remember { AndroidCodecProbe.hasHardwareDecoder(MediaFormat.MIMETYPE_VIDEO_AV1) }
    val hasHevc = remember { AndroidCodecProbe.hasHardwareDecoder(MediaFormat.MIMETYPE_VIDEO_HEVC) }
    val hasH264 = remember { AndroidCodecProbe.hasHardwareDecoder(MediaFormat.MIMETYPE_VIDEO_AVC) }
    val hasHdr10 = remember(context) { AndroidCodecProbe.supportsHdr10(context) }
    val hwCodec = remember { AndroidCodecProbe.preferredCodec().uppercase() }

    var codec by remember { mutableStateOf(prefs.codec) }
    var resHeight by remember { mutableIntStateOf(prefs.resHeight) }
    var fps by remember { mutableIntStateOf(prefs.fps) }
    var bitrateKbps by remember { mutableIntStateOf(prefs.bitrateKbps) }
    var hdr10 by remember { mutableStateOf(prefs.hdr10) }
    var muteMac by remember { mutableStateOf(prefs.muteMac) }
    var autoShowPad by remember { mutableStateOf(prefs.autoShowPad) }
    var gyroAimEnabled by remember { mutableStateOf(prefs.gyroAimEnabled) }
    var statusText by remember { mutableStateOf<String?>(null) }

    LazyColumn(
        modifier = Modifier
            .fillMaxSize()
            .padding(horizontal = 16.dp, vertical = 12.dp),
        contentPadding = PaddingValues(bottom = 20.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        item {
            GlassCard {
                SectionHeader(
                    title = "Stream Quality & Controls",
                    subtitle = "Saved locally and applied to every Mac Beam Stream session."
                )
                Spacer(Modifier.height(12.dp))
                Text("Video Codec", color = TextSecondary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.height(6.dp))
                SegmentedPills(
                    options = listOf("auto" to "Auto ($hwCodec)", "av1" to "AV1", "hevc" to "HEVC", "h264" to "H.264"),
                    selected = codec,
                    onSelect = { codec = it; prefs.codec = it },
                    modifier = Modifier.fillMaxWidth()
                )

                Spacer(Modifier.height(12.dp))
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Resolution", color = TextSecondary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                        Spacer(Modifier.height(6.dp))
                        SegmentedPills(
                            options = listOf(1080 to "1080p", 720 to "720p"),
                            selected = resHeight,
                            onSelect = { resHeight = it; prefs.resHeight = it },
                            modifier = Modifier.fillMaxWidth()
                        )
                    }
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Frame Rate", color = TextSecondary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                        Spacer(Modifier.height(6.dp))
                        SegmentedPills(
                            options = listOf(60 to "60 FPS", 30 to "30 FPS"),
                            selected = fps,
                            onSelect = { fps = it; prefs.fps = it },
                            modifier = Modifier.fillMaxWidth()
                        )
                    }
                }

                Spacer(Modifier.height(12.dp))
                Text("Target Bitrate", color = TextSecondary, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.height(6.dp))
                SegmentedPills(
                    options = listOf(
                        6000 to "6 Mbps",
                        12000 to "12 Mbps",
                        20000 to "20 Mbps",
                        30000 to "30 Mbps"
                    ),
                    selected = bitrateKbps,
                    onSelect = { bitrateKbps = it; prefs.bitrateKbps = it },
                    modifier = Modifier.fillMaxWidth()
                )

                Spacer(Modifier.height(12.dp))
                Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("HDR10 Streaming", color = TextPrimary, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                        Text(
                            if (hasHdr10) {
                                "Stream in 10-bit HDR10 (BT.2020 PQ). Turn off for SDR displays."
                            } else {
                                "This display reports SDR-only — keep off to avoid washed-out HDR colors."
                            },
                            color = if (hasHdr10) TextMuted else RayAmber,
                            fontSize = 11.sp
                        )
                    }
                    Switch(
                        checked = hdr10,
                        onCheckedChange = { hdr10 = it; prefs.hdr10 = it },
                        colors = SwitchDefaults.colors(checkedTrackColor = RayCoral, checkedThumbColor = Color.White)
                    )
                }

                Spacer(Modifier.height(8.dp))
                Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Mute Mac Speaker While Streaming", color = TextPrimary, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                        Text("Routes game audio exclusively to this Android device", color = TextMuted, fontSize = 11.sp)
                    }
                    Switch(
                        checked = muteMac,
                        onCheckedChange = { muteMac = it; prefs.muteMac = it },
                        colors = SwitchDefaults.colors(checkedTrackColor = RayCyan, checkedThumbColor = Color(0xFF06101B))
                    )
                }

                Spacer(Modifier.height(8.dp))
                Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Auto-Show On-Screen Gamepad", color = TextPrimary, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                        Text("Show dual-stick touch controls immediately when a stream starts", color = TextMuted, fontSize = 11.sp)
                    }
                    Switch(
                        checked = autoShowPad,
                        onCheckedChange = { autoShowPad = it; prefs.autoShowPad = it },
                        colors = SwitchDefaults.colors(checkedTrackColor = RayCyan, checkedThumbColor = Color(0xFF06101B))
                    )
                }

                Spacer(Modifier.height(10.dp))
                Column(modifier = Modifier.fillMaxWidth()) {
                    Text("In-Stream HUD Bar", color = TextPrimary, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                    Text(
                        "Hidden during gameplay — double-tap the top edge of the screen or press L3 + R3 (or − and +) on your controller to show or hide.",
                        color = TextMuted,
                        fontSize = 11.sp
                    )
                }
            }
        }

        item {
            GlassCard {
                SectionHeader(
                    title = "Dual-Screen Handheld (AYN Thor)",
                    subtitle = "Shows the Companion library on top and a hero showcase on the bottom screen, switching to stream + 5-tab Companion Deck during gameplay.",
                    trailing = {
                        StatusPill(
                            label = if (secondaryDisplayConnected) "2nd Display Ready" else "Single Display",
                            accent = if (secondaryDisplayConnected) RayEmerald else TextMuted
                        )
                    }
                )
                Spacer(Modifier.height(10.dp))
                Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Dual-Screen Console Mode", color = TextPrimary, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                        Text("Automatically uses the secondary touchscreen when detected", color = TextMuted, fontSize = 11.sp)
                    }
                    Switch(
                        checked = dualScreenEnabled,
                        onCheckedChange = onDualScreenEnabledChange,
                        colors = SwitchDefaults.colors(checkedTrackColor = RayCyan, checkedThumbColor = Color(0xFF06101B))
                    )
                }
                Spacer(Modifier.height(8.dp))
                Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Swap Top & Bottom Screens", color = TextPrimary, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                        Text("Use if your handheld enumerates the lower screen as primary", color = TextMuted, fontSize = 11.sp)
                    }
                    Switch(
                        checked = swapDualScreens,
                        onCheckedChange = { if (it != swapDualScreens) onSwapDualScreensChange() },
                        colors = SwitchDefaults.colors(checkedTrackColor = RayIndigo, checkedThumbColor = Color.White)
                    )
                }
                Spacer(Modifier.height(8.dp))
                Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Gyro Aim Forwarding", color = TextPrimary, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                        Text("Forward handheld accelerometer & gyroscope data during streams", color = TextMuted, fontSize = 11.sp)
                    }
                    Switch(
                        checked = gyroAimEnabled,
                        onCheckedChange = { gyroAimEnabled = it; prefs.gyroAimEnabled = it },
                        colors = SwitchDefaults.colors(checkedTrackColor = RayCyan, checkedThumbColor = Color(0xFF06101B))
                    )
                }
            }
        }

        item {
            GlassCard {
                SectionHeader(
                    title = "Hardware Decoders & Diagnostics",
                    subtitle = "Android SDK ${Build.VERSION.SDK_INT} · Low-latency AAudio + MediaCodec"
                )
                Spacer(Modifier.height(10.dp))
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    StatusPill(label = "AV1 HW", accent = if (hasAv1) RayEmerald else TextMuted)
                    StatusPill(label = "HEVC HW", accent = if (hasHevc) RayEmerald else TextMuted)
                    StatusPill(label = "H.264 HW", accent = if (hasH264) RayEmerald else TextMuted)
                    StatusPill(
                        label = if (hasHdr10) "HDR10" else "SDR Display",
                        accent = if (hasHdr10) RayCoral else TextMuted
                    )
                }
                Spacer(Modifier.height(12.dp))
                Text(
                    text = "Copies a sanitized Discord-ready report (redacts personal paths, IPs, emails, keys, and tokens; capped at 1900 chars).",
                    color = TextMuted,
                    fontSize = 12.sp
                )
                Spacer(Modifier.height(10.dp))
                RayPrimaryButton(
                    text = "Copy Discord Tester Report",
                    modifier = Modifier.fillMaxWidth(),
                    onClick = {
                        scope.launch {
                            val res = withContext(Dispatchers.IO) {
                                JSONObject(
                                    RayBridge.getSanitizedTesterReportJson(
                                        "HW: $hwCodec (AV1=$hasAv1, HEVC=$hasHevc, H264=$hasH264)",
                                        "Android SDK ${Build.VERSION.SDK_INT} · ${prefs.resHeight}p${prefs.fps} @ ${prefs.bitrateKbps / 1000}Mbps",
                                        statusText ?: "No recent errors."
                                    )
                                )
                            }
                            if (res.optBoolean("ok")) {
                                val report = res.getJSONObject("data").optString("report")
                                copyToClipboard(context, "NX18 Ray Tester Report", report)
                                statusText = "Copied sanitized Discord tester report (${report.length} chars)."
                            } else {
                                statusText = "Report error: ${res.optString("error")}"
                            }
                        }
                    }
                )
                statusText?.let {
                    Spacer(Modifier.height(8.dp))
                    Text(it, color = RayCyan, fontSize = 12.sp)
                }
            }
        }
    }
}
