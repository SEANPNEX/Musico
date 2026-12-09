package com.musico.ui.components

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.OpenInNew
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.ErrorOutline
import androidx.compose.material.icons.rounded.SystemUpdate
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withLink
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.musico.i18n.LocalStrings
import com.musico.update.MarkdownInline
import com.musico.update.ReleaseNotesBlock
import com.musico.update.ReleaseNotesMarkdown
import com.musico.update.UpdateManager
import com.musico.update.UpdateUiState
import kotlinx.coroutines.launch
import java.util.Locale

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun UpdateDialog(
    updateManager: UpdateManager,
    onDismiss: () -> Unit,
) {
    val strings = LocalStrings.current
    val state by updateManager.state.collectAsStateWithLifecycle()
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val currentVersion = updateManager.currentVersion

    fun openReleasePage(url: String) {
        runCatching {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(intent)
        }
    }

    val isDownloading = state is UpdateUiState.Downloading

    AlertDialog(
        onDismissRequest = { if (!isDownloading) onDismiss() },
        icon = {
            val icon = when (state) {
                is UpdateUiState.UpToDate -> Icons.Rounded.CheckCircle
                is UpdateUiState.Error -> Icons.Rounded.ErrorOutline
                else -> Icons.Rounded.SystemUpdate
            }
            Icon(imageVector = icon, contentDescription = null)
        },
        title = {
            val titleText = when (state) {
                is UpdateUiState.Idle,
                is UpdateUiState.Checking -> strings.checkingForUpdates
                is UpdateUiState.UpToDate -> strings.youreUpToDate
                is UpdateUiState.Available -> strings.updateAvailable
                is UpdateUiState.Downloading -> strings.downloadingUpdate
                is UpdateUiState.ReadyToInstall -> strings.readyToInstall
                is UpdateUiState.Error -> strings.updateError
            }
            Text(titleText)
        },
        text = {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                when (val current = state) {
                    is UpdateUiState.Idle,
                    is UpdateUiState.Checking -> {
                        Text(
                            text = strings.currentVersionLabel(currentVersion),
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                        Text(
                            text = strings.checkingGithubReleases,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }

                    is UpdateUiState.UpToDate -> {
                        Text(
                            text = strings.musicoIsLatest(currentVersion),
                            style = MaterialTheme.typography.bodyMedium,
                        )
                        TextButton(
                            onClick = { openReleasePage(UpdateManager.RELEASES_PAGE_URL) },
                        ) {
                            Icon(
                                imageVector = Icons.AutoMirrored.Rounded.OpenInNew,
                                contentDescription = null,
                                modifier = Modifier.size(18.dp),
                            )
                            Spacer(Modifier.width(6.dp))
                            Text(
                                text = strings.openReleasePage,
                                maxLines = 1,
                                softWrap = false,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }

                    is UpdateUiState.Available -> {
                        val release = current.release
                        VersionTransitionRow(
                            currentVersion = currentVersion,
                            latestVersion = release.version.toString(),
                            sizeBytes = release.apkAsset.sizeBytes,
                        )
                        ReleaseNotesBox(notes = release.body, onOpenUrl = ::openReleasePage)
                        TextButton(
                            onClick = { openReleasePage(release.htmlUrl) },
                        ) {
                            Icon(
                                imageVector = Icons.AutoMirrored.Rounded.OpenInNew,
                                contentDescription = null,
                                modifier = Modifier.size(18.dp),
                            )
                            Spacer(Modifier.width(6.dp))
                            Text(
                                text = strings.openReleasePage,
                                maxLines = 1,
                                softWrap = false,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }

                    is UpdateUiState.Downloading -> {
                        val release = current.release
                        VersionTransitionRow(
                            currentVersion = currentVersion,
                            latestVersion = release.version.toString(),
                            sizeBytes = release.apkAsset.sizeBytes,
                        )
                        if (current.progress >= 0f) {
                            LinearProgressIndicator(
                                progress = { current.progress.coerceIn(0f, 1f) },
                                modifier = Modifier.fillMaxWidth(),
                            )
                            Text(
                                text = strings.downloadingAssetProgress(release.apkAsset.name, (current.progress * 100).toInt()),
                                style = MaterialTheme.typography.bodySmall.copy(fontFeatureSettings = "tnum"),
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                maxLines = 2,
                                overflow = TextOverflow.Ellipsis,
                            )
                        } else {
                            LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                            Text(
                                text = strings.downloadingAsset(release.apkAsset.name),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                maxLines = 2,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }

                    is UpdateUiState.ReadyToInstall -> {
                        val release = current.release
                        VersionTransitionRow(
                            currentVersion = currentVersion,
                            latestVersion = release.version.toString(),
                            sizeBytes = release.apkAsset.sizeBytes,
                        )
                        Text(
                            text = strings.packageVerifiedReady,
                            style = MaterialTheme.typography.bodyMedium,
                        )
                        ReleaseNotesBox(notes = release.body, onOpenUrl = ::openReleasePage)
                        TextButton(
                            onClick = { openReleasePage(release.htmlUrl) },
                        ) {
                            Icon(
                                imageVector = Icons.AutoMirrored.Rounded.OpenInNew,
                                contentDescription = null,
                                modifier = Modifier.size(18.dp),
                            )
                            Spacer(Modifier.width(6.dp))
                            Text(
                                text = strings.openReleasePage,
                                maxLines = 1,
                                softWrap = false,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }

                    is UpdateUiState.Error -> {
                        Text(
                            text = current.message,
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.error,
                        )
                        Text(
                            text = strings.currentVersionLabel(currentVersion),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        TextButton(
                            onClick = { openReleasePage(UpdateManager.RELEASES_PAGE_URL) },
                        ) {
                            Icon(
                                imageVector = Icons.AutoMirrored.Rounded.OpenInNew,
                                contentDescription = null,
                                modifier = Modifier.size(18.dp),
                            )
                            Spacer(Modifier.width(6.dp))
                            Text(
                                text = strings.openReleasePage,
                                maxLines = 1,
                                softWrap = false,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                }
            }
        },
        confirmButton = {
            when (val current = state) {
                is UpdateUiState.Available -> {
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        TextButton(
                            onClick = {
                                updateManager.skipVersion(current.release.version.toString())
                                onDismiss()
                            },
                        ) {
                            Text(
                                text = strings.skipVersion,
                                maxLines = 1,
                                softWrap = false,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        TextButton(onClick = onDismiss) {
                            Text(
                                text = strings.later,
                                maxLines = 1,
                                softWrap = false,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        Button(
                            onClick = {
                                scope.launch {
                                    val result = updateManager.downloadAndVerify(current.release)
                                    result.onSuccess { apkFile ->
                                        updateManager.installApk(context, apkFile)
                                    }
                                }
                            },
                        ) {
                            Text(
                                text = strings.downloadAndInstall,
                                maxLines = 1,
                                softWrap = false,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                }

                is UpdateUiState.ReadyToInstall -> {
                    Button(
                        onClick = {
                            updateManager.installApk(context, current.apkFile)
                        },
                    ) {
                        Text(
                            text = strings.install,
                            maxLines = 1,
                            softWrap = false,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }

                is UpdateUiState.UpToDate -> {
                    TextButton(
                        onClick = {
                            scope.launch { updateManager.checkForUpdates(silent = false) }
                        },
                    ) {
                        Text(
                            text = strings.checkAgain,
                            maxLines = 1,
                            softWrap = false,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }

                is UpdateUiState.Error -> {
                    TextButton(
                        onClick = {
                            scope.launch { updateManager.checkForUpdates(silent = false) }
                        },
                    ) {
                        Text(
                            text = strings.retry,
                            maxLines = 1,
                            softWrap = false,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }

                is UpdateUiState.Idle,
                is UpdateUiState.Checking,
                is UpdateUiState.Downloading -> {
                    // No primary confirm action while checking/downloading.
                }
            }
        },
        dismissButton = {
            when (state) {
                is UpdateUiState.Available -> Unit

                is UpdateUiState.Downloading -> {
                    TextButton(onClick = onDismiss) {
                        Text(
                            text = strings.hide,
                            maxLines = 1,
                            softWrap = false,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }

                else -> {
                    TextButton(onClick = onDismiss) {
                        Text(
                            text = strings.close,
                            maxLines = 1,
                            softWrap = false,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        },
    )
}

@Composable
private fun VersionTransitionRow(
    currentVersion: String,
    latestVersion: String,
    sizeBytes: Long,
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Surface(
            color = MaterialTheme.colorScheme.secondaryContainer,
            shape = MaterialTheme.shapes.small,
        ) {
            Text(
                text = "$currentVersion → $latestVersion",
                style = MaterialTheme.typography.labelLarge,
                fontWeight = FontWeight.SemiBold,
                color = MaterialTheme.colorScheme.onSecondaryContainer,
                modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
            )
        }
        if (sizeBytes > 0L) {
            Text(
                text = formatBytes(sizeBytes),
                style = MaterialTheme.typography.labelMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

@Composable
private fun ReleaseNotesBox(
    notes: String,
    onOpenUrl: (String) -> Unit,
) {
    val strings = LocalStrings.current
    val blocks = remember(notes) { ReleaseNotesMarkdown.parseBlocks(notes) }
    val primaryColor = MaterialTheme.colorScheme.onSurface
    val secondaryColor = MaterialTheme.colorScheme.onSurfaceVariant
    val accentColor = MaterialTheme.colorScheme.primary
    val codeBackground = MaterialTheme.colorScheme.surfaceContainerHighest.copy(alpha = 0.7f)

    Surface(
        color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.5f),
        contentColor = secondaryColor,
        shape = MaterialTheme.shapes.small,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(max = 240.dp)
                .verticalScroll(rememberScrollState())
                .padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            if (blocks.isEmpty()) {
                Text(
                    text = strings.noReleaseNotes,
                    style = MaterialTheme.typography.bodySmall,
                    color = secondaryColor,
                )
            } else {
                blocks.forEachIndexed { index, block ->
                    when (block) {
                        is ReleaseNotesBlock.Heading -> {
                            val headingStyle = when (block.level) {
                                1, 2 -> MaterialTheme.typography.titleSmall.copy(fontWeight = FontWeight.Bold)
                                3 -> MaterialTheme.typography.labelLarge.copy(fontWeight = FontWeight.SemiBold)
                                else -> MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.SemiBold)
                            }
                            Text(
                                text = buildInlineMarkdownAnnotatedString(
                                    text = block.text,
                                    accentColor = accentColor,
                                    codeBackground = codeBackground,
                                    onOpenUrl = onOpenUrl,
                                ),
                                style = headingStyle,
                                color = primaryColor,
                                modifier = if (index > 0) Modifier.padding(top = 4.dp) else Modifier,
                            )
                        }

                        is ReleaseNotesBlock.Bullet -> {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(start = (block.indent * 12).dp),
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                verticalAlignment = Alignment.Top,
                            ) {
                                Text(
                                    text = "\u2022",
                                    style = MaterialTheme.typography.bodySmall.copy(fontWeight = FontWeight.SemiBold),
                                    color = accentColor,
                                )
                                Text(
                                    text = buildInlineMarkdownAnnotatedString(
                                        text = block.text,
                                        accentColor = accentColor,
                                        codeBackground = codeBackground,
                                        onOpenUrl = onOpenUrl,
                                    ),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = secondaryColor,
                                    modifier = Modifier.weight(1f),
                                )
                            }
                        }

                        is ReleaseNotesBlock.Numbered -> {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                verticalAlignment = Alignment.Top,
                            ) {
                                Text(
                                    text = "${block.number}.",
                                    style = MaterialTheme.typography.bodySmall.copy(
                                        fontWeight = FontWeight.SemiBold,
                                        fontFeatureSettings = "tnum",
                                    ),
                                    color = accentColor,
                                )
                                Text(
                                    text = buildInlineMarkdownAnnotatedString(
                                        text = block.text,
                                        accentColor = accentColor,
                                        codeBackground = codeBackground,
                                        onOpenUrl = onOpenUrl,
                                    ),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = secondaryColor,
                                    modifier = Modifier.weight(1f),
                                )
                            }
                        }

                        is ReleaseNotesBlock.Paragraph -> {
                            Text(
                                text = buildInlineMarkdownAnnotatedString(
                                    text = block.text,
                                    accentColor = accentColor,
                                    codeBackground = codeBackground,
                                    onOpenUrl = onOpenUrl,
                                ),
                                style = MaterialTheme.typography.bodySmall,
                                color = secondaryColor,
                            )
                        }

                        ReleaseNotesBlock.Divider -> {
                            HorizontalDivider(
                                modifier = Modifier.padding(vertical = 2.dp),
                                color = MaterialTheme.colorScheme.outlineVariant,
                            )
                        }
                    }
                }
            }
        }
    }
}

private fun buildInlineMarkdownAnnotatedString(
    text: String,
    accentColor: Color,
    codeBackground: Color,
    onOpenUrl: (String) -> Unit,
): AnnotatedString = buildAnnotatedString {
    for (span in ReleaseNotesMarkdown.parseInline(text)) {
        when (span) {
            is MarkdownInline.Plain -> append(span.text)
            is MarkdownInline.Bold -> withStyle(SpanStyle(fontWeight = FontWeight.SemiBold)) {
                append(span.text)
            }
            is MarkdownInline.Italic -> withStyle(SpanStyle(fontStyle = FontStyle.Italic)) {
                append(span.text)
            }
            is MarkdownInline.Code -> withStyle(
                SpanStyle(
                    fontFamily = FontFamily.Monospace,
                    background = codeBackground,
                ),
            ) {
                append(span.text)
            }
            is MarkdownInline.Link -> {
                val link = LinkAnnotation.Url(
                    url = span.url,
                    styles = TextLinkStyles(
                        style = SpanStyle(
                            color = accentColor,
                            textDecoration = TextDecoration.Underline,
                        ),
                    ),
                    linkInteractionListener = { onOpenUrl(span.url) },
                )
                withLink(link) {
                    append(span.label)
                }
            }
        }
    }
}
