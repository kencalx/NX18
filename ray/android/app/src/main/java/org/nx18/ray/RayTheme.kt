package org.nx18.ray

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

val BgTwilightTop = Color(0xFF0A101D)
val BgTwilightMid = Color(0xFF0E1526)
val BgTwilightBottom = Color(0xFF070A12)

val GlassSidebar = Color(0xD80D1320)
val GlassBar = Color(0xDD0E1422)
val GlassSurface = Color(0xBF131A29)
val GlassElevated = Color(0xCC1A2336)
val GlassInput = Color(0xCC111827)

val BorderTopLeft = Color(0x30FFFFFF)
val BorderBottomRight = Color(0x12FFFFFF)
val BorderSubtle = Color(0x22FFFFFF)

val RayCyan = Color(0xFF00C8FF)
val RayCoral = Color(0xFFFF4B63)
val RayEmerald = Color(0xFF2CE08B)
val RayAmber = Color(0xFFFFB547)
val RayIndigo = Color(0xFF5674FF)

val TextPrimary = Color(0xFFF1F5F9)
val TextSecondary = Color(0xFFCBD5E1)
val TextMuted = Color(0xFF8B9BB4)

val GlassBorderBrush = Brush.linearGradient(
    colors = listOf(BorderTopLeft, BorderBottomRight)
)

enum class RayTab(val label: String) {
    Stream("Stream"),
    Carts("Carts"),
    Friends("Friends"),
    Settings("Settings")
}

@Composable
fun RayAmbientBackdrop(modifier: Modifier = Modifier) {
    Canvas(modifier = modifier.fillMaxSize()) {
        val w = size.width
        val h = size.height

        drawRect(
            brush = Brush.verticalGradient(
                colorStops = arrayOf(
                    0.0f to BgTwilightTop,
                    0.52f to BgTwilightMid,
                    1.0f to BgTwilightBottom
                )
            )
        )

        // Top-left soft cyan aurora glow
        drawRect(
            brush = Brush.radialGradient(
                colors = listOf(
                    RayCyan.copy(alpha = 0.17f),
                    RayCyan.copy(alpha = 0.05f),
                    Color.Transparent
                ),
                center = Offset(w * 0.12f, h * 0.10f),
                radius = maxOf(w, h) * 0.68f
            )
        )

        // Top-right soft coral-rose aurora glow
        drawRect(
            brush = Brush.radialGradient(
                colors = listOf(
                    RayCoral.copy(alpha = 0.15f),
                    RayCoral.copy(alpha = 0.04f),
                    Color.Transparent
                ),
                center = Offset(w * 0.88f, h * 0.16f),
                radius = maxOf(w, h) * 0.62f
            )
        )

        // Lower-center soft indigo depth glow
        drawRect(
            brush = Brush.radialGradient(
                colors = listOf(
                    RayIndigo.copy(alpha = 0.18f),
                    RayIndigo.copy(alpha = 0.05f),
                    Color.Transparent
                ),
                center = Offset(w * 0.50f, h * 0.92f),
                radius = maxOf(w, h) * 0.72f
            )
        )
    }
}

@Composable
fun GlassCard(
    modifier: Modifier = Modifier,
    cornerRadius: Dp = 18.dp,
    containerColor: Color = GlassSurface,
    contentPadding: PaddingValues = PaddingValues(16.dp),
    content: @Composable ColumnScope.() -> Unit
) {
    val shape = RoundedCornerShape(cornerRadius)
    Surface(
        modifier = modifier,
        shape = shape,
        color = containerColor,
        border = BorderStroke(1.dp, GlassBorderBrush),
        tonalElevation = 0.dp,
        shadowElevation = 0.dp
    ) {
        Column(
            modifier = Modifier.padding(contentPadding),
            content = content
        )
    }
}

@Composable
fun SectionHeader(
    title: String,
    subtitle: String? = null,
    trailing: (@Composable () -> Unit)? = null
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = title,
                color = TextPrimary,
                fontWeight = FontWeight.Bold,
                fontSize = 16.sp,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            if (!subtitle.isNullOrBlank()) {
                Spacer(Modifier.height(2.dp))
                Text(
                    text = subtitle,
                    color = TextMuted,
                    fontSize = 12.sp,
                    lineHeight = 16.sp
                )
            }
        }
        if (trailing != null) {
            Spacer(Modifier.width(8.dp))
            trailing()
        }
    }
}

@Composable
fun StatusPill(
    label: String,
    accent: Color,
    modifier: Modifier = Modifier,
    showDot: Boolean = true
) {
    Row(
        modifier = modifier
            .clip(RoundedCornerShape(999.dp))
            .background(accent.copy(alpha = 0.14f))
            .border(1.dp, accent.copy(alpha = 0.38f), RoundedCornerShape(999.dp))
            .padding(horizontal = 10.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp)
    ) {
        if (showDot) {
            Box(
                modifier = Modifier
                    .size(7.dp)
                    .clip(CircleShape)
                    .background(accent)
            )
        }
        Text(
            text = label,
            color = accent,
            fontSize = 11.sp,
            fontWeight = FontWeight.SemiBold,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
    }
}

@Composable
fun <T> SegmentedPills(
    options: List<Pair<T, String>>,
    selected: T,
    onSelect: (T) -> Unit,
    modifier: Modifier = Modifier,
    accent: Color = RayCyan
) {
    Row(
        modifier = modifier
            .clip(RoundedCornerShape(13.dp))
            .background(GlassInput)
            .border(1.dp, BorderSubtle, RoundedCornerShape(13.dp))
            .padding(3.dp),
        horizontalArrangement = Arrangement.spacedBy(3.dp)
    ) {
        options.forEach { (value, label) ->
            val isSelected = value == selected
            Box(
                modifier = Modifier
                    .weight(1f)
                    .clip(RoundedCornerShape(10.dp))
                    .background(
                        if (isSelected) accent.copy(alpha = 0.22f) else Color.Transparent
                    )
                    .then(
                        if (isSelected) {
                            Modifier.border(1.dp, accent.copy(alpha = 0.55f), RoundedCornerShape(10.dp))
                        } else {
                            Modifier
                        }
                    )
                    .clickable { onSelect(value) }
                    .padding(horizontal = 8.dp, vertical = 7.dp),
                contentAlignment = Alignment.Center
            ) {
                Text(
                    text = label,
                    color = if (isSelected) TextPrimary else TextMuted,
                    fontWeight = if (isSelected) FontWeight.Bold else FontWeight.Medium,
                    fontSize = 12.sp,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
        }
    }
}

@Composable
fun RayPrimaryButton(
    text: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    accent: Color = RayCyan
) {
    val contentColor = if (accent == RayCyan || accent == RayEmerald) Color(0xFF06101B) else Color.White
    Button(
        onClick = onClick,
        enabled = enabled,
        modifier = modifier.height(40.dp),
        shape = RoundedCornerShape(12.dp),
        contentPadding = PaddingValues(horizontal = 14.dp, vertical = 0.dp),
        colors = ButtonDefaults.buttonColors(
            containerColor = accent,
            contentColor = contentColor,
            disabledContainerColor = accent.copy(alpha = 0.28f),
            disabledContentColor = TextMuted
        )
    ) {
        Text(
            text = text,
            fontWeight = FontWeight.Bold,
            fontSize = 13.sp,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
    }
}

@Composable
fun GradientProgressBar(
    fraction: Float,
    modifier: Modifier = Modifier
) {
    val clamped = fraction.coerceIn(0f, 1f)
    Box(
        modifier = modifier
            .fillMaxWidth()
            .height(9.dp)
            .clip(RoundedCornerShape(999.dp))
            .background(Color(0xFF0A101C))
            .border(1.dp, BorderSubtle, RoundedCornerShape(999.dp))
    ) {
        if (clamped > 0.005f) {
            Box(
                modifier = Modifier
                    .fillMaxWidth(clamped)
                    .fillMaxHeight()
                    .clip(RoundedCornerShape(999.dp))
                    .background(
                        Brush.horizontalGradient(listOf(RayCyan, RayCoral))
                    )
            )
        }
    }
}

@Composable
fun RayNavIcon(
    tab: RayTab,
    tint: Color,
    modifier: Modifier = Modifier.size(22.dp)
) {
    Canvas(modifier = modifier) {
        val w = size.width
        val h = size.height
        val stroke = Stroke(width = w * 0.085f, cap = StrokeCap.Round, join = StrokeJoin.Round)
        when (tab) {
            RayTab.Stream -> {
                // Rounded display screen + play triangle
                drawRoundRect(
                    color = tint,
                    topLeft = Offset(w * 0.10f, h * 0.16f),
                    size = Size(w * 0.80f, h * 0.56f),
                    cornerRadius = CornerRadius(w * 0.12f, w * 0.12f),
                    style = stroke
                )
                drawLine(
                    color = tint,
                    start = Offset(w * 0.34f, h * 0.84f),
                    end = Offset(w * 0.66f, h * 0.84f),
                    strokeWidth = w * 0.09f,
                    cap = StrokeCap.Round
                )
                val tri = Path().apply {
                    moveTo(w * 0.42f, h * 0.32f)
                    lineTo(w * 0.64f, h * 0.44f)
                    lineTo(w * 0.42f, h * 0.56f)
                    close()
                }
                drawPath(tri, color = tint)
            }
            RayTab.Carts -> {
                // Game cartridge outline with notched corner and pin stripes
                val cart = Path().apply {
                    moveTo(w * 0.22f, h * 0.12f)
                    lineTo(w * 0.70f, h * 0.12f)
                    lineTo(w * 0.82f, h * 0.24f)
                    lineTo(w * 0.82f, h * 0.88f)
                    lineTo(w * 0.18f, h * 0.88f)
                    lineTo(w * 0.18f, h * 0.16f)
                    close()
                }
                drawPath(cart, color = tint, style = stroke)
                drawRoundRect(
                    color = tint,
                    topLeft = Offset(w * 0.31f, h * 0.30f),
                    size = Size(w * 0.38f, h * 0.28f),
                    cornerRadius = CornerRadius(w * 0.06f, w * 0.06f),
                    style = Stroke(width = w * 0.07f)
                )
                for (i in 0..2) {
                    val x = w * (0.34f + i * 0.16f)
                    drawLine(
                        color = tint,
                        start = Offset(x, h * 0.70f),
                        end = Offset(x, h * 0.80f),
                        strokeWidth = w * 0.075f,
                        cap = StrokeCap.Round
                    )
                }
            }
            RayTab.Friends -> {
                // Primary player + secondary companion silhouette
                drawCircle(
                    color = tint,
                    radius = w * 0.16f,
                    center = Offset(w * 0.38f, h * 0.32f),
                    style = stroke
                )
                val arc1 = Path().apply {
                    moveTo(w * 0.12f, h * 0.82f)
                    quadraticTo(w * 0.16f, h * 0.56f, w * 0.38f, h * 0.56f)
                    quadraticTo(w * 0.60f, h * 0.56f, w * 0.64f, h * 0.82f)
                }
                drawPath(arc1, color = tint, style = stroke)
                drawCircle(
                    color = tint.copy(alpha = 0.78f),
                    radius = w * 0.12f,
                    center = Offset(w * 0.70f, h * 0.36f),
                    style = Stroke(width = w * 0.075f)
                )
                val arc2 = Path().apply {
                    moveTo(w * 0.64f, h * 0.58f)
                    quadraticTo(w * 0.82f, h * 0.58f, w * 0.88f, h * 0.78f)
                }
                drawPath(arc2, color = tint.copy(alpha = 0.78f), style = stroke)
            }
            RayTab.Settings -> {
                // Three horizontal tuning sliders matching Mac Beam Settings
                val ys = floatArrayOf(0.24f, 0.50f, 0.76f)
                val knobs = floatArrayOf(0.66f, 0.34f, 0.58f)
                for (i in 0..2) {
                    val y = h * ys[i]
                    val kx = w * knobs[i]
                    drawLine(
                        color = tint,
                        start = Offset(w * 0.14f, y),
                        end = Offset(w * 0.86f, y),
                        strokeWidth = w * 0.08f,
                        cap = StrokeCap.Round
                    )
                    drawCircle(
                        color = tint,
                        radius = w * 0.105f,
                        center = Offset(kx, y)
                    )
                }
            }
        }
    }
}

fun formatBytes(bytes: Long): String {
    if (bytes < 1024L) return "$bytes B"
    val kb = bytes / 1024.0
    if (kb < 1024.0) return "%.1f KB".format(kb)
    val mb = kb / 1024.0
    if (mb < 1024.0) return "%.1f MB".format(mb)
    return "%.2f GB".format(mb / 1024.0)
}
