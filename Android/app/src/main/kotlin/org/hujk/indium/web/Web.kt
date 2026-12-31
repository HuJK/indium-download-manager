package org.hujk.indium.web

import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.webkit.CookieManager
import android.webkit.WebView
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.webkit.*
import org.hujk.indium.AndroidSystem
import org.hujk.indium.Core
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/** The web views, for the engine in Swift (`WebViewEngine.swift`): what it asks, and what they tell it. Main thread, if not said otherwise. */
object Web {
    internal val main = Handler(Looper.getMainLooper())
    /** The screens look: a page may be made after its place on one is. */
    private val pages = mutableStateMapOf<Int, Page>()
    /** For what takes a while. */
    private val aside = Executors.newSingleThreadExecutor()

    /** The local proxy, as the web views see it. */
    internal var proxyPort = 0
    internal var proxyRealm = ""
    /** The channel's name in the pages (`agent.js`). */
    internal var channel = ""
    val hasWorlds by lazy { WebViewFeature.isFeatureSupported(WebViewFeature.JS_INJECTION_IN_FRAME_AND_WORLD) }

    // What needs a screen: the activity has these while there is one.
    /** Files for a page. */
    var picksFiles: ((android.content.Intent, (Array<Uri>?) -> Unit) -> Unit)? = null
    /** A film that fills the screen, and how it is told to leave. */
    var fullscreen by mutableStateOf<Pair<android.view.View, () -> Unit>?>(null)
    /** The menu of a link in a page. */
    var menu by mutableStateOf<LinkMenu?>(null)
    class LinkMenu(val page: Int, val link: String, val items: List<Pair<String, String>>, val x: Float, val y: Float)

    fun page(number: Int): Page? = pages[number]

    internal fun send(what: String, page: Int, vararg values: Pair<String, Any?>): String? = Core.send("web/$what", "page" to page, *values)
        .also { if (org.hujk.indium.BuildConfig.DEBUG) android.util.Log.v("IndiumWeb", "$page $what ${values.joinToString { (name, value) -> "$name=${value.toString().take(80)}" }} -> $it") }

    /** Answers that come later, by their number: any thread waits for them. */
    private val questions = ConcurrentHashMap<Int, (JSONObject) -> Unit>()
    private val last = AtomicInteger()
    internal fun question(then: (JSONObject) -> Unit): Int = last.incrementAndGet().also { questions[it] = then }

    /** Asks on the main thread, and waits here for what it comes to: for the web view's own threads. */
    internal fun wait(seconds: Long, ask: (Int) -> Unit): JSONObject? {
        val answer = CompletableFuture<JSONObject>()
        val number = question { answer.complete(it) }
        main.post { ask(number) }
        return try { answer.get(seconds, java.util.concurrent.TimeUnit.SECONDS) } catch (_: Exception) { null } finally { questions.remove(number) }
    }

    fun answer(what: String, values: JSONObject): Any? {
        // Any thread.
        when (what) {
            "distrust" -> {
                val chain = values.getJSONArray("chain")
                return OwnCertificates.distrust(List(chain.length()) { Base64.decode(chain.getString(it), Base64.DEFAULT) }, values.getString("host")) ?: "none"
            }
            "facts" -> return facts(Base64.decode(values.getString("certificate"), Base64.DEFAULT))
        }
        when (what) {
            "start" -> start(values)
            "cookies" -> later(values) { Cookies.of(values.getString("profile")).all() }
            "setCookie" -> later(values) { Cookies.of(values.getString("profile")).set(values.getString("url"), values.getString("cookie")); null }
            "clear" -> clear(values)
            "watch" -> Cookies.of(values.getString("profile")).watched = values.getBoolean("on")
            "remove" -> Profiles.remove(values.getString("profile"))
            "served", "decided", "said" -> questions.remove(values.getInt("number"))?.invoke(values)
            "make" -> values.getInt("page").let { pages[it] = Page(it, values) }
            "close" -> pages.remove(values.getInt("page"))?.close()
            else -> return pages[values.optInt("page")]?.perform(what, values)
        }
        return null
    }

    private fun answered(values: JSONObject, value: Any?) = Core.send("answered", "reply" to values.getInt("reply"), "value" to value)
    private fun later(values: JSONObject, work: () -> Any?) = aside.execute { val value = work(); main.post { answered(values, value) } }

    private fun start(values: JSONObject) {
        OwnCertificates.key = Base64.decode(values.getString("key"), Base64.DEFAULT)
        OwnCertificates.install()
        proxyPort = values.getInt("port")
        proxyRealm = values.getString("realm")
        channel = values.getString("name")
        Profiles.begin()
        // Loopback goes straight, as in every browser.
        val proxy = ProxyConfig.Builder().addProxyRule("http://127.0.0.1:$proxyPort").build()
        ProxyController.getInstance().setProxyOverride(proxy, AndroidSystem.app.mainExecutor) {
            answered(values, JSONObject().put("worlds", hasWorlds).put("suits", WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)).put("version", WebViewCompat.getCurrentWebViewPackage(AndroidSystem.app)?.versionName))
        }
    }

    private fun clear(values: JSONObject) {
        val name = values.getString("profile")
        val profile = Profiles.profile(name)
        fun done() = later(values) { Cookies.of(name).forget(); null }
        if (WebViewFeature.isFeatureSupported(WebViewFeature.DELETE_BROWSING_DATA)) return WebStorageCompat.deleteBrowsingData(profile.webStorage) { done() }
        profile.webStorage.deleteAllData()
        pages.values.firstOrNull { it.profile == name }?.view?.clearCache(true)
        profile.cookieManager.removeAllCookies { done() }
    }

    private fun facts(certificate: ByteArray): JSONObject? = try {
        val it = CertificateFactory.getInstance("X.509").generateCertificate(ByteArrayInputStream(certificate)) as X509Certificate
        val name = Regex("""(?:^|,)CN=([^,]+)""").find(it.subjectX500Principal.name)?.groupValues?.get(1) ?: it.subjectX500Principal.name
        JSONObject().put("name", name).put("selfSigned", it.subjectX500Principal == it.issuerX500Principal).put("until", it.notAfter.time / 1000.0)
    } catch (_: java.security.cert.CertificateException) { null }
}

/** The web view's profiles: one for each plug-in, named by its id. */
internal object Profiles {
    private val gone by lazy { AndroidSystem.app.getSharedPreferences("web-profiles", 0) }

    fun profile(name: String): Profile = ProfileStore.getInstance().getOrCreateProfile(name)

    /** One that is loaded cannot be deleted: it goes at the next start. */
    fun remove(name: String) {
        gone.edit().putBoolean(name, true).apply()
        Cookies.of(name).forget()
        begin()
    }

    fun begin() {
        for (name in gone.all.keys) {
            runCatching { ProfileStore.getInstance().deleteProfile(name) }.onSuccess { gone.edit().remove(name).apply() }
        }
    }
}

/**
 * A profile's cookies. Android gives those of an address, not all there are, and tells nobody of a change: so the addresses
 * its pages asked are kept, and looked through. Any thread but the web view's own.
 */
internal class Cookies private constructor(private val name: String) {
    companion object {
        private val all = ConcurrentHashMap<String, Cookies>()
        fun of(name: String) = all.getOrPut(name) { Cookies(name) }
        private val clock = Executors.newSingleThreadScheduledExecutor()
        private const val MOST = 2000
    }

    private val manager: CookieManager by lazy {
        val made = CompletableFuture<CookieManager>()
        if (Looper.myLooper() == Looper.getMainLooper()) made.complete(Profiles.profile(name).cookieManager) else Web.main.post { made.complete(Profiles.profile(name).cookieManager) }
        made.get()
    }
    private val file = java.io.File(AndroidSystem.app.filesDir, "web-addresses/$name")
    /** Schemes, hosts and folders: cookies may be for a folder only. */
    private val places: MutableSet<String> = ConcurrentHashMap.newKeySet<String>().apply { if (file.exists()) addAll(file.readLines()) }
    @Volatile private var isChanged = false
    /** What there was when somebody looked last. The first look finds a change where there are any: better once too often. */
    private var seen = "[]"
    private var turn: java.util.concurrent.ScheduledFuture<*>? = null

    /** A page of the profile asks for something. */
    fun saw(url: Uri) {
        val scheme = url.scheme
        if ((scheme != "https" && scheme != "http") || url.host == null || places.size > MOST) return
        val folder = url.path.orEmpty().substringBeforeLast('/', "").split('/').take(3).joinToString("/")
        if (places.add("$scheme://${url.encodedAuthority?.substringAfterLast('@')}$folder/")) isChanged = true
    }

    fun all(): JSONArray {
        save()
        val found = LinkedHashMap<String, JSONObject>()
        val hasInfo = WebViewFeature.isFeatureSupported(WebViewFeature.GET_COOKIE_INFO)
        for (place in places) {
            val host = Uri.parse(place).host?.removeSurrounding("[", "]") ?: continue
            val cookies = if (hasInfo) CookieManagerCompat.getCookieInfo(manager, place) else manager.getCookie(place)?.split("; ").orEmpty()
            for (cookie in cookies) found.getOrPut("$cookie\n${if ("; domain=" in cookie.lowercase()) "" else host}") { JSONObject().put("host", host).put("cookie", cookie) }
        }
        return JSONArray(found.values)
    }

    fun set(url: String, cookie: String) {
        saw(Uri.parse(url))
        val done = CompletableFuture<Boolean>()
        // The answer needs a thread with a looper.
        Web.main.post { manager.setCookie(url, cookie) { done.complete(it) } }
        runCatching { done.get(5, java.util.concurrent.TimeUnit.SECONDS) }
        manager.flush()
    }

    fun forget() {
        places.clear()
        file.delete()
    }

    private fun save() {
        if (!isChanged) return
        isChanged = false
        file.parentFile!!.mkdirs()
        file.writeText(places.joinToString("\n"))
    }

    var watched = false
        set(on) {
            field = on
            turn?.cancel(false)
            turn = null
            if (!on) return
            turn = clock.scheduleWithFixedDelay({ runCatching(::look) }, 1, 1, java.util.concurrent.TimeUnit.SECONDS)
        }

    private fun look() {
        val now = all().toString()
        if (now == seen) return
        seen = now
        Web.main.post { Core.send("web/cookiesChanged", "profile" to name) }
    }
}
