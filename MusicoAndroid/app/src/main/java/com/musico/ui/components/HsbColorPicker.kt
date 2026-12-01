package com.musico.ui.components

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.drag
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipPath
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.unit.dp
import com.musico.ui.theme.HsbColor
import com.musico.ui.theme.hsbToRgb
import kotlin.math.PI
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.sin
import kotlin.math.sqrt

private enum class WheelDragTarget {
    RING,
    SQUARE,
}

private val HueSpectrumColors = listOf(
    Color(0xFFFF0000),
    Color(0xFFFFFF00),
    Color(0xFF00FF00),
    Color(0xFF00FFFF),
    Color(0xFF0000FF),
    Color(0xFFFF00FF),
    Color(0xFFFF0000),
)

@Composable
fun ColorRingSbPicker(
    hsb: HsbColor,
    onHsbChange: (HsbColor) -> Unit,
    modifier: Modifier = Modifier,
) {
    val latestHsb by rememberUpdatedState(hsb)
    val latestOnChange by rememberUpdatedState(onHsbChange)
    val outlineColor = MaterialTheme.colorScheme.outlineVariant

    Canvas(
        modifier = modifier
            .size(216.dp)
            .pointerInput(Unit) {
                val ringWidthPx = 24.dp.toPx()
                val paddingPx = 8.dp.toPx()
                val innerGapPx = 8.dp.toPx()
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false)
                    down.consume()

                    val canvasSize = minOf(size.width, size.height).toFloat()
                    val cx = size.width / 2f
                    val cy = size.height / 2f
                    val outerRadius = (canvasSize / 2f) - paddingPx
                    val innerRadius = (outerRadius - ringWidthPx).coerceAtLeast(16f)
                    val sqSide = ((innerRadius - innerGapPx) * sqrt(2f)).coerceAtLeast(32f)
                    val sqLeft = cx - sqSide / 2f
                    val sqTop = cy - sqSide / 2f

                    val dx0 = down.position.x - cx
                    val dy0 = down.position.y - cy
                    val target = if (hypot(dx0, dy0) >= innerRadius - 4.dp.toPx()) {
                        WheelDragTarget.RING
                    } else {
                        WheelDragTarget.SQUARE
                    }

                    fun applyPosition(pos: Offset) {
                        val current = latestHsb
                        when (target) {
                            WheelDragTarget.RING -> {
                                var deg = (atan2(pos.y - cy, pos.x - cx) * 180.0 / PI).toFloat()
                                if (deg < 0f) deg += 360f
                                latestOnChange(current.copy(hue = deg))
                            }
                            WheelDragTarget.SQUARE -> {
                                val s = ((pos.x - sqLeft) / sqSide).coerceIn(0f, 1f)
                                val b = (1f - ((pos.y - sqTop) / sqSide)).coerceIn(0f, 1f)
                                latestOnChange(current.copy(saturation = s, brightness = b))
                            }
                        }
                    }

                    applyPosition(down.position)
                    drag(down.id) { change ->
                        change.consume()
                        applyPosition(change.position)
                    }
                }
            },
    ) {
        val ringWidthPx = 24.dp.toPx()
        val paddingPx = 8.dp.toPx()
        val innerGapPx = 8.dp.toPx()
        val cornerPx = 6.dp.toPx()

        val canvasSize = minOf(size.width, size.height)
        val center = Offset(size.width / 2f, size.height / 2f)
        val outerRadius = (canvasSize / 2f) - paddingPx
        val centerRingRadius = outerRadius - (ringWidthPx / 2f)
        val innerRadius = (outerRadius - ringWidthPx).coerceAtLeast(16f)

        // Outer hue color ring (0° Red clockwise)
        drawCircle(
            brush = Brush.sweepGradient(
                colors = HueSpectrumColors,
                center = center,
            ),
            radius = centerRingRadius,
            center = center,
            style = Stroke(width = ringWidthPx),
        )
        drawCircle(
            color = outlineColor,
            radius = outerRadius,
            center = center,
            style = Stroke(width = 1.dp.toPx()),
        )
        drawCircle(
            color = outlineColor,
            radius = innerRadius,
            center = center,
            style = Stroke(width = 1.dp.toPx()),
        )

        // Inscribed Saturation/Brightness square
        val sqSide = ((innerRadius - innerGapPx) * sqrt(2f)).coerceAtLeast(32f)
        val sqLeft = center.x - sqSide / 2f
        val sqTop = center.y - sqSide / 2f
        val pureHueColor = hsbToRgb(hsb.hue, 1f, 1f).toComposeColor()

        val clipSquare = Path().apply {
            addRoundRect(
                RoundRect(
                    left = sqLeft,
                    top = sqTop,
                    right = sqLeft + sqSide,
                    bottom = sqTop + sqSide,
                    cornerRadius = CornerRadius(cornerPx, cornerPx),
                ),
            )
        }
        clipPath(clipSquare) {
            drawRect(
                brush = Brush.horizontalGradient(
                    colors = listOf(Color.White, pureHueColor),
                    startX = sqLeft,
                    endX = sqLeft + sqSide,
                ),
                topLeft = Offset(sqLeft, sqTop),
                size = Size(sqSide, sqSide),
            )
            drawRect(
                brush = Brush.verticalGradient(
                    colors = listOf(Color.Transparent, Color.Black),
                    startY = sqTop,
                    endY = sqTop + sqSide,
                ),
                topLeft = Offset(sqLeft, sqTop),
                size = Size(sqSide, sqSide),
            )
        }
        drawRoundRect(
            color = outlineColor,
            topLeft = Offset(sqLeft, sqTop),
            size = Size(sqSide, sqSide),
            cornerRadius = CornerRadius(cornerPx, cornerPx),
            style = Stroke(width = 1.dp.toPx()),
        )

        // Ring thumb
        val hueRad = hsb.hue * (PI / 180.0)
        val ringThumbCenter = Offset(
            x = center.x + (centerRingRadius * cos(hueRad)).toFloat(),
            y = center.y + (centerRingRadius * sin(hueRad)).toFloat(),
        )
        drawPickerThumb(
            center = ringThumbCenter,
            radius = (ringWidthPx * 0.42f).coerceAtLeast(8.dp.toPx()),
            fillColor = pureHueColor,
        )

        // SB square thumb
        val sbThumbCenter = Offset(
            x = sqLeft + hsb.saturation.coerceIn(0f, 1f) * sqSide,
            y = sqTop + (1f - hsb.brightness.coerceIn(0f, 1f)) * sqSide,
        )
        drawPickerThumb(
            center = sbThumbCenter,
            radius = 8.dp.toPx(),
            fillColor = hsb.toComposeColor(),
        )
    }
}

private fun androidx.compose.ui.graphics.drawscope.DrawScope.drawPickerThumb(
    center: Offset,
    radius: Float,
    fillColor: Color,
) {
    drawCircle(
        color = fillColor,
        radius = radius,
        center = center,
    )
    drawCircle(
        color = Color.White,
        radius = radius,
        center = center,
        style = Stroke(width = 2.dp.toPx()),
    )
    drawCircle(
        color = Color.Black.copy(alpha = 0.45f),
        radius = radius + 0.75.dp.toPx(),
        center = center,
        style = Stroke(width = 1.dp.toPx()),
    )
}

@Composable
fun HsbGradientSlider(
    label: String,
    valueText: String,
    fraction: Float,
    trackColors: List<Color>,
    thumbColor: Color,
    onFractionChange: (Float) -> Unit,
    modifier: Modifier = Modifier,
) {
    val latestOnFractionChange by rememberUpdatedState(onFractionChange)
    val outlineColor = MaterialTheme.colorScheme.outlineVariant

    Column(
        modifier = modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = label,
                style = MaterialTheme.typography.bodySmall,
            )
            Text(
                text = valueText,
                style = MaterialTheme.typography.labelMedium.copy(fontFeatureSettings = "tnum"),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }

        Canvas(
            modifier = Modifier
                .fillMaxWidth()
                .height(32.dp)
                .pointerInput(Unit) {
                    val thumbRadiusPx = 11.dp.toPx()
                    awaitEachGesture {
                        val down = awaitFirstDown(requireUnconsumed = false)
                        down.consume()

                        val usableWidth = (size.width - thumbRadiusPx * 2f).coerceAtLeast(1f)
                        fun applyX(x: Float) {
                            val next = ((x - thumbRadiusPx) / usableWidth).coerceIn(0f, 1f)
                            latestOnFractionChange(next)
                        }

                        applyX(down.position.x)
                        drag(down.id) { change ->
                            change.consume()
                            applyX(change.position.x)
                        }
                    }
                },
        ) {
            val trackHeightPx = 14.dp.toPx()
            val thumbRadiusPx = 11.dp.toPx()
            val trackTop = (size.height - trackHeightPx) / 2f
            val corner = CornerRadius(trackHeightPx / 2f, trackHeightPx / 2f)

            drawRoundRect(
                brush = Brush.horizontalGradient(colors = trackColors),
                topLeft = Offset(0f, trackTop),
                size = Size(size.width, trackHeightPx),
                cornerRadius = corner,
            )
            drawRoundRect(
                color = outlineColor,
                topLeft = Offset(0f, trackTop),
                size = Size(size.width, trackHeightPx),
                cornerRadius = corner,
                style = Stroke(width = 1.dp.toPx()),
            )

            val usableWidth = (size.width - thumbRadiusPx * 2f).coerceAtLeast(1f)
            val thumbCenterX = thumbRadiusPx + fraction.coerceIn(0f, 1f) * usableWidth
            drawPickerThumb(
                center = Offset(thumbCenterX, size.height / 2f),
                radius = thumbRadiusPx,
                fillColor = thumbColor,
            )
        }
    }
}
