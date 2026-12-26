package com.musico

import android.app.Application
import com.musico.store.AppContainer
import com.musico.store.AppContainerProvider

class MusicoApplication : Application(), AppContainerProvider {
    @Volatile
    private var appContainerInitialized: Boolean = false

    override val appContainer: AppContainer by lazy {
        AppContainer(applicationContext).also {
            appContainerInitialized = true
        }
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (appContainerInitialized) {
            appContainer.onTrimMemory(level)
        }
    }
}
