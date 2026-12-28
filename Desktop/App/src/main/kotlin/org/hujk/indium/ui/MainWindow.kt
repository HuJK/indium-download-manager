package org.hujk.indium.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.draganddrop.dragAndDropTarget
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.draganddrop.DragAndDropEvent
import androidx.compose.ui.draganddrop.DragAndDropTarget
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import dev.nucleusframework.macoscompose.components.AlertDialog
import dev.nucleusframework.macoscompose.components.AlertType
import dev.nucleusframework.macoscompose.components.ColumnVisibility
import dev.nucleusframework.macoscompose.components.ColumnWidth
import dev.nucleusframework.macoscompose.components.LocalWindowDragAreaModifier
import dev.nucleusframework.macoscompose.components.Scaffold
import dev.nucleusframework.macoscompose.components.TitleBar
import dev.nucleusframework.macoscompose.components.TitleBarButtonGroup
import dev.nucleusframework.macoscompose.components.TitleBarGroupButton
import dev.nucleusframework.macoscompose.theme.GlassMaterialSize
import dev.nucleusframework.macoscompose.theme.LocalSidebarHide
import dev.nucleusframework.macoscompose.theme.LocalSidebarWidth
import dev.nucleusframework.macoscompose.theme.macosGlassMaterial
import java.awt.datatransfer.DataFlavor
import java.awt.dnd.DropTargetDropEvent
import org.hujk.indium.Core
import org.hujk.indium.HomeScreen
import org.hujk.indium.QuestionScreen
import org.hujk.indium.t

/** The downloads, and the plug-ins: what there is on the left, the list in the middle, what there is to know of the picked task on
 *  the right. */
@Composable
fun MainWindow(home: HomeScreen) = Box(Modifier.fillMaxSize().opensDropped()) {
    var columns by remember { mutableStateOf(ColumnVisibility.All) }
    val isFront = inFront
    LaunchedEffect(isFront) { Core.send("front", "window" to "main", "on" to isFront) }
    val title = home.filters.firstOrNull { it.id == home.page }?.title.orEmpty()
    val plugins = Core.places?.plugins.orEmpty()
    val form = Core.pages[plugins.lastOrNull()]
    Scaffold(
        columnVisibility = columns, onColumnVisibilityChange = { columns = it },
        sidebar = { SideList(home) }, sidebarWidth = ColumnWidth.Flexible(180.dp, 222.dp, 290.dp),
        // Only beside a picked task: there is nothing to say of none, or of many.
        inspector = { Core.details?.let { Details(it) } }, inspectorVisible = home.tasks != null && Core.details != null, inspectorWidth = ColumnWidth.Flexible(280.dp, 330.dp, 480.dp),
        titleBar = {
            TitleBar(showBottomBorder = true, navigationActions = {
                if (home.tasks == null) FormTitle(plugins) else Column(Modifier.padding(start = 6.dp)) {
                    Text(title, style = Fonts.title, lines = 1)
                    home.rate?.let { Caption(it, lines = 1) }
                }
            }, actions = { if (home.tasks != null) Tools(home) else if (form != null) FormTools(plugins.last(), form) })
        },
    ) { edges ->
        Box(Modifier.padding(edges)) { if (home.tasks != null) TaskTable(home.tasks, home.picked) else if (form != null) FormContent(plugins.last(), form) }
    }

    Banner(home.banner, home.bannerTappable) { Core.send("tapBanner") }
    FormSheets("main")
    home.notice?.let { notice ->
        AlertDialog(true, { Core.send("closeNotice") }, notice.title, notice.text, AlertType.Warning, confirmText = notice.action ?: t("OK"),
            cancelText = notice.action?.let { t("Cancel") }, onConfirm = { Core.send("closeNotice", "act" to (notice.action != null)) })
    }
    home.deletion?.let { deletion ->
        AlertDialog(true, { Core.send("deletion") }, deletion.title, "", AlertType.Warning, confirmText = t("Cancel"), cancelText = null, destructiveText = deletion.button,
            onConfirm = { Core.send("deletion") }, onDestructive = { Core.send("deletion", "go" to true) })
    }
    Core.question?.takeIf { it.window == null }?.let { Question(it) }
}

@Composable
fun Question(question: QuestionScreen) {
    CoversPages()
    val no = question.buttons.indexOfFirst { !it.isYes }
    val yes = question.buttons.indexOfFirst { it.isYes }.coerceAtLeast(0)
    AlertDialog(true, { Core.send("answer", "id" to question.id) }, question.title ?: question.message, if (question.title == null) "" else question.message,
        confirmText = question.buttons[yes].text, cancelText = question.buttons.getOrNull(no)?.text,
        onConfirm = { Core.send("answer", "id" to question.id, "button" to yes) }, onCancel = { Core.send("answer", "id" to question.id, "button" to no) })
}

/** Files that are dropped on the window are opened. */
@OptIn(ExperimentalComposeUiApi::class)
@Composable
private fun Modifier.opensDropped(): Modifier {
    val target = remember {
        object : DragAndDropTarget {
            override fun onDrop(event: DragAndDropEvent): Boolean {
                val brought = (event.nativeEvent as? DropTargetDropEvent)?.transferable?.takeIf { it.isDataFlavorSupported(DataFlavor.javaFileListFlavor) }
                val files = (brought?.getTransferData(DataFlavor.javaFileListFlavor) as? List<*>).orEmpty().map { it.toString() }
                if (files.isNotEmpty()) Core.send("open", "what" to files)
                return files.isNotEmpty()
            }
        }
    }
    return dragAndDropTarget({ true }, target)
}

/** What there is. The kit's sidebar has no numbers beside its rows. */
@Composable
private fun SideList(home: HomeScreen) = Box(Modifier.width(LocalSidebarWidth.current).fillMaxHeight().then(LocalWindowDragAreaModifier.current).padding(8.dp)) {
    val shape = RoundedCornerShape(18.dp)
    Column(Modifier.fillMaxSize().shadow(6.dp, shape, ambientColor = Color.Black.copy(alpha = 0.2f), spotColor = Color.Black.copy(alpha = 0.15f)).background(Colors.page, shape)
        .macosGlassMaterial(shape, GlassMaterialSize.Large, shadow = false).background(if (Colors.dark) Color.Transparent else Color.Black.copy(alpha = 0.035f)).border(0.5.dp, Colors.line, shape)) {
        Row(Modifier.fillMaxWidth().height(44.dp).padding(end = 6.dp), Arrangement.End, Alignment.CenterVertically) {
            LocalSidebarHide.current?.let { SymbolButton("sidebar.leading", t("Hide Sidebar"), size = 18.dp, tint = Colors.text, onClick = it) }
        }
        Text(t("Downloads"), Modifier.padding(start = 18.dp, top = 4.dp, bottom = 5.dp), Fonts.captionStrong, Colors.second)
        for (filter in home.filters) SideRow(filter.title, filter.icon, filter.count, home.page == filter.id) { Core.send("page", "page" to filter.id) }
        Gap(12.dp)
        SideRow(t("Plug-ins"), "puzzlepiece.extension", home.pluginUpdates, home.page == "plugins") { Core.send("page", "page" to "plugins") }
        Box(Modifier.weight(1f))
        // The Mac has them in its menu bar.
        SideRow(t("Settings"), "gearshape", 0, false) { Core.send("showSettings") }
        Gap(8.dp)
    }
}

@Composable
fun SideRow(title: String, symbol: String?, count: Int, isOn: Boolean, onClick: () -> Unit) =
    Row(Modifier.padding(horizontal = 8.dp).fillMaxWidth().height(32.dp).clip(RoundedCornerShape(9.dp)).background(if (isOn) (if (Colors.dark) Color.White.copy(alpha = 0.12f) else Color.Black.copy(alpha = 0.07f)) else Color.Transparent)
        .clickable(remember { MutableInteractionSource() }, null, role = Role.Tab, onClick = onClick).padding(horizontal = 9.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        if (symbol != null) Symbol(symbol, size = 18.dp, tint = if (isOn) Colors.accent else Colors.text)
        Text(title, Modifier.weight(1f), lines = 1, style = if (isOn) Fonts.strong else Fonts.body)
        if (count > 0) Caption("$count")
    }

/** What can be done with the picked tasks, and a new one. */
@Composable
private fun Tools(home: HomeScreen) {
    val picked = home.tasks.orEmpty().filter { it.id in home.picked }
    val running = picked.filter { it.runs }
    val stopped = picked.filter { it.stopped }
    TitleBarButtonGroup {
        if (running.isEmpty()) Tool("play", t("Resume"), stopped.isNotEmpty()) { Core.send("resume", "tasks" to stopped.map { it.id }) }
        else Tool("pause", t("Pause")) { Core.send("pause", "tasks" to running.map { it.id }) }
        Tool("plus", t("New Download")) { Core.send("newTask") }
        MenuOpener({ appMenu(home) }) { open -> Tool("ellipsis", t("More"), onClick = open) }
    }
}

@Composable
private fun Tool(symbol: String, says: String, enabled: Boolean = true, onClick: () -> Unit) =
    TitleBarGroupButton(onClick, enabled = enabled, iconScale = 1f, circularHighlight = true) { Symbol(symbol, size = 17.dp, says = says) }

/** What the Mac has in its menu bar. */
private fun appMenu(home: HomeScreen) = buildList {
    if (home.fileEndings.isNotEmpty()) add(MenuEntry(t("Open File")) { Core.send("pickFiles") })
    add(MenuEntry(t("Details"), isOn = home.showsDetails) { Core.send("showsDetails", "on" to !home.showsDetails) })
    add(menuLine)
    add(MenuEntry(t("Pause All"), home.canPauseAll) { Core.send("pauseAll") })
    add(MenuEntry(t("Resume All"), home.canResumeAll) { Core.send("resumeAll") })
    add(menuLine)
    add(MenuEntry(t("Settings...")) { Core.send("showSettings") })
}

/** A short message at the bottom. */
@Composable
fun Banner(text: String?, isTappable: Boolean, onTap: () -> Unit) = Box(Modifier.fillMaxSize().padding(bottom = 20.dp), Alignment.BottomCenter) {
    var last by remember { mutableStateOf("") }
    text?.let { last = it }
    AnimatedVisibility(text != null, enter = fadeIn(), exit = fadeOut()) {
        Box(Modifier.overPages().shadow(10.dp, CircleShape).clip(CircleShape).background(if (Colors.dark) Color(0xFF3A3A3A) else Color(0xFFF1F1F1)).border(0.5.dp, Colors.line, CircleShape)
            .clickable(remember { MutableInteractionSource() }, null, isTappable, onClick = onTap).padding(horizontal = 16.dp, vertical = 10.dp)) { Text(last, lines = 3) }
    }
}
