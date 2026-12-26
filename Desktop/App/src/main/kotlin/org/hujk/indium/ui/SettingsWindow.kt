package org.hujk.indium.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import dev.nucleusframework.macoscompose.components.LocalWindowDragAreaModifier
import dev.nucleusframework.macoscompose.components.Scaffold
import dev.nucleusframework.macoscompose.components.TitleBar
import dev.nucleusframework.macoscompose.components.VerticalScrollbar
import dev.nucleusframework.macoscompose.components.ColumnWidth
import dev.nucleusframework.macoscompose.components.rememberScrollbarState
import dev.nucleusframework.macoscompose.theme.LocalSidebarWidth
import org.hujk.indium.Core
import org.hujk.indium.SettingsScreen
import org.hujk.indium.t

/** The settings: what can be set on the left, with every plug-in that has settings; the page of it on the right. */
@Composable
fun SettingsWindow(settings: SettingsScreen) = Box(Modifier.fillMaxSize()) {
    val isFront = inFront
    LaunchedEffect(isFront) { Core.send("front", "window" to "settings", "on" to isFront) }
    val pages = Core.places?.settings.orEmpty()
    val form = Core.pages[pages.lastOrNull()]
    Scaffold(sidebarWidth = ColumnWidth.Fixed(200.dp), sidebar = {
        Box(Modifier.width(LocalSidebarWidth.current).fillMaxHeight().then(LocalWindowDragAreaModifier.current).padding(8.dp)) {
            val shape = RoundedCornerShape(18.dp)
            Column(Modifier.fillMaxSize().shadow(6.dp, shape, ambientColor = Color.Black.copy(alpha = 0.2f), spotColor = Color.Black.copy(alpha = 0.15f)).background(Colors.page, shape)
                .background(if (Colors.dark) Color.White.copy(alpha = 0.06f) else Color.Black.copy(alpha = 0.045f), shape).border(0.5.dp, Colors.line, shape)) {
                Scrolling(Modifier.fillMaxSize()) {
                    Gap(12.dp)
                    for (page in settings.pages) SideRow(page.title, page.symbol, 0, settings.page == page.id) { Core.send("settingsPage", "page" to page.id) }
                    if (settings.plugins.isNotEmpty()) Text(t("Plug-ins"), Modifier.padding(start = 18.dp, top = 14.dp, bottom = 5.dp), Fonts.captionStrong, Colors.second)
                    for (page in settings.plugins) SideRow(page.title, null, 0, settings.page == page.id) { Core.send("settingsPage", "page" to page.id) }
                    Gap(12.dp)
                }
            }
        }
    }, titleBar = {
        TitleBar(showBottomBorder = true, navigationActions = { FormTitle(pages) }, actions = { if (form != null) FormTools(pages.last(), form) })
    }) { edges -> Box(Modifier.padding(edges).fillMaxSize()) { if (form != null) FormContent(pages.last(), form) } }
    FormSheets("settings")
}
