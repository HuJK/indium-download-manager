@file:OptIn(ExperimentalFoundationApi::class)

package org.hujk.indium.ui

import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.ViewGroup
import android.widget.FrameLayout
import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.grid.*
import androidx.compose.foundation.shape.*
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.runtime.*
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.*
import androidx.compose.ui.draw.*
import androidx.compose.ui.focus.*
import androidx.compose.ui.graphics.*
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.*
import androidx.compose.ui.viewinterop.AndroidView
import org.hujk.indium.*
import org.hujk.indium.web.Web
import org.json.JSONObject
import zone.ien.hig.*

/** A web view on the screen, by the number of its page. When it leaves, the page goes on without a window. */
@Composable
fun WebView(number: Int?, modifier: Modifier = Modifier, scrolled: ((Boolean) -> Unit)? = null) {
    val page = number?.let { Web.page(it) }
    val view = page?.view
    val activity = LocalActivity.current
    val tell = rememberUpdatedState(scrolled)
    if (view == null) return Box(modifier)
    key(view) {
        AndroidView({ context ->
            FrameLayout(context).also { frame ->
                (view.parent as? ViewGroup)?.removeView(view)
                (view.context as android.content.MutableContextWrapper).baseContext = activity ?: context
                frame.addView(view, ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
                // How far the finger went one way; turning around starts again. Pages without much to scroll keep the controls.
                var way = 0
                val turn = 30 * context.resources.displayMetrics.density
                view.setOnScrollChangeListener { _, _, y, _, last ->
                    @Suppress("DEPRECATION") val end = (view.contentHeight * view.scale - view.height).toInt()
                    if (y <= turn / 2 || end < turn * 5) { way = 0; tell.value?.invoke(false) } else {
                        val step = y - last
                        way = if ((step < 0) == (way < 0)) way + step else step
                        if (way > turn) tell.value?.invoke(true) else if (way < -turn) tell.value?.invoke(false)
                    }
                }
            }
        }, modifier, onRelease = { frame -> if (view.parent === frame) { frame.removeView(view); page.left() } })
    }
}

/** What floats over a page. */
@Composable
private fun Modifier.floating(shape: Shape) = shadow(8.dp, shape, ambientColor = Color.Black.copy(alpha = 0.3f), spotColor = Color.Black.copy(alpha = 0.3f)).background(colors.secondarySystemGroupedBackground.copy(alpha = 0.97f), shape)
    .border(0.5.dp, colors.separator, shape).clip(shape)

private fun send(what: String, text: String = "") { Core.send("browser", "what" to what, "text" to text) }

/** The screen of a plug-in (App/iOS/PluginRunnerView.swift): its own page, its browser, or both. */
@Composable
fun Runner(runner: JSONObject) = Box(Modifier.fillMaxSize().pointerInput(Unit) {}.background(colors.systemBackground)) {
    val browser = Core.screens["browser"]
    val leave = { Core.send("exitPlugin", "downloads" to false); Unit }
    if (!runner.isNull("page") || runner.isOn("isEmpty")) {
        BackHandler(onBack = leave)
        Page(runner.getString("name"), leave, isLarge = false, leading = { BarButton("xmark", t("Stop Plug-in"), onClick = leave) }, actions = {
            val title = runner.text("browserTitle")
            if (title != null) BarButton("safari", title) { Core.send("showBrowser") }
            else BarButton("arrow.down.circle", t("Stop and View Downloads")) { Core.send("exitPlugin", "downloads" to true) }
        }, fill = if (runner.isOn("isEmpty")) null else ({ WebView(runner.getInt("page"), Modifier.weight(1f).fillMaxWidth().imePadding()) }),
            empty = if (runner.isOn("isEmpty")) ({ Nothing("puzzlepiece.extension", t("This plug-in has no interface")) }) else null) {}
    }
    if (browser != null) Browser(browser)
}

/** The browser of a plug-in: the page fills the screen, the controls float over its lower end, as in Safari. */
@Composable
private fun Browser(it: JSONObject) {
    var isEditing by remember { mutableStateOf(false) }
    var isSmall by remember { mutableStateOf(false) }
    var showsTabs by remember { mutableStateOf(false) }
    val page = if (it.isNull("page")) null else it.getInt("page")
    val failure = it.optJSONObject("failure")
    val warning = it.optJSONObject("warning")
    // Another page, or something to say about this one: all controls.
    LaunchedEffect(page, it.text("address"), failure != null, warning != null) { isSmall = false }

    BackHandler {
        when {
            isEditing -> isEditing = false
            warning != null -> send("warningBack")
            it.isOn("canGoBack") -> send("back")
            it.isOn("isPopup") -> send("closePopup")
            else -> send("leave")
        }
    }

    Box(Modifier.fillMaxSize().background(colors.systemBackground)) {
        val ime = WindowInsets.ime.asPaddingValues().calculateBottomPadding()
        val system = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
        val bar = if (isSmall) 0.dp else 58.dp + system
        Box(Modifier.fillMaxSize().statusBarsPadding().padding(bottom = if (isEditing) bar else maxOf(ime, bar))) {
            if (page != null) WebView(page, Modifier.fillMaxSize()) { down -> if (!isEditing) isSmall = down }
            else if (it.list("tabs").isEmpty()) Nothing("square.on.square", t("No Tabs")) { Prominent(t("Open New Tab")) { send("open") } }
            if (warning != null) Warning(warning)
        }
        if (isEditing) Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.2f)).clickable(remember { androidx.compose.foundation.interaction.MutableInteractionSource() }, null) { isEditing = false })
        Column(Modifier.align(Alignment.BottomCenter).widthIn(max = 560.dp).padding(horizontal = 12.dp).padding(bottom = maxOf(if (isEditing) ime else 0.dp, system) + 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally) {
            failure?.let { Failure(it) }
            val buttons = it.list("toolbar")
            if (!isEditing && buttons.isNotEmpty()) Row(Modifier.align(Alignment.End).floating(CircleShape)) { for (button in buttons) PlugInButton(button, buttons.size == 1 && !isSmall) }
            if (isEditing) Address(it.text("address").orEmpty()) { isEditing = false }
            else if (isSmall) Row(Modifier.floating(CircleShape).clickable(onClickLabel = t("Show Toolbar")) { isSmall = false }.padding(horizontal = 14.dp, vertical = 8.dp), Arrangement.spacedBy(5.dp), Alignment.CenterVertically) {
                Lock(it)
                Text(it.getString("host"), style = fonts.footnote, lines = 1)
            } else Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                History(it)
                Pill(it, Modifier.weight(1f)) { isEditing = true }
                if (!it.isOn("isSingle")) Box(Modifier.size(46.dp).floating(CircleShape).clickable(onClickLabel = t("New Tab")) { showsTabs = true }.semantics { contentDescription = "${it.list("tabs").size}" }, Alignment.Center) {
                    Box(Modifier.size(22.dp).border(1.8.dp, colors.label, RoundedCornerShape(6.dp)), Alignment.Center) { Text("${it.list("tabs").size}", style = fonts.caption2, weight = FontWeight.Bold) }
                }
            }
        }
        if (showsTabs) Tabs(it.list("tabs")) { showsTabs = false }
        it.optJSONObject("panel")?.let { panel ->
            val close = { send("closePanel") }
            Sheet(close) { Page(panel.getString("title"), close, isLarge = false, leading = { BarButton("xmark", t("Close"), onClick = close) }, fill = { WebView(if (panel.isNull("page")) null else panel.getInt("page"), Modifier.weight(1f).fillMaxWidth().imePadding()) }) {} }
        }
    }
    it.text("question")?.let { question ->
        Alert(t("Download"), question, { send("answer", "no") }) {
            cancel({ send("answer", "no") }) { Text(t("Cancel")) }
            default({ send("answer", "yes") }) { Text(t("Download")) }
        }
    }
}

@Composable
private fun Lock(it: JSONObject) {
    if (it.isOn("isUnsafe")) return Symbol("exclamationmark.triangle.fill", tint = tint("red"), says = t("Not Secure"), size = 13.dp)
    when (it.getString("security")) {
        "secure" -> Symbol("lock.fill", tint = colors.secondaryLabel, says = t("Secure connection"), size = 13.dp)
        "insecure" -> Symbol("exclamationmark.triangle", tint = tint("orange"), says = t("Not a secure connection"), size = 13.dp)
        "none" -> Symbol("magnifyingglass", tint = colors.secondaryLabel, size = 13.dp)
        else -> Symbol("globe", tint = colors.secondaryLabel, size = 13.dp)
    }
}

@Composable
private fun Tap(symbol: String, says: String, width: Dp = 42.dp, isEnabled: Boolean = true, onClick: () -> Unit) =
    Box(Modifier.size(width, 46.dp).clickable(isEnabled, onClick = onClick).semantics { contentDescription = says }, Alignment.Center) { Symbol(symbol, tint = if (isEnabled) colors.label else colors.tertiaryLabel, size = 20.dp) }

@Composable
private fun History(it: JSONObject) = Row(Modifier.floating(CircleShape).padding(horizontal = 3.dp)) {
    if (it.isOn("isPopup")) return@Row Tap("xmark", t("Close Pop-up")) { send("closePopup") }
    // Nothing to go back to: the way out of the browser. Its tabs stay.
    if (it.isOn("canGoBack")) Tap("chevron.backward", t("Back"), 38.dp) { send("back") } else Tap("xmark", it.getString("closeTitle"), 38.dp) { send("leave") }
    Tap("chevron.forward", t("Forward"), 38.dp, it.isOn("canGoForward")) { send("forward") }
}

/** The menu, the real host, which a page can't change, and reload. */
@Composable
private fun Pill(it: JSONObject, modifier: Modifier, edit: () -> Unit) = Box(modifier.height(46.dp).floating(CircleShape)) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        PageMenu(it)
        Column(Modifier.weight(1f).fillMaxHeight().clickable(!it.isOn("isSingle"), onClick = edit), Arrangement.Center, Alignment.CenterHorizontally) {
            Row(horizontalArrangement = Arrangement.spacedBy(5.dp), verticalAlignment = Alignment.CenterVertically) {
                if (!it.isOn("isUnsafe")) Lock(it)
                // Of a long host its end counts.
                if (it.isNull("address")) Text(it.getString("host"), style = fonts.subhead, color = colors.secondaryLabel, lines = 1)
                else CupertinoText(it.getString("host"), color = colors.label, maxLines = 1, overflow = TextOverflow.StartEllipsis, style = fonts.callout)
            }
            if (it.isOn("isUnsafe")) Row(horizontalArrangement = Arrangement.spacedBy(3.dp), verticalAlignment = Alignment.CenterVertically) {
                Symbol("exclamationmark.triangle.fill", tint = tint("red"), size = 10.dp)
                Text(t("Not Secure"), style = fonts.caption2, color = tint("red"), weight = FontWeight.SemiBold)
            }
        }
        if (it.isNull("address")) Spacer(Modifier.width(12.dp)) else if (it.isOn("isLoading")) Tap("xmark", t("Stop")) { send("reload") } else Tap("arrow.clockwise", t("Reload")) { send("reload") }
    }
    if (it.isOn("isLoading")) Box(Modifier.align(Alignment.BottomStart).fillMaxWidth(it.getDouble("progress").toFloat().coerceIn(0f, 1f)).height(2.5.dp).background(colors.accent))
}

/** At the start of the address, as in Safari. */
@Composable
private fun PageMenu(it: JSONObject) = Box {
    var isOpen by remember { mutableStateOf(false) }
    var showsScripts by remember { mutableStateOf(false) }
    val running = it.getInt("running")
    Tap("list.bullet.below.rectangle", t("Menu")) { showsScripts = false; isOpen = true }
    if (running > 0) Text("$running", Modifier.align(Alignment.TopEnd).padding(top = 5.dp).background(colors.accent, CircleShape).padding(horizontal = 4.5.dp, vertical = 1.dp), fonts.caption2, Color.White, weight = FontWeight.Bold)
    Menu(isOpen, { isOpen = false }) {
        for (section in it.list(if (showsScripts) "scripts" else "menu")) MenuSection(section.text("title")?.let { { Text(it) } }) {
            for (item in section.list("items")) {
                val id = item.text("id")
                // The ticks stay open, as one often wants several.
                MenuAction({
                    if (id == "scripts") showsScripts = true else {
                        if (id?.startsWith("script/") != true) isOpen = false
                        send("menu", id.orEmpty())
                    }
                }, enabled = id != null, contentColor = if (item.isOn("isDangerous")) tint("red") else colors.label, trailingIcon = item.text("symbol")?.let { { Symbol(it, size = 20.dp) } }) {
                    Column {
                        Text(item.getString("title"))
                        item.text("detail")?.let { detail -> Caption(detail) }
                    }
                }
            }
        }
    }
}

@Composable
private fun PlugInButton(it: JSONObject, hasRoom: Boolean) = Row(Modifier.clickable(it.isOn("isEnabled")) { send("toolbar", it.getString("id")) }.semantics { contentDescription = it.text("title") ?: it.getString("id") }
    .heightIn(min = 40.dp).padding(horizontal = 12.dp).animateContentSize(), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
    Symbol(it.getString("symbol"), tint = colors.accent, size = 19.dp)
    if (hasRoom) it.text("title")?.let { Text(it, style = fonts.footnote, lines = 1) }
    it.text("badge")?.let { Text(it, Modifier.background(colors.accent, CircleShape).padding(horizontal = 7.dp, vertical = 2.dp), fonts.caption1, Color.White, weight = FontWeight.Bold) }
}

@Composable
private fun Address(address: String, close: () -> Unit) = Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
    // The whole address is selected, so typing replaces it.
    var field by remember { mutableStateOf(TextFieldValue(address, TextRange(0, address.length))) }
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { focus.requestFocus() }
    Row(Modifier.weight(1f).height(46.dp).floating(CircleShape).padding(horizontal = 16.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
        Symbol("magnifyingglass", tint = colors.secondaryLabel, size = 15.dp)
        BasicTextField(field, { field = it }, Modifier.weight(1f).focusRequester(focus).semantics { contentDescription = t("Search or enter address") }, singleLine = true, textStyle = fonts.body.copy(color = colors.label), cursorBrush = SolidColor(colors.accent),
            keyboardOptions = KeyboardOptions(KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Go), keyboardActions = KeyboardActions(onGo = { send("go", field.text); close() })) { inner ->
            Box {
                if (field.text.isEmpty()) Text(t("Search or enter address"), color = colors.placeholderText, lines = 1)
                inner()
            }
        }
        if (field.text.isNotEmpty()) Symbol("xmark.circle.fill", Modifier.clickable { field = TextFieldValue("") }, colors.secondaryLabel, t("Clear"), 18.dp)
    }
    Box(Modifier.floating(CircleShape)) { Tap("xmark", t("Cancel"), 46.dp, onClick = close) }
}

/** Why a page did not open: the one before it stays (App/UI/PageFailureStrip.swift). */
@Composable
private fun Failure(it: JSONObject) = Row(Modifier.fillMaxWidth().floating(RoundedCornerShape(20.dp)).padding(horizontal = 16.dp, vertical = 10.dp), Arrangement.spacedBy(10.dp), Alignment.CenterVertically) {
    Symbol("wifi.exclamationmark", tint = tint("orange"))
    Column(Modifier.weight(1f), Arrangement.spacedBy(1.dp)) {
        Text(it.getString("title"), style = fonts.subhead, lines = 1, weight = FontWeight.SemiBold)
        Caption(it.getString("message"))
    }
    if (it.isOn("canRetry")) Text(t("Try Again"), Modifier.clickable { send("retry") }.padding(4.dp), fonts.subhead, colors.accent)
    Symbol("xmark", Modifier.clickable { send("closeFailure") }.padding(4.dp), colors.secondaryLabel, t("Close"))
}

/** App/UI/CertificateWarning.swift */
@Composable
private fun Warning(it: JSONObject) {
    var isExpanded by remember(it.getString("fingerprint") + it.getString("host")) { mutableStateOf(false) }
    Column(Modifier.fillMaxSize().background(colors.systemBackground).verticalScroll(rememberScrollState()).padding(24.dp).widthIn(max = 560.dp), Arrangement.spacedBy(16.dp)) {
        Symbol("exclamationmark.triangle.fill", tint = tint("red"), size = 44.dp)
        Text(t("Your Connection Isn't Private"), style = fonts.title2, weight = FontWeight.SemiBold)
        Text(t("Someone may be trying to steal your information from %@, such as passwords, messages or credit card numbers.").replace("%@", it.getString("host")))
        if (it.isOn("hasChanged")) Text(t("This certificate isn't the one you allowed before. If you haven't reset or updated this device, don't continue."), color = tint("red"), weight = FontWeight.Bold)
        Text(it.getString("explanation"), color = colors.secondaryLabel)
        CupertinoButton({ send("warningBack") }, Modifier.fillMaxWidth(), size = CupertinoButtonSize.Large) { Text(t("Go Back")) }
        CupertinoButton({ isExpanded = !isExpanded }, Modifier.fillMaxWidth(), colors = CupertinoButtonDefaults.borderlessButtonColors()) { Text(t(if (isExpanded) "Hide Details" else "Advanced")) }
        if (isExpanded) {
            Column(Modifier.fillMaxWidth().background(colors.secondarySystemBackground, RoundedCornerShape(12.dp)).padding(14.dp), Arrangement.spacedBy(8.dp)) {
                Detail(t("Certificate Name"), it.getString("name"))
                it.text("until")?.let { Detail(t("Valid Until"), it) }
                Detail("SHA-256", it.getString("fingerprint"))
            }
            if (it.isOn("canProceed")) {
                Caption(t("Continue only if you're sure this is the device you want to reach. The certificate is remembered for 7 days; if the site changes it, you'll be asked again."))
                CupertinoButton({ send("proceed") }, Modifier.fillMaxWidth(), colors = CupertinoButtonDefaults.borderlessButtonColors(contentColor = tint("red")), size = CupertinoButtonSize.Large) { Text(t("Continue to %@ (not secure)").replace("%@", it.getString("host"))) }
            } else Caption(it.text("refusal").orEmpty())
        }
    }
}

@Composable
private fun Detail(title: String, value: String) = Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
    Caption(title)
    androidx.compose.foundation.text.selection.SelectionContainer { Text(value, style = fonts.callout) }
}

/** All tabs as cards: tap to switch, x to close, + for a new one. */
@Composable
private fun Tabs(tabs: List<JSONObject>, close: () -> Unit) = Sheet(close) {
    Page(t("%lld Tabs").replace("%lld", "${tabs.size}"), close, isLarge = false, leading = { BarButton("plus", t("New Tab")) { send("open"); close() } }, actions = { BarText(t("Done"), isBold = true, onClick = close) }, fill = {
        LazyVerticalGrid(GridCells.Adaptive(150.dp), Modifier.weight(1f), contentPadding = PaddingValues(16.dp), horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            items(tabs, { it.getString("id") }) { tab ->
                val picture = remember { if (tab.isNull("page")) null else Web.page(tab.getInt("page"))?.picture() }
                Column(Modifier.clickable { send("tab", tab.getString("id")); close() }, Arrangement.spacedBy(4.dp)) {
                    Box(Modifier.fillMaxWidth().height(180.dp).clip(RoundedCornerShape(10.dp)).background(colors.secondarySystemGroupedBackground).border(if (tab.isOn("isActive")) 3.dp else 0.dp, if (tab.isOn("isActive")) colors.accent else Color.Transparent, RoundedCornerShape(10.dp))) {
                        if (picture != null) Image(picture.asImageBitmap(), null, Modifier.fillMaxSize(), Alignment.TopCenter, ContentScale.Crop) else Symbol("globe", Modifier.align(Alignment.Center), colors.tertiaryLabel, size = 34.dp)
                        Symbol("xmark.circle.fill", Modifier.align(Alignment.TopEnd).clickable { send("closeTab", tab.getString("id")) }.padding(6.dp), colors.secondaryLabel, t("Close"), 34.dp)
                    }
                    Caption(tab.getString("title"), lines = 1)
                }
            }
        }
    }) {}
}

/** The menu of a link in a page, where the finger is. */
@Composable
fun LinkMenus() {
    val menu = Web.menu ?: return
    val close = { Web.menu = null }
    val at = with(LocalDensity.current) { DpOffset(menu.x.toDp(), menu.y.toDp()) }
    Box(Modifier.offset(at.x.coerceAtLeast(0.dp), at.y.coerceAtLeast(0.dp)).statusBarsPadding()) {
        Menu(true, close) {
            MenuSection({ Text(menu.link, lines = 2) }) { menu.items.forEachIndexed { index, (title, symbol) -> Entry(title, symbol, close) { Core.send("web/chosen", "page" to menu.page, "index" to index) } } }
        }
    }
}

/** A film that fills the screen. */
@Composable
fun Fullscreen() {
    val (film, leave) = Web.fullscreen ?: return
    BackHandler { leave() }
    val activity = LocalActivity.current
    DisposableEffect(film) {
        val bars = activity?.window?.let { androidx.core.view.WindowCompat.getInsetsController(it, it.decorView) }
        bars?.systemBarsBehavior = androidx.core.view.WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        bars?.hide(androidx.core.view.WindowInsetsCompat.Type.systemBars())
        onDispose { bars?.show(androidx.core.view.WindowInsetsCompat.Type.systemBars()) }
    }
    AndroidView({ FrameLayout(it).apply { (film.parent as? ViewGroup)?.removeView(film); addView(film) } }, Modifier.fillMaxSize().background(Color.Black), onRelease = { it.removeAllViews() })
}
