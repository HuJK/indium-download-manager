package org.hujk.indium

import androidx.compose.runtime.mutableStateMapOf
import org.json.JSONObject
import org.json.JSONTokener

/** The app itself, in Swift (libIndium.so): what it shows comes as JSON, and what the user does goes to it. Main thread only. */
object Core {
    /** What each screen shows now ("home", "task", "newTask", "settings"); missing: it is not open. */
    val screens = mutableStateMapOf<String, JSONObject>()
    private val texts = HashMap<String, String>()

    /** From now on this thread is Swift's main thread. */
    @JvmStatic private external fun begin()
    @JvmStatic private external fun receive(name: ByteArray, json: ByteArray): ByteArray?

    fun start(places: JSONObject) {
        System.loadLibrary("Indium")
        Content.begin()
        Content.watch()
        begin()
        receive("begin".toByteArray(), places.toString().toByteArray())
    }

    fun send(name: String, vararg values: Pair<String, Any?>): String? {
        val json = JSONObject()
        for ((key, value) in values) json.put(key, value ?: JSONObject.NULL)
        return receive(name.toByteArray(), json.toString().toByteArray())?.toString(Charsets.UTF_8)
    }

    /** The same with JSON that is there already, and may be large. */
    fun sendRaw(name: String, json: String) { receive(name.toByteArray(), json.toByteArray()) }

    /** A text in the app's language, by its English (Translations/). */
    fun text(key: String): String = texts.getOrPut(key) { send("text", "key" to key) ?: key }

    /** What Swift asks: any thread. */
    @JvmStatic
    fun call(name: ByteArray, json: ByteArray): ByteArray? {
        val what = name.toString(Charsets.UTF_8)
        val value = JSONTokener(json.toString(Charsets.UTF_8)).nextValue() as? JSONObject
        if (what.startsWith("show/")) {
            val screen = what.removePrefix("show/")
            if (value == null) screens.remove(screen) else screens[screen] = value
            return null
        }
        val answer = AndroidSystem.answer(what, value ?: JSONObject()) ?: return null
        return (if (answer is String) JSONObject.quote(answer) else answer.toString()).toByteArray()
    }
}

/** A text in the app's language. */
fun t(key: String) = Core.text(key)
