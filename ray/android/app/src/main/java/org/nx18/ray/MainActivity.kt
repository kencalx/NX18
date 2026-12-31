package org.nx18.ray

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

private val BgObsidian = Color(0xFF0B0E14)
private val BgCard = Color(0xFF131823)
private val RayCyan = Color(0xFF00C8FF)
private val RayCoral = Color(0xFFFF4B63)
private val TextMuted = Color(0xFF94A3B8)

private val streamLifecycleExec = Executors.newSingleThreadExecutor { r ->
    Thread(r, "nx18-stream-lifecycle").apply { isDaemon = true }
}
private val streamSessionActive = AtomicBoolean(false)

private fun stopStreamSessionSerialized() {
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

class MainActivity : androidx.activity.ComponentActivity() {
    private val pendingFriendLink = mutableStateOf<String?>(null)
    private val pendingNxUri = mutableStateOf<Uri?>(null)

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        RayBridge.initCore(filesDir.absolutePath)
        pendingFriendLink.value = extractFriendLink(intent)
        pendingNxUri.value = extractNxUri(this, intent)
        setContent {
            MaterialTheme(
                colorScheme = darkColorScheme(
                    primary = RayCyan,
                    secondary = RayCoral,
                    background = BgObsidian,
                    surface = BgCard
                )
            ) {
                Surface(modifier = Modifier.fillMaxSize(), color = BgObsidian) {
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

    override fun onDestroy() {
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
    var tab by remember { mutableIntStateOf(if (friendLink != null) 2 else if (nxUri != null) 1 else 0) }
    var activeStream by remember { mutableStateOf<JSONObject?>(null) }
    var currentFriendLink by remember { mutableStateOf(friendLink) }
    var currentNxUri by remember { mutableStateOf(nxUri) }

    LaunchedEffect(friendLink) {
        if (friendLink != null) {
            currentFriendLink = friendLink
            tab = 2
            onFriendLinkConsumed()
        }
    }

    LaunchedEffect(nxUri) {
        if (nxUri != null) {
            currentNxUri = nxUri
            tab = 1
            onNxUriConsumed()
        }
    }

    LaunchedEffect(activeStream) {
        if (activeStream != null) {
            streamSessionActive.set(true)
        }
    }

    val closeStream = {
        activeStream = null
        stopStreamSessionSerialized()
    }

    if (activeStream != null) {
        BackHandler(enabled = true) { closeStream() }
        val sess = activeStream!!
        FullScreenStreamView(
            session = sess,
            onClose = closeStream
        )
        return
    }

    Scaffold(
        containerColor = BgObsidian,
        topBar = {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(BgCard)
                    .padding(horizontal = 16.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Image(
                    painter = painterResource(id = R.drawable.ic_ray_mark),
                    contentDescription = "NX18 Ray",
                    modifier = Modifier.size(28.dp).clip(RoundedCornerShape(7.dp))
                )
                Spacer(Modifier.width(8.dp))
                Text("NX18", color = RayCyan, fontWeight = FontWeight.ExtraBold, fontSize = 20.sp)
                Spacer(Modifier.width(4.dp))
                Text("RAY", color = RayCoral, fontWeight = FontWeight.ExtraBold, fontSize = 20.sp)
                Spacer(Modifier.weight(1f))
                val hwCodec = remember { AndroidCodecProbe.preferredCodec().uppercase() }
                Text("HW: $hwCodec", color = TextMuted, fontSize = 11.sp, fontFamily = FontFamily.Monospace)
            }
        },
        bottomBar = {
            NavigationBar(containerColor = BgCard) {
                NavigationBarItem(selected = tab == 0, onClick = { tab = 0 }, icon = { Text("▶") }, label = { Text("Stream") })
                NavigationBarItem(selected = tab == 1, onClick = { tab = 1 }, icon = { Text("⬡") }, label = { Text("Carts") })
                NavigationBarItem(selected = tab == 2, onClick = { tab = 2 }, icon = { Text("☺") }, label = { Text("Friends") })
                NavigationBarItem(selected = tab == 3, onClick = { tab = 3 }, icon = { Text("⚙") }, label = { Text("Settings") })
            }
        }
    ) { inner ->
        Box(modifier = Modifier.fillMaxSize().padding(inner)) {
            when (tab) {
                0 -> StreamHubScreen(context = context, onStreamStarted = { activeStream = it })
                1 -> CartsToolsScreen(context = context, initialNxUri = currentNxUri, onNxHandled = { currentNxUri = null })
                2 -> FriendsProfileScreen(initialFriendLink = currentFriendLink)
                else -> SettingsScreen(context = context)
            }
        }
    }
}

@Composable
private fun StreamHubScreen(context: Context, onStreamStarted: (JSONObject) -> Unit) {
    val scope = rememberCoroutineScope()
    var macStatus by remember { mutableStateOf(JSONObject()) }
    var games by remember { mutableStateOf<List<JSONObject>>(emptyList()) }
    var hostInput by remember { mutableStateOf("") }
    var portInput by remember { mutableStateOf("41818") }
    var codeInput by remember { mutableStateOf("") }
    var gsHostInput by remember { mutableStateOf("") }
    var gsPortInput by remember { mutableStateOf("41818") }
    var gsCodeInput by remember { mutableStateOf("") }
    var selectedCodec by remember { mutableStateOf(AndroidCodecProbe.preferredCodec()) }
    var statusMsg by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }

    fun refresh() {
        scope.launch {
            val st = withContext(Dispatchers.IO) { JSONObject(RayBridge.getMacStatusJson()).optJSONObject("data") ?: JSONObject() }
            macStatus = st
            if (st.optBoolean("paired")) {
                val gResp = withContext(Dispatchers.IO) { JSONObject(RayBridge.listMacGamesJson()) }
                if (gResp.optBoolean("ok")) {
                    val arr = gResp.optJSONArray("data") ?: JSONArray()
                    val list = mutableListOf<JSONObject>()
                    for (i in 0 until arr.length()) {
                        val obj = arr.getJSONObject(i)
                        if (obj.optBoolean("can_stream")) list.add(obj)
                    }
                    games = list
                } else {
                    statusMsg = gResp.optString("error")
                }
            }
        }
    }

    LaunchedEffect(Unit) { refresh() }

    Column(modifier = Modifier.fillMaxSize().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        statusMsg?.let {
            Text(it, color = RayCoral, fontSize = 13.sp)
        }
        Card(colors = CardDefaults.cardColors(containerColor = BgCard), shape = RoundedCornerShape(16.dp)) {
            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("Join GameShare Party (P2–P4)", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 16.sp)
                Text("Join a host Mac's live GameShare party directly with its 6-character join code.", color = TextMuted, fontSize = 12.sp)
                OutlinedTextField(value = gsHostInput, onValueChange = { gsHostInput = it }, label = { Text("Host IP (e.g. 10.0.0.28)") }, modifier = Modifier.fillMaxWidth())
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedTextField(value = gsPortInput, onValueChange = { gsPortInput = it }, label = { Text("Port") }, modifier = Modifier.weight(1f))
                    OutlinedTextField(value = gsCodeInput, onValueChange = { gsCodeInput = it }, label = { Text("6-Char Join Code") }, modifier = Modifier.weight(1.5f))
                }
                Button(
                    onClick = {
                        busy = true
                        scope.launch {
                            val res = withContext(Dispatchers.IO) {
                                JSONObject(
                                    RayBridge.joinGameShareParty(
                                        gsHostInput.trim(),
                                        gsPortInput.toIntOrNull() ?: 41818,
                                        gsCodeInput.trim(),
                                        "NX18 Ray Android"
                                    )
                                )
                            }
                            busy = false
                            if (res.optBoolean("ok")) {
                                onStreamStarted(res.getJSONObject("data"))
                            } else {
                                statusMsg = res.optString("error")
                            }
                        }
                    },
                    enabled = !busy,
                    colors = ButtonDefaults.buttonColors(containerColor = RayCoral),
                    modifier = Modifier.fillMaxWidth()
                ) { Text("Join") }
            }
        }
        if (!macStatus.optBoolean("paired")) {
            Card(colors = CardDefaults.cardColors(containerColor = BgCard), shape = RoundedCornerShape(16.dp)) {
                Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("Pair with Mac NX 18 Beam", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 16.sp)
                    Text("Enter your Mac LAN IP and the 6-digit code. Cellular/WAN Remote Tunnel is saved automatically.", color = TextMuted, fontSize = 12.sp)
                    OutlinedTextField(value = hostInput, onValueChange = { hostInput = it }, label = { Text("Mac IP (e.g. 10.0.0.28)") }, modifier = Modifier.fillMaxWidth())
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedTextField(value = portInput, onValueChange = { portInput = it }, label = { Text("Port") }, modifier = Modifier.weight(1f))
                        OutlinedTextField(value = codeInput, onValueChange = { codeInput = it }, label = { Text("6-Digit Code") }, modifier = Modifier.weight(1.5f))
                    }
                    Button(
                        onClick = {
                            busy = true
                            scope.launch {
                                val res = withContext(Dispatchers.IO) {
                                    JSONObject(RayBridge.pairWithMac(hostInput, portInput.toIntOrNull() ?: 41818, codeInput, "NX18 Ray Android"))
                                }
                                busy = false
                                if (res.optBoolean("ok")) {
                                    statusMsg = "Paired! Remote WAN ready: ${res.getJSONObject("data").optBoolean("has_remote")}"
                                    refresh()
                                } else {
                                    statusMsg = res.optString("error")
                                }
                            }
                        },
                        enabled = !busy,
                        modifier = Modifier.fillMaxWidth()
                    ) { Text("Pair Mac") }
                }
            }
        } else {
            Card(colors = CardDefaults.cardColors(containerColor = BgCard), shape = RoundedCornerShape(14.dp)) {
                Row(modifier = Modifier.fillMaxWidth().padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text(macStatus.optString("mac_name", "Mac"), color = Color.White, fontWeight = FontWeight.Bold)
                        Text(
                            if (macStatus.optBoolean("using_remote")) "● WAN Tunnel" else "● LAN Direct",
                            color = if (macStatus.optBoolean("using_remote")) RayCoral else RayCyan,
                            fontSize = 12.sp
                        )
                    }
                    TextButton(onClick = { refresh() }) { Text("Refresh") }
                    TextButton(onClick = {
                        RayBridge.unpairMac()
                        games = emptyList()
                        refresh()
                    }) { Text("Unpair", color = RayCoral) }
                }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                listOf("av1" to "AV1", "hevc" to "HEVC", "h264" to "H.264").forEach { (id, label) ->
                    FilterChip(selected = selectedCodec == id, onClick = { selectedCodec = id }, label = { Text(label) })
                }
            }
            LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                items(games) { g ->
                    Card(colors = CardDefaults.cardColors(containerColor = BgCard), shape = RoundedCornerShape(14.dp)) {
                        Row(modifier = Modifier.fillMaxWidth().padding(14.dp), verticalAlignment = Alignment.CenterVertically) {
                            Column(modifier = Modifier.weight(1f)) {
                                Text(g.optString("title"), color = Color.White, fontWeight = FontWeight.SemiBold)
                                Text(g.optString("title_id"), color = TextMuted, fontSize = 11.sp, fontFamily = FontFamily.Monospace)
                            }
                            Button(
                                onClick = {
                                    busy = true
                                    scope.launch {
                                        val res = withContext(Dispatchers.IO) {
                                            JSONObject(RayBridge.startStreamSession(g.optString("title_id"), 1920, 1080, 60, 8000, selectedCodec, 1))
                                        }
                                        busy = false
                                        if (res.optBoolean("ok")) {
                                            onStreamStarted(res.getJSONObject("data"))
                                        } else {
                                            statusMsg = res.optString("error")
                                        }
                                    }
                                },
                                enabled = !busy
                            ) { Text("Stream") }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun FullScreenStreamView(session: JSONObject, onClose: () -> Unit) {
    val context = LocalContext.current
    val player = remember { AndroidStreamPlayer(context) }
    var statsText by remember { mutableStateOf("Connecting…") }
    var errorBanner by remember { mutableStateOf<String?>(null) }
    var showPad by remember { mutableStateOf(false) }
    val assignedPlayer = remember(session) { session.optInt("assigned_player", 0) }
    val joinCode = remember(session) { session.optString("join_code", "").takeIf { it.isNotBlank() } }

    LaunchedEffect(Unit) {
        while (true) {
            delay(500)
            try {
                val st = JSONObject(player.latestStatsJson)
                statsText = "${st.optInt("width")}x${st.optInt("height")} · ${st.optString("codec_label")} · RTT ${"%.1f".format(st.optDouble("rtt_ms"))}ms"
                val err = if (st.isNull("error")) null else st.optString("error").takeIf { it.isNotBlank() }
                errorBanner = err
            } catch (_: Exception) {}
        }
    }

    DisposableEffect(Unit) {
        onDispose { player.stop() }
    }

    val padMasks = remember { LongArray(3) } // 0 = key, 1 = motion, 2 = virtual overlay
    Box(modifier = Modifier.fillMaxSize().background(Color.Black)) {
        AndroidView(
            modifier = Modifier.fillMaxSize(),
            factory = { ctx ->
                SurfaceView(ctx).apply {
                    isFocusable = true
                    isFocusableInTouchMode = true
                    requestFocus()
                    holder.addCallback(object : SurfaceHolder.Callback {
                        override fun surfaceCreated(holder: SurfaceHolder) {
                            player.start(
                                holder.surface,
                                session.optInt("width", 1920),
                                session.optInt("height", 1080),
                                session.optString("codec", "h264")
                            )
                        }
                        override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}
                        override fun surfaceDestroyed(holder: SurfaceHolder) { player.stop() }
                    })
                    setOnTouchListener { v, ev ->
                        val w = v.width.coerceAtLeast(1).toFloat()
                        val h = v.height.coerceAtLeast(1).toFloat()
                        if (ev.actionMasked == MotionEvent.ACTION_UP || ev.actionMasked == MotionEvent.ACTION_CANCEL) {
                            player.touchFloats = null
                        } else {
                            val count = ev.pointerCount.coerceAtMost(4)
                            val arr = FloatArray(count * 3)
                            for (i in 0 until count) {
                                arr[i * 3] = ev.getPointerId(i).toFloat()
                                arr[i * 3 + 1] = (ev.getX(i) / w).coerceIn(0f, 1f)
                                arr[i * 3 + 2] = (ev.getY(i) / h).coerceIn(0f, 1f)
                            }
                            player.touchFloats = arr
                        }
                        true
                    }
                    setOnGenericMotionListener { _, ev ->
                        val isPad = (ev.source and InputDevice.SOURCE_JOYSTICK) == InputDevice.SOURCE_JOYSTICK ||
                            (ev.source and InputDevice.SOURCE_GAMEPAD) == InputDevice.SOURCE_GAMEPAD
                        if (isPad && ev.action == MotionEvent.ACTION_MOVE) {
                            fun applyDeadzone(v: Float): Int {
                                return if (kotlin.math.abs(v) < 0.08f) 0 else (v.coerceIn(-1f, 1f) * 32767f).toInt()
                            }
                            player.lx = applyDeadzone(ev.getAxisValue(MotionEvent.AXIS_X))
                            player.ly = applyDeadzone(-ev.getAxisValue(MotionEvent.AXIS_Y))
                            player.rx = applyDeadzone(ev.getAxisValue(MotionEvent.AXIS_Z))
                            player.ry = applyDeadzone(-ev.getAxisValue(MotionEvent.AXIS_RZ))

                            val zl = ev.getAxisValue(MotionEvent.AXIS_LTRIGGER) > 0.25f
                            val zr = ev.getAxisValue(MotionEvent.AXIS_RTRIGGER) > 0.25f
                            val hatX = ev.getAxisValue(MotionEvent.AXIS_HAT_X)
                            val hatY = ev.getAxisValue(MotionEvent.AXIS_HAT_Y)

                            var mask = 0L
                            if (zl) mask = mask or (1L shl 8)
                            if (zr) mask = mask or (1L shl 9)
                            if (hatX < -0.5f) mask = mask or (1L shl 12)
                            if (hatY < -0.5f) mask = mask or (1L shl 13)
                            if (hatX > 0.5f) mask = mask or (1L shl 14)
                            if (hatY > 0.5f) mask = mask or (1L shl 15)
                            padMasks[1] = mask
                            player.buttonsMask = padMasks[0] or padMasks[1] or padMasks[2]
                            true
                        } else {
                            false
                        }
                    }
                    setOnKeyListener { _, keyCode, event ->
                        val bit: Long = when (keyCode) {
                            KeyEvent.KEYCODE_BUTTON_A -> 1L shl 0
                            KeyEvent.KEYCODE_BUTTON_B -> 1L shl 1
                            KeyEvent.KEYCODE_BUTTON_X -> 1L shl 2
                            KeyEvent.KEYCODE_BUTTON_Y -> 1L shl 3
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
                        if (bit != 0L) {
                            padMasks[0] = if (event.action == KeyEvent.ACTION_DOWN) {
                                padMasks[0] or bit
                            } else {
                                padMasks[0] and bit.inv()
                            }
                            player.buttonsMask = padMasks[0] or padMasks[1] or padMasks[2]
                            true
                        } else false
                    }
                }
            }
        )

        if (showPad) {
            VirtualGamepadOverlay(
                onButtonChange = { bit, pressed ->
                    padMasks[2] = if (pressed) {
                        padMasks[2] or bit
                    } else {
                        padMasks[2] and bit.inv()
                    }
                    player.buttonsMask = padMasks[0] or padMasks[1] or padMasks[2]
                }
            )
        }

        errorBanner?.let { err ->
            Box(
                modifier = Modifier
                    .align(Alignment.TopCenter)
                    .padding(top = 60.dp)
                    .background(Color(0xEE3C0E18), RoundedCornerShape(12.dp))
                    .padding(horizontal = 14.dp, vertical = 6.dp)
            ) {
                Text(err, color = RayCoral, fontSize = 12.sp, fontWeight = FontWeight.SemiBold)
            }
        }

        Row(
            modifier = Modifier
                .align(Alignment.TopCenter)
                .padding(top = 12.dp)
                .background(Color(0xCC0F141E), RoundedCornerShape(24.dp))
                .padding(horizontal = 14.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Button(onClick = onClose, colors = ButtonDefaults.buttonColors(containerColor = RayCoral)) {
                Text("End Stream")
            }
            Text(
                "P${assignedPlayer + 1}",
                color = if (assignedPlayer == 0) RayCyan else RayCoral,
                fontFamily = FontFamily.Monospace,
                fontWeight = FontWeight.Bold,
                fontSize = 12.sp
            )
            if (joinCode != null) {
                Text(
                    "Code $joinCode",
                    color = TextMuted,
                    fontFamily = FontFamily.Monospace,
                    fontSize = 11.sp
                )
            }
            Text(statsText, color = RayCyan, fontFamily = FontFamily.Monospace, fontSize = 11.sp)
            OutlinedButton(
                onClick = { showPad = !showPad },
                contentPadding = PaddingValues(horizontal = 10.dp, vertical = 4.dp)
            ) {
                Text(if (showPad) "Pad ON" else "Pad OFF", fontSize = 11.sp, color = if (showPad) RayCyan else TextMuted)
            }
        }
    }
}

@Composable
private fun BoxScope.VirtualGamepadOverlay(onButtonChange: (Long, Boolean) -> Unit) {
    // Left side: ZL / L / - and D-Pad
    Column(
        modifier = Modifier.align(Alignment.BottomStart).padding(start = 20.dp, bottom = 20.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp),
        horizontalAlignment = Alignment.Start
    ) {
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            PadButton("ZL", 1L shl 8, 56.dp, 36.dp, onButtonChange)
            PadButton("L", 1L shl 6, 56.dp, 36.dp, onButtonChange)
            PadButton("−", 1L shl 11, 40.dp, 36.dp, onButtonChange)
        }
        Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(4.dp)) {
            PadButton("▲", 1L shl 13, 48.dp, 48.dp, onButtonChange)
            Row(horizontalArrangement = Arrangement.spacedBy(40.dp)) {
                PadButton("◀", 1L shl 12, 48.dp, 48.dp, onButtonChange)
                PadButton("▶", 1L shl 14, 48.dp, 48.dp, onButtonChange)
            }
            PadButton("▼", 1L shl 15, 48.dp, 48.dp, onButtonChange)
        }
    }

    // Right side: + / R / ZR and ABXY diamond
    Column(
        modifier = Modifier.align(Alignment.BottomEnd).padding(end = 20.dp, bottom = 20.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp),
        horizontalAlignment = Alignment.End
    ) {
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            PadButton("+", 1L shl 10, 40.dp, 36.dp, onButtonChange)
            PadButton("R", 1L shl 7, 56.dp, 36.dp, onButtonChange)
            PadButton("ZR", 1L shl 9, 56.dp, 36.dp, onButtonChange)
        }
        Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(4.dp)) {
            PadButton("X", 1L shl 2, 48.dp, 48.dp, onButtonChange, round = true)
            Row(horizontalArrangement = Arrangement.spacedBy(40.dp)) {
                PadButton("Y", 1L shl 3, 48.dp, 48.dp, onButtonChange, round = true)
                PadButton("A", 1L shl 0, 48.dp, 48.dp, onButtonChange, round = true, accent = RayCoral)
            }
            PadButton("B", 1L shl 1, 48.dp, 48.dp, onButtonChange, round = true)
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
            .background(if (pressed) accent.copy(alpha = 0.45f) else Color(0x66131823))
            .border(1.dp, if (pressed) accent else Color(0x88FFFFFF), shape)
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
        Text(label, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 13.sp)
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
    var keysPath by remember { mutableStateOf<String?>(null) }
    var basePath by remember { mutableStateOf<String?>(null) }
    var building by remember { mutableStateOf(false) }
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
                    val fileName = queryDisplayName(context, uri, "opened_cart.nx")
                    val pickDir = File(context.cacheDir, "opened_nx").apply { mkdirs() }
                    pickDir.listFiles()?.forEach { old ->
                        if (old.isFile && old.name != fileName) old.delete()
                    }
                    val dst = File(pickDir, fileName)
                    val copied = context.contentResolver.openInputStream(uri)?.use { inp ->
                        dst.outputStream().use { inp.copyTo(it) }
                    } != null
                    if (copied) dst else null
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
    val gamePicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) {
            scope.launch {
                statusText = "Copying game package…"
                val staged = withContext(Dispatchers.IO) {
                    try {
                        val fileName = queryDisplayName(context, uri, "import_pkg.nsp")
                        val pickDir = File(context.cacheDir, "picked").apply { mkdirs() }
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
                if (staged != null) {
                    basePath = staged
                    statusText = "Staged ${File(staged).name} for Virtual Cart build."
                } else {
                    statusText = "Failed to stage selected game package."
                }
            }
        }
    }

    Column(modifier = Modifier.fillMaxSize().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text("Virtual Cart Builder & Tools", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 18.sp)
        Text(statusText, color = RayCyan, fontSize = 12.sp)

        inspectedCart?.let { cart ->
            Card(colors = CardDefaults.cardColors(containerColor = BgCard), shape = RoundedCornerShape(16.dp)) {
                Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(
                        "Opened Virtual Cart: ${cart.optString("file_name", "cart.nx")}",
                        color = Color.White,
                        fontWeight = FontWeight.Bold
                    )
                    val apps = cart.optJSONArray("applications")
                    val sealedLabel = if (cart.optBoolean("is_nx18_sealed")) "N18C Sealed" else "Legacy NXAR"
                    Text(
                        "$sealedLabel · ${apps?.length() ?: 0} app(s)",
                        color = RayCyan,
                        fontSize = 12.sp,
                        fontFamily = FontFamily.Monospace
                    )
                    if (apps != null && apps.length() > 0) {
                        val first = apps.optJSONObject(0)
                        if (first != null) {
                            Text(
                                "${first.optString("name", "Unknown")} [${first.optString("title_id", "")}]",
                                color = TextMuted,
                                fontSize = 12.sp
                            )
                        }
                    }
                }
            }
        }

        Card(colors = CardDefaults.cardColors(containerColor = BgCard), shape = RoundedCornerShape(16.dp)) {
            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(onClick = { keysPicker.launch(arrayOf("*/*")) }) {
                        Text(if (keysPath != null) "prod.keys ✓" else "Import prod.keys")
                    }
                    OutlinedButton(onClick = { gamePicker.launch(arrayOf("*/*")) }) {
                        Text(if (basePath != null) "Package Ready ✓" else "Pick NSP/XCI/NUP")
                    }
                }
                Button(
                    onClick = {
                        val bp = basePath ?: return@Button
                        building = true
                        scope.launch {
                            val outPath = File(cartsDir, "built_${System.currentTimeMillis()}.nx").absolutePath
                            val spec = JSONObject()
                                .put("base_path", bp)
                                .put("out_nx_path", outPath)
                                .put("playable_mode", true)
                                .put("compress_zstd", true)
                            if (keysPath != null) spec.put("prod_keys_path", keysPath)
                            val res = withContext(Dispatchers.IO) { JSONObject(RayBridge.buildVirtualCartJson(spec.toString())) }
                            building = false
                            statusText = if (res.optBoolean("ok")) {
                                "Built N18C Virtual Cart -> $outPath"
                            } else {
                                "Build error: ${res.optString("error")}"
                            }
                        }
                    },
                    enabled = basePath != null && !building,
                    modifier = Modifier.fillMaxWidth()
                ) { Text(if (building) "Building Virtual Cart…" else "Build N18C Virtual Cart (.nx)") }
            }
        }

        Card(colors = CardDefaults.cardColors(containerColor = BgCard), shape = RoundedCornerShape(16.dp)) {
            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("Beam Link LAN Cart Server", color = Color.White, fontWeight = FontWeight.Bold)
                Text("Serve built .nx carts from this Android device to your Mac/iPhone/iPad.", color = TextMuted, fontSize = 12.sp)
                if (serverInfo != null) {
                    val info = serverInfo!!
                    Text("http://${info.optString("ip")}:${info.optInt("port")} · Code: ${info.optString("pairing_code")}", color = RayCyan, fontFamily = FontFamily.Monospace)
                    Button(onClick = {
                        scope.launch {
                            withContext(Dispatchers.IO) { RayBridge.stopLocalCartServer() }
                            serverInfo = null
                        }
                    }, colors = ButtonDefaults.buttonColors(containerColor = RayCoral)) { Text("Stop Server") }
                } else {
                    Button(onClick = {
                        scope.launch {
                            val res = withContext(Dispatchers.IO) {
                                JSONObject(RayBridge.startLocalCartServer(cartsDir.absolutePath, 4818))
                            }
                            if (res.optBoolean("ok")) serverInfo = res.getJSONObject("data")
                            else statusText = res.optString("error")
                        }
                    }) { Text("Start LAN Server") }
                }
            }
        }
    }
}

@Composable
private fun FriendsProfileScreen(initialFriendLink: String?) {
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

    LaunchedEffect(initialFriendLink) {
        if (!initialFriendLink.isNullOrBlank()) {
            friendInput = initialFriendLink
        }
    }
    LaunchedEffect(Unit) { reload() }

    Column(modifier = Modifier.fillMaxSize().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        msgText?.let { Text(it, color = RayCyan, fontSize = 12.sp) }
        Card(colors = CardDefaults.cardColors(containerColor = BgCard), shape = RoundedCornerShape(16.dp)) {
            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("NX18 Profile", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 16.sp)
                Text(
                    "Friend Code: ${profile.optString("friend_code", "—")}",
                    color = RayCyan,
                    fontFamily = FontFamily.Monospace,
                    fontWeight = FontWeight.Bold
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    OutlinedTextField(value = nameEdit, onValueChange = { nameEdit = it }, label = { Text("Nickname") }, modifier = Modifier.weight(1f))
                    Button(onClick = {
                        val res = JSONObject(RayBridge.setProfileName(nameEdit))
                        msgText = if (res.optBoolean("ok")) "Saved nickname." else res.optString("error")
                        reload()
                    }) { Text("Save") }
                }
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(onClick = {
                        scope.launch {
                            val res = withContext(Dispatchers.IO) { JSONObject(RayBridge.syncProfileWithMac()) }
                            msgText = if (res.optBoolean("ok")) "Linked with Mac!" else res.optString("error")
                            reload()
                        }
                    }) { Text("Link Mac Profile") }
                    OutlinedButton(onClick = {
                        scope.launch {
                            val res = withContext(Dispatchers.IO) { JSONObject(RayBridge.refreshSocialNow()) }
                            msgText = if (res.optBoolean("ok")) res.getJSONObject("data").optString("message") else res.optString("error")
                            reload()
                        }
                    }) { Text("Sync Relay") }
                }
            }
        }
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            OutlinedTextField(value = friendInput, onValueChange = { friendInput = it }, label = { Text("NX-XXXX-XXXX-XXXX or link") }, modifier = Modifier.weight(1f))
            Button(onClick = {
                scope.launch {
                    val res = withContext(Dispatchers.IO) { JSONObject(RayBridge.addFriend(friendInput)) }
                    msgText = if (res.optBoolean("ok")) { friendInput = ""; "Request sent!" } else res.optString("error")
                    reload()
                }
            }) { Text("Add") }
        }
        LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            items(friends) { f ->
                val fCode = f.optString("friendCode")
                val fState = f.optString("state")
                Card(colors = CardDefaults.cardColors(containerColor = BgCard), shape = RoundedCornerShape(12.dp)) {
                    Row(modifier = Modifier.fillMaxWidth().padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                        Column(modifier = Modifier.weight(1f)) {
                            Text(f.optString("displayName"), color = Color.White, fontWeight = FontWeight.SemiBold)
                            Text("$fCode · ${f.optString("presence")}", color = TextMuted, fontSize = 11.sp, fontFamily = FontFamily.Monospace)
                        }
                        if (fState == "pendingIncoming") {
                            Button(onClick = {
                                scope.launch {
                                    withContext(Dispatchers.IO) { RayBridge.acceptFriend(fCode) }
                                    reload()
                                }
                            }) { Text("Accept") }
                        } else if (fState == "accepted") {
                            OutlinedButton(onClick = { chatFriend = f }) { Text("Chat") }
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
            containerColor = BgCard,
            title = {
                Column {
                    Text(activeFriend.optString("displayName", peerCode), color = Color.White, fontWeight = FontWeight.Bold)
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
                                        color = if (isMine) RayCyan.copy(alpha = 0.2f) else BgObsidian,
                                        shape = RoundedCornerShape(10.dp)
                                    ) {
                                        Text(
                                            m.optString("body"),
                                            color = Color.White,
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
                        modifier = Modifier.fillMaxWidth()
                    )
                }
            },
            confirmButton = {
                Button(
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
                    },
                    enabled = chatDraft.isNotBlank()
                ) { Text("Send") }
            },
            dismissButton = {
                TextButton(onClick = { chatFriend = null; chatDraft = "" }) { Text("Close") }
            }
        )
    }
}

@Composable
private fun SettingsScreen(context: Context) {
    val scope = rememberCoroutineScope()
    val hwCodec = remember { AndroidCodecProbe.preferredCodec().uppercase() }
    var statusText by remember { mutableStateOf<String?>(null) }

    Column(modifier = Modifier.fillMaxSize().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text("Settings", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 18.sp)
        Card(colors = CardDefaults.cardColors(containerColor = BgCard), shape = RoundedCornerShape(16.dp)) {
            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("Diagnostics & Tester Report", color = Color.White, fontWeight = FontWeight.Bold)
                Text("Preferred hardware decoder: $hwCodec", color = TextMuted, fontSize = 12.sp)
                Text(
                    "Copies a sanitized Discord-ready report (redacts personal paths, IPs, emails, keys, and tokens; capped at 1900 chars).",
                    color = TextMuted,
                    fontSize = 12.sp
                )
                Button(
                    onClick = {
                        scope.launch {
                            val res = withContext(Dispatchers.IO) {
                                JSONObject(
                                    RayBridge.getSanitizedTesterReportJson(
                                        "HW: $hwCodec",
                                        "Android SDK ${android.os.Build.VERSION.SDK_INT}",
                                        statusText ?: "No recent errors."
                                    )
                                )
                            }
                            if (res.optBoolean("ok")) {
                                val report = res.getJSONObject("data").optString("report")
                                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                                cm.setPrimaryClip(ClipData.newPlainText("NX18 Ray Tester Report", report))
                                statusText = "Copied sanitized Discord tester report (${report.length} chars)."
                            } else {
                                statusText = "Report error: ${res.optString("error")}"
                            }
                        }
                    },
                    modifier = Modifier.fillMaxWidth()
                ) { Text("Copy Discord Tester Report") }
                statusText?.let { Text(it, color = RayCyan, fontSize = 12.sp) }
            }
        }
    }
}
