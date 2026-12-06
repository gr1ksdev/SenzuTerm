package dev.senzu.term

import com.thothterm.Application
import jackpal.androidterm.TermService

class SenzuApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        TermService.setExitProcessOnDestroy(false)
        LocalRuntimeController.init(this)
        ThothDockController.init(this)
    }
}
