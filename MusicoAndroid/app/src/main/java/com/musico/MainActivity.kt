package com.musico

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.musico.store.AppContainerProvider
import com.musico.ui.MusicoApp
import com.musico.ui.theme.MusicoTheme

class MainActivity : ComponentActivity() {

    private var pendingFolderCallback: ((Uri) -> Unit)? = null
    private var pendingLyricsCallback: ((Uri) -> Unit)? = null
    private var pendingImageCallback: ((Uri) -> Unit)? = null
    private var pendingExtensionCallback: ((List<Uri>) -> Unit)? = null

    private val openDocumentTreeLauncher = registerForActivityResult(
        ActivityResultContracts.OpenDocumentTree()
    ) { uri: Uri? ->
        val callback = pendingFolderCallback
        pendingFolderCallback = null
        if (uri != null) {
            runCatching {
                contentResolver.takePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                )
            }.onFailure {
                runCatching {
                    contentResolver.takePersistableUriPermission(
                        uri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION
                    )
                }
            }
            callback?.invoke(uri)
        }
    }

    private val openLyricsDocumentLauncher = registerForActivityResult(
        ActivityResultContracts.OpenDocument()
    ) { uri: Uri? ->
        val callback = pendingLyricsCallback
        pendingLyricsCallback = null
        if (uri != null) {
            callback?.invoke(uri)
        }
    }

    private val pickImageLauncher = registerForActivityResult(
        ActivityResultContracts.GetContent()
    ) { uri: Uri? ->
        val callback = pendingImageCallback
        pendingImageCallback = null
        if (uri != null) {
            callback?.invoke(uri)
        }
    }

    private val openExtensionDocumentLauncher = registerForActivityResult(
        ActivityResultContracts.OpenMultipleDocuments()
    ) { uris: List<Uri> ->
        val callback = pendingExtensionCallback
        pendingExtensionCallback = null
        if (uris.isNotEmpty()) {
            callback?.invoke(uris)
        }
    }

    private val requestNotificationPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { _ -> }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        requestNotificationPermissionIfNeeded()

        val appContainer = (application as AppContainerProvider).appContainer

        setContent {
            val appearance by appContainer.themeStore.settings.collectAsStateWithLifecycle()
            val systemDark = isSystemInDarkTheme()
            val resolvedDark = appearance.resolveDarkTheme(systemDark)
            LaunchedEffect(resolvedDark) {
                enableEdgeToEdge(
                    statusBarStyle = SystemBarStyle.auto(
                        android.graphics.Color.TRANSPARENT,
                        android.graphics.Color.TRANSPARENT,
                    ) { resolvedDark },
                    navigationBarStyle = SystemBarStyle.auto(
                        android.graphics.Color.argb(0xe6, 0xFF, 0xFF, 0xFF),
                        android.graphics.Color.argb(0x80, 0x1b, 0x1b, 0x1b),
                    ) { resolvedDark },
                )
            }

            MusicoTheme(appearance = appearance) {
                MusicoApp(
                    appContainer = appContainer,
                    onPickFolder = { onPicked ->
                        pendingFolderCallback = onPicked
                        openDocumentTreeLauncher.launch(null)
                    },
                    onPickLyricsFile = { onPicked ->
                        pendingLyricsCallback = onPicked
                        openLyricsDocumentLauncher.launch(
                            arrayOf("*/*")
                        )
                    },
                    onPickImage = { onPicked ->
                        pendingImageCallback = onPicked
                        pickImageLauncher.launch("image/*")
                    },
                    onPickExtensionFiles = { onPicked ->
                        pendingExtensionCallback = onPicked
                        openExtensionDocumentLauncher.launch(arrayOf("*/*"))
                    },
                )
            }
        }
    }

    override fun onStart() {
        super.onStart()
        val appContainer = (application as AppContainerProvider).appContainer
        appContainer.playerController.reconcileOnForeground()
    }

    override fun onStop() {
        super.onStop()
        val appContainer = (application as AppContainerProvider).appContainer
        appContainer.playerController.persistPosition(flush = true)
        appContainer.flushPersistence()
    }

    private fun requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) {
                requestNotificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
            }
        }
    }
}
