package org.hujk.indium.web

import android.annotation.SuppressLint
import android.content.Intent
import android.content.MutableContextWrapper
import android.graphics.Bitmap
import android.net.Uri
import android.net.http.SslError
import android.os.Message
import android.util.Base64
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.webkit.*
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.webkit.*
import org.hujk.indium.AndroidSystem
import org.hujk.indium.Core
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap

/** A page of the engine's: a web view, or the next one when its process ended. */
@SuppressLint("SetJavaScriptEnabled", "ViewConstructor", "ClickableViewAccessibility")
class Page(val number: Int, private val made: JSONObject) {
    companion object {
        /** A plug-in's own pages (`ext://<host>/`): the web view takes only real addresses for more than a bare document. */
        private const val OWN = ".ext.indium.invalid"
        private val everywhere = setOf("*")
        private val density get() = AndroidSystem.app.resources.displayMetrics.density
    }

    internal val profile: String = made.getString("profile")
    private val serves = made.getBoolean("serves")
    /** Changes when the web view's process ended. */
    var view by mutableStateOf(View(this))
        private set
    private var isUnseen = false
    private var isClosed = false

    /** A web view that can be told that it is seen, and lives without a window. */
    @SuppressLint("ViewConstructor")
    class View(private val page: Page) : WebView(MutableContextWrapper(AndroidSystem.app)) {
        var touched = 0f to 0f
        override fun onWindowVisibilityChanged(visibility: Int) = super.onWindowVisibilityChanged(if (page.isUnseen) VISIBLE else visibility)
        override fun onTouchEvent(event: MotionEvent): Boolean {
            touched = event.x to event.y
            return super.onTouchEvent(event)
        }
    }

    private fun send(what: String, vararg values: Pair<String, Any?>) = if (isClosed) null else Web.send(what, number, *values)
    private fun has(feature: String) = WebViewFeature.isFeatureSupported(feature)

    private fun prepare() {
        WebViewCompat.setProfile(view, profile)
        view.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            allowContentAccess = false
            allowFileAccess = false
            setSupportMultipleWindows(true)
            javaScriptCanOpenWindowsAutomatically = true
            mediaPlaybackRequiresUserGesture = made.getBoolean("needsTap")
            mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
            useWideViewPort = true
            loadWithOverviewMode = true
            builtInZoomControls = true
            displayZoomControls = false
            // As the browser on this device says it. Many sites send a web view away.
            val own = userAgentString.replace("; wv", "").replace(Regex(" Version/[0-9.]+"), "")
            userAgentString = if (made.isNull("agent")) own + (if (made.isNull("agentSuffix")) "" else " " + made.getString("agentSuffix")) else made.getString("agent")
            if (has(WebViewFeature.USER_AGENT_METADATA)) {
                val told = WebSettingsCompat.getUserAgentMetadata(this)
                val brands = told.brandVersionList.map {
                    if (it.brand != "Android WebView") it else UserAgentMetadata.BrandVersion.Builder().setBrand("Google Chrome").setMajorVersion(it.majorVersion).setFullVersion(it.fullVersion).build()
                }
                val isPhone = "Mobile" in userAgentString
                val metadata = UserAgentMetadata.Builder(told).setBrandVersionList(brands).setMobile(isPhone)
                Regex("Windows|Macintosh|X11; Linux|X11; CrOS").find(userAgentString)?.let {
                    metadata.setPlatform(when (it.value) { "Windows" -> "Windows"; "Macintosh" -> "macOS"; "X11; CrOS" -> "Chrome OS"; else -> "Linux" }).setPlatformVersion("").setModel("")
                }
                WebSettingsCompat.setUserAgentMetadata(this, metadata.build())
            }
            // The app's name is nobody's business.
            if (has(WebViewFeature.REQUESTED_WITH_HEADER_ALLOW_LIST)) WebSettingsCompat.setRequestedWithHeaderOriginAllowList(this, emptySet())
        }
        if (made.getBoolean("inspectable")) WebView.setWebContentsDebuggingEnabled(true)
        view.webViewClient = client
        view.webChromeClient = chrome
        view.setDownloadListener { url, _, disposition, type, size ->
            tellLink()
            send("download", "url" to url, "disposition" to disposition, "type" to type, "size" to size, "name" to URLUtil.guessFileName(url, disposition, type))
        }
        view.setOnLongClickListener { offersMenu() }
        hide(made.getDouble("width"), made.getDouble("height"))
        installed?.let(::install)
    }

    // What Swift asks.

    fun perform(what: String, values: JSONObject): Any? {
        when (what) {
            "scripts" -> install(values)
            "load" -> load(values)
            "go" -> go(values.getString("action"))
            "run" -> run(values)
            "post" -> channel(values.getInt("frame"), values.getString("world"))?.postMessage(values.getString("text"))
            "pause" -> for (frame in frames.values) frame.channels.values.firstOrNull()?.postMessage("""{"pause":true}""")
            "unseen" -> {
                isUnseen = true
                view.dispatchWindowVisibilityChanged(android.view.View.VISIBLE)
            }
            "hide" -> hide(values.getDouble("width"), values.getDouble("height"))
        }
        return null
    }

    private fun load(values: JSONObject) {
        val url = values.getString("url")
        isRestoring = false
        if (values.getString("method") == "POST") return view.postUrl(url, if (values.isNull("body")) ByteArray(0) else Base64.decode(values.getString("body"), Base64.DEFAULT))
        val headers = values.getJSONObject("headers")
        view.loadUrl(url, headers.keys().asSequence().associateWith { headers.getString(it) })
    }

    private fun go(action: String) = when (action) {
        "back" -> view.goBack()
        "forward" -> view.goForward()
        "reload" -> view.reload()
        else -> view.stopLoading()
    }

    /** From the screen: it goes on without a window. */
    private fun hide(width: Double, height: Double) {
        (view.parent as? ViewGroup)?.removeView(view)
        (view.context as MutableContextWrapper).baseContext = AndroidSystem.app
        val screen = AndroidSystem.app.resources.displayMetrics
        val w = if (width > 0) (width * density).toInt() else view.width.takeIf { it > 0 } ?: screen.widthPixels
        val h = if (height > 0) (height * density).toInt() else view.height.takeIf { it > 0 } ?: screen.heightPixels
        view.measure(android.view.View.MeasureSpec.makeMeasureSpec(w, android.view.View.MeasureSpec.EXACTLY), android.view.View.MeasureSpec.makeMeasureSpec(h, android.view.View.MeasureSpec.EXACTLY))
        view.layout(0, 0, w, h)
    }

    /** Its screen went: it goes on without a window. */
    fun left() { if (!isClosed) hide(0.0, 0.0) }

    /** What it shows now, small. */
    fun picture(): Bitmap? {
        if (view.width == 0 || view.height == 0) return null
        val small = 0.4f
        return Bitmap.createBitmap((view.width * small).toInt(), (view.height * small).toInt(), Bitmap.Config.RGB_565).also {
            val canvas = android.graphics.Canvas(it)
            canvas.scale(small, small)
            canvas.translate(-view.scrollX.toFloat(), -view.scrollY.toFloat())
            view.draw(canvas)
        }
    }

    fun close() {
        isClosed = true
        (view.parent as? ViewGroup)?.removeView(view)
        view.stopLoading()
        view.destroy()
    }

    // Scripts and frames.

    /** A document in a frame, and its channels by world. */
    private class Frame(val number: Int, val isMain: Boolean, val key: String) { val channels = HashMap<String, JavaScriptReplyProxy>() }
    private val frames = HashMap<Int, Frame>()
    private var lastFrame = 0
    private var installed: JSONObject? = null
    private val handlers = ArrayList<ScriptHandler>()
    private val worlds = HashSet<String>()
    /** Scripts for the main frame, until it says that it is there. */
    private val early = ArrayList<JSONObject>()
    private val bodies = ConcurrentHashMap<String, CompletableFuture<ByteArray>>()

    private fun world(name: String) = WebViewCompat.getExecutionWorld(view, name.ifEmpty { JavaScriptExecutionWorld.PAGE_WORLD_NAME })
    private fun channel(frame: Int, world: String) = frames[frame]?.channels?.get(if (Web.hasWorlds) world else "")

    private fun install(values: JSONObject) {
        installed = values
        handlers.forEach { it.remove() }
        handlers.clear()
        val names = values.getJSONArray("worlds")
        if (worlds.isEmpty()) view.addJavascriptInterface(Links(), Web.channel + "l")
        for (name in if (Web.hasWorlds) List(names.length()) { names.getString(it) } else listOf("")) {
            if (!worlds.add(name)) continue
            val listener = WebViewCompat.WebMessageListener { _, message, origin, isMain, channel -> message.data?.let { heard(it, name, origin, isMain, channel) } }
            if (Web.hasWorlds) WebViewCompat.addWebMessageListener(view, Web.channel, everywhere, world(name), listener)
            else WebViewCompat.addWebMessageListener(view, Web.channel, everywhere, listener)
        }
        val scripts = values.getJSONArray("scripts")
        for (i in 0 until scripts.length()) {
            val script = scripts.getJSONObject(i)
            val source = script.getString("source")
            handlers += if (Web.hasWorlds) WebViewCompat.addJavaScriptOnEvent(view, source,
                if (script.getBoolean("end")) WebViewCompat.INJECTION_EVENT_DOCUMENT_END else WebViewCompat.INJECTION_EVENT_DOCUMENT_START, everywhere, world(script.getString("world")))
            else WebViewCompat.addDocumentStartJavaScript(view, source, everywhere)
        }
    }

    /** What the agent in a frame says (`agent.js`). What is for Swift goes on as it is: it may be large. */
    private fun heard(text: String, world: String, origin: Uri, isMain: Boolean, channel: JavaScriptReplyProxy) {
        if (text.startsWith("{\"here\"")) return arrived(JSONObject(text), world, origin, isMain, channel)
        if (text.startsWith("{\"say\"") || text.startsWith("{\"end\"")) {
            val frame = frames.values.firstOrNull { it.channels[world] === channel } ?: return
            Core.sendRaw("message/$number/${frame.number}", text)
            return
        }
        val message = JSONObject(text)
        if (message.has("sent")) body(message.getString("sent")).complete(Base64.decode(message.getString("data"), Base64.DEFAULT))
    }

    /** The link that was clicked last, told by its page while it waits (`agent.js`). */
    @Volatile private var followed: Array<Any?>? = null
    private inner class Links {
        @Suppress("unused") @JavascriptInterface fun followed(url: String, save: Boolean, name: String) { followed = arrayOf(url, save, name) }
        /** A link that is only to be saved: the page does not follow it. */
        @Suppress("unused") @JavascriptInterface fun save(url: String, name: String) {
            Web.main.post {
                tellLink()
                send("download", "url" to url, "name" to name)
            }
        }
    }
    /** To Swift, before what may come of it. */
    private fun tellLink() {
        val (url, save, name) = followed ?: return
        followed = null
        send("link", "url" to url, "save" to save, "name" to name)
    }

    private fun arrived(message: JSONObject, world: String, origin: Uri, isMain: Boolean, channel: JavaScriptReplyProxy) {
        val key = message.get("key").toString()
        // The worlds of one document tell the same time.
        var frame = frames.values.firstOrNull { it.key == key && it.isMain == isMain && world !in it.channels }
        if (frame == null) {
            // Another main document: the frames of the last are gone.
            if (isMain) frames.clear()
            frame = Frame(++lastFrame, isMain, key)
            frames[frame.number] = frame
            send("frame", "frame" to frame.number, "main" to isMain, "url" to message.getString("here"), "origin" to origin.toString())
        }
        frame.channels[world] = channel
        if (isMain) early.filter { it.getString("world") == world }.forEach { early.remove(it); run(it) }
    }

    private fun run(values: JSONObject) {
        val script = values.getString("script")
        val world = values.getString("world")
        fun unran(why: String?) { if (values.has("call")) send("unran", "call" to values.getInt("call"), "text" to why) }
        if (values.isNull("frame") && (world.isEmpty() || !Web.hasWorlds)) return view.evaluateJavascript(script) { if (it == "null") unran(null) }
        val frame = if (values.isNull("frame")) frames.values.firstOrNull { it.isMain } else frames[values.getInt("frame")]
        val channel = frame?.channels?.get(if (Web.hasWorlds) world else "")
        if (channel == null) {
            if (!values.isNull("frame")) return unran("the frame is gone")
            // The document has just begun.
            early += values
            Web.main.postDelayed({ if (early.remove(values)) unran(null) }, 3000)
            return
        }
        if (!Web.hasWorlds) return channel.postMessage(JSONObject().put("run", script).toString())
        channel.executeJavaScript(script, object : WebViewOutcomeReceiver<String, JavaScriptExecutionException> {
            override fun onResult(result: String) {}
            override fun onError(error: JavaScriptExecutionException) = unran(error.message)
        })
    }

    // Going somewhere. Android tells of a new document in several steps; `begun` and `arriving` say where it is.

    /** Swift was told that a page comes. */
    private var isBegun = false
    /** The next change of the address is the new document's. */
    private var isArriving = false
    /** The page that comes is Chromium's own, about an error. It is told of as finished first, and as there then. */
    private var isError = false
    /** After an error: the page there was comes back. */
    private var isRestoring = false
    private var place = -1

    private fun moved() {
        val list = view.copyBackForwardList()
        send("history", "back" to view.canGoBack(), "forward" to (view.canGoForward() && list.currentIndex != failedAt - 1))
    }
    /** The place of a page that is none: nobody goes forward to it. */
    private var failedAt = -1

    private val client = object : WebViewClient() {
        override fun shouldOverrideUrlLoading(web: WebView, request: WebResourceRequest): Boolean {
            val url = request.url.toString()
            tellLink()
            opener?.let { from ->
                opener = null
                if (Web.send("opens", from, "made" to number, "url" to url) == null) return true
            }
            val question = Web.question { answer ->
                // It was held up for the answer: it goes there now.
                if (answer.getBoolean("goes") && request.isForMainFrame) view.loadUrl(url, headers(request).filterKeys { it.equals("Referer", true) }.ifEmpty { mapOf("Referer" to (web.url ?: "")) })
            }
            return when (decide(request, question)) {
                "allow" -> request.isForMainFrame && request.hasGesture() && isAnApps(request.url)
                "here" -> false
                else -> true
            }
        }

        override fun shouldInterceptRequest(web: WebView, request: WebResourceRequest): WebResourceResponse? {
            // Not the main thread.
            if (serves && request.url.host?.endsWith(OWN) == true) return serve(request)
            Cookies.of(profile).saw(request.url)
            // Nobody is asked about a form otherwise.
            if (!request.isForMainFrame || request.method == "GET" || request.method == "HEAD") return null
            val answer = Web.wait(120) { number ->
                when (decide(request, number)) {
                    "allow", "here" -> Web.answer("decided", JSONObject().put("number", number).put("goes", true))
                    "wait" -> {}
                    else -> Web.answer("decided", JSONObject().put("number", number).put("goes", false))
                }
            }
            return if (answer?.getBoolean("goes") == true) null else WebResourceResponse(null, null, 204, "No Content", emptyMap(), ByteArrayInputStream(ByteArray(0)))
        }

        private fun decide(request: WebResourceRequest, number: Int) =
            send("decide", "url" to request.url.toString(), "method" to request.method, "headers" to JSONObject(headers(request)), "main" to request.isForMainFrame, "number" to number)

        override fun onPageStarted(web: WebView, url: String, icon: Bitmap?) {
            if (isRestoring || isError) return
            isArriving = true
            if (!isBegun) send("started", "url" to url)
            isBegun = true
        }

        override fun doUpdateVisitedHistory(web: WebView, url: String, isReload: Boolean) {
            if (isError) {
                isError = false
                return restore()
            }
            if (isArriving || isRestoring) {
                send("committed", "url" to url, "again" to isRestoring)
                isArriving = false
                isRestoring = false
                isBegun = true
                place = view.copyBackForwardList().currentIndex
                if (failedAt <= place) failedAt = -1
                send("secure", "secure" to (view.certificate != null && url.startsWith("https:")))
            } else send("moved", "url" to url)
            moved()
        }

        override fun onPageFinished(web: WebView, url: String?) {
            if (isError || isRestoring) return
            if (isBegun && !isArriving) {
                isBegun = false
                send("finished")
                moved()
            } else {
                isBegun = false
                isArriving = false
                send("nothing")
            }
        }

        override fun onReceivedError(web: WebView, request: WebResourceRequest, error: WebResourceError) {
            if (request.isForMainFrame) failed(request.url.toString(), error.errorCode, error.description.toString())
        }

        override fun onReceivedSslError(web: WebView, handler: SslErrorHandler, error: SslError) {
            val leaf = error.certificate.x509Certificate?.encoded
            val url = Uri.parse(error.url)
            if (leaf != null && send("trusts", "host" to url.host, "port" to (url.port.takeIf { it > 0 } ?: 443), "certificate" to Base64.encodeToString(leaf, Base64.NO_WRAP)) != null) return handler.proceed()
            refused = Refused(error.url, leaf, when (error.primaryError) {
                SslError.SSL_EXPIRED, SslError.SSL_DATE_INVALID, SslError.SSL_NOTYETVALID -> "net::ERR_CERT_DATE_INVALID"
                else -> "net::ERR_CERT_AUTHORITY_INVALID"
            })
            handler.cancel()
            // It says nothing more of a page it was not to load.
            if (error.url == web.url || web.progress < 100) Web.main.post { refused?.let { failed(it.url, 0, it.why); refused = null } }
        }

        override fun onReceivedHttpAuthRequest(web: WebView, handler: HttpAuthHandler, host: String, realm: String) {
            if (host.startsWith("127.0.0.1") && realm == Web.proxyRealm) handler.proceed(made.getString("user"), made.getString("password")) else handler.cancel()
        }

        override fun onRenderProcessGone(web: WebView, detail: RenderProcessGoneDetail): Boolean {
            if (isClosed) return true
            val old = view
            val url = old.url
            val size = old.width / density.toDouble() to old.height / density.toDouble()
            (old.parent as? ViewGroup)?.removeView(old)
            handlers.clear()
            worlds.clear()
            frames.clear()
            view = View(this@Page)
            prepare()
            hide(size.first, size.second)
            old.destroy()
            // "Reload" has to have something to load.
            died = url
            send("died")
            return true
        }
    }
    private var died: String? = null

    private class Refused(val url: String, val certificate: ByteArray?, val why: String)
    private var refused: Refused? = null

    private fun failed(url: String, code: Int, text: String) {
        val certificate = refused?.takeIf { it.url == url }?.certificate
        isError = "ERR_CERT" !in text
        isBegun = false
        isArriving = false
        send("failed", "url" to url, "code" to code, "text" to text, "certificate" to certificate?.let { Base64.encodeToString(it, Base64.NO_WRAP) })
    }

    /** Chromium shows a page of its own where none came. The one before it stays, as elsewhere. */
    private fun restore() {
        val list = view.copyBackForwardList()
        if (place in 0 until list.currentIndex) {
            failedAt = list.currentIndex
            isRestoring = true
            view.goBack()
        } else view.evaluateJavascript("document.documentElement.replaceChildren()", null)
        moved()
    }

    /** An app of the user's opens the link instead, if one wants such links. */
    private fun isAnApps(url: Uri): Boolean {
        if (android.os.Build.VERSION.SDK_INT < 30) return false
        val intent = Intent(Intent.ACTION_VIEW, url).addCategory(Intent.CATEGORY_BROWSABLE)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REQUIRE_NON_BROWSER or Intent.FLAG_ACTIVITY_REQUIRE_DEFAULT)
        return try { AndroidSystem.app.startActivity(intent); true } catch (_: android.content.ActivityNotFoundException) { false }
    }

    // A plug-in's own pages.

    /** There may be none, whatever Android's own description says. */
    private fun headers(request: WebResourceRequest): Map<String, String> = request.requestHeaders ?: emptyMap<String, String>()
    private fun body(id: String) = bodies.getOrPut(id) { CompletableFuture() }

    private fun serve(request: WebResourceRequest): WebResourceResponse {
        val id = headers(request).entries.firstOrNull { it.key.equals("X-Indium-Body", true) }?.value
        val body = id?.let { runCatching { body(it).get(20, java.util.concurrent.TimeUnit.SECONDS) }.getOrNull().also { _ -> bodies.remove(id) } }
        val answer = Web.wait(120) { number ->
            send("serve", "number" to number, "url" to request.url.toString(), "method" to request.method, "headers" to JSONObject(headers(request)),
                "body" to body?.let { Base64.encodeToString(it, Base64.NO_WRAP) })
        } ?: return WebResourceResponse("text/plain", "utf-8", 504, "Timeout", emptyMap(), ByteArrayInputStream(ByteArray(0)))
        val given = answer.getJSONObject("headers")
        val headers = given.keys().asSequence().associateWith { given.getString(it) }
        val type = headers["content-type"] ?: "application/octet-stream"
        // It takes no 3xx.
        val status = answer.getInt("status").takeIf { it in 200..299 || it in 400..599 } ?: 502
        return WebResourceResponse(type.substringBefore(';').trim(), Regex("charset=([^;]+)").find(type)?.groupValues?.get(1), status, "OK", headers,
            ByteArrayInputStream(Base64.decode(answer.getString("body"), Base64.DEFAULT)))
    }

    // Windows, dialogs, files.

    /** The page that opened this one, until this one knows where it goes. */
    private var opener: Int? = null

    private val chrome = object : WebChromeClient() {
        override fun onProgressChanged(web: WebView, progress: Int) { send("progress", "progress" to progress / 100.0) }

        override fun onReceivedTitle(web: WebView, title: String?) {
            if (isError || isRestoring) return
            // Without one it tells the address.
            val url = web.url.orEmpty()
            send("title", "title" to if (title == null || url == title || url.substringAfter("://") == title || url.substringAfter("://").trimEnd('/') == title) "" else title)
        }

        override fun onCreateWindow(web: WebView, isDialog: Boolean, isUserGesture: Boolean, message: Message): Boolean {
            tellLink()
            val new = send("window")?.toIntOrNull()?.let(Web::page) ?: return false
            new.opener = number
            (message.obj as WebView.WebViewTransport).webView = new.view
            message.sendToTarget()
            // `window.open()` alone: it goes nowhere yet.
            Web.main.postDelayed({
                if (new.opener != null) {
                    new.opener = null
                    send("opens", "made" to new.number, "url" to "about:blank")
                }
            }, 300)
            return true
        }

        override fun onCloseWindow(web: WebView) { send("closed") }

        private fun says(url: String?, text: String?, asks: Boolean, result: JsResult): Boolean {
            val number = Web.question { if (it.getBoolean("yes") || !asks) result.confirm() else result.cancel() }
            send("says", "number" to number, "url" to url, "text" to text, "asks" to asks) 
            if (isClosed) result.cancel()
            return true
        }
        override fun onJsAlert(web: WebView, url: String?, text: String?, result: JsResult) = says(url, text, false, result)
        override fun onJsConfirm(web: WebView, url: String?, text: String?, result: JsResult) = says(url, text, true, result)
        override fun onJsPrompt(web: WebView, url: String?, text: String?, value: String?, result: JsPromptResult): Boolean { result.cancel(); return true }
        override fun onJsBeforeUnload(web: WebView, url: String?, text: String?, result: JsResult): Boolean { result.confirm(); return true }

        override fun onShowFileChooser(web: WebView, chosen: ValueCallback<Array<Uri>>, parameters: FileChooserParams): Boolean {
            val pick = Web.picksFiles
            if (pick == null || send("files") == null) return false
            pick(parameters.createIntent().apply { if (parameters.mode == FileChooserParams.MODE_OPEN_MULTIPLE) putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true) }) { chosen.onReceiveValue(it) }
            return true
        }

        /** Nothing instead of the system's large grey picture. */
        override fun getDefaultVideoPoster(): android.graphics.Bitmap = android.graphics.Bitmap.createBitmap(1, 1, android.graphics.Bitmap.Config.ARGB_8888)

        override fun onShowCustomView(film: android.view.View, leave: CustomViewCallback) { Web.fullscreen = film to { leave.onCustomViewHidden() } }
        override fun onHideCustomView() { Web.fullscreen = null }

        override fun onConsoleMessage(message: ConsoleMessage): Boolean = !made.getBoolean("inspectable")
    }

    private fun offersMenu(): Boolean {
        val hit = view.hitTestResult
        val (x, y) = view.touched
        fun offer(link: String) {
            val items = send("menu", "url" to link)?.let(::JSONArray) ?: return
            if (items.length() > 0) Web.menu = Web.LinkMenu(number, link, List(items.length()) { items.getJSONObject(it).run { getString("title") to getString("symbol") } }, x, y)
        }
        when (hit.type) {
            WebView.HitTestResult.SRC_ANCHOR_TYPE -> offer(hit.extra ?: return false)
            WebView.HitTestResult.SRC_IMAGE_ANCHOR_TYPE -> view.requestFocusNodeHref(Message.obtain(object : android.os.Handler(android.os.Looper.getMainLooper()) {
                override fun handleMessage(message: Message) { message.data.getString("url")?.let(::offer) }
            }))
            else -> return false
        }
        return true
    }

    // Last: it uses all of the above.
    init { prepare() }
}
