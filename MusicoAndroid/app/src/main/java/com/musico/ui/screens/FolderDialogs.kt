package com.musico.ui.screens

import android.net.Uri
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.CloudDownload
import androidx.compose.material.icons.rounded.CloudQueue
import androidx.compose.material.icons.rounded.Download
import androidx.compose.material.icons.rounded.Edit
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ElevatedCard
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.documentfile.provider.DocumentFile
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.musico.cloud.CloudErrorCode
import com.musico.cloud.CloudExporter
import com.musico.cloud.CloudSourceException
import com.musico.cloud.extractCloudSourceInput
import com.musico.extensions.CloudProviderAvailability
import com.musico.extensions.CloudProviderRegistry
import com.musico.extensions.CloudSourceProvider
import com.musico.i18n.AppStrings
import com.musico.i18n.LocalStrings
import com.musico.model.CloudTrackingInfo
import com.musico.model.LibraryRoot
import com.musico.model.RootKind
import com.musico.model.Track
import com.musico.store.CloudDownloadJob
import com.musico.store.CloudDownloadKind
import com.musico.store.CloudDownloadManager
import com.musico.store.CloudDownloadStatus
import com.musico.store.LibraryException
import com.musico.store.LibraryStore
import com.musico.ui.components.CloudTransferProgressSection
import com.musico.ui.components.EmptyState
import kotlinx.coroutines.launch
import java.io.File

internal data class SaveCloudTarget(
    val root: LibraryRoot,
    val tracks: List<Track>,
    val isWholeRootExport: Boolean = true,
)

internal data class FolderUpdateTarget(
    val root: LibraryRoot,
    val subfolderPath: String = "",
)

internal data class EditCloudSourceTarget(
    val root: LibraryRoot,
    val subfolderPath: String = "",
    val tracking: CloudTrackingInfo,
    val preferredProviderId: String? = null,
    val reopenUpdateOnSave: Boolean = false,
)

internal fun editTargetForCloudRoot(
    root: LibraryRoot,
    preferredProviderId: String? = null,
): EditCloudSourceTarget = EditCloudSourceTarget(
    root = root,
    subfolderPath = "",
    tracking = root.trackingFor("") ?: CloudTrackingInfo(
        sourceUrl = root.sourceUrl?.takeIf { it.isNotBlank() } ?: root.remoteId.orEmpty(),
        remoteId = root.remoteId,
        cloudKind = root.kind,
        providerId = root.resolvedProviderId,
        cookie = root.cookie,
        lastSyncedEpochMs = root.lastSyncedEpochMs,
        streamQualityId = root.streamQualityId,
        downloadQualityId = root.downloadQualityId,
    ),
    preferredProviderId = preferredProviderId,
)

internal fun displayRootName(root: LibraryRoot, strings: AppStrings): String {
    return if (root.kind == RootKind.APP_FOLDER && root.name == LibraryStore.APP_FOLDER_NAME) {
        strings.musicoFolderName
    } else {
        root.name
    }
}

internal fun localizeLibraryError(
    err: Throwable,
    fallback: String,
    strings: AppStrings,
    enabledExtensionNames: List<String> = emptyList(),
): String {
    return when (err) {
        is LibraryException.DuplicateRoot -> strings.errorDuplicateRoot
        is LibraryException.NotAFolder -> strings.errorNotAFolder
        is LibraryException.UnsupportedCloudUrl -> strings.errorUnsupportedCloudUrlFor(enabledExtensionNames)
        is LibraryException.ExtensionUnavailable -> strings.errorExtensionUnavailable
        is CloudSourceException -> when (err.code) {
            CloudErrorCode.EXTENSION_UNAVAILABLE -> strings.errorExtensionUnavailable
            else -> err.message
        }
        else -> err.message ?: fallback
    }
}

@Composable
internal fun AddCloudFolderDialog(
    providers: List<CloudSourceProvider>,
    enabledExtensionNames: List<String>,
    previewMatchedProvider: (String) -> CloudSourceProvider?,
    onDismiss: () -> Unit,
    onAdd: suspend (url: String, cookie: String?, providerIdHint: String?) -> Result<Unit>
) {
    val strings = LocalStrings.current
    val scope = rememberCoroutineScope()
    var url by remember { mutableStateOf("") }
    var cookie by remember { mutableStateOf("") }
    var selectedProviderId by remember { mutableStateOf<String?>(null) }
    var providerMenuExpanded by remember { mutableStateOf(false) }
    var isAdding by remember { mutableStateOf(false) }
    var errorText by remember { mutableStateOf<String?>(null) }

    val selectedProvider = remember(providers, selectedProviderId) {
        selectedProviderId?.let { id -> providers.firstOrNull { it.providerId == id } }
    }
    val detectedProvider = remember(url, selectedProviderId, providers) {
        if (selectedProviderId == null) previewMatchedProvider(url) else null
    }
    val effectiveProvider = selectedProvider ?: detectedProvider
    val showCookieField = effectiveProvider?.supportsCookie ?: true

    AlertDialog(
        onDismissRequest = { if (!isAdding) onDismiss() },
        icon = { Icon(Icons.Rounded.CloudQueue, contentDescription = null) },
        title = { Text(strings.addCloudFolder) },
        text = {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(
                        text = strings.cloudProviderLabel,
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Box {
                        OutlinedButton(
                            enabled = !isAdding,
                            onClick = { providerMenuExpanded = true },
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Text(
                                text = selectedProvider?.displayName ?: strings.providerAutoDetect,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f),
                            )
                        }
                        DropdownMenu(
                            expanded = providerMenuExpanded,
                            onDismissRequest = { providerMenuExpanded = false },
                        ) {
                            DropdownMenuItem(
                                text = { Text(strings.providerAutoDetect) },
                                leadingIcon = if (selectedProviderId == null) {
                                    { Icon(Icons.Rounded.Check, contentDescription = null) }
                                } else null,
                                onClick = {
                                    selectedProviderId = null
                                    providerMenuExpanded = false
                                    errorText = null
                                },
                            )
                            providers.forEach { provider ->
                                DropdownMenuItem(
                                    text = { Text(provider.displayName) },
                                    leadingIcon = if (selectedProviderId == provider.providerId) {
                                        { Icon(Icons.Rounded.Check, contentDescription = null) }
                                    } else null,
                                    onClick = {
                                        selectedProviderId = provider.providerId
                                        providerMenuExpanded = false
                                        errorText = null
                                    },
                                )
                            }
                        }
                    }
                    if (detectedProvider != null) {
                        Text(
                            text = strings.detectedProviderHint(detectedProvider.displayName),
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.primary,
                        )
                    }
                }

                OutlinedTextField(
                    value = url,
                    onValueChange = {
                        url = it
                        errorText = null
                    },
                    label = { Text(strings.cloudUrlLabel) },
                    placeholder = { Text(strings.cloudUrlPlaceholder) },
                    supportingText = {
                        Text(strings.cloudUrlSupportingTextFor(enabledExtensionNames))
                    },
                    singleLine = true,
                    enabled = !isAdding,
                    modifier = Modifier.fillMaxWidth()
                )
                if (showCookieField) {
                    OutlinedTextField(
                        value = cookie,
                        onValueChange = { cookie = it },
                        label = { Text(strings.cookieOptionalLabel) },
                        placeholder = { Text(strings.cookiePlaceholder) },
                        minLines = 2,
                        maxLines = 3,
                        enabled = !isAdding,
                        modifier = Modifier.fillMaxWidth()
                    )
                }
                if (isAdding) {
                    LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                }
                val err = errorText
                if (err != null) {
                    Text(
                        text = err,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error
                    )
                }
            }
        },
        confirmButton = {
            TextButton(
                enabled = extractCloudSourceInput(url).isNotEmpty() && !isAdding,
                onClick = {
                    isAdding = true
                    errorText = null
                    val cleanedUrl = extractCloudSourceInput(url)
                    scope.launch {
                        val effectiveCookie = if (showCookieField) cookie.takeIf { it.isNotBlank() } else null
                        val result = onAdd(cleanedUrl, effectiveCookie, selectedProviderId)
                        isAdding = false
                        result.onSuccess {
                            onDismiss()
                        }.onFailure { err ->
                            errorText = localizeLibraryError(
                                err = err,
                                fallback = strings.cloudPlaylistLoadErrorFallback,
                                strings = strings,
                                enabledExtensionNames = enabledExtensionNames,
                            )
                        }
                    }
                }
            ) {
                Text(if (isAdding) strings.addingEllipsis else strings.add)
            }
        },
        dismissButton = {
            TextButton(
                enabled = !isAdding,
                onClick = onDismiss
            ) {
                Text(strings.cancel)
            }
        }
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun DownloadsBottomSheet(
    cloudDownloadManager: CloudDownloadManager,
    strings: AppStrings,
    onDismiss: () -> Unit,
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val jobs by cloudDownloadManager.jobs.collectAsStateWithLifecycle()
    val hasFinished = remember(jobs) { jobs.any { !it.isActive } }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(bottom = 16.dp),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(start = 20.dp, end = 12.dp, bottom = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text(
                    text = strings.downloadsTitle,
                    style = MaterialTheme.typography.titleLarge,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                Spacer(Modifier.width(8.dp))
                TextButton(
                    enabled = hasFinished,
                    onClick = { cloudDownloadManager.clearFinished() },
                ) {
                    Text(strings.clearFinished, maxLines = 1, softWrap = false, overflow = TextOverflow.Ellipsis)
                }
            }
            HorizontalDivider()

            if (jobs.isEmpty()) {
                EmptyState(
                    icon = Icons.Rounded.Download,
                    title = strings.noDownloadsTitle,
                    description = strings.noDownloadsDesc,
                )
            } else {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f, fill = false),
                    contentPadding = PaddingValues(16.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    items(jobs, key = { it.id }) { job ->
                        DownloadJobCard(
                            job = job,
                            strings = strings,
                            onCancel = { cloudDownloadManager.cancel(job.id) },
                            onDismiss = { cloudDownloadManager.dismiss(job.id) },
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun DownloadJobCard(
    job: CloudDownloadJob,
    strings: AppStrings,
    onCancel: () -> Unit,
    onDismiss: () -> Unit,
) {
    val kindLabel = when (job.kind) {
        CloudDownloadKind.PLAYLIST_EXPORT -> strings.downloadKindPlaylistExport
        CloudDownloadKind.TRACK_EXPORT -> strings.downloadKindTrackExport
        CloudDownloadKind.FOLDER_UPDATE -> strings.downloadKindFolderUpdate
    }
    ElevatedCard(modifier = Modifier.fillMaxWidth()) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(14.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = job.title,
                        style = MaterialTheme.typography.titleSmall,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        text = kindLabel,
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                if (job.isActive) {
                    TextButton(onClick = onCancel) {
                        Text(strings.cancel)
                    }
                } else {
                    IconButton(onClick = onDismiss) {
                        Icon(Icons.Rounded.Close, contentDescription = strings.dismiss)
                    }
                }
            }

            if (job.isActive) {
                val activeStatus = when (job.kind) {
                    CloudDownloadKind.PLAYLIST_EXPORT ->
                        if (job.currentTrackTitle.isNotBlank()) {
                            strings.savingProgressWithTitle(job.completedTracks, job.totalTracks, job.currentTrackTitle)
                        } else {
                            strings.savingProgress(job.completedTracks, job.totalTracks)
                        }
                    CloudDownloadKind.TRACK_EXPORT -> strings.downloadingTrack(job.title)
                    CloudDownloadKind.FOLDER_UPDATE ->
                        if (job.totalTracks > 0) {
                            if (job.currentTrackTitle.isNotBlank()) {
                                strings.checkingProgressWithTitle(job.completedTracks, job.totalTracks, job.currentTrackTitle)
                            } else {
                                strings.checkingProgress(job.completedTracks, job.totalTracks)
                            }
                        } else {
                            strings.fetchingLatestCloudPlaylist
                        }
                }
                CloudTransferProgressSection(job = job, statusLine = activeStatus)
            } else {
                val summaryText = when (job.status) {
                    CloudDownloadStatus.CANCELLED -> strings.downloadStatusCancelled
                    CloudDownloadStatus.FAILED ->
                        if (job.locationUnavailable) strings.savedFolderLocationUnavailable
                        else (job.errorMessage ?: strings.downloadStatusFailed)
                    CloudDownloadStatus.COMPLETED -> when (job.kind) {
                        CloudDownloadKind.PLAYLIST_EXPORT -> job.exportSummary?.let { res ->
                            strings.savePlaylistSummary(res.savedCount, job.totalTracks, res.failedCount)
                        } ?: strings.downloadStatusCompleted
                        CloudDownloadKind.TRACK_EXPORT ->
                            job.savedFileName?.let { strings.savedAsFile(it) } ?: strings.downloadStatusCompleted
                        CloudDownloadKind.FOLDER_UPDATE -> job.updateSummary?.let { res ->
                            if (res.addedCount > 0) {
                                strings.updateAddedSongsSummary(res.addedCount, res.skippedCount)
                            } else {
                                strings.alreadyUpToDateSummary(res.skippedCount)
                            }
                        } ?: strings.downloadStatusCompleted
                    }
                    CloudDownloadStatus.RUNNING -> ""
                }
                val color = if (job.status == CloudDownloadStatus.FAILED) {
                    MaterialTheme.colorScheme.error
                } else {
                    MaterialTheme.colorScheme.onSurfaceVariant
                }
                Text(
                    text = summaryText,
                    style = MaterialTheme.typography.bodySmall,
                    color = color,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

@Composable
internal fun SaveCloudPlaylistDialog(
    root: LibraryRoot,
    tracks: List<Track>,
    isWholeRootExport: Boolean,
    cloudDownloadManager: CloudDownloadManager,
    onPickFolder: ((Uri) -> Unit) -> Unit,
    onDismiss: () -> Unit,
) {
    val strings = LocalStrings.current
    val context = LocalContext.current
    val jobs by cloudDownloadManager.jobs.collectAsStateWithLifecycle()
    val defaultName = remember(root.id, root.name, strings.cloudPlaylistDefaultName) {
        CloudExporter.sanitizeFileName(root.name, strings.cloudPlaylistDefaultName)
    }
    var folderName by remember(root.id) { mutableStateOf(defaultName) }
    var pickedParentUri by remember(root.id) { mutableStateOf<Uri?>(null) }
    var addToLibrary by remember(root.id) { mutableStateOf(true) }
    var jobId by remember(root.id) { mutableStateOf<String?>(null) }

    val activeJob = remember(jobs, jobId) {
        jobId?.let { id -> jobs.firstOrNull { it.id == id } }
    }
    val isExporting = activeJob?.isActive == true
    val summary = activeJob?.exportSummary
    val isFailed = activeJob?.status == CloudDownloadStatus.FAILED
    val isCancelled = activeJob?.status == CloudDownloadStatus.CANCELLED

    val pickedLocationLabel = remember(pickedParentUri, strings.noFolderSelected) {
        val uri = pickedParentUri ?: return@remember strings.noFolderSelected
        if (uri.scheme == "file" && uri.path != null) {
            File(uri.path!!).name.ifBlank { uri.path!! }
        } else {
            runCatching { DocumentFile.fromTreeUri(context, uri)?.name }.getOrNull()
                ?.takeIf { it.isNotBlank() }
                ?: uri.lastPathSegment
                ?: uri.toString()
        }
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        icon = { Icon(Icons.Rounded.Download, contentDescription = null) },
        title = {
            Text(
                when {
                    isExporting -> strings.savingPlaylistTitle
                    summary != null -> strings.saveCompleteTitle
                    isFailed -> strings.saveFailedTitle
                    isCancelled -> strings.downloadStatusCancelled
                    else -> strings.saveToLocalFolderTitle
                }
            )
        },
        text = {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                if (activeJob == null) {
                    OutlinedTextField(
                        value = folderName,
                        onValueChange = { folderName = it },
                        label = { Text(strings.folderNameLabel) },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text(
                            text = strings.locationLabel,
                            style = MaterialTheme.typography.labelMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            Text(
                                text = pickedLocationLabel,
                                style = MaterialTheme.typography.bodyMedium,
                                color = if (pickedParentUri != null) {
                                    MaterialTheme.colorScheme.onSurface
                                } else {
                                    MaterialTheme.colorScheme.onSurfaceVariant
                                },
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f),
                            )
                            OutlinedButton(
                                onClick = {
                                    onPickFolder { uri ->
                                        pickedParentUri = uri
                                    }
                                },
                                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 8.dp),
                            ) {
                                Text(strings.chooseFolder, maxLines = 1, softWrap = false, overflow = TextOverflow.Ellipsis)
                            }
                        }
                    }
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable { addToLibrary = !addToLibrary },
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Checkbox(
                            checked = addToLibrary,
                            onCheckedChange = { addToLibrary = it },
                        )
                        Spacer(Modifier.width(4.dp))
                        Text(
                            text = strings.addSavedFolderToLibrary,
                            style = MaterialTheme.typography.bodyMedium,
                        )
                    }
                } else if (isExporting) {
                    val statusLine = if (activeJob.currentTrackTitle.isNotBlank()) {
                        strings.savingProgressWithTitle(
                            activeJob.completedTracks,
                            activeJob.totalTracks,
                            activeJob.currentTrackTitle,
                        )
                    } else {
                        strings.savingProgress(activeJob.completedTracks, activeJob.totalTracks)
                    }
                    CloudTransferProgressSection(job = activeJob, statusLine = statusLine)
                }

                if (summary != null) {
                    Text(
                        text = strings.savePlaylistSummary(summary.savedCount, tracks.size, summary.failedCount),
                        style = MaterialTheme.typography.bodyMedium,
                    )
                    if (activeJob.libraryAddAttempted) {
                        val libNote = if (activeJob.libraryUpdated) {
                            strings.addedSavedFolderWithCloudTracking
                        } else {
                            val addErr = activeJob.libraryAddError
                            if (addErr != null) {
                                localizeLibraryError(addErr, strings.couldNotAddFolderToLibraryFallback, strings)
                            } else {
                                strings.couldNotAddFolderToLibraryFallback
                            }
                        }
                        Text(
                            text = libNote,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    if (activeJob.keptCloudRootOnPartialFailure) {
                        Text(
                            text = strings.partialExportKeptCloudFolder,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    if (summary.errors.isNotEmpty()) {
                        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            summary.errors.take(5).forEach { msg ->
                                Text(
                                    text = "• $msg",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.error,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            if (summary.errors.size > 5) {
                                Text(
                                    text = strings.andMoreErrors(summary.errors.size - 5),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                        }
                    }
                }

                if (isFailed) {
                    Text(
                        text = activeJob?.errorMessage ?: strings.couldNotSavePlaylistFallback,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                    )
                } else if (isCancelled) {
                    Text(
                        text = strings.downloadStatusCancelled,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        },
        confirmButton = {
            when {
                activeJob == null -> {
                    Button(
                        enabled = pickedParentUri != null && folderName.trim().isNotEmpty() && tracks.isNotEmpty(),
                        onClick = {
                            val parentUri = pickedParentUri ?: return@Button
                            jobId = cloudDownloadManager.startPlaylistExport(
                                tracks = tracks,
                                root = root,
                                parentUri = parentUri,
                                folderName = folderName,
                                addToLibrary = addToLibrary,
                                isWholeRootExport = isWholeRootExport,
                            )
                        },
                    ) {
                        Text(strings.save, maxLines = 1, softWrap = false, overflow = TextOverflow.Ellipsis)
                    }
                }
                isExporting -> {
                    TextButton(onClick = onDismiss) {
                        Text(strings.runInBackground, maxLines = 1, softWrap = false, overflow = TextOverflow.Ellipsis)
                    }
                }
                else -> {
                    Button(onClick = onDismiss) {
                        Text(strings.done, maxLines = 1, softWrap = false, overflow = TextOverflow.Ellipsis)
                    }
                }
            }
        },
        dismissButton = {
            if (activeJob == null || isExporting) {
                TextButton(
                    onClick = {
                        jobId?.let(cloudDownloadManager::cancel)
                        onDismiss()
                    },
                ) {
                    Text(strings.cancel, maxLines = 1, softWrap = false, overflow = TextOverflow.Ellipsis)
                }
            }
        },
    )
}

@Composable
internal fun UpdateTrackedFolderDialog(
    root: LibraryRoot,
    subfolderPath: String,
    tracking: CloudTrackingInfo?,
    cloudDownloadManager: CloudDownloadManager,
    onEditSource: () -> Unit,
    onDismiss: () -> Unit,
) {
    val strings = LocalStrings.current
    val jobs by cloudDownloadManager.jobs.collectAsStateWithLifecycle()
    val folderTitle = remember(root, subfolderPath, strings) {
        val norm = LibraryRoot.normalizeFolderPath(subfolderPath)
        if (norm.isEmpty()) displayRootName(root, strings) else norm.substringAfterLast('/')
    }
    val trackingUrl = tracking?.sourceUrl ?: root.sourceUrl
    var jobId by remember(root.id, subfolderPath, trackingUrl) { mutableStateOf<String?>(null) }

    LaunchedEffect(root.id, subfolderPath, trackingUrl) {
        jobId = cloudDownloadManager.startFolderUpdate(
            root = root,
            subfolderPath = subfolderPath,
            sourceUrlOverride = trackingUrl,
            cookieOverride = tracking?.cookie,
        )
    }

    val activeJob = remember(jobs, jobId, folderTitle, trackingUrl) {
        jobId?.let { id -> jobs.firstOrNull { it.id == id } } ?: CloudDownloadJob(
            id = jobId.orEmpty(),
            kind = CloudDownloadKind.FOLDER_UPDATE,
            title = folderTitle,
            subtitle = trackingUrl,
        )
    }
    val isUpdating = activeJob.isActive
    val summary = activeJob.updateSummary
    val isFailed = activeJob.status == CloudDownloadStatus.FAILED
    val isCancelled = activeJob.status == CloudDownloadStatus.CANCELLED

    AlertDialog(
        onDismissRequest = onDismiss,
        icon = { Icon(Icons.Rounded.CloudDownload, contentDescription = null) },
        title = {
            Text(
                when {
                    isUpdating -> strings.updatingFolderTitle(folderTitle)
                    summary != null -> strings.updateCompleteTitle
                    isCancelled -> strings.downloadStatusCancelled
                    else -> strings.updateFromCloud
                }
            )
        },
        text = {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(
                        text = trackingUrl ?: strings.notAvailable,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    TextButton(
                        onClick = {
                            if (isUpdating) {
                                jobId?.let(cloudDownloadManager::cancel)
                            }
                            onEditSource()
                        }
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.Edit,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp),
                        )
                        Spacer(Modifier.width(4.dp))
                        Text(strings.edit)
                    }
                }

                if (isUpdating) {
                    val statusLine = if (activeJob.totalTracks > 0) {
                        if (activeJob.currentTrackTitle.isNotBlank()) {
                            strings.checkingProgressWithTitle(
                                activeJob.completedTracks,
                                activeJob.totalTracks,
                                activeJob.currentTrackTitle,
                            )
                        } else {
                            strings.checkingProgress(activeJob.completedTracks, activeJob.totalTracks)
                        }
                    } else {
                        strings.fetchingLatestCloudPlaylist
                    }
                    CloudTransferProgressSection(job = activeJob, statusLine = statusLine)
                }

                if (summary != null) {
                    val summaryLine = if (summary.addedCount > 0) {
                        strings.updateAddedSongsSummary(summary.addedCount, summary.skippedCount)
                    } else {
                        strings.alreadyUpToDateSummary(summary.skippedCount)
                    }
                    Text(summaryLine, style = MaterialTheme.typography.bodyMedium)
                    if (summary.failedCount > 0) {
                        Text(
                            text = strings.failedCountLine(summary.failedCount),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.error,
                        )
                        summary.errors.take(5).forEach { msg ->
                            Text(
                                text = "• $msg",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.error,
                                maxLines = 2,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                }

                if (isFailed) {
                    val errMessage = if (activeJob.locationUnavailable) {
                        strings.savedFolderLocationUnavailable
                    } else {
                        activeJob.errorMessage ?: strings.couldNotUpdateFromCloudFallback
                    }
                    Text(
                        text = errMessage,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                    )
                } else if (isCancelled) {
                    Text(
                        text = strings.downloadStatusCancelled,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        },
        confirmButton = {
            if (isUpdating) {
                TextButton(onClick = onDismiss) {
                    Text(strings.runInBackground, maxLines = 1, softWrap = false, overflow = TextOverflow.Ellipsis)
                }
            } else {
                Button(onClick = onDismiss) {
                    Text(strings.done, maxLines = 1, softWrap = false, overflow = TextOverflow.Ellipsis)
                }
            }
        },
        dismissButton = {
            if (isUpdating) {
                TextButton(
                    onClick = {
                        jobId?.let(cloudDownloadManager::cancel)
                        onDismiss()
                    },
                ) {
                    Text(strings.cancel, maxLines = 1, softWrap = false, overflow = TextOverflow.Ellipsis)
                }
            }
        },
    )
}

@Composable
internal fun EditCloudSourceDialog(
    target: EditCloudSourceTarget,
    libraryStore: LibraryStore,
    activeProviders: List<CloudSourceProvider>,
    enabledExtensionNames: List<String>,
    providerRegistry: CloudProviderRegistry,
    onDismiss: () -> Unit,
    onSaved: () -> Unit,
) {
    val strings = LocalStrings.current
    val scope = rememberCoroutineScope()
    val collectionProviders = remember(activeProviders) {
        activeProviders.filter { it.supportsCollections }
    }
    var url by remember(target) { mutableStateOf(target.tracking.sourceUrl) }
    val initialProviderId = remember(target) {
        target.preferredProviderId ?: target.tracking.resolvedProviderId
    }
    var selectedProviderId by remember(target) { mutableStateOf(initialProviderId) }
    var providerMenuExpanded by remember { mutableStateOf(false) }
    var cookie by remember(target) { mutableStateOf(target.tracking.cookie.orEmpty()) }
    var streamQualityId by remember(target) { mutableStateOf(target.tracking.streamQualityId) }
    var downloadQualityId by remember(target) { mutableStateOf(target.tracking.downloadQualityId) }
    var streamQualityMenuExpanded by remember { mutableStateOf(false) }
    var downloadQualityMenuExpanded by remember { mutableStateOf(false) }
    var isSaving by remember(target) { mutableStateOf(false) }
    var errorText by remember(target) { mutableStateOf<String?>(null) }

    val compatibleProviders = remember(url, collectionProviders) {
        providerRegistry.compatibleProvidersForUrl(url)
    }
    val selectedActiveProvider = remember(selectedProviderId, collectionProviders) {
        selectedProviderId?.let { id -> collectionProviders.firstOrNull { it.providerId == id } }
    }
    val detectedProvider = remember(url, selectedProviderId, collectionProviders) {
        if (selectedProviderId == null) {
            providerRegistry.previewProvider(url)
        } else {
            null
        }
    }
    val effectiveProvider = selectedActiveProvider ?: detectedProvider

    val missingCurrentId = target.tracking.resolvedProviderId
        ?.takeIf { id -> collectionProviders.none { it.providerId == id } }
    val missingCurrentAvailability = remember(missingCurrentId, activeProviders) {
        missingCurrentId?.let { providerRegistry.availabilityFor(it) }
    }
    fun missingDisplayLabel(providerId: String): String {
        val rawName = providerId.removePrefix("ext.")
        return if (missingCurrentAvailability == CloudProviderAvailability.DISABLED) {
            strings.providerDisabledLabel(rawName)
        } else {
            strings.providerMissingLabel(rawName)
        }
    }

    val selectedProviderLabel = when {
        selectedProviderId == null -> strings.providerAutoMatchUrl
        selectedActiveProvider != null -> selectedActiveProvider.displayName
        else -> missingDisplayLabel(selectedProviderId!!)
    }

    val showCookieField = effectiveProvider?.supportsCookie ?: target.tracking.cookie?.isNotBlank() == true
    val qualities = effectiveProvider?.availableQualities.orEmpty()
    val effectiveStreamQualityId = streamQualityId
        ?.takeIf { q -> qualities.any { it.id == q } }
        ?: effectiveProvider?.defaultStreamQualityId
    val effectiveDownloadQualityId = downloadQualityId
        ?.takeIf { q -> qualities.any { it.id == q } }
        ?: effectiveProvider?.defaultDownloadQualityId

    AlertDialog(
        onDismissRequest = { if (!isSaving) onDismiss() },
        icon = { Icon(Icons.Rounded.Edit, contentDescription = null) },
        title = { Text(strings.editCloudSourceTitle) },
        text = {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                OutlinedTextField(
                    value = url,
                    onValueChange = {
                        url = it
                        errorText = null
                    },
                    label = { Text(strings.cloudUrlLabel) },
                    placeholder = { Text(strings.cloudUrlPlaceholder) },
                    supportingText = { Text(strings.cloudUrlSupportingTextFor(enabledExtensionNames)) },
                    singleLine = true,
                    enabled = !isSaving,
                    modifier = Modifier.fillMaxWidth(),
                )

                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(
                        text = strings.cloudProviderLabel,
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Box {
                        OutlinedButton(
                            enabled = !isSaving,
                            onClick = { providerMenuExpanded = true },
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Text(
                                text = selectedProviderLabel,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f),
                            )
                        }
                        DropdownMenu(
                            expanded = providerMenuExpanded,
                            onDismissRequest = { providerMenuExpanded = false },
                        ) {
                            DropdownMenuItem(
                                text = { Text(strings.providerAutoMatchUrl) },
                                leadingIcon = if (selectedProviderId == null) {
                                    { Icon(Icons.Rounded.Check, contentDescription = null) }
                                } else null,
                                onClick = {
                                    selectedProviderId = null
                                    providerMenuExpanded = false
                                    errorText = null
                                },
                            )
                            val dropdownProviders = compatibleProviders.ifEmpty { collectionProviders }
                            dropdownProviders.forEach { provider ->
                                DropdownMenuItem(
                                    text = { Text(provider.displayName) },
                                    leadingIcon = if (selectedProviderId == provider.providerId) {
                                        { Icon(Icons.Rounded.Check, contentDescription = null) }
                                    } else null,
                                    onClick = {
                                        selectedProviderId = provider.providerId
                                        providerMenuExpanded = false
                                        errorText = null
                                    },
                                )
                            }
                            if (missingCurrentId != null) {
                                DropdownMenuItem(
                                    text = {
                                        Text(
                                            text = missingDisplayLabel(missingCurrentId),
                                            color = MaterialTheme.colorScheme.error,
                                        )
                                    },
                                    leadingIcon = if (selectedProviderId == missingCurrentId) {
                                        { Icon(Icons.Rounded.Check, contentDescription = null) }
                                    } else null,
                                    onClick = {
                                        selectedProviderId = missingCurrentId
                                        providerMenuExpanded = false
                                        errorText = null
                                    },
                                )
                            }
                        }
                    }
                    if (selectedProviderId == null && detectedProvider != null) {
                        Text(
                            text = strings.detectedProviderHint(detectedProvider.displayName),
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.primary,
                        )
                    }
                }

                if (showCookieField) {
                    OutlinedTextField(
                        value = cookie,
                        onValueChange = { cookie = it },
                        label = { Text(strings.cookieOptionalLabel) },
                        placeholder = { Text(strings.cookiePlaceholder) },
                        minLines = 2,
                        maxLines = 3,
                        enabled = !isSaving,
                        modifier = Modifier.fillMaxWidth(),
                    )
                }

                if (qualities.isNotEmpty()) {
                    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text(
                            text = strings.streamingQualityLabel,
                            style = MaterialTheme.typography.labelMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        Box {
                            FilledTonalButton(
                                enabled = !isSaving,
                                onClick = { streamQualityMenuExpanded = true },
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                val label = qualities.firstOrNull { it.id == effectiveStreamQualityId }?.label
                                    ?: effectiveStreamQualityId.orEmpty()
                                Text(
                                    text = label,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.weight(1f),
                                )
                            }
                            DropdownMenu(
                                expanded = streamQualityMenuExpanded,
                                onDismissRequest = { streamQualityMenuExpanded = false },
                            ) {
                                qualities.forEach { option ->
                                    DropdownMenuItem(
                                        text = { Text(option.label) },
                                        leadingIcon = if (option.id == effectiveStreamQualityId) {
                                            { Icon(Icons.Rounded.Check, contentDescription = null) }
                                        } else null,
                                        onClick = {
                                            streamQualityId = option.id
                                            streamQualityMenuExpanded = false
                                        },
                                    )
                                }
                            }
                        }
                    }
                    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text(
                            text = strings.downloadQualityLabel,
                            style = MaterialTheme.typography.labelMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        Box {
                            FilledTonalButton(
                                enabled = !isSaving,
                                onClick = { downloadQualityMenuExpanded = true },
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                val label = qualities.firstOrNull { it.id == effectiveDownloadQualityId }?.label
                                    ?: effectiveDownloadQualityId.orEmpty()
                                Text(
                                    text = label,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.weight(1f),
                                )
                            }
                            DropdownMenu(
                                expanded = downloadQualityMenuExpanded,
                                onDismissRequest = { downloadQualityMenuExpanded = false },
                            ) {
                                qualities.forEach { option ->
                                    DropdownMenuItem(
                                        text = { Text(option.label) },
                                        leadingIcon = if (option.id == effectiveDownloadQualityId) {
                                            { Icon(Icons.Rounded.Check, contentDescription = null) }
                                        } else null,
                                        onClick = {
                                            downloadQualityId = option.id
                                            downloadQualityMenuExpanded = false
                                        },
                                    )
                                }
                            }
                        }
                    }
                }

                if (isSaving) {
                    LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                }
                val err = errorText
                if (err != null) {
                    Text(
                        text = err,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                    )
                }
            }
        },
        confirmButton = {
            TextButton(
                enabled = extractCloudSourceInput(url).isNotEmpty() && !isSaving,
                onClick = {
                    isSaving = true
                    errorText = null
                    scope.launch {
                        val res = libraryStore.updateCloudTrackingAddress(
                            rootId = target.root.id,
                            path = target.subfolderPath,
                            newSourceUrl = url,
                            cookie = if (showCookieField) cookie.takeIf { it.isNotBlank() } else null,
                            providerIdHint = selectedProviderId,
                            streamQualityId = if (qualities.isNotEmpty()) effectiveStreamQualityId else null,
                            downloadQualityId = if (qualities.isNotEmpty()) effectiveDownloadQualityId else null,
                        )
                        isSaving = false
                        res.onSuccess {
                            onDismiss()
                            onSaved()
                        }.onFailure { err ->
                            errorText = localizeLibraryError(
                                err = err,
                                fallback = strings.couldNotUpdateFromCloudFallback,
                                strings = strings,
                                enabledExtensionNames = enabledExtensionNames,
                            )
                        }
                    }
                },
            ) {
                Text(strings.save)
            }
        },
        dismissButton = {
            TextButton(
                enabled = !isSaving,
                onClick = onDismiss,
            ) {
                Text(strings.cancel)
            }
        },
    )
}
