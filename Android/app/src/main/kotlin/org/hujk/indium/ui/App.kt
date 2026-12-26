@file:OptIn(ExperimentalCupertinoApi::class)

package org.hujk.indium.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.dp
import com.kyant.backdrop.backdrops.*
import org.hujk.indium.Core
import org.hujk.indium.t
import org.json.JSONObject
import zone.ien.hig.*

/** The one window: three pages, and what lies over them (App/iOS/RootView.swift). */
@Composable
fun App(question: JSONObject?, answer: (Int?) -> Unit, pickFile: () -> Unit) = IndiumTheme {
    val home = Core.screens["home"] ?: return@IndiumTheme
    val places = Core.screens["places"] ?: return@IndiumTheme
    val task = Core.screens["task"]
    val tab = home.getString("tab")
    val tabs = listOf(Triple("downloads", "arrow.down.circle", "Downloads"), Triple("plugins", "puzzlepiece.extension", "Plug-ins"), Triple("settings", "gearshape", "Settings"))
    val isOnTask = tab == "downloads" && task != null
    val backdrop = rememberLayerBackdrop()
    val chosen = rememberUpdatedState(tabs.indexOfFirst { it.first == tab })
    val chosenTab = remember { { chosen.value } }
    var barHeight by remember { mutableIntStateOf(0) }

    val pages = places.strings(if (tab == "plugins") "plugins" else "settings")

    // The last one that is on goes first.
    BackHandler(tab != "downloads") { Core.send("tab", "tab" to "downloads") }
    BackHandler(isOnTask) { Core.send("back") }

    // A plug-in's screen covers all of it: nobody touches or reads what is behind.
    val behind = if (Core.screens["runner"] != null) Modifier.clearAndSetSemantics {} else Modifier

    // The bar leaves room for the line that stands for Home, but not for three buttons.
    val buttons = (WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding() - 24.dp).coerceAtLeast(0.dp)
    Box(Modifier.fillMaxSize().background(colors.systemBackground)) {
        if (isWide) Box(Modifier.fillMaxSize().then(behind)) { Wide(home, places, task, pickFile) } else CompositionLocalProvider(LocalBottomBar provides with(LocalDensity.current) { barHeight.toDp() }) {
            Box(Modifier.fillMaxSize().layerBackdrop(backdrop).then(behind).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal))) {
                when {
                    isOnTask -> TaskPage(task!!)
                    tab == "downloads" -> DownloadsPage(home, pickFile)
                    // The first one is the tab itself.
                    pages.isNotEmpty() -> pages.last().let { page -> key(page) { FormPage(page, if (pages.size == 1) null else ({ Core.send("closePage", "page" to page) })) } }
                }
            }
        }
        if (!isWide) TabBar(Modifier.align(Alignment.BottomCenter).then(behind).onSizeChanged { barHeight = it.height }.padding(bottom = buttons), backdrop, chosenTab, tabs.size, { Core.send("tab", "tab" to tabs[it].first) }) {
            for ((name, symbol, title) in tabs) CupertinoNavigationBarItem({ Core.send("tab", "tab" to name) }, icon = { Symbol(symbol) }, label = { Text(t(title)) })
        }
        Core.screens["runner"]?.let { Runner(it) }
        for (window in places.list("sheets")) key(window.strings("pages").first()) { FormWindow(window) }
        places.optJSONObject("newTask")?.let { key(it.strings("pages").first()) { FormWindow(it) } }
        for (window in places.list("above")) key(window.strings("pages").first()) { FormWindow(window) }
        LinkMenus()
        home.text("banner")?.let { banner ->
            Box(Modifier.align(Alignment.BottomCenter).padding(start = 16.dp, end = 16.dp, bottom = if (Core.screens["browser"] != null) 118.dp else if (isWide) 24.dp else 104.dp + buttons).shadow(8.dp, CircleShape).background(colors.secondarySystemGroupedBackground, CircleShape)
                .clickable(home.isOn("bannerTappable")) { Core.send("tapBanner") }.padding(horizontal = 16.dp, vertical = 10.dp)) { Text(banner, style = fonts.callout) }
        }
    }

    Fullscreen()

    home.optJSONObject("notice")?.let { notice ->
        val close = { Core.send("closeNotice", "act" to false); Unit }
        Alert(notice.getString("title"), notice.getString("text"), close) {
            notice.text("action")?.let { default({ Core.send("closeNotice", "act" to true) }) { Text(it) } }
            cancel(close) { Text(t("OK")) }
        }
    }
    question?.let { asked ->
        Alert(asked.text("title") ?: asked.getString("message"), asked.getString("message").takeIf { asked.text("title") != null }, { answer(null) }) {
            asked.strings("buttons").forEachIndexed { index, name -> default({ answer(index) }) { Text(name) } }
        }
    }
}

/** Room for pages beside each other: a tablet, unless its window is small. No phone on its side. */
val isWide: Boolean @Composable get() = LocalConfiguration.current.let { it.screenWidthDp >= 600 && it.screenHeightDp >= 480 }

/** Brings the sidebar back; null while it is there, and where there is none. */
val LocalSidebar = compositionLocalOf<(() -> Unit)?> { null }

/** The same pages with more room (App/iOS/WideView.swift). */
@Composable
private fun Wide(home: JSONObject, places: JSONObject, task: JSONObject?, pickFile: () -> Unit) {
    val tab = home.getString("tab")
    // The page has two columns itself, and there is no room for a third: the sidebar goes, and comes over the page when it is called.
    val isTight = LocalConfiguration.current.screenWidthDp < 1000 && (tab == "settings" || tab == "downloads" && task != null)
    var isHidden by remember(isTight) { mutableStateOf(isTight) }
    val pages = places.strings(if (tab == "plugins") "plugins" else "settings")
    @Composable
    fun page(id: String, isFirst: Boolean) = key(id) { FormPage(id, if (isFirst) null else ({ Core.send("closePage", "page" to id) })) }
    CompositionLocalProvider(LocalBottomBar provides WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()) {
        Row(Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal))) {
            if (!isHidden && !isTight) {
                Sidebar(home, { isHidden = true })
                VerticalLine()
            }
            CompositionLocalProvider(LocalSidebar provides if (isHidden) ({ isHidden = false }) else null) {
                when (tab) {
                    "downloads" -> {
                        Box(Modifier.weight(1f)) { DownloadsPage(home, pickFile, isNarrowed = true) }
                        if (task != null) {
                            VerticalLine()
                            Box(Modifier.width(360.dp)) { CompositionLocalProvider(LocalSidebar provides null) { TaskPage(task) } }
                        }
                    }
                    "plugins" -> Box(Modifier.weight(1f)) { pages.lastOrNull()?.let { page(it, pages.size == 1) } }
                    else -> {
                        Box(Modifier.width(300.dp)) { pages.firstOrNull()?.let { page(it, true) } }
                        VerticalLine()
                        Box(Modifier.weight(1f).fillMaxHeight().background(colors.systemGroupedBackground)) {
                            CompositionLocalProvider(LocalSidebar provides null) { if (pages.size > 1) page(pages.last(), pages.size == 2) }
                        }
                    }
                }
            }
        }
        if (!isHidden && isTight) {
            Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.2f)).pointerInput(Unit) { detectTapGestures { isHidden = true } })
            Sidebar(home) { isHidden = true }
        }
    }
}

@Composable
private fun VerticalLine() = Box(Modifier.fillMaxHeight().width(0.5.dp).background(colors.separator))

@Composable
private fun Sidebar(home: JSONObject, hide: () -> Unit) = Column(Modifier.width(240.dp).fillMaxHeight().background(colors.systemGroupedBackground).pointerInput(Unit) {}.statusBarsPadding().padding(horizontal = 12.dp)) {
    val tab = home.getString("tab")
    @Composable
    fun entry(title: String, symbol: String, isOpen: Boolean, count: Int = 0, open: () -> Unit) =
        Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(if (isOpen) colors.secondarySystemFill else Color.Transparent).selectable(isOpen, onClick = open).heightIn(min = 44.dp).padding(horizontal = 12.dp),
            Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
            Symbol(symbol, tint = colors.accent, size = 21.dp)
            Text(title, Modifier.weight(1f), lines = 1)
            if (count > 0) Text("$count", color = colors.secondaryLabel)
        }
    Row(Modifier.fillMaxWidth().padding(vertical = 4.dp), Arrangement.End) { BarButton("sidebar.leading", t("Sidebar"), onClick = hide) }
    Text(t("Downloads"), Modifier.padding(12.dp), fonts.headline)
    for (filter in home.list("filters")) entry(filter.getString("title"), filter.getString("symbol"), tab == "downloads" && home.getString("filter") == filter.getString("id"), filter.getInt("count")) { Core.send("filter", "filter" to filter.getString("id")) }
    Spacer(Modifier.height(16.dp))
    entry(t("Plug-ins"), "puzzlepiece.extension", tab == "plugins") { Core.send("tab", "tab" to "plugins") }
    entry(t("Settings"), "gearshape", tab == "settings") { Core.send("tab", "tab" to "settings") }
}
