package org.hujk.indium

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** The app itself, in Swift: what it shows comes as JSON, and what the user does goes to it. */
object Core {
    // What each screen shows now; null: it is not open.
    var home by mutableStateOf<HomeScreen?>(null)
    var details by mutableStateOf<DetailsScreen?>(null)
    var places by mutableStateOf<PlacesScreen?>(null)
    val pages = mutableStateMapOf<String, FormScreen>()
    var settings by mutableStateOf<SettingsScreen?>(null)
    var question by mutableStateOf<QuestionScreen?>(null)
    var windows by mutableStateOf<List<PluginWindowScreen>?>(null)
    var player by mutableStateOf<PlayerScreen?>(null)
    var pointer by mutableStateOf<PointerScreen?>(null)
    var keyTaker by mutableStateOf<KeyTakerScreen?>(null)

    @JvmStatic private external fun receive(name: ByteArray, json: ByteArray)
    @JvmStatic private external fun text(key: ByteArray): ByteArray?
    @JvmStatic private external fun view(page: ByteArray): Long
    @JvmStatic private external fun viewLeft(page: ByteArray)
    @JvmStatic private external fun viewCover(page: ByteArray, whole: Boolean, holes: FloatArray)
    @JvmStatic private external fun viewKeys(page: ByteArray, on: Boolean)
    @JvmStatic private external fun viewStill(page: ByteArray): ByteArray?

    /** The system's view of a web page, for a place in a window, until `leaveView`; 0: there is none. Only on the screens' thread. */
    fun view(page: String): Long = view(page.toByteArray())
    fun leaveView(page: String) = viewLeft(page.toByteArray())
    /** Something lies over it: over all of it, or in places: x, y, width, height and radius of each. Such a view may be above all that Compose draws. */
    fun coverView(page: String, whole: Boolean, holes: FloatArray = FloatArray(0)) = viewCover(page.toByteArray(), whole, holes)
    /** Whether keys are for it, or for what else is in its window. */
    fun keysToView(page: String, on: Boolean) = viewKeys(page.toByteArray(), on)
    /** What it shows now, as a picture's file. */
    fun stillOfView(page: String) = viewStill(page.toByteArray())

    /** Does something on the screens' thread, one after another. */
    private var later: (() -> Unit) -> Unit = {}

    /** The screens are there. Swift begins to send. */
    fun begin(later: (() -> Unit) -> Unit) {
        this.later = later
        send("began")
    }

    /** How the user left the windows and the table, for the next time: a few words by name. */
    var kept = emptyMap<String, String>()
        private set
    fun keep(name: String, value: String) {
        if (kept[name] == value) return
        kept = kept + (name to value)
        send("keep", "name" to name, "value" to value)
    }

    /** Nothing comes back; what changes is shown. */
    fun send(name: String, vararg values: Pair<String, Any?>) {
        if (stage != null) return
        receive(name.toByteArray(), JsonObject(values.associate { (key, value) -> key to json(value) }).toString().toByteArray())
    }

    private fun json(value: Any?): JsonElement = when (value) {
        null -> JsonNull
        is Boolean -> JsonPrimitive(value)
        is Number -> JsonPrimitive(value)
        is Iterable<*> -> JsonArray(value.map(::json))
        is Map<*, *> -> JsonObject(value.entries.associate { (key, value) -> key.toString() to json(value) })
        else -> JsonPrimitive(value.toString())
    }

    /** Pictures.kt has no Swift: the texts it gives instead. */
    var stage: ((String) -> String)? = null
    private val texts = HashMap<String, String>()

    /** A text in the app's language, by its English (Translations/). */
    fun text(key: String): String = stage?.invoke(key) ?: synchronized(texts) { texts.getOrPut(key) { text(key.toByteArray())?.toString(Charsets.UTF_8) ?: key } }

    private val decoder = Json { ignoreUnknownKeys = true }

    /** What Swift sends, on its own thread. */
    @JvmStatic
    fun call(name: ByteArray, json: ByteArray): ByteArray? {
        val value = json.toString(Charsets.UTF_8)
        when (val what = name.toString(Charsets.UTF_8)) {
            "show/home" -> show<HomeScreen>(value) { home = it }
            "show/details" -> show<DetailsScreen>(value) { details = it }
            "show/places" -> show<PlacesScreen>(value) { places = it }
            "show/settings" -> show<SettingsScreen>(value) { settings = it }
            "show/question" -> show<QuestionScreen>(value) { question = it }
            "show/windows" -> show<List<PluginWindowScreen>>(value) { windows = it }
            "show/player" -> show<PlayerScreen>(value) { player = it }
            "show/pointer" -> show<PointerScreen>(value) { pointer = it }
            "show/keyTaker" -> show<KeyTakerScreen>(value) { keyTaker = it }
            "show/kept" -> decoder.decodeFromString<Map<String, String>?>(value)?.let { all -> later { kept = all } }
            "show/asked" -> {}
            "progress", "notify" -> {}
            else -> if (what.startsWith("show/page/")) show<FormScreen>(value) { if (it == null) pages.remove(what.removePrefix("show/")) else pages[what.removePrefix("show/")] = it } else System.err.println("unknown: $what")
        }
        return null
    }

    /** It is read here, and shown on the screens' thread: Compose does not bear another one changing what it draws. */
    private inline fun <reified T> show(json: String, noinline set: (T?) -> Unit) {
        val value = decoder.decodeFromString<T?>(json)
        later { set(value) }
    }
}

/** A text in the app's language. */
fun t(key: String) = Core.text(key)

/** With the words that go into it. */
fun t(key: String, vararg words: Any) = words.fold(Core.text(key)) { text, word -> text.replaceFirst(Regex("%(\\d\\$)?(@|lld)"), Regex.escapeReplacement(word.toString())) }
