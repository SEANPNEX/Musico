package com.musico.store

import android.content.Context
import android.os.Environment
import com.musico.audio.AudioEngine
import com.musico.audio.PlayerController
import com.musico.cloud.AndroidCloudProbeNetworkMonitor
import com.musico.cloud.CloudExporter
import com.musico.cloud.CloudHttpClient
import com.musico.cloud.CloudMetadataProbePrefs
import com.musico.cloud.CloudStreamResolver
import com.musico.cloud.GoogleDriveClient
import com.musico.cloud.GoogleDriveOAuthManager
import com.musico.cloud.UrlConnectionCloudHttpClient
import com.musico.core.AndroidMetadataReader
import com.musico.core.ArtworkCache
import com.musico.core.CloudThumbnailCache
import com.musico.core.LyricsStore
import com.musico.core.MetadataReading
import com.musico.extensions.CloudProviderRegistry
import com.musico.extensions.ExtensionStore
import com.musico.i18n.LanguageStore
import com.musico.ui.theme.ThemeStore
import com.musico.update.UpdateManager
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import java.io.File

interface AppContainerProvider {
    val appContainer: AppContainer
}

class AppContainer(context: Context) {
    private val appContext: Context = context.applicationContext
    private val mainScope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    val stateDir: File = File(appContext.filesDir, "musico").apply { mkdirs() }
    val appMusicDir: File = (
        appContext.getExternalFilesDir(Environment.DIRECTORY_MUSIC)
            ?: File(appContext.filesDir, "Music")
        ).apply { mkdirs() }

    val artworkCache: ArtworkCache = ArtworkCache(File(stateDir, "artwork"))
    val metadataReader: MetadataReading = AndroidMetadataReader(appContext)
    val cloudHttpClient: CloudHttpClient = UrlConnectionCloudHttpClient()
    val cloudThumbnailCache: CloudThumbnailCache = CloudThumbnailCache(cloudHttpClient)
    val googleDriveOAuthManager: GoogleDriveOAuthManager = GoogleDriveOAuthManager(appContext, cloudHttpClient)
    val googleDriveClient: GoogleDriveClient = GoogleDriveClient(
        httpClient = cloudHttpClient,
        oauthTokenProvider = { forceRefresh -> googleDriveOAuthManager.validAccessToken(forceRefresh) },
    )
    val cloudProviderRegistry: CloudProviderRegistry = CloudProviderRegistry(
        googleDriveClient = googleDriveClient,
    )
    val extensionStore: ExtensionStore = ExtensionStore(
        stateDir = stateDir,
        httpClient = cloudHttpClient,
        providerRegistry = cloudProviderRegistry,
    )
    val cloudStreamResolver: CloudStreamResolver = CloudStreamResolver(cloudProviderRegistry)
    val cloudMetadataProbePrefs: CloudMetadataProbePrefs = CloudMetadataProbePrefs(appContext)
    val cloudProbeNetworkMonitor: AndroidCloudProbeNetworkMonitor = AndroidCloudProbeNetworkMonitor(appContext)
    lateinit var libraryStore: LibraryStore
    val cloudExporter: CloudExporter = CloudExporter(
        context = appContext,
        cloudResolver = cloudStreamResolver,
        providerRegistry = cloudProviderRegistry,
        artworkCache = artworkCache,
        thumbnailCache = cloudThumbnailCache,
        httpClient = cloudHttpClient,
        metadataOverrideLookup = { trackId -> libraryStore.metadataOverrideFor(trackId) },
    )
    init {
        libraryStore = LibraryStore(
            directory = stateDir,
            appFolderDir = appMusicDir,
            reader = metadataReader,
            artwork = artworkCache,
            context = appContext,
            cloudHttpClient = cloudHttpClient,
            googleDriveClient = googleDriveClient,
            providerRegistry = cloudProviderRegistry,
            cloudStreamResolver = cloudStreamResolver,
            cloudMetadataProbePrefs = cloudMetadataProbePrefs,
            cloudProbeNetworkMonitor = cloudProbeNetworkMonitor,
            enableCloudMetadataProbing = true,
            persistenceDebounceMs = PERSISTENCE_DEBOUNCE_MS,
            deferInitialLoad = true,
        ).also { store ->
            extensionStore.onAvailabilityChanged = {
                store.refreshAvailability()
            }
        }
    }
    val queueStore: QueueStore = QueueStore(
        directory = stateDir,
        persistenceDebounceMs = PERSISTENCE_DEBOUNCE_MS,
    ).also { qStore ->
        libraryStore.referencedQueueTrackIdsProvider = { qStore.allReferencedTrackIds() }
        qStore.onReferencedTrackIdsChanged = { ids -> libraryStore.pruneEphemeralTracks(ids) }
    }
    val historyStore: PlayHistoryStore = PlayHistoryStore(
        directory = stateDir,
        persistenceDebounceMs = PERSISTENCE_DEBOUNCE_MS,
    )
    val lyricsStore: LyricsStore = LyricsStore(File(stateDir, "lyrics"))
    val cloudLyricsService: com.musico.lyrics.CloudLyricsService = com.musico.lyrics.CloudLyricsService(
        httpClient = cloudHttpClient,
        extensionSearch = { extId, query -> extensionStore.searchLyrics(extId, query) },
    )
    val languageStore: LanguageStore = LanguageStore(appContext)
    val themeStore: ThemeStore = ThemeStore(appContext, stateDir)
    val updateManager: UpdateManager = UpdateManager(appContext)
    val audioEngine: AudioEngine = AudioEngine(appContext)
    val playerController: PlayerController = PlayerController(
        context = appContext,
        library = libraryStore,
        queues = queueStore,
        history = historyStore,
        engine = audioEngine,
        settingsFile = File(stateDir, "settings.json"),
        cloudResolver = cloudStreamResolver,
        settingsPersistenceDebounceMs = PERSISTENCE_DEBOUNCE_MS,
    ).also { controller ->
        libraryStore.onTracksRemapped = { idMap ->
            controller.tracksRemapped(idMap)
            historyStore.remapTracks(idMap)
        }
    }
    val cloudDownloadManager: CloudDownloadManager = CloudDownloadManager(
        libraryStore = libraryStore,
        cloudExporter = cloudExporter,
        onFolderSavedWithoutLibrary = { folderName ->
            playerController.onFolderAdded(folderName, emptyList())
        },
    )

    init {
        libraryStore.invokeOnLoaded {
            libraryStore.pruneEphemeralTracks(queueStore.allReferencedTrackIds())
            mainScope.launch {
                if (playerController.state.value.currentTrack == null) {
                    playerController.restore()
                }
            }
        }
    }

    fun onTrimMemory(level: Int) {
        artworkCache.onTrimMemory(level)
        cloudThumbnailCache.onTrimMemory(level)
    }

    fun flushPersistence() {
        libraryStore.flushPersistence()
        queueStore.flushPersistence()
        historyStore.save()
        playerController.flushSettings()
    }

    companion object {
        private const val PERSISTENCE_DEBOUNCE_MS = 500L
    }
}
