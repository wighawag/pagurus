package dev.pagurus.push

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.graphics.drawable.IconCompat
import org.json.JSONObject
import java.io.IOException
import java.util.UUID

/** The system's notifications for this app's messages. */
class Notifier(private val context: Context) {
    private val store = Store(context)
    private val manager = context.getSystemService(NotificationManager::class.java)

    /** On in the phone's settings, for the app and for its one channel. */
    val allowed: Boolean
        get() = manager.areNotificationsEnabled() &&
            manager.getNotificationChannel(CHANNEL)?.importance != NotificationManager.IMPORTANCE_NONE

    fun channel() = manager.createNotificationChannel(
        NotificationChannel(CHANNEL, store.channelName, NotificationManager.IMPORTANCE_HIGH),
    )

    fun show(m: Message) {
        channel()
        // A tag replaces the notification that has it. Its number is always the
        // same then, and one that no other has without a tag.
        val tag = m.tag?.let { "tag:$it" } ?: "one:${UUID.randomUUID()}"
        val n = NotificationCompat.Builder(context, CHANNEL)
            .setContentTitle(m.title)
            .setContentText(m.body)
            .setSmallIcon(icon())
            .setAutoCancel(true)
            .setGroup(CHANNEL)
            .setOnlyAlertOnce(!m.renotify)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setContentIntent(tap(m, tag))
        if (m.body != null) n.setStyle(NotificationCompat.BigTextStyle().bigText(m.body))
        if (store.color != 0) n.setColor(store.color)
        if (m.silent) n.setSilent(true)
        m.timestamp?.let { n.setWhen(it).setShowWhen(true) }
        try {
            val one = n.build()
            NotificationManagerCompat.from(context).notify(tag, ONE, one)
            manager.notify(GROUP, group(one.contentIntent))
        } catch (_: SecurityException) {
            // the permission went away since `allowed`
        }
    }

    /** What a tap opens: extras cannot tell one PendingIntent from another, so each has an action of its own. */
    private fun tap(m: Message, tag: String) = PendingIntent.getActivity(
        context,
        0,
        Intent(context, TapActivity::class.java)
            .setAction("dev.pagurus.push.TAP.${UUID.randomUUID()}")
            .putExtra(TapActivity.TAG, tag)
            .putExtra(TapActivity.NAVIGATE, m.navigate)
            .putExtra(TapActivity.TIMESTAMP, m.timestamp ?: System.currentTimeMillis())
            .putExtra(TapActivity.DATA, m.data?.let { JSONObject().put("data", it).toString() }),
        PendingIntent.FLAG_IMMUTABLE,
    )

    /**
     * What several of them fold into; Android shows it from the second one on. A
     * tap on it, folded, leads where its last message does ([tap]): some versions
     * open it then rather than unfold it. (Also when that one was swiped away since. It does not cancel itself: that takes
     * all of them away.)
     */
    private fun group(tap: PendingIntent?) = NotificationCompat.Builder(context, CHANNEL)
        .setContentTitle(context.applicationInfo.loadLabel(context.packageManager))
        .setSmallIcon(icon())
        .setColor(store.color)
        .setGroup(CHANNEL)
        .setGroupSummary(true)
        .setSilent(true)
        .setContentIntent(tap)
        .build()

    /** The one with [tag] was tapped, itself or folded in its group. */
    fun tapped(tag: String) {
        manager.cancel(tag, ONE)
        val last = manager.activeNotifications.filter { it.id == ONE && it.tag != tag }.maxByOrNull { it.postTime }
        if (last == null) manager.cancel(GROUP) else manager.notify(GROUP, group(last.notification.contentIntent))
    }

    /** The web manifest's `monochrome` icon, which the build put in the assets, else a bell. */
    private fun icon(): IconCompat = try {
        context.assets.open("flutter_assets/assets/pagurus/notification.png").use { file ->
            BitmapFactory.decodeStream(file)?.let { IconCompat.createWithBitmap(it) }
        }
    } catch (_: IOException) {
        null
    } ?: IconCompat.createWithResource(context, R.drawable.pagurus_push)

    private companion object {
        const val CHANNEL = "pagurus_push"
        const val ONE = 1
        const val GROUP = 2
    }
}
