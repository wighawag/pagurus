package dev.pagurus.push

import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import org.unifiedpush.android.connector.FailedReason
import org.unifiedpush.android.connector.PushService
import org.unifiedpush.android.connector.data.PushEndpoint
import org.unifiedpush.android.connector.data.PushMessage

/**
 * What the push service sends this app, also when it is closed: Android then
 * starts the process for this alone, with no page and no Flutter.
 */
class PushReceiver : PushService() {
    private val main = Handler(Looper.getMainLooper())

    override fun onMessage(message: PushMessage, instance: String) {
        if (!message.decrypted) {
            // Not for our keys, or in the old encryption (aesgcm), which arrives
            // without what is needed to read it. Nothing to show.
            Log.w(TAG, "a message that cannot be decrypted was dropped (${message.content.size} bytes)")
            return
        }
        val text = message.content.decodeToString()
        // the library lets the phone sleep again as soon as this returns
        getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "$packageName:push").acquire(5_000)
        main.post {
            val shown = Message.parse(text, applicationInfo.loadLabel(packageManager).toString())
            val notifier = Notifier(this)
            if (!notifier.allowed) return@post
            val page = PushPlugin.live
            if (page == null || !page.inFront) return@post notifier.show(shown)
            page.offer(text, shown) { taken -> if (!taken) notifier.show(shown) }
        }
    }

    override fun onNewEndpoint(endpoint: PushEndpoint, instance: String) {
        val keys = endpoint.pubKeySet ?: return
        main.post {
            Push.get(this).onEndpoint(endpoint.url, keys.pubKey, keys.auth)
            PushPlugin.live?.changed()
        }
    }

    override fun onRegistrationFailed(reason: FailedReason, instance: String) {
        Log.w(TAG, "the push service refused: $reason")
        main.post {
            Push.get(this).onFailed(reason.name)
            PushPlugin.live?.changed()
        }
    }

    override fun onUnregistered(instance: String) {
        main.post {
            Push.get(this).onUnregistered()
            PushPlugin.live?.changed()
        }
    }
}
