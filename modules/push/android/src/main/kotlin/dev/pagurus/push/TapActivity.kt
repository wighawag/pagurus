package dev.pagurus.push

import android.app.Activity
import android.os.Bundle

/**
 * A notification was tapped: keeps where it leads for the page, and brings the
 * app to the front as its icon does, whether it runs or not.
 */
class TapActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        pending = mapOf("navigate" to intent.getStringExtra(NAVIGATE), "data" to intent.getStringExtra(DATA), "timestamp" to intent.getLongExtra(TIMESTAMP, 0))
        intent.getStringExtra(TAG)?.let { Notifier(this).tapped(it) }
        PushPlugin.live?.tapped()
        packageManager.getLaunchIntentForPackage(packageName)?.let { startActivity(it) }
        finish()
    }

    companion object {
        const val TAG = "tag"
        const val NAVIGATE = "navigate"
        const val DATA = "data"
        const val TIMESTAMP = "timestamp"

        /** The last tap, until the shell takes it. In memory: one from another day leads nowhere. */
        private var pending: Map<String, Any?>? = null

        fun take(): Map<String, Any?>? = pending.also { pending = null }
    }
}
