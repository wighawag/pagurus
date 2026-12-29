package dev.pagurus.push

import android.app.Activity
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import org.unifiedpush.android.connector.INSTANCE_DEFAULT
import org.unifiedpush.android.connector.UnifiedPush
import org.unifiedpush.android.connector.data.ResolvedDistributor

internal const val TAG = "pagurus-push"

/** Why `subscribe` failed, under the names a browser gives. */
class PushError(val name: String, message: String) : Exception(message)

/**
 * The subscription, through UnifiedPush: the user's own push app if they have
 * one, else Google Play services through the library's embedded part. One per
 * app, as a website has one per browser. Used on the main thread.
 */
class Push(private val context: Context) {
    val store = Store(context)
    private val main = Handler(Looper.getMainLooper())

    /** What the running `subscribe` waits for: the answer of the push service. */
    private class Waiting(val vapid: String, val done: (PushError?) -> Unit) {
        var retried = false
        var choosing = false
    }

    private var waiting: Waiting? = null
    private val tooLate = Runnable { fail("AbortError", "the push service did not answer") }

    private val againAfter = listOf(5_000L, 30_000L, 120_000L)
    private var renewals = 0
    private val again = Runnable { askForCurrent() }

    val available: Boolean get() = UnifiedPush.getDistributors(context).isNotEmpty()

    private fun installed(s: Subscription) = s.distributor in UnifiedPush.getDistributors(context)

    fun subscribe(activity: Activity, vapid: String, done: (PushError?) -> Unit) {
        // (Android's dialog can go away without a word)
        if (waiting?.choosing == true) fail("AbortError", "asked again")
        if (waiting != null) return done(PushError("AbortError", "already subscribing"))
        val now = store.current
        if (now != null && installed(now)) {
            return done(if (now.vapid == vapid) null else PushError("InvalidStateError", "already subscribed with another applicationServerKey"))
        }
        if (now != null) UnifiedPush.unregister(context, INSTANCE_DEFAULT)
        waiting = Waiting(vapid, done)
        when (val found = UnifiedPush.resolveDefaultDistributor(context)) {
            is ResolvedDistributor.Found -> {
                UnifiedPush.saveDistributor(context, found.packageName)
                ask(vapid)
            }
            // several push apps and no default: Android's own dialog, once
            ResolvedDistributor.ToSelect -> {
                val w = waiting!!
                w.choosing = true
                UnifiedPush.tryUseDefaultDistributor(activity) { chosen ->
                    main.post {
                        if (waiting !== w) return@post
                        w.choosing = false
                        if (chosen) ask(vapid) else fail("AbortError", "no push app was chosen")
                    }
                }
            }
            ResolvedDistributor.NoneAvailable ->
                // several push apps, none of which can be made the default
                if (context.packageName in UnifiedPush.getDistributors(context)) {
                    UnifiedPush.saveDistributor(context, context.packageName)
                    ask(vapid)
                } else {
                    fail("NotSupportedError", "this device has no push service")
                }
        }
    }

    private fun ask(vapid: String) {
        main.removeCallbacks(tooLate)
        main.postDelayed(tooLate, 30_000)
        try {
            register(vapid)
        } catch (_: UnifiedPush.VapidNotValidException) {
            fail("InvalidAccessError", "the applicationServerKey is not a P-256 public key")
        }
    }

    private fun register(vapid: String) =
        UnifiedPush.register(context, INSTANCE_DEFAULT, context.applicationInfo.loadLabel(context.packageManager).toString(), vapid)

    private fun fail(name: String, message: String) {
        val w = waiting ?: return
        finished()
        UnifiedPush.unregister(context, INSTANCE_DEFAULT)
        w.done(PushError(name, message))
    }

    private fun finished() {
        main.removeCallbacks(again)
        main.removeCallbacks(tooLate)
        waiting = null
    }

    fun unsubscribe() {
        fail("AbortError", "unsubscribed meanwhile")
        UnifiedPush.unregister(context, INSTANCE_DEFAULT)
        store.unsubscribed()
    }

    /**
     * At each start: the push service answers with the address it has for this
     * app now, a new one if the old one is gone. A push app that was
     * uninstalled is noticed here too.
     */
    fun renew() {
        renewals = 0
        askForCurrent()
    }

    private fun askForCurrent() {
        val now = store.current ?: return
        if (waiting != null) return
        if (!installed(now)) {
            UnifiedPush.unregister(context, INSTANCE_DEFAULT)
            return onUnregistered()
        }
        register(now.vapid)
    }

    fun onEndpoint(url: String, p256dh: String, auth: String) {
        val vapid = waiting?.vapid ?: store.current?.vapid ?: return
        val distributor = UnifiedPush.getSavedDistributor(context) ?: context.packageName
        val new = Subscription(url, p256dh, auth, vapid, distributor)
        val w = waiting
        if (w != null) {
            finished()
            store.subscribed(new)
            w.done(null)
        } else {
            store.changed(new)
        }
    }

    fun onFailed(reason: String) {
        val w = waiting
        if (w == null) {
            // A renewal, often offline: what we have is kept, and asked for again
            // a few times while the app runs, then at the next start.
            val wait = againAfter.getOrNull(renewals++) ?: return
            main.removeCallbacks(again)
            main.postDelayed(again, wait)
            return
        }
        if (reason == "INTERNAL_ERROR" && !w.retried) {
            w.retried = true
            main.postDelayed({ if (waiting === w) ask(w.vapid) }, 1_000)
            return
        }
        fail("AbortError", when (reason) {
            "NETWORK" -> "the push service cannot be reached"
            "ACTION_REQUIRED" -> "the push app has to be set up first: open it"
            else -> "the push service refused ($reason)"
        })
    }

    /** The push service ended the subscription (the library has forgotten it and its keys already). */
    fun onUnregistered() {
        val now = store.current ?: return
        val left = UnifiedPush.getDistributors(context)
        if (now.distributor in left) {
            // the user removed this app in their push app: that is their answer
            Log.i(TAG, "the push app ended the subscription")
            return store.changed(null)
        }
        val next = (UnifiedPush.resolveDefaultDistributor(context) as? ResolvedDistributor.Found)?.packageName
            ?: context.packageName.takeIf { it in left }
        Log.i(TAG, "the push app is gone, ${if (next == null) "and there is no other" else "asking the next one"}")
        if (next == null) return store.changed(null)
        UnifiedPush.saveDistributor(context, next)
        register(now.vapid)
    }

    companion object {
        @Volatile private var one: Push? = null
        fun get(context: Context): Push = one ?: synchronized(this) { one ?: Push(context.applicationContext).also { one = it } }
    }
}
