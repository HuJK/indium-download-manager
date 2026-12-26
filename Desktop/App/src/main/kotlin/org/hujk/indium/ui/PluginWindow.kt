package org.hujk.indium.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.hoverable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsHoveredAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isAltPressed
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import dev.nucleusframework.application.NucleusApplicationScope
import dev.nucleusframework.macoscompose.components.AlertDialog
import dev.nucleusframework.macoscompose.components.Scaffold
import dev.nucleusframework.macoscompose.components.SegmentedControl
import dev.nucleusframework.macoscompose.components.TitleBar
import dev.nucleusframework.macoscompose.components.TitleBarButtonGroup
import dev.nucleusframework.macoscompose.components.TitleBarGroupButton
import dev.nucleusframework.macoscompose.window.MacosDecoratedWindow
import org.hujk.indium.BrowserScreen
import org.hujk.indium.Core
import org.hujk.indium.PluginWindowScreen
import org.hujk.indium.icon
import org.hujk.indium.rememberKept
import org.hujk.indium.t

/** The window of one running plug-in: its own page, its browser, or both. Closing it ends the plug-in; its tasks go on. */
@Composable
fun NucleusApplicationScope.PluginWindow(window: PluginWindowScreen) {
    fun send(name: String, vararg values: Pair<String, Any?>) = Core.send(name, "window" to window.id, *values)
    val keys = remember { Keys() }
    // The keys every browser has.
    fun onKey(event: KeyEvent): Boolean {
        if (keys.onKey(event)) return true
        val browser = window.browser?.takeIf { window.showsBrowser } ?: return false
        if (event.type != KeyEventType.KeyDown) return false
        when {
            event.isAltPressed && event.key == Key.DirectionLeft -> send("goBack")
            event.isAltPressed && event.key == Key.DirectionRight -> send("goForward")
            event.key == Key.F5 || event.isCtrlPressed && event.key == Key.R -> send("reload")
            browser.isSingle || !event.isCtrlPressed -> return false
            event.key == Key.T -> send("newTab")
            event.key == Key.W -> browser.active?.let { send("closeTab", "tab" to it) }
            event.key == Key.Tab && browser.tabs.size > 1 -> {
                val i = browser.tabs.indexOfFirst { it.id == browser.active } + (if (event.isShiftPressed) -1 else 1)
                send("activate", "tab" to browser.tabs[(i + browser.tabs.size) % browser.tabs.size].id)
            }
            else -> return false
        }
        return true
    }
    MacosDecoratedWindow({ send("closePlugin") }, rememberKept("plugin", DpSize(1100.dp, 760.dp)), title = window.title, icon = icon,
        minimumSize = DpSize(560.dp, 400.dp), onKeyEvent = ::onKey) {
        IndiumTheme(keys) { PluginScreen(window) }
    }
}

@Composable
fun PluginScreen(window: PluginWindowScreen) = CompositionLocalProvider(LocalCovers provides remember { Covers() }) { Box(Modifier.fillMaxSize()) {
    fun send(name: String, vararg values: Pair<String, Any?>) = Core.send(name, "window" to window.id, *values)
    val isFront = inFront
    LaunchedEffect(isFront) { Core.send("front", "window" to "plugin/${window.id}", "on" to isFront) }

    val browser = window.browser?.takeIf { window.showsBrowser }
    Scaffold(titleBar = {
        TitleBar(showBottomBorder = true, navigationActions = {
            Row(Modifier.padding(start = 6.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
                window.names?.let { names -> SegmentedControl(names, if (window.showsBrowser) 1 else 0, { send("showsBrowser", "on" to (it == 1)) }) }
                if (browser == null) { if (window.names == null) Text(window.title, style = Fonts.title, lines = 1) } else TitleBarButtonGroup {
                    if (browser.isPopup) Tool("xmark", t("Close Pop-up")) { send("closePopup") }
                    Tool("chevron.backward", t("Back"), browser.canGoBack) { send("goBack") }
                    Tool("chevron.forward", t("Forward"), browser.canGoForward) { send("goForward") }
                }
            }
        }, title = { if (browser != null) Address(browser, ::send) }, actions = { if (browser != null) BrowserTools(browser, ::send) })
    }) { edges ->
        Column(Modifier.padding(edges).fillMaxSize()) {
            if (browser != null) {
                if (browser.tabs.size > 1 && !browser.isSingle) Tabs(browser, ::send)
                browser.failure?.let { Failure(it, ::send) }
                Row(Modifier.fillMaxSize()) {
                    Box(Modifier.weight(1f).fillMaxHeight()) {
                        when {
                            browser.warning != null -> Warning(browser.warning, ::send)
                            browser.view != null -> WebPage(browser.view)
                            browser.tabs.isEmpty() -> Column(Modifier.fillMaxSize(), Arrangement.Center, Alignment.CenterHorizontally) {
                                Symbol("square.on.square", size = 44.dp, tint = Colors.third)
                                Gap(10.dp)
                                Text(t("No Tabs"), style = Fonts.title, color = Colors.second)
                                Gap(12.dp)
                                PushButton(t("Open New Tab"), isMain = true) { send("newTab") }
                            }
                        }
                    }
                    browser.panel?.let {
                        Box(Modifier.width(1.dp).fillMaxHeight().background(Colors.line))
                        Box(Modifier.width(340.dp).fillMaxHeight()) { WebPage(it) }
                    }
                }
            } else if (window.page != null) WebPage(window.page) else Nothing(t("This plug-in has no interface"), "puzzlepiece.extension")
        }
    }

    Banner(window.banner, window.bannerTappable) { send("tapBanner") }
    FormSheets("plugin/${window.id}")
    browser?.confirmation?.let {
        CoversPages()
        AlertDialog(true, { send("confirm", "on" to false) }, t("Download"), it, confirmText = t("Download"), cancelText = t("Cancel"), onConfirm = { send("confirm", "on" to true) }, onCancel = { send("confirm", "on" to false) })
    }
    Core.question?.takeIf { it.window == window.id }?.let { Question(it) }
} }

private typealias Send = (String, Array<out Pair<String, Any?>>) -> Unit
private operator fun Send.invoke(name: String, vararg values: Pair<String, Any?>) = invoke(name, values)

@Composable
private fun Tool(symbol: String, says: String, enabled: Boolean = true, onClick: () -> Unit) =
    TitleBarGroupButton(onClick, enabled = enabled, iconScale = 1f, circularHighlight = true) { Symbol(symbol, size = 17.dp, says = says) }

@Composable
private fun BrowserTools(browser: BrowserScreen, send: Send) = TitleBarButtonGroup {
    for (tool in browser.tools) Box {
        TitleBarGroupButton({ send("tool", "tool" to tool.id) }, enabled = tool.enabled, iconScale = 1f, circularHighlight = true) {
            Symbol(tool.symbol, size = 17.dp, says = tool.title, tint = if (tool.isOn) Colors.accent else Colors.text)
        }
        tool.badge?.let {
            Box(Modifier.align(Alignment.TopEnd).offset(4.dp, (-2).dp).clip(CircleShape).background(Colors.accent).padding(horizontal = 5.dp, vertical = 1.dp)) { Text(it, style = Fonts.captionStrong, color = Color.White, lines = 1) }
        }
    }
    browser.scripts?.let { scripts ->
        MenuOpener({
            if (scripts.isEmpty()) listOf(MenuEntry(t(if (browser.hasScripts) "No scripts for this page" else "No scripts that this browser accepts are installed"), enabled = false) {})
            else scripts.map { MenuEntry(it.name, isOn = it.isOn) { send("script", "script" to it.id, "on" to !it.isOn) } }
        }) { open -> Tool("curlybraces", t("Userscripts"), onClick = open) }
    }
    if (!browser.isSingle) Tool("plus", t("New Tab")) { send("newTab") }
    Tool("arrow.down.circle", t("Download List")) { send("showDownloads") }
}

/** Where the page is from: the real host, which a page cannot change. */
@Composable
private fun Address(browser: BrowserScreen, send: Send) {
    var text by remember { mutableStateOf<String?>(null) }
    val accent = Colors.accent
    Row(Modifier.widthIn(min = 220.dp, max = 640.dp).fillMaxWidth().height(28.dp).clip(RoundedCornerShape(14.dp)).background(Colors.button)
        .drawBehind { browser.progress?.let { drawRect(accent, Offset(0f, size.height - 2.dp.toPx()), Size(size.width * it.toFloat(), 2.dp.toPx())) } }
        .clickable(remember { MutableInteractionSource() }, null, enabled = !browser.isSingle && text == null) { text = browser.address }
        .padding(horizontal = 10.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
        val written = text
        if (written != null) {
            val focus = remember { FocusRequester() }
            var wasFocused by remember { mutableStateOf(false) }
            LaunchedEffect(Unit) { focus.requestFocus() }
            OnEscape { text = null }
            Field(written, t("Search or enter address"), Modifier.weight(1f).onFocusChanged { if (it.isFocused) wasFocused = true else if (wasFocused) text = null }, t("Search or enter address"), focus = focus,
                onEnter = { send("goTo", "address" to text.orEmpty()); text = null }) { text = it }
        } else {
            Security(browser, send)
            Text(browser.host ?: t("Search or enter address"), Modifier.weight(1f), color = if (browser.host == null) Colors.second else Colors.text, lines = 1, align = androidx.compose.ui.text.style.TextAlign.Center)
            if (browser.host != null) {
                if (browser.progress != null) SymbolButton("xmark", t("Stop"), size = 13.dp) { send("stop") } else SymbolButton("arrow.clockwise", t("Reload"), size = 13.dp) { send("reload") }
            }
        }
    }
}

@Composable
private fun Security(browser: BrowserScreen, send: Send) = when (browser.security) {
    "unsafe" -> MenuOpener({
        // The way back, as long as the certificate is accepted.
        if (browser.warning != null) emptyList() else listOf(MenuEntry(t("You allowed this site's certificate, which is why it connects."), enabled = false) {}, MenuEntry(t("Stop Allowing"), isBad = true) { send("distrust") })
    }) { open ->
        Row(Modifier.clickable(enabled = browser.warning == null, onClick = open), Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
            Symbol("exclamationmark.triangle.fill", size = 14.dp, tint = Colors.red)
            Text(t("Not Secure"), color = Colors.red, lines = 1)
        }
    }
    "secure" -> Symbol("lock.fill", size = 13.dp, tint = Colors.second, says = t("Secure connection"))
    "plain" -> Symbol("exclamationmark.triangle", size = 14.dp, tint = Colors.orange, says = t("Not a secure connection"))
    "none" -> Symbol("magnifyingglass", size = 14.dp, tint = Colors.second)
    else -> Symbol("globe", size = 14.dp, tint = Colors.second)
}

/** The open tabs, side by side. */
@Composable
private fun Tabs(browser: BrowserScreen, send: Send) = Row(Modifier.fillMaxWidth().height(30.dp).background(Colors.button).lineBelow(), Arrangement.spacedBy(1.dp)) {
    for (tab in browser.tabs) key(tab.id) {
        val source = remember { MutableInteractionSource() }
        val isHovered by source.collectIsHoveredAsState()
        val isActive = tab.id == browser.active
        // The one in front is part of the page under it.
        Box(Modifier.weight(1f).fillMaxHeight().background(if (isActive) Colors.page else if (isHovered) Colors.button else Color.Transparent).hoverable(source).clickable(source, null) { send("activate", "tab" to tab.id) }, Alignment.Center) {
            Text(tab.title, Modifier.padding(horizontal = 26.dp), color = if (isActive) Colors.text else Colors.second, lines = 1)
            if (isHovered || isActive) SymbolButton("xmark", t("Close Tab %@", tab.title), Modifier.align(Alignment.CenterStart).padding(start = 4.dp), size = 10.dp) { send("closeTab", "tab" to tab.id) }
        }
    }
}

/** A page that did not load; the one before is still there. */
@Composable
private fun Failure(failure: BrowserScreen.Failure, send: Send) = Row(Modifier.fillMaxWidth().background(Colors.orange.copy(alpha = 0.12f)).lineBelow().padding(horizontal = 12.dp, vertical = 7.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
    Symbol("exclamationmark.triangle.fill", size = 15.dp, tint = Colors.orange)
    Column(Modifier.weight(1f)) {
        Text(failure.message, lines = 2)
        if (failure.host.isNotEmpty()) Caption(failure.host, lines = 1)
    }
    if (failure.canRetry) PushButton(t("Try Again")) { send("closeFailure", "retry" to true) }
    SymbolButton("xmark", t("Close"), size = 12.dp) { send("closeFailure") }
}

/** Instead of a page whose certificate the computer does not trust. */
@Composable
private fun Warning(warning: BrowserScreen.Warning, send: Send) = key(warning.host + warning.fingerprint) {
    var showsMore by remember { mutableStateOf(false) }
    Scrolling(Modifier.fillMaxSize().background(Colors.page)) {
        Box(Modifier.fillMaxWidth(), Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 560.dp).padding(24.dp), Arrangement.spacedBy(14.dp)) {
                Symbol("exclamationmark.triangle.fill", size = 44.dp, tint = Colors.red)
                Text(t("Your Connection Isn't Private"), style = Fonts.title)
                Text(t("Someone may be trying to steal your information from %@, such as passwords, messages or credit card numbers.", warning.host))
                if (warning.changed) Text(t("This certificate isn't the one you allowed before. If you haven't reset or updated this device, don't continue."), style = Fonts.strong, color = Colors.red)
                Text(warning.explanation, color = Colors.second)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    PushButton(t("Go Back"), isMain = true) { send("closeWarning") }
                    PushButton(t(if (showsMore) "Hide Details" else "Advanced")) { showsMore = !showsMore }
                }
                if (showsMore) {
                    Group(rows = buildList {
                        for (fact in warning.facts) add { FormRow(fact.title) { Text(fact.value, color = Colors.second) } }
                        add {
                            Column(Modifier.padding(10.dp), Arrangement.spacedBy(4.dp)) {
                                Text(t("SHA-256 Fingerprint"))
                                Text(warning.fingerprint, style = Fonts.mono, color = Colors.second)
                            }
                        }
                    })
                    if (warning.canProceed) {
                        Caption(t("Continue only if you're sure this is the device you want to reach. The certificate is remembered for 7 days; if the site changes it, you'll be asked again."))
                        PushButton(t("Continue to %@ (not secure)", warning.host), isBad = true) { send("closeWarning", "go" to true) }
                    } else Caption(t(if (warning.isRevoked) "The certificate has been revoked, so you can't continue." else "This site requires a secure connection, so you can't continue."))
                }
            }
        }
    }
}
