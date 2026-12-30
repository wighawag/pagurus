package dev.pagurus.push

import android.Manifest
import android.app.Activity
import android.app.Application
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/** The module's Dart side (lib/src/android.dart) and Android, while the app runs. */
class PushPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler, PluginRegistry.RequestPermissionsResultListener {
    private lateinit var context: Context
    private lateinit var channel: MethodChannel
    private lateinit var push: Push
    private val main = Handler(Looper.getMainLooper())
    private var binding: ActivityPluginBinding? = null
    private val activity: Activity? get() = binding?.activity
    private var asked: ((Boolean) -> Unit)? = null

    /** The app is what the user looks at. */
    var inFront = false
        private set

    override fun onAttachedToEngine(b: FlutterPlugin.FlutterPluginBinding) {
        context = b.applicationContext
        push = Push.get(context)
        channel = MethodChannel(b.binaryMessenger, "dev.pagurus/push")
        channel.setMethodCallHandler(this)
        (context as Application).registerActivityLifecycleCallbacks(lifecycle)
    }

    override fun onDetachedFromEngine(b: FlutterPlugin.FlutterPluginBinding) {
        if (live === this) live = null
        channel.setMethodCallHandler(null)
        (context as Application).unregisterActivityLifecycleCallbacks(lifecycle)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> {
                push.store.channelName = call.argument<String>("channelName")!!
                push.store.color = call.argument<Number>("color")?.toInt() ?: 0
                Notifier(context).channel()
                live = this
                push.renew()
                result.success(state())
            }
            "state" -> result.success(state())
            "subscribe" -> subscribe(call.argument<String>("key")!!) { e ->
                if (e == null) result.success(state()) else result.error(e.name, e.message, null)
            }
            "unsubscribe" -> {
                push.unsubscribe()
                result.success(state())
            }
            "told" -> {
                push.store.told(Subscription.of(call.argument<String>("seen")))
                result.success(null)
            }
            "takeTap" -> result.success(TapActivity.take())
            else -> result.notImplemented()
        }
    }

    private fun state(): Map<String, Any?> = mapOf(
        "available" to push.available,
        "permission" to permission(),
        "current" to push.store.current?.toJson()?.toString(),
        "old" to push.store.old?.toJson()?.toString(),
    )

    // --- to the page

    fun changed() = main.post { if (live === this) channel.invokeMethod("changed", state()) }

    fun tapped() = main.post { if (live === this) channel.invokeMethod("tapped", null) }

    /** Offers a message to the page in front. It has a second to take it, and one more to say so, else [then] hears false. */
    fun offer(text: String, m: Message, then: (Boolean) -> Unit) {
        var done = false
        fun answer(taken: Boolean) {
            if (done) return
            done = true
            then(taken)
        }
        main.postDelayed({ answer(false) }, 2_000)
        channel.invokeMethod("push", mapOf("text" to text, "until" to System.currentTimeMillis() + 1_000, "notification" to m.toJson().toString()), object : MethodChannel.Result {
            override fun success(r: Any?) = answer(r == true)
            override fun error(code: String, message: String?, details: Any?) = answer(false)
            override fun notImplemented() = answer(false)
        })
    }

    // --- the permission

    private fun subscribe(key: String, done: (PushError?) -> Unit) {
        val a = activity ?: return done(PushError("AbortError", "the app is not on the screen"))
        if (!push.available) return done(PushError("NotSupportedError", "this device has no push service"))
        if (asked != null) return done(PushError("AbortError", "already asking"))
        askPermission(a) { granted ->
            if (granted) push.subscribe(a, key, done) else done(PushError("NotAllowedError", "notifications are not allowed"))
        }
    }

    private fun permission(): String {
        if (Notifier(context).allowed) {
            push.store.refusedOnce = false // allowed since, in the settings
            return "granted"
        }
        val a = activity
        if (Build.VERSION.SDK_INT < 33 || hasPermission()) return "denied" // switched off in the settings
        return if (push.store.refusedOnce && a != null && !mayAskAgain(a)) "denied" else "default"
    }

    private fun mayAskAgain(a: Activity) = a.shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS)

    private fun hasPermission() =
        Build.VERSION.SDK_INT < 33 || context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    private fun askPermission(a: Activity, then: (Boolean) -> Unit) {
        if (Notifier(context).allowed) return then(true)
        if (hasPermission()) return then(false)
        if (mayAskAgain(a)) push.store.refusedOnce = true
        asked = then
        a.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST)
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, results: IntArray): Boolean {
        if (code != REQUEST) return false
        // Android tells a no from a question that was only put away: after a no
        // it says that the app may explain itself and ask again, once.
        val granted = Notifier(context).allowed
        if (granted) push.store.refusedOnce = false
        else if (activity?.let(::mayAskAgain) == true) push.store.refusedOnce = true
        asked.also { asked = null }?.invoke(granted)
        changed()
        return true
    }

    // --- the activity

    override fun onAttachedToActivity(b: ActivityPluginBinding) {
        binding = b.also { it.addRequestPermissionsResultListener(this) }
    }

    override fun onDetachedFromActivity() {
        binding?.removeRequestPermissionsResultListener(this)
        binding = null
        inFront = false
        asked.also { asked = null }?.invoke(false)
    }

    override fun onReattachedToActivityForConfigChanges(b: ActivityPluginBinding) = onAttachedToActivity(b)
    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    private val lifecycle = object : Application.ActivityLifecycleCallbacks {
        override fun onActivityResumed(a: Activity) { if (a === activity) inFront = true }
        override fun onActivityPaused(a: Activity) { if (a === activity) inFront = false }
        override fun onActivityCreated(a: Activity, b: Bundle?) {}
        override fun onActivityStarted(a: Activity) {}
        override fun onActivityStopped(a: Activity) {}
        override fun onActivitySaveInstanceState(a: Activity, b: Bundle) {}
        override fun onActivityDestroyed(a: Activity) {}
    }

    companion object {
        private const val REQUEST = 0x9A6

        /** The app's, once the module has started. */
        @Volatile var live: PushPlugin? = null
            private set
    }
}
