package dev.pagurus.push

import org.json.JSONException
import org.json.JSONObject

/**
 * What a push's text says to show. The text is untrusted: every field is read
 * as what it should be or left out, and nothing in it is opened or fetched.
 */
data class Message(
    val title: String,
    val body: String?,
    val tag: String?,
    /** where a tap leads, as written: the shell decides what it is worth (lib/src/address.dart) */
    val navigate: String?,
    /** the notification's `data`, for the page */
    val data: Any?,
    val silent: Boolean,
    val renotify: Boolean,
    val timestamp: Long?,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("title", title)
        body?.let { put("body", it) }
        tag?.let { put("tag", it) }
        navigate?.let { put("navigate", it) }
        data?.let { put("data", it) }
        if (silent) put("silent", true)
    }

    companion object {
        /**
         * As the templates' service worker reads it: a declarative push
         * (`web_push: 8030`, its `notification`), the older `{title, options}` or
         * `{notification: {title, ...}}`, any other text as the body.
         */
        fun parse(text: String, appName: String): Message {
            val json = try {
                JSONObject(text)
            } catch (_: JSONException) {
                return plain(appName, text.ifBlank { null })
            }
            val shown = json.optJSONObject("notification")
            val options = shown ?: json.optJSONObject("options") ?: json
            val data = options.opt("data")?.takeIf { it != JSONObject.NULL }
            return Message(
                title = clean(options.text("title") ?: json.text("title"), 200) ?: appName,
                body = clean(options.text("body"), 4000),
                tag = options.text("tag")?.take(200),
                navigate = options.text("navigate") ?: (data as? JSONObject)?.text("navigate"),
                data = data,
                silent = options.opt("silent") == true,
                renotify = options.opt("renotify") == true,
                timestamp = (options.opt("timestamp") as? Number)?.toLong()?.takeIf { it > 0 },
            )
        }

        private fun plain(title: String, body: String?) =
            Message(title, clean(body, 4000), null, null, null, silent = false, renotify = false, timestamp = null)

        private fun JSONObject.text(name: String): String? = (opt(name) as? String)?.takeIf { it.isNotBlank() }

        /**
         * No control characters, and none that turn the direction of what
         * follows: they would let a text rewrite how the rest of it reads.
         */
        private fun clean(text: String?, max: Int): String? =
            text?.replace(Regex("[\\u0000-\\u0008\\u000B-\\u001F\\u007F-\\u009F\\u202A-\\u202E\\u2066-\\u2069]"), "")
                ?.trim()?.take(max)?.takeIf { it.isNotEmpty() }
    }
}
