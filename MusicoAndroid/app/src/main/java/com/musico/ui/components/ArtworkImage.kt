package com.musico.ui.components

import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.MusicNote
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.musico.core.ArtworkCache
import com.musico.core.CloudThumbnailCache

val LocalThumbnailCache = staticCompositionLocalOf<CloudThumbnailCache?> { null }

private data class ArtworkRequestKey(
    val artworkKey: String?,
    val remoteArtworkUrl: String?,
    val targetPx: Int,
    val artworkCache: ArtworkCache,
    val thumbnailCache: CloudThumbnailCache?,
)

private data class KeyedBitmap(
    val requestKey: ArtworkRequestKey,
    val bitmap: Bitmap?,
)

@Composable
fun rememberArtworkBitmap(
    artworkKey: String?,
    artworkCache: ArtworkCache,
    remoteArtworkUrl: String? = null,
    thumbnailCache: CloudThumbnailCache? = LocalThumbnailCache.current,
    targetPx: Int = 0,
): Bitmap? {
    val resolvedTargetPx = targetPx.coerceAtLeast(0)
    val requestKey = remember(artworkKey, remoteArtworkUrl, resolvedTargetPx, artworkCache, thumbnailCache) {
        ArtworkRequestKey(
            artworkKey = artworkKey,
            remoteArtworkUrl = remoteArtworkUrl,
            targetPx = resolvedTargetPx,
            artworkCache = artworkCache,
            thumbnailCache = thumbnailCache,
        )
    }
    val cached = remember(requestKey) {
        when {
            artworkKey != null -> artworkCache.peekMemory(artworkKey, resolvedTargetPx)
            !remoteArtworkUrl.isNullOrBlank() && thumbnailCache != null ->
                thumbnailCache.peek(remoteArtworkUrl, resolvedTargetPx)
            else -> null
        }
    }
    val loadedState by produceState(
        initialValue = KeyedBitmap(requestKey, cached),
        key1 = requestKey,
    ) {
        if (cached != null) {
            value = KeyedBitmap(requestKey, cached)
            return@produceState
        }
        value = KeyedBitmap(requestKey, null)
        val loaded = when {
            artworkKey != null -> artworkCache.loadBitmap(artworkKey, resolvedTargetPx)
            !remoteArtworkUrl.isNullOrBlank() && thumbnailCache != null ->
                thumbnailCache.load(remoteArtworkUrl, targetPx = resolvedTargetPx)
            else -> null
        }
        value = KeyedBitmap(requestKey, loaded)
    }
    return cached ?: loadedState.takeIf { it.requestKey == requestKey }?.bitmap
}

@Composable
fun ArtworkImage(
    artworkKey: String?,
    artworkCache: ArtworkCache,
    modifier: Modifier = Modifier,
    size: Dp? = null,
    cornerRadius: Dp = 8.dp,
    remoteArtworkUrl: String? = null,
    thumbnailCache: CloudThumbnailCache? = LocalThumbnailCache.current,
    fallbackIcon: ImageVector = Icons.Rounded.MusicNote,
) {
    val density = LocalDensity.current
    val targetPx = remember(size, density) {
        size?.let { with(density) { it.roundToPx() } } ?: 0
    }
    val bitmap = rememberArtworkBitmap(
        artworkKey = artworkKey,
        artworkCache = artworkCache,
        remoteArtworkUrl = remoteArtworkUrl,
        thumbnailCache = thumbnailCache,
        targetPx = targetPx,
    )

    val sizedModifier = if (size != null) {
        modifier.size(size)
    } else {
        modifier.aspectRatio(1f)
    }

    Box(
        modifier = sizedModifier
            .clip(RoundedCornerShape(cornerRadius))
            .background(MaterialTheme.colorScheme.surfaceVariant),
        contentAlignment = Alignment.Center
    ) {
        val loaded = bitmap
        if (loaded != null) {
            val imageBitmap = remember(loaded) { loaded.asImageBitmap() }
            Image(
                bitmap = imageBitmap,
                contentDescription = null,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize()
            )
        } else {
            Icon(
                imageVector = fallbackIcon,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.7f),
                modifier = Modifier.size(if (size != null) size * 0.45f else 48.dp)
            )
        }
    }
}
