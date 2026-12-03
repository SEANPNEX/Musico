package com.musico.ui.components

import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.CubicBezierEasing
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.musico.ui.theme.LocalReduceMotion
import kotlinx.coroutines.launch
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.roundToInt

private val CapsuleSlideEasing = CubicBezierEasing(0.32f, 0.72f, 0f, 1f)
private const val CAPSULE_SLIDE_DURATION_MS = 220

@Composable
fun <T> CompactSegmentedControl(
    options: List<T>,
    selected: T,
    onSelect: (T) -> Unit,
    label: (T) -> String,
    modifier: Modifier = Modifier,
) {
    if (options.isEmpty()) return

    val reduceMotion = LocalReduceMotion.current
    val density = LocalDensity.current
    val textMeasurer = rememberTextMeasurer()
    val scrollState = rememberScrollState()

    val baseTextStyle = MaterialTheme.typography.labelMedium.copy(
        fontSize = 13.sp,
        letterSpacing = 0.sp,
    )
    val measuredTextStyle = baseTextStyle.copy(fontWeight = FontWeight.SemiBold)
    val labels = options.map(label)
    val selectedIndex = options.indexOf(selected)

    Surface(
        modifier = modifier,
        shape = CircleShape,
        color = Color.Transparent,
        border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant),
        tonalElevation = 0.dp,
    ) {
        BoxWithConstraints(
            modifier = Modifier
                .fillMaxWidth()
                .padding(3.dp),
        ) {
            val availableWidthPx = constraints.maxWidth.toFloat().coerceAtLeast(0f)
            val horizontalPadPx = with(density) { 20.dp.toPx() }
            val safetyBufferPx = with(density) { 2.dp.toPx() }

            val naturalWidthsPx = remember(labels, measuredTextStyle, density.density, density.fontScale) {
                labels.map { text ->
                    val measured = textMeasurer.measure(
                        text = text,
                        style = measuredTextStyle,
                        maxLines = 1,
                        softWrap = false,
                    )
                    ceil(measured.size.width + horizontalPadPx + safetyBufferPx)
                }
            }

            val totalNaturalPx = naturalWidthsPx.sum()
            val needsScroll = availableWidthPx > 0f && totalNaturalPx > availableWidthPx

            val segmentWidthsPx = remember(naturalWidthsPx, availableWidthPx, needsScroll) {
                if (needsScroll || availableWidthPx <= 0f) {
                    naturalWidthsPx
                } else {
                    val extraPerSegment = (availableWidthPx - totalNaturalPx) / naturalWidthsPx.size
                    val base = naturalWidthsPx.map { floor(it + extraPerSegment) }.toMutableList()
                    val remainder = (availableWidthPx - base.sum()).coerceAtLeast(0f)
                    if (remainder > 0f && base.isNotEmpty()) {
                        val widestIndex = base.indices.maxByOrNull { base[it] } ?: 0
                        base[widestIndex] = base[widestIndex] + floor(remainder)
                    }
                    base.toList()
                }
            }

            val segmentOffsetsPx = remember(segmentWidthsPx) {
                var running = 0f
                segmentWidthsPx.map { width ->
                    val offset = running
                    running += width
                    offset
                }
            }

            val indicatorOffsetPx = remember {
                Animatable(if (selectedIndex in segmentOffsetsPx.indices) segmentOffsetsPx[selectedIndex] else 0f)
            }
            val indicatorWidthPx = remember {
                Animatable(if (selectedIndex in segmentWidthsPx.indices) segmentWidthsPx[selectedIndex] else 0f)
            }
            var lastSelectedIndex by remember { mutableIntStateOf(selectedIndex) }
            var initialized by remember { mutableStateOf(false) }

            LaunchedEffect(selectedIndex, segmentOffsetsPx, segmentWidthsPx, reduceMotion) {
                if (selectedIndex !in segmentWidthsPx.indices) {
                    lastSelectedIndex = selectedIndex
                    return@LaunchedEffect
                }
                val targetOffset = segmentOffsetsPx[selectedIndex]
                val targetWidth = segmentWidthsPx[selectedIndex]
                val shouldSnap = !initialized || reduceMotion || lastSelectedIndex == selectedIndex
                if (shouldSnap) {
                    indicatorOffsetPx.snapTo(targetOffset)
                    indicatorWidthPx.snapTo(targetWidth)
                } else {
                    val animSpec = tween<Float>(
                        durationMillis = CAPSULE_SLIDE_DURATION_MS,
                        easing = CapsuleSlideEasing,
                    )
                    launch { indicatorOffsetPx.animateTo(targetOffset, animSpec) }
                    launch { indicatorWidthPx.animateTo(targetWidth, animSpec) }
                }
                if (needsScroll && availableWidthPx > 0f) {
                    val maxScroll = (segmentWidthsPx.sum() - availableWidthPx).roundToInt().coerceAtLeast(0)
                    val targetScroll = (targetOffset + targetWidth / 2f - availableWidthPx / 2f)
                        .roundToInt()
                        .coerceIn(0, maxScroll)
                    if (shouldSnap) {
                        scrollState.scrollTo(targetScroll)
                    } else {
                        scrollState.animateScrollTo(targetScroll)
                    }
                }
                lastSelectedIndex = selectedIndex
                initialized = true
            }

            val trackModifier = if (needsScroll) {
                Modifier
                    .fillMaxWidth()
                    .clip(CircleShape)
                    .horizontalScroll(scrollState)
            } else {
                Modifier
                    .fillMaxWidth()
                    .clip(CircleShape)
            }

            Box(modifier = trackModifier) {
                if (selectedIndex in segmentWidthsPx.indices) {
                    Box(
                        modifier = Modifier
                            .matchParentSize()
                            .clip(CircleShape),
                    ) {
                        Box(
                            modifier = Modifier
                                .fillMaxHeight()
                                .width(with(density) { indicatorWidthPx.value.coerceAtLeast(0f).toDp() })
                                .graphicsLayer { translationX = indicatorOffsetPx.value }
                                .clip(CircleShape)
                                .background(MaterialTheme.colorScheme.secondaryContainer),
                        )
                    }
                }

                Row(
                    modifier = Modifier.selectableGroup(),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    options.forEachIndexed { index, option ->
                        val isSelected = option == selected
                        val contentColor by animateColorAsState(
                            targetValue = if (isSelected) {
                                MaterialTheme.colorScheme.onSecondaryContainer
                            } else {
                                MaterialTheme.colorScheme.onSurfaceVariant
                            },
                            animationSpec = if (reduceMotion) snap() else tween(durationMillis = 160),
                            label = "segment_content_color_$index",
                        )
                        Box(
                            modifier = Modifier
                                .width(with(density) { segmentWidthsPx[index].toDp() })
                                .heightIn(min = 38.dp)
                                .clip(CircleShape)
                                .selectable(
                                    selected = isSelected,
                                    role = Role.Tab,
                                    onClick = { onSelect(option) },
                                )
                                .padding(horizontal = 10.dp, vertical = 8.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = labels[index],
                                style = baseTextStyle.copy(
                                    fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Medium,
                                ),
                                color = contentColor,
                                maxLines = 1,
                                softWrap = false,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                }
            }
        }
    }
}
