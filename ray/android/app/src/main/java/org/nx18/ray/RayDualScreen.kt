package org.nx18.ray

import android.app.Activity
import android.app.Presentation
import android.content.Context
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.Display
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import androidx.activity.compose.LocalActivityResultRegistryOwner
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.setViewTreeLifecycleOwner
import androidx.lifecycle.setViewTreeViewModelStoreOwner
import androidx.savedstate.setViewTreeSavedStateRegistryOwner
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

internal const val DM_BTN_SHAKE_MASK: Long = Long.MIN_VALUE // 1ull << 63 in dm/host/dm_input.h

internal fun isGamepadMotionEvent(ev: MotionEvent): Boolean {
    return (ev.source and InputDevice.SOURCE_JOYSTICK) == InputDevice.SOURCE_JOYSTICK ||
        (ev.source and InputDevice.SOURCE_GAMEPAD) == InputDevice.SOURCE_GAMEPAD
}

internal fun isGamepadKeyEvent(event: KeyEvent): Boolean {
    return event.keyCode == KeyEvent.KEYCODE_BUTTON_MODE ||
        KeyEvent.isGamepadButton(event.keyCode) ||
        (event.source and InputDevice.SOURCE_GAMEPAD) == InputDevice.SOURCE_GAMEPAD ||
        (event.source and InputDevice.SOURCE_JOYSTICK) == InputDevice.SOURCE_JOYSTICK
}

internal fun Activity.currentDisplayIdCompat(): Int {
    return if (Build.VERSION.SDK_INT >= 30) {
        display?.displayId ?: Display.DEFAULT_DISPLAY
    } else {
        @Suppress("DEPRECATION")
        windowManager.defaultDisplay?.displayId ?: Display.DEFAULT_DISPLAY
    }
}

private fun findSecondaryDisplay(dm: DisplayManager, selfDisplayId: Int): Display? {
    val presentationDisplays = dm.getDisplays(DisplayManager.DISPLAY_CATEGORY_PRESENTATION)
    presentationDisplays.firstOrNull {
        it.displayId != selfDisplayId && it.state != Display.STATE_OFF
    }?.let { return it }

    return dm.displays.firstOrNull {
        it.displayId != selfDisplayId && it.state != Display.STATE_OFF
    }
}

@Composable
fun rememberSecondaryDisplay(activity: Activity?): Display? {
    var secondary by remember(activity) { mutableStateOf<Display?>(null) }

    DisposableEffect(activity) {
        if (activity == null) {
            secondary = null
            onDispose { }
        } else {
            val dm = activity.getSystemService(Context.DISPLAY_SERVICE) as DisplayManager
            val handler = Handler(Looper.getMainLooper())
            fun refresh() {
                secondary = findSecondaryDisplay(dm, activity.currentDisplayIdCompat())
            }
            refresh()
            val listener = object : DisplayManager.DisplayListener {
                override fun onDisplayAdded(displayId: Int) = refresh()
                override fun onDisplayRemoved(displayId: Int) = refresh()
                override fun onDisplayChanged(displayId: Int) = refresh()
            }
            dm.registerDisplayListener(listener, handler)
            onDispose {
                dm.unregisterDisplayListener(listener)
            }
        }
    }

    return secondary
}

internal class RaySecondaryPresentation(
    private val hostActivity: MainActivity,
    display: Display,
    private val contentState: State<@Composable () -> Unit>
) : Presentation(hostActivity, display) {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val win = window
        if (win != null) {
            win.decorView.defaultFocusHighlightEnabled = false
            win.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            val decor = win.decorView
            decor.setViewTreeLifecycleOwner(hostActivity)
            decor.setViewTreeViewModelStoreOwner(hostActivity)
            decor.setViewTreeSavedStateRegistryOwner(hostActivity)
            WindowCompat.setDecorFitsSystemWindows(win, false)
            val controller = WindowCompat.getInsetsController(win, decor)
            controller.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            controller.hide(WindowInsetsCompat.Type.systemBars())
        }

        val composeView = ComposeView(context).apply {
            defaultFocusHighlightEnabled = false
            setViewTreeLifecycleOwner(hostActivity)
            setViewTreeViewModelStoreOwner(hostActivity)
            setViewTreeSavedStateRegistryOwner(hostActivity)
            setContent {
                CompositionLocalProvider(
                    LocalActivityResultRegistryOwner provides hostActivity
                ) {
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
                        contentState.value()
                    }
                }
            }
        }
        setContentView(composeView)
    }

    fun setBlackoutMode(blackout: Boolean) {
        val win = window ?: return
        val lp = win.attributes
        val target = if (blackout) 0.01f else WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
        if (lp.screenBrightness != target) {
            lp.screenBrightness = target
            win.attributes = lp
        }
    }

    override fun dispatchGenericMotionEvent(ev: MotionEvent): Boolean {
        if (isGamepadMotionEvent(ev) && hostActivity.dispatchSecondaryMotionEvent(ev)) {
            return true
        }
        return super.dispatchGenericMotionEvent(ev)
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (isGamepadKeyEvent(event) && hostActivity.dispatchSecondaryKeyEvent(event)) {
            return true
        }
        return super.dispatchKeyEvent(event)
    }
}

@Composable
fun RaySecondaryPresentationHost(
    activity: MainActivity,
    display: Display,
    blackout: Boolean,
    content: @Composable () -> Unit
) {
    val contentState = rememberUpdatedState(content)
    val presentation = remember(activity, display.displayId) {
        RaySecondaryPresentation(activity, display, contentState)
    }

    LaunchedEffect(presentation, blackout) {
        presentation.setBlackoutMode(blackout)
    }

    DisposableEffect(activity, presentation) {
        fun safeShow() {
            if (!presentation.isShowing && activity.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) {
                try {
                    presentation.show()
                } catch (_: WindowManager.InvalidDisplayException) {
                } catch (_: IllegalStateException) {
                }
            }
        }

        fun safeDismiss() {
            presentation.setBlackoutMode(false)
            if (presentation.isShowing) {
                try {
                    presentation.dismiss()
                } catch (_: IllegalArgumentException) {
                } catch (_: IllegalStateException) {
                }
            }
        }

        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_START -> safeShow()
                Lifecycle.Event.ON_STOP -> safeDismiss()
                else -> Unit
            }
        }
        activity.lifecycle.addObserver(observer)
        safeShow()

        onDispose {
            activity.lifecycle.removeObserver(observer)
            safeDismiss()
        }
    }
}

class DualScreenLibraryState {
    var paired by mutableStateOf(false)
    var macName by mutableStateOf("Mac Beam")
    var usingRemote by mutableStateOf(false)
    var games by mutableStateOf<List<JSONObject>>(emptyList())
    var highlightedTitleId by mutableStateOf<String?>(null)
    var busy by mutableStateOf(false)
    var resHeight by mutableIntStateOf(1080)
    var fps by mutableIntStateOf(60)
    var bitrateKbps by mutableIntStateOf(12000)
    var codecLabel by mutableStateOf("AUTO")
    var hdrActive by mutableStateOf(false)
    var onLaunchGame: ((JSONObject) -> Unit)? = null

    fun highlightedGame(): JSONObject? {
        val list = games
        if (list.isEmpty()) return null
        val id = highlightedTitleId
        return if (!id.isNullOrBlank()) {
            list.firstOrNull { it.optString("title_id") == id } ?: list.first()
        } else {
            list.first()
        }
    }

    fun cycleHighlight(delta: Int) {
        val list = games
        if (list.isEmpty()) return
        val curId = highlightedTitleId
        val curIdx = if (!curId.isNullOrBlank()) {
            list.indexOfFirst { it.optString("title_id") == curId }.coerceAtLeast(0)
        } else {
            0
        }
        val next = ((curIdx + delta) % list.size + list.size) % list.size
        highlightedTitleId = list[next].optString("title_id")
    }

    fun launchHighlighted() {
        if (busy) return
        val game = highlightedGame() ?: return
        onLaunchGame?.invoke(game)
    }
}

@Composable
fun DualScreenHeroShowcase(
    state: DualScreenLibraryState,
    hwCodec: String,
    onSwapScreens: () -> Unit,
    onDisableDualScreen: () -> Unit
) {
    val game = state.highlightedGame()
    val titleId = game?.optString("title_id").orEmpty()
    val title = game?.optString("title", titleId).orEmpty()
    val version = remember(game) { normalizeVersionLabel(game?.optString("version", "").orEmpty()) }

    var coverArt by remember(titleId) {
        mutableStateOf<ImageBitmap?>(if (titleId.isNotEmpty()) GameMediaCache.getCachedArt(titleId) else null)
    }
    var gameLogo by remember(titleId) {
        mutableStateOf<ImageBitmap?>(if (titleId.isNotEmpty()) GameMediaCache.getCachedLogo(titleId) else null)
    }

    LaunchedEffect(titleId) {
        if (titleId.isNotEmpty()) {
            if (coverArt == null) {
                coverArt = withContext(Dispatchers.IO) { GameMediaCache.loadArtSync(titleId) }
            }
            if (gameLogo == null) {
                gameLogo = withContext(Dispatchers.IO) { GameMediaCache.loadLogoSync(titleId) }
            }
        }
    }

    BoxWithConstraints(
        modifier = Modifier
            .fillMaxSize()
            .background(BgTwilightBottom)
    ) {
        val compact = maxWidth < 600.dp

        if (coverArt != null) {
            Image(
                bitmap = coverArt!!,
                contentDescription = title,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize()
            )
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(
                        Brush.verticalGradient(
                            colorStops = arrayOf(
                                0.0f to Color(0x88060A13),
                                0.42f to Color(0x44060A13),
                                0.78f to Color(0xD8060A13),
                                1.0f to Color(0xFA060A13)
                            )
                        )
                    )
            )
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(
                        Brush.horizontalGradient(
                            colorStops = arrayOf(
                                0.0f to Color(0xC8060A13),
                                0.45f to Color(0x55060A13),
                                1.0f to Color(0x22060A13)
                            )
                        )
                    )
            )
        } else {
            RayAmbientBackdrop()
        }

        // Top Bar: Brand + Mac Link Status + Dual-Screen Quick Actions
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .align(Alignment.TopCenter)
                .padding(
                    horizontal = if (compact) 14.dp else 24.dp,
                    vertical = if (compact) 12.dp else 18.dp
                ),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(if (compact) 6.dp else 10.dp)
        ) {
            Image(
                painter = painterResource(id = R.drawable.ic_ray_emblem),
                contentDescription = "NX18 Ray",
                contentScale = ContentScale.Fit,
                modifier = Modifier.size(if (compact) 26.dp else 34.dp)
            )
            if (!compact) {
                Image(
                    painter = painterResource(id = R.drawable.ic_ray_title_logo),
                    contentDescription = "NX18 Ray",
                    contentScale = ContentScale.Fit,
                    modifier = Modifier.height(34.dp)
                )
            }
            StatusPill(
                label = if (state.paired) {
                    if (state.usingRemote) "${state.macName} · WAN" else "${state.macName} · LAN"
                } else {
                    "Not Paired"
                },
                accent = if (state.paired) (if (state.usingRemote) RayCoral else RayEmerald) else RayAmber,
                modifier = Modifier.weight(1f, fill = false)
            )
            Spacer(Modifier.weight(1f))
            if (!compact) {
                StatusPill(label = "HW $hwCodec", accent = RayCyan)
            }
            DeckChip(label = "⇄ Swap", active = false, onClick = onSwapScreens)
            DeckChip(label = "1-Screen", active = false, onClick = onDisableDualScreen)
        }

        // Center / Lower Showcase
        if (game != null && state.paired) {
            val hdrTag = if (state.hdrActive) "HDR10" else "SDR"
            if (compact) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .align(Alignment.BottomStart)
                        .padding(horizontal = 16.dp, vertical = 16.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    val logo = gameLogo
                    if (logo != null) {
                        Image(
                            bitmap = logo,
                            contentDescription = title,
                            contentScale = ContentScale.Fit,
                            alignment = Alignment.CenterStart,
                            modifier = Modifier
                                .heightIn(min = 40.dp, max = 82.dp)
                                .widthIn(max = 320.dp)
                        )
                    } else {
                        Text(
                            text = title,
                            color = TextPrimary,
                            fontSize = 24.sp,
                            fontWeight = FontWeight.ExtraBold,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis
                        )
                    }

                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        if (version.isNotEmpty()) {
                            StatusPill(label = version, accent = RayCyan, showDot = false)
                        }
                        if (titleId.isNotEmpty()) {
                            StatusPill(label = titleId, accent = TextSecondary, showDot = false)
                        }
                        StatusPill(
                            label = "${state.resHeight}p${state.fps} · ${state.bitrateKbps / 1000}M · $hdrTag",
                            accent = if (state.hdrActive) RayCoral else RayEmerald,
                            showDot = false
                        )
                    }

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        Text(
                            text = "◀ ▶ Browse · A / Start",
                            color = TextSecondary.copy(alpha = 0.88f),
                            fontSize = 11.sp,
                            fontFamily = FontFamily.Monospace,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f)
                        )
                        Spacer(Modifier.width(10.dp))
                        RayPrimaryButton(
                            text = if (state.busy) "Starting…" else "Play Stream",
                            enabled = !state.busy,
                            accent = RayCyan,
                            onClick = { state.launchHighlighted() },
                            modifier = Modifier
                                .width(142.dp)
                                .height(44.dp)
                        )
                    }
                }
            } else {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .align(Alignment.BottomStart)
                        .padding(horizontal = 32.dp, vertical = 28.dp),
                    verticalAlignment = Alignment.Bottom,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Column(
                        modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        val logo = gameLogo
                        if (logo != null) {
                            Image(
                                bitmap = logo,
                                contentDescription = title,
                                contentScale = ContentScale.Fit,
                                alignment = Alignment.CenterStart,
                                modifier = Modifier
                                    .heightIn(min = 56.dp, max = 128.dp)
                                    .widthIn(max = 460.dp)
                            )
                        } else {
                            Text(
                                text = title,
                                color = TextPrimary,
                                fontSize = 36.sp,
                                fontWeight = FontWeight.ExtraBold,
                                maxLines = 2,
                                overflow = TextOverflow.Ellipsis
                            )
                        }

                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            if (version.isNotEmpty()) {
                                StatusPill(label = version, accent = RayCyan, showDot = false)
                            }
                            if (titleId.isNotEmpty()) {
                                StatusPill(label = titleId, accent = TextSecondary, showDot = false)
                            }
                            StatusPill(
                                label = "${state.resHeight}p${state.fps} · ${state.codecLabel} · ${state.bitrateKbps / 1000} Mbps · $hdrTag",
                                accent = if (state.hdrActive) RayCoral else RayEmerald,
                                showDot = false
                            )
                        }

                        Text(
                            text = "◀ ▶ Browse Library   ·   A / Start  Launch Stream",
                            color = TextSecondary.copy(alpha = 0.88f),
                            fontSize = 13.sp,
                            fontFamily = FontFamily.Monospace
                        )
                    }

                    Spacer(Modifier.width(20.dp))

                    RayPrimaryButton(
                        text = if (state.busy) "Starting…" else "Play Stream",
                        enabled = !state.busy,
                        accent = RayCyan,
                        onClick = { state.launchHighlighted() },
                        modifier = Modifier
                            .width(172.dp)
                            .height(50.dp)
                    )
                }
            }
        } else {
            Column(
                modifier = Modifier
                    .align(Alignment.Center)
                    .padding(horizontal = if (compact) 24.dp else 40.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                Image(
                    painter = painterResource(id = R.drawable.ic_ray_emblem),
                    contentDescription = null,
                    alpha = 0.55f,
                    modifier = Modifier.size(if (compact) 72.dp else 92.dp)
                )
                Text(
                    text = if (!state.paired) "Dual-Screen Console Ready" else "No Streamable Games Yet",
                    color = TextPrimary,
                    fontWeight = FontWeight.Bold,
                    fontSize = if (compact) 22.sp else 26.sp,
                    textAlign = TextAlign.Center
                )
                Text(
                    text = if (!state.paired) {
                        "Pair with your Mac NX 18 Beam or join a GameShare party on the main screen to preview your library here."
                    } else {
                        "Refresh your Mac library on the main screen once your Virtual Carts are indexed."
                    },
                    color = TextMuted,
                    fontSize = if (compact) 13.sp else 14.sp,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.widthIn(max = 540.dp)
                )
            }
        }
    }
}

private enum class DeckTab(val label: String) {
    Touch("Touch"),
    Vitals("Vitals"),
    Notes("Notes"),
    Chat("Chat"),
    Dark("Dark")
}

private data class TurboTarget(val label: String, val bit: Long)

private val TURBO_TARGETS = listOf(
    TurboTarget("A", 1L shl 0),
    TurboTarget("B", 1L shl 1),
    TurboTarget("X", 1L shl 2),
    TurboTarget("Y", 1L shl 3),
    TurboTarget("R", 1L shl 7),
    TurboTarget("ZR", 1L shl 9)
)

@Composable
fun DualScreenStreamDeck(
    hostContext: Context,
    player: AndroidStreamPlayer,
    session: JSONObject,
    prefs: RayPrefs,
    onSwapScreens: () -> Unit,
    onBlackoutChanged: (Boolean) -> Unit,
    onClose: () -> Unit
) {
    var activeTab by remember { mutableStateOf(DeckTab.Touch) }
    var liveFps by remember { mutableIntStateOf(session.optInt("fps", prefs.fps)) }
    val assignedPlayer = remember(session) { session.optInt("assigned_player", 0) }
    val titleId = remember(session) { session.optString("title_id", "").ifBlank { "default" } }
    val gameTitle = remember(session) { session.optString("title", titleId) }

    LaunchedEffect(activeTab) {
        onBlackoutChanged(activeTab == DeckTab.Dark)
    }

    DisposableEffect(Unit) {
        onDispose {
            onBlackoutChanged(false)
            player.clearCompanionButtons()
            player.touchFloats = null
        }
    }

    LaunchedEffect(player) {
        while (true) {
            delay(500L)
            val measured = player.decodedFps
            if (measured > 0) liveFps = measured
        }
    }

    if (activeTab == DeckTab.Dark) {
        BlackoutDeckTab(onWake = { activeTab = DeckTab.Touch })
        return
    }

    Box(modifier = Modifier.fillMaxSize()) {
        RayAmbientBackdrop()
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(horizontal = 10.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            // Compact deck header + 5-tab bar
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(14.dp))
                    .background(GlassBar)
                    .border(1.dp, BorderSubtle, RoundedCornerShape(14.dp))
                    .padding(horizontal = 8.dp, vertical = 5.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                Box(
                    modifier = Modifier
                        .clip(RoundedCornerShape(8.dp))
                        .background((if (assignedPlayer == 0) RayCyan else RayCoral).copy(alpha = 0.2f))
                        .padding(horizontal = 6.dp, vertical = 3.dp)
                ) {
                    Text(
                        text = "P${assignedPlayer + 1}",
                        color = if (assignedPlayer == 0) RayCyan else RayCoral,
                        fontFamily = FontFamily.Monospace,
                        fontWeight = FontWeight.Bold,
                        fontSize = 10.sp
                    )
                }

                Row(
                    modifier = Modifier.weight(1f),
                    horizontalArrangement = Arrangement.spacedBy(4.dp)
                ) {
                    DeckTab.entries.forEach { tab ->
                        val selected = activeTab == tab
                        val accent = if (tab == DeckTab.Dark) RayIndigo else RayCyan
                        Box(
                            modifier = Modifier
                                .weight(1f)
                                .clip(RoundedCornerShape(9.dp))
                                .background(if (selected) accent.copy(alpha = 0.24f) else Color.Transparent)
                                .then(
                                    if (selected) {
                                        Modifier.border(1.dp, accent.copy(alpha = 0.55f), RoundedCornerShape(9.dp))
                                    } else Modifier
                                )
                                .clickable { activeTab = tab }
                                .padding(vertical = 6.dp),
                            contentAlignment = Alignment.Center
                        ) {
                            Text(
                                text = tab.label,
                                color = if (selected) TextPrimary else TextMuted,
                                fontWeight = if (selected) FontWeight.Bold else FontWeight.Medium,
                                fontSize = 11.sp,
                                maxLines = 1
                            )
                        }
                    }
                }

                Text(
                    text = "${liveFps}f",
                    color = RayEmerald,
                    fontFamily = FontFamily.Monospace,
                    fontWeight = FontWeight.Bold,
                    fontSize = 10.sp,
                    modifier = Modifier.padding(end = 2.dp)
                )
            }

            Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
                when (activeTab) {
                    DeckTab.Touch -> TouchActionsDeckTab(
                        player = player,
                        prefs = prefs,
                        gameTitle = gameTitle,
                        onSwapScreens = onSwapScreens,
                        onClose = onClose
                    )
                    DeckTab.Vitals -> VitalsDeckTab(
                        hostContext = hostContext,
                        player = player,
                        session = session
                    )
                    DeckTab.Notes -> NotesSketchDeckTab(
                        hostContext = hostContext,
                        titleId = titleId,
                        gameTitle = gameTitle
                    )
                    DeckTab.Chat -> ChatDeckTab()
                    DeckTab.Dark -> Unit
                }
            }
        }
    }
}

@Composable
private fun TouchActionsDeckTab(
    player: AndroidStreamPlayer,
    prefs: RayPrefs,
    gameTitle: String,
    onSwapScreens: () -> Unit,
    onClose: () -> Unit
) {
    var relativeMode by remember { mutableStateOf(prefs.trackpadRelativeMode) }
    var gyroEnabled by remember { mutableStateOf(prefs.gyroAimEnabled) }
    var turboEnabled by remember { mutableStateOf(false) }
    var turboIndex by remember { mutableIntStateOf(0) }
    var shakePressed by remember { mutableStateOf(false) }
    var cursorX by remember { mutableFloatStateOf(0.5f) }
    var cursorY by remember { mutableFloatStateOf(0.5f) }
    var cursorActive by remember { mutableStateOf(false) }

    val turboTarget = TURBO_TARGETS[turboIndex % TURBO_TARGETS.size]

    LaunchedEffect(gyroEnabled) {
        player.motionEnabled = gyroEnabled
        prefs.gyroAimEnabled = gyroEnabled
    }

    LaunchedEffect(turboEnabled, turboTarget.bit) {
        if (!turboEnabled) {
            player.updateCompanionButton(turboTarget.bit, false)
            return@LaunchedEffect
        }
        var high = false
        try {
            while (turboEnabled) {
                high = !high
                player.updateCompanionButton(turboTarget.bit, high)
                delay(33L) // ~15 Hz rapid toggle
            }
        } finally {
            player.updateCompanionButton(turboTarget.bit, false)
        }
    }

    DisposableEffect(Unit) {
        onDispose {
            player.touchFloats = null
            player.clearCompanionButtons()
        }
    }

    Column(
        modifier = Modifier.fillMaxSize(),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        // Touchpad header bar
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            Text(
                text = gameTitle,
                color = TextSecondary,
                fontSize = 11.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f)
            )
            DeckChip(
                label = if (relativeMode) "Trackpad" else "Direct 1:1",
                active = true,
                accent = if (relativeMode) RayIndigo else RayCyan,
                onClick = {
                    relativeMode = !relativeMode
                    prefs.trackpadRelativeMode = relativeMode
                    player.touchFloats = null
                    cursorActive = false
                }
            )
        }

        // 16:9 Switch Touchpad Surface
        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth(),
            contentAlignment = Alignment.Center
        ) {
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .aspectRatio(16f / 9f, matchHeightConstraintsFirst = false)
                    .clip(RoundedCornerShape(16.dp))
                    .background(Color(0xCC0A101E))
                    .border(
                        1.dp,
                        if (cursorActive) RayCyan.copy(alpha = 0.72f) else BorderTopLeft,
                        RoundedCornerShape(16.dp)
                    )
            ) {
                if (!relativeMode) {
                    AndroidView(
                        modifier = Modifier.fillMaxSize(),
                        factory = { ctx ->
                            View(ctx).apply {
                                setOnTouchListener { v, ev ->
                                    when (ev.actionMasked) {
                                        MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                                            player.touchFloats = null
                                            cursorActive = false
                                            true
                                        }
                                        else -> {
                                            val w = v.width.coerceAtLeast(1).toFloat()
                                            val h = v.height.coerceAtLeast(1).toFloat()
                                            val skipIdx = if (ev.actionMasked == MotionEvent.ACTION_POINTER_UP) ev.actionIndex else -1
                                            val coords = ArrayList<Float>(12)
                                            for (i in 0 until ev.pointerCount) {
                                                if (i == skipIdx || coords.size >= 12) continue
                                                coords.add(ev.getPointerId(i).toFloat())
                                                coords.add((ev.getX(i) / w).coerceIn(0f, 1f))
                                                coords.add((ev.getY(i) / h).coerceIn(0f, 1f))
                                            }
                                            if (coords.isEmpty()) {
                                                player.touchFloats = null
                                                cursorActive = false
                                            } else {
                                                cursorX = coords[1]
                                                cursorY = coords[2]
                                                cursorActive = true
                                                player.touchFloats = coords.toFloatArray()
                                            }
                                            true
                                        }
                                    }
                                }
                            }
                        }
                    )
                } else {
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .pointerInput(Unit) {
                                detectDragGestures(
                                    onDragStart = {
                                        cursorActive = true
                                        player.touchFloats = floatArrayOf(0f, cursorX, cursorY)
                                    },
                                    onDragEnd = {
                                        cursorActive = false
                                        player.touchFloats = null
                                    },
                                    onDragCancel = {
                                        cursorActive = false
                                        player.touchFloats = null
                                    },
                                    onDrag = { change, dragAmount ->
                                        change.consume()
                                        val w = size.width.coerceAtLeast(1).toFloat()
                                        val h = size.height.coerceAtLeast(1).toFloat()
                                        cursorX = (cursorX + (dragAmount.x / w) * 1.35f).coerceIn(0f, 1f)
                                        cursorY = (cursorY + (dragAmount.y / h) * 1.35f).coerceIn(0f, 1f)
                                        cursorActive = true
                                        player.touchFloats = floatArrayOf(0f, cursorX, cursorY)
                                    }
                                )
                            }
                    )
                }

                // Grid & crosshair visual guide
                Canvas(modifier = Modifier.fillMaxSize()) {
                    val lineColor = Color(0x18FFFFFF)
                    for (i in 1..3) {
                        val x = size.width * (i / 4f)
                        drawLine(lineColor, Offset(x, 0f), Offset(x, size.height), strokeWidth = 1f)
                    }
                    for (i in 1..2) {
                        val y = size.height * (i / 3f)
                        drawLine(lineColor, Offset(0f, y), Offset(size.width, y), strokeWidth = 1f)
                    }
                    if (cursorActive || relativeMode) {
                        val cx = size.width * cursorX
                        val cy = size.height * cursorY
                        val ringColor = if (cursorActive) RayCyan else RayCyan.copy(alpha = 0.55f)
                        drawCircle(ringColor.copy(alpha = 0.22f), radius = 16.dp.toPx(), center = Offset(cx, cy))
                        drawCircle(ringColor, radius = 9.dp.toPx(), center = Offset(cx, cy), style = Stroke(width = 2.dp.toPx()))
                        drawCircle(Color.White, radius = 2.5.dp.toPx(), center = Offset(cx, cy))
                    }
                }

                if (!cursorActive) {
                    Text(
                        text = if (relativeMode) "Drag Trackpad · Switch Touch" else "16:9 Direct Switch Touchpad",
                        color = TextMuted.copy(alpha = 0.7f),
                        fontSize = 11.sp,
                        fontFamily = FontFamily.Monospace,
                        modifier = Modifier.align(Alignment.Center)
                    )
                }
            }
        }

        // Action & Macro Strip (Row 1: Gameplay helpers)
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            Box(
                modifier = Modifier
                    .weight(1f)
                    .height(40.dp)
                    .clip(RoundedCornerShape(11.dp))
                    .background(if (shakePressed) RayAmber.copy(alpha = 0.34f) else GlassElevated)
                    .border(1.dp, if (shakePressed) RayAmber else BorderSubtle, RoundedCornerShape(11.dp))
                    .pointerInput(Unit) {
                        awaitEachGesture {
                            awaitFirstDown(requireUnconsumed = false)
                            shakePressed = true
                            player.updateCompanionButton(DM_BTN_SHAKE_MASK, true)
                            while (true) {
                                val ev = awaitPointerEvent()
                                if (ev.changes.none { it.pressed }) break
                            }
                            shakePressed = false
                            player.updateCompanionButton(DM_BTN_SHAKE_MASK, false)
                        }
                    },
                contentAlignment = Alignment.Center
            ) {
                Text(
                    "Shake",
                    color = if (shakePressed) RayAmber else TextPrimary,
                    fontSize = 11.sp,
                    fontWeight = FontWeight.Bold
                )
            }

            ActionTile(
                label = if (gyroEnabled) "Gyro On" else "Gyro Off",
                active = gyroEnabled,
                accent = RayCyan,
                modifier = Modifier.weight(1f),
                onClick = { gyroEnabled = !gyroEnabled }
            )

            ActionTile(
                label = if (turboEnabled) "Turbo ${turboTarget.label}" else "Turbo Off",
                active = turboEnabled,
                accent = RayEmerald,
                modifier = Modifier.weight(1.1f),
                onClick = { turboEnabled = !turboEnabled }
            )

            ActionTile(
                label = "Key: ${turboTarget.label}",
                active = false,
                accent = RayEmerald,
                modifier = Modifier.weight(0.85f),
                onClick = {
                    val prevBit = turboTarget.bit
                    player.updateCompanionButton(prevBit, false)
                    turboIndex = (turboIndex + 1) % TURBO_TARGETS.size
                }
            )
        }

        // Action & Macro Strip (Row 2: Stream controls)
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            ActionTile(
                label = "Fix Video",
                active = false,
                accent = RayCyan,
                modifier = Modifier.weight(1f),
                onClick = { player.requestKeyframe() }
            )
            ActionTile(
                label = "⇄ Swap",
                active = false,
                accent = RayIndigo,
                modifier = Modifier.weight(1f),
                onClick = onSwapScreens
            )
            ActionTile(
                label = "End Stream",
                active = true,
                accent = RayCoral,
                modifier = Modifier.weight(1.2f),
                onClick = onClose
            )
        }
    }
}

@Composable
private fun VitalsDeckTab(
    hostContext: Context,
    player: AndroidStreamPlayer,
    session: JSONObject
) {
    val fpsSamples = remember { mutableStateListOf<Float>() }
    val latencySamples = remember { mutableStateListOf<Float>() }

    var codecLabel by remember(session) { mutableStateOf(session.optString("codec", "HEVC").uppercase()) }
    var streamW by remember(session) { mutableIntStateOf(session.optInt("width", 1920)) }
    var streamH by remember(session) { mutableIntStateOf(session.optInt("height", 1080)) }
    var liveFps by remember { mutableIntStateOf(session.optInt("fps", 60)) }
    var rttMs by remember { mutableDoubleStateOf(0.0) }
    var jitterMs by remember { mutableDoubleStateOf(0.0) }
    var lossPct by remember { mutableDoubleStateOf(0.0) }
    var fecRecovered by remember { mutableLongStateOf(0L) }
    var decMs by remember { mutableFloatStateOf(0f) }
    var qDepth by remember { mutableIntStateOf(0) }
    var qTarget by remember { mutableIntStateOf(2) }
    var isTunnel by remember { mutableStateOf(false) }
    var copiedBanner by remember { mutableStateOf(false) }

    val assignedPlayer = remember(session) { session.optInt("assigned_player", 0) }
    val joinCode = remember(session) { session.optString("join_code", "").takeIf { it.isNotBlank() } }

    LaunchedEffect(player) {
        while (true) {
            delay(350L)
            try {
                val st = JSONObject(player.latestStatsJson)
                val w = st.optInt("width", 0)
                val h = st.optInt("height", 0)
                if (w > 16 && h > 16) {
                    streamW = w
                    streamH = h
                }
                val cl = st.optString("codec_label", "")
                if (cl.isNotBlank()) codecLabel = cl
                val measured = player.decodedFps
                liveFps = if (measured > 0) measured else st.optInt("fps", liveFps)
                rttMs = st.optDouble("rtt_ms", 0.0)
                jitterMs = st.optDouble("jitter_ms", 0.0)
                lossPct = st.optDouble("loss_pct", 0.0)
                fecRecovered = st.optLong("fec_recovered", 0L)
                decMs = player.latestDecodeMs
                qDepth = player.queueDepth
                qTarget = player.targetQueueDepth
                isTunnel = st.optBoolean("is_tunnel", false)

                fpsSamples.add(liveFps.toFloat())
                if (fpsSamples.size > 60) fpsSamples.removeAt(0)
                latencySamples.add((rttMs.toFloat() + decMs).coerceAtLeast(0f))
                if (latencySamples.size > 60) latencySamples.removeAt(0)
            } catch (_: Exception) {}
        }
    }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        item {
            GlassCard(cornerRadius = 14.dp, contentPadding = PaddingValues(12.dp)) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Text("FPS & Latency (60 samples)", color = TextSecondary, fontSize = 11.sp, fontWeight = FontWeight.SemiBold)
                    Text(
                        text = "${streamW}×${streamH} · $codecLabel",
                        color = RayCyan,
                        fontFamily = FontFamily.Monospace,
                        fontSize = 10.sp
                    )
                }
                Spacer(Modifier.height(8.dp))
                DualSparkline(
                    fpsSamples = fpsSamples,
                    latencySamples = latencySamples,
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(74.dp)
                )
            }
        }

        item {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    MetricTile("FPS", "$liveFps fps", RayEmerald, Modifier.weight(1f))
                    MetricTile("RTT / Jit", "${"%.1f".format(rttMs)} / ${"%.0f".format(jitterMs)} ms", RayCyan, Modifier.weight(1f))
                    MetricTile("Decode", "${"%.1f".format(decMs)} ms", RayIndigo, Modifier.weight(1f))
                }
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    MetricTile("Loss / FEC", "${"%.1f".format(lossPct)}% · $fecRecovered", if (lossPct > 1.5) RayCoral else RayEmerald, Modifier.weight(1f))
                    MetricTile("Queue", "$qDepth / $qTarget", RayAmber, Modifier.weight(1f))
                    MetricTile("Link", if (isTunnel) "WAN Tunnel" else "LAN Direct", if (isTunnel) RayCoral else RayEmerald, Modifier.weight(1f))
                }
            }
        }

        if (joinCode != null) {
            item {
                GlassCard(cornerRadius = 14.dp, contentPadding = PaddingValues(12.dp)) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        Column {
                            Text("GameShare Party · P${assignedPlayer + 1}", color = RayCoral, fontWeight = FontWeight.Bold, fontSize = 12.sp)
                            Text(joinCode, color = TextPrimary, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.ExtraBold, fontSize = 18.sp)
                        }
                        DeckChip(
                            label = if (copiedBanner) "Copied!" else "Copy Code",
                            active = true,
                            accent = RayCoral,
                            onClick = {
                                copyToClipboard(hostContext, "GameShare Code", joinCode)
                                copiedBanner = true
                            }
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun DualSparkline(
    fpsSamples: List<Float>,
    latencySamples: List<Float>,
    modifier: Modifier = Modifier
) {
    Canvas(
        modifier = modifier
            .clip(RoundedCornerShape(10.dp))
            .background(Color(0xAA070B14))
            .border(1.dp, BorderSubtle, RoundedCornerShape(10.dp))
            .padding(6.dp)
    ) {
        val w = size.width
        val h = size.height
        if (w <= 1f || h <= 1f) return@Canvas

        drawLine(Color(0x1EFFFFFF), Offset(0f, h * 0.5f), Offset(w, h * 0.5f), strokeWidth = 1f)

        if (fpsSamples.size >= 2) {
            val maxFps = maxOf(65f, fpsSamples.maxOrNull() ?: 60f)
            val path = Path()
            fpsSamples.forEachIndexed { i, v ->
                val x = (i.toFloat() / (fpsSamples.size - 1).coerceAtLeast(1)) * w
                val y = h - ((v / maxFps).coerceIn(0f, 1f) * h)
                if (i == 0) path.moveTo(x, y) else path.lineTo(x, y)
            }
            drawPath(path, RayEmerald, style = Stroke(width = 2.dp.toPx(), cap = StrokeCap.Round, join = StrokeJoin.Round))
        }

        if (latencySamples.size >= 2) {
            val maxLat = maxOf(35f, latencySamples.maxOrNull() ?: 35f)
            val path = Path()
            latencySamples.forEachIndexed { i, v ->
                val x = (i.toFloat() / (latencySamples.size - 1).coerceAtLeast(1)) * w
                val y = h - ((v / maxLat).coerceIn(0f, 1f) * h)
                if (i == 0) path.moveTo(x, y) else path.lineTo(x, y)
            }
            drawPath(path, RayCyan, style = Stroke(width = 2.dp.toPx(), cap = StrokeCap.Round, join = StrokeJoin.Round))
        }
    }
}

private data class NoteStroke(val colorIdx: Int, val points: List<Offset>)

private val INK_COLORS = listOf(RayCyan, RayCoral, RayEmerald, RayAmber)

private fun noteFileFor(context: Context, titleId: String): File {
    val safe = titleId.replace(Regex("[^A-Za-z0-9_-]"), "_").ifBlank { "default" }
    val dir = File(context.filesDir, "game_notes").apply { mkdirs() }
    return File(dir, "$safe.json")
}

private fun loadGameNotes(context: Context, titleId: String): Pair<String, List<NoteStroke>> {
    val file = noteFileFor(context, titleId)
    if (!file.isFile) return "" to emptyList()
    return try {
        val root = JSONObject(file.readText())
        val text = root.optString("text", "")
        val strokes = mutableListOf<NoteStroke>()
        val sArr = root.optJSONArray("strokes") ?: JSONArray()
        for (i in 0 until sArr.length()) {
            val obj = sArr.optJSONObject(i) ?: continue
            val colorIdx = obj.optInt("c", 0).coerceIn(0, INK_COLORS.lastIndex)
            val pArr = obj.optJSONArray("p") ?: continue
            val pts = ArrayList<Offset>(pArr.length() / 2)
            var j = 0
            while (j + 1 < pArr.length()) {
                pts.add(Offset(pArr.optDouble(j, 0.0).toFloat(), pArr.optDouble(j + 1, 0.0).toFloat()))
                j += 2
            }
            if (pts.isNotEmpty()) strokes.add(NoteStroke(colorIdx, pts))
        }
        text to strokes
    } catch (_: Exception) {
        "" to emptyList()
    }
}

private fun saveGameNotes(context: Context, titleId: String, text: String, strokes: List<NoteStroke>) {
    try {
        val sArr = JSONArray()
        for (s in strokes) {
            val pArr = JSONArray()
            for (pt in s.points) {
                pArr.put(pt.x.toDouble())
                pArr.put(pt.y.toDouble())
            }
            sArr.put(JSONObject().put("c", s.colorIdx).put("p", pArr))
        }
        val root = JSONObject().put("text", text).put("strokes", sArr)
        noteFileFor(context, titleId).writeText(root.toString())
    } catch (_: Exception) {
    }
}

@Composable
private fun NotesSketchDeckTab(
    hostContext: Context,
    titleId: String,
    gameTitle: String
) {
    val scope = rememberCoroutineScope()
    var sketchMode by remember { mutableStateOf(false) }
    var textNote by remember(titleId) { mutableStateOf("") }
    val strokes = remember(titleId) { mutableStateListOf<NoteStroke>() }
    val activeStroke = remember { mutableStateListOf<Offset>() }
    var colorIdx by remember { mutableIntStateOf(0) }
    var loaded by remember(titleId) { mutableStateOf(false) }

    LaunchedEffect(titleId) {
        val (savedText, savedStrokes) = withContext(Dispatchers.IO) { loadGameNotes(hostContext, titleId) }
        textNote = savedText
        strokes.clear()
        strokes.addAll(savedStrokes)
        loaded = true
    }

    LaunchedEffect(textNote, loaded) {
        if (!loaded) return@LaunchedEffect
        delay(350L)
        val snapText = textNote
        val snapStrokes = strokes.toList()
        withContext(Dispatchers.IO) { saveGameNotes(hostContext, titleId, snapText, snapStrokes) }
    }

    fun persistStrokes() {
        val snapText = textNote
        val snapStrokes = strokes.toList()
        scope.launch(Dispatchers.IO) { saveGameNotes(hostContext, titleId, snapText, snapStrokes) }
    }

    Column(
        modifier = Modifier.fillMaxSize(),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            SegmentedPills(
                options = listOf(false to "Notepad", true to "Sketchpad"),
                selected = sketchMode,
                onSelect = { sketchMode = it },
                modifier = Modifier.weight(1f)
            )
            if (sketchMode) {
                DeckChip(
                    label = "Undo",
                    active = false,
                    onClick = {
                        if (strokes.isNotEmpty()) {
                            strokes.removeAt(strokes.lastIndex)
                            persistStrokes()
                        }
                    }
                )
                DeckChip(
                    label = "Clear",
                    active = false,
                    accent = RayCoral,
                    onClick = {
                        strokes.clear()
                        activeStroke.clear()
                        persistStrokes()
                    }
                )
            }
        }

        if (!sketchMode) {
            OutlinedTextField(
                value = textNote,
                onValueChange = { textNote = it },
                label = { Text("Notes for $gameTitle (auto-saved)") },
                colors = rayTextFieldColors(),
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f)
            )
        } else {
            Row(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text("Ink:", color = TextMuted, fontSize = 11.sp)
                INK_COLORS.forEachIndexed { idx, col ->
                    Box(
                        modifier = Modifier
                            .size(22.dp)
                            .clip(CircleShape)
                            .background(col)
                            .then(
                                if (colorIdx == idx) Modifier.border(2.dp, Color.White, CircleShape)
                                else Modifier
                            )
                            .clickable { colorIdx = idx }
                    )
                }
            }

            Canvas(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f)
                    .clip(RoundedCornerShape(14.dp))
                    .background(Color(0xE0090E18))
                    .border(1.dp, BorderSubtle, RoundedCornerShape(14.dp))
                    .pointerInput(colorIdx) {
                        detectDragGestures(
                            onDragStart = { start ->
                                val w = size.width.coerceAtLeast(1).toFloat()
                                val h = size.height.coerceAtLeast(1).toFloat()
                                activeStroke.clear()
                                activeStroke.add(Offset((start.x / w).coerceIn(0f, 1f), (start.y / h).coerceIn(0f, 1f)))
                            },
                            onDrag = { change, _ ->
                                change.consume()
                                val w = size.width.coerceAtLeast(1).toFloat()
                                val h = size.height.coerceAtLeast(1).toFloat()
                                activeStroke.add(Offset((change.position.x / w).coerceIn(0f, 1f), (change.position.y / h).coerceIn(0f, 1f)))
                            },
                            onDragEnd = {
                                if (activeStroke.isNotEmpty()) {
                                    strokes.add(NoteStroke(colorIdx, activeStroke.toList()))
                                    activeStroke.clear()
                                    persistStrokes()
                                }
                            },
                            onDragCancel = {
                                activeStroke.clear()
                            }
                        )
                    }
            ) {
                val w = size.width
                val h = size.height
                fun drawNormStroke(pts: List<Offset>, color: Color) {
                    if (pts.isEmpty()) return
                    if (pts.size == 1) {
                        drawCircle(color, radius = 2.5.dp.toPx(), center = Offset(pts[0].x * w, pts[0].y * h))
                        return
                    }
                    val path = Path()
                    pts.forEachIndexed { idx, p ->
                        val x = p.x * w
                        val y = p.y * h
                        if (idx == 0) path.moveTo(x, y) else path.lineTo(x, y)
                    }
                    drawPath(path, color, style = Stroke(width = 3.dp.toPx(), cap = StrokeCap.Round, join = StrokeJoin.Round))
                }
                strokes.forEach { s -> drawNormStroke(s.points, INK_COLORS[s.colorIdx]) }
                if (activeStroke.isNotEmpty()) drawNormStroke(activeStroke, INK_COLORS[colorIdx])
            }
        }
    }
}

private val QUICK_REPLIES = listOf("GG!", "Ready!", "One sec", "Join up!")

@Composable
private fun ChatDeckTab() {
    val scope = rememberCoroutineScope()
    val listState = rememberLazyListState()
    var myCode by remember { mutableStateOf("") }
    var friends by remember { mutableStateOf<List<JSONObject>>(emptyList()) }
    var messages by remember { mutableStateOf<List<JSONObject>>(emptyList()) }
    var selectedFriendCode by remember { mutableStateOf<String?>(null) }
    var draft by remember { mutableStateOf("") }
    var statusBanner by remember { mutableStateOf<String?>(null) }

    suspend fun reload() {
        val prof = withContext(Dispatchers.IO) {
            try { JSONObject(RayBridge.getProfileJson()).optJSONObject("data") ?: JSONObject() } catch (_: Exception) { JSONObject() }
        }
        myCode = prof.optString("friend_code", "").uppercase()
        val snap = withContext(Dispatchers.IO) {
            try { JSONObject(RayBridge.getFriendsSnapshotJson()).optJSONObject("data") ?: JSONObject() } catch (_: Exception) { JSONObject() }
        }
        val fArr = snap.optJSONArray("friends") ?: JSONArray()
        val fOut = ArrayList<JSONObject>(fArr.length())
        for (i in 0 until fArr.length()) fOut.add(fArr.getJSONObject(i))
        friends = fOut

        val mArr = snap.optJSONArray("messages") ?: JSONArray()
        val mOut = ArrayList<JSONObject>(mArr.length())
        for (i in 0 until mArr.length()) mOut.add(mArr.getJSONObject(i))
        messages = mOut

        if (selectedFriendCode == null || fOut.none { it.optString("friendCode") == selectedFriendCode }) {
            selectedFriendCode = fOut.firstOrNull { it.optString("state") == "accepted" }?.optString("friendCode")
                ?: fOut.firstOrNull()?.optString("friendCode")
        }
    }

    LaunchedEffect(Unit) {
        while (true) {
            reload()
            delay(5000L)
        }
    }

    val activeFriend = friends.firstOrNull { it.optString("friendCode") == selectedFriendCode }
    val thread = remember(messages, selectedFriendCode) {
        val peer = selectedFriendCode?.uppercase() ?: return@remember emptyList()
        messages.filter { it.optString("conversationID").uppercase() == peer }
    }

    LaunchedEffect(thread.size) {
        if (thread.isNotEmpty()) {
            listState.animateScrollToItem(thread.lastIndex)
        }
    }

    fun send(text: String) {
        val peer = selectedFriendCode ?: return
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return
        scope.launch {
            val res = withContext(Dispatchers.IO) {
                JSONObject(RayBridge.sendChatMessage(peer, trimmed))
            }
            if (res.optBoolean("ok")) {
                draft = ""
                statusBanner = null
                reload()
            } else {
                statusBanner = res.optString("error")
            }
        }
    }

    Column(
        modifier = Modifier.fillMaxSize(),
        verticalArrangement = Arrangement.spacedBy(6.dp)
    ) {
        // Friend selector strip + Sync button
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            LazyRow(
                modifier = Modifier.weight(1f),
                horizontalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                items(friends, key = { it.optString("friendCode") }) { f ->
                    val code = f.optString("friendCode")
                    val selected = code == selectedFriendCode
                    val presence = f.optString("presence", "offline")
                    val unread = f.optInt("unreadCount", 0)
                    val dotColor = when (presence) {
                        "inGame" -> RayEmerald
                        "online" -> RayCyan
                        else -> TextMuted
                    }
                    Row(
                        modifier = Modifier
                            .clip(RoundedCornerShape(999.dp))
                            .background(if (selected) RayCyan.copy(alpha = 0.2f) else GlassInput)
                            .border(1.dp, if (selected) RayCyan.copy(alpha = 0.6f) else BorderSubtle, RoundedCornerShape(999.dp))
                            .clickable { selectedFriendCode = code }
                            .padding(horizontal = 9.dp, vertical = 5.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp)
                    ) {
                        Box(modifier = Modifier.size(6.dp).clip(CircleShape).background(dotColor))
                        Text(
                            text = f.optString("displayName", code) + if (unread > 0) " ($unread)" else "",
                            color = if (selected) TextPrimary else TextSecondary,
                            fontSize = 11.sp,
                            fontWeight = if (selected) FontWeight.Bold else FontWeight.Medium,
                            maxLines = 1
                        )
                    }
                }
            }
            DeckChip(
                label = "Sync",
                active = false,
                onClick = {
                    scope.launch {
                        withContext(Dispatchers.IO) { RayBridge.refreshSocialNow() }
                        reload()
                    }
                }
            )
        }

        statusBanner?.let {
            Text(it, color = RayCoral, fontSize = 11.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }

        if (activeFriend == null) {
            Box(modifier = Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                Text(
                    "No friends added yet. Add friends in the pre-game Friends tab.",
                    color = TextMuted,
                    fontSize = 12.sp,
                    textAlign = TextAlign.Center
                )
            }
        } else if (activeFriend.optString("state") == "pendingIncoming") {
            Box(modifier = Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                RayPrimaryButton(
                    text = "Accept ${activeFriend.optString("displayName", selectedFriendCode.orEmpty())}",
                    accent = RayEmerald,
                    onClick = {
                        val code = activeFriend.optString("friendCode")
                        scope.launch {
                            withContext(Dispatchers.IO) { RayBridge.acceptFriend(code) }
                            reload()
                        }
                    }
                )
            }
        } else {
            LazyColumn(
                state = listState,
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(12.dp))
                    .background(Color(0x88080D17))
                    .border(1.dp, BorderSubtle, RoundedCornerShape(12.dp))
                    .padding(8.dp),
                verticalArrangement = Arrangement.spacedBy(5.dp)
            ) {
                if (thread.isEmpty()) {
                    item {
                        Text("E2EE thread ready — send a quick reply!", color = TextMuted, fontSize = 11.sp)
                    }
                } else {
                    items(thread) { m ->
                        val isMine = m.optString("senderCode").uppercase() == myCode
                        Box(
                            modifier = Modifier.fillMaxWidth(),
                            contentAlignment = if (isMine) Alignment.CenterEnd else Alignment.CenterStart
                        ) {
                            Surface(
                                color = if (isMine) RayCyan.copy(alpha = 0.24f) else GlassElevated,
                                shape = RoundedCornerShape(10.dp),
                                border = BorderStroke(1.dp, if (isMine) RayCyan.copy(alpha = 0.45f) else BorderSubtle)
                            ) {
                                Text(
                                    text = m.optString("body"),
                                    color = TextPrimary,
                                    fontSize = 12.sp,
                                    modifier = Modifier.padding(horizontal = 9.dp, vertical = 5.dp)
                                )
                            }
                        }
                    }
                }
            }

            LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                items(QUICK_REPLIES) { reply ->
                    DeckChip(label = reply, active = false, accent = RayEmerald, onClick = { send(reply) })
                }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                OutlinedTextField(
                    value = draft,
                    onValueChange = { draft = it },
                    placeholder = { Text("Message…", color = TextMuted, fontSize = 12.sp) },
                    singleLine = true,
                    colors = rayTextFieldColors(),
                    modifier = Modifier.weight(1f)
                )
                RayPrimaryButton(
                    text = "Send",
                    enabled = draft.isNotBlank() && activeFriend.optString("state") == "accepted",
                    onClick = { send(draft) }
                )
            }
        }
    }
}

@Composable
private fun BlackoutDeckTab(onWake: () -> Unit) {
    var showHint by remember { mutableStateOf(true) }
    val hintAlpha by animateFloatAsState(
        targetValue = if (showHint) 0.55f else 0f,
        animationSpec = tween(durationMillis = 600),
        label = "blackoutHint"
    )
    var lastTapMs by remember { mutableLongStateOf(0L) }

    LaunchedEffect(Unit) {
        delay(2500L)
        showHint = false
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black)
            .pointerInput(Unit) {
                awaitEachGesture {
                    awaitFirstDown(requireUnconsumed = false)
                    val now = System.nanoTime() / 1_000_000L
                    if (lastTapMs > 0L && (now - lastTapMs) in 40L..420L) {
                        lastTapMs = 0L
                        onWake()
                    } else {
                        lastTapMs = now
                        showHint = true
                    }
                }
            },
        contentAlignment = Alignment.Center
    ) {
        Text(
            text = "OLED Blackout · Double-tap to wake",
            color = TextSecondary,
            fontSize = 12.sp,
            fontFamily = FontFamily.Monospace,
            modifier = Modifier.alpha(hintAlpha)
        )
    }
}

@Composable
private fun DeckChip(
    label: String,
    active: Boolean,
    accent: Color = RayCyan,
    onClick: () -> Unit
) {
    Box(
        modifier = Modifier
            .clip(RoundedCornerShape(999.dp))
            .background(if (active) accent.copy(alpha = 0.22f) else GlassElevated)
            .border(1.dp, if (active) accent.copy(alpha = 0.65f) else BorderSubtle, RoundedCornerShape(999.dp))
            .clickable { onClick() }
            .padding(horizontal = 10.dp, vertical = 5.dp)
    ) {
        Text(
            text = label,
            color = if (active) accent else TextSecondary,
            fontSize = 11.sp,
            fontWeight = FontWeight.SemiBold,
            maxLines = 1,
            softWrap = false
        )
    }
}

@Composable
private fun ActionTile(
    label: String,
    active: Boolean,
    accent: Color,
    modifier: Modifier = Modifier,
    onClick: () -> Unit
) {
    Box(
        modifier = modifier
            .height(38.dp)
            .clip(RoundedCornerShape(11.dp))
            .background(if (active) accent.copy(alpha = 0.24f) else GlassElevated)
            .border(1.dp, if (active) accent.copy(alpha = 0.72f) else BorderSubtle, RoundedCornerShape(11.dp))
            .clickable { onClick() }
            .padding(horizontal = 6.dp),
        contentAlignment = Alignment.Center
    ) {
        Text(
            text = label,
            color = if (active) accent else TextPrimary,
            fontSize = 11.sp,
            fontWeight = FontWeight.Bold,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
    }
}

@Composable
private fun MetricTile(
    title: String,
    value: String,
    accent: Color,
    modifier: Modifier = Modifier
) {
    Column(
        modifier = modifier
            .clip(RoundedCornerShape(12.dp))
            .background(GlassSurface)
            .border(1.dp, BorderSubtle, RoundedCornerShape(12.dp))
            .padding(horizontal = 9.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(2.dp)
    ) {
        Text(title, color = TextMuted, fontSize = 10.sp, maxLines = 1)
        Text(
            text = value,
            color = accent,
            fontFamily = FontFamily.Monospace,
            fontWeight = FontWeight.Bold,
            fontSize = 11.sp,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
    }
}
