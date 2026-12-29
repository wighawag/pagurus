package dev.pagurus.push

import android.content.Context
import androidx.core.content.edit
import org.json.JSONObject

/** A Web Push subscription: what the page's server sends to. */
data class Subscription(
    val endpoint: String,
    val p256dh: String,
    val auth: String,
    val vapid: String,
    /** the package of the push service, this app's own for Google's */
    val distributor: String,
) {
    fun toJson(): JSONObject = JSONObject()
        .put("endpoint", endpoint).put("p256dh", p256dh).put("auth", auth).put("vapid", vapid).put("distributor", distributor)

    companion object {
        fun of(text: String?): Subscription? = try {
            text?.let { JSONObject(it) }?.let {
                Subscription(it.getString("endpoint"), it.getString("p256dh"), it.getString("auth"), it.getString("vapid"), it.getString("distributor"))
            }
        } catch (_: org.json.JSONException) {
            null
        }
    }
}

/**
 * What has to be known without the page: messages come, and subscriptions
 * change, with the app closed. (The private key is the UnifiedPush library's,
 * sealed by a key of the Android Keystore.)
 */
class Store(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences("pagurus_push", Context.MODE_PRIVATE)

    var current: Subscription?
        get() = Subscription.of(prefs.getString("current", null))
        private set(v) = prefs.edit { putString("current", v?.toJson()?.toString()) }

    /** The subscription the page last knew, when the system has changed it since. */
    var old: Subscription?
        get() = Subscription.of(prefs.getString("old", null))
        private set(v) = prefs.edit { putString("old", v?.toJson()?.toString()) }

    /** The page asked for this one. */
    @Synchronized
    fun subscribed(s: Subscription) {
        current = s
    }

    /** The page ended it. */
    @Synchronized
    fun unsubscribed() {
        prefs.edit { remove("current").remove("old") }
    }

    /** The system replaced or ended it. */
    @Synchronized
    fun changed(to: Subscription?) {
        val was = current
        if (was == to) return
        val known = old ?: was
        current = to
        // (back to the one the page knew: it may have been told of the other meanwhile)
        old = if (known == to) was else known
    }

    /** The page has dealt with the change, when [seen] was the current one (null for none). */
    @Synchronized
    fun told(seen: Subscription?) {
        old = if (current == seen) null else seen ?: old
    }

    /** Android said, once, that the permission may be asked again: from then on, not saying it means no. */
    var refusedOnce: Boolean
        get() = prefs.getBoolean("refusedOnce", false)
        set(v) = prefs.edit { putBoolean("refusedOnce", v) }

    // How notifications look, kept from the last start for when only a message starts the app.
    var channelName: String
        get() = prefs.getString("channelName", null) ?: "Notifications"
        set(v) = prefs.edit { putString("channelName", v) }
    var color: Int
        get() = prefs.getInt("color", 0)
        set(v) = prefs.edit { putInt("color", v) }
}
