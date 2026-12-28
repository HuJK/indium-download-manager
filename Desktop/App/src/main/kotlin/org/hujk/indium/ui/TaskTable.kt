package org.hujk.indium.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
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
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isMetaPressed
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerEventType
import androidx.compose.ui.input.pointer.isCtrlPressed
import androidx.compose.ui.input.pointer.isMetaPressed
import androidx.compose.ui.input.pointer.isSecondaryPressed
import androidx.compose.ui.input.pointer.isShiftPressed
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalViewConfiguration
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import dev.nucleusframework.macoscompose.components.ContextMenu
import dev.nucleusframework.macoscompose.components.VerticalScrollbar
import dev.nucleusframework.macoscompose.components.rememberScrollbarState
import dev.nucleusframework.macoscompose.theme.LocalContentColor
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import org.hujk.indium.Core
import org.hujk.indium.TaskLine
import org.hujk.indium.t

private enum class Column(val title: String, val width: Dp, val least: Dp) {
    Name("Name", Dp.Unspecified, 190.dp), Status("Status", 190.dp, 110.dp), Size("Size", 88.dp, 72.dp), Created("Created", 160.dp, 100.dp), Engine("Engine", 110.dp, 70.dp);

    companion object { fun of(name: String) = entries.firstOrNull { it.name == name } }
}

private val rowHeight = 24.dp

/** The tasks as a table. (The kit's own is made of cards, with rows twice as high.) */
@Composable
fun TaskTable(tasks: List<TaskLine>, pickedIds: List<String>) {
    // Null: newest first, as Swift has them.
    var order by remember { mutableStateOf(Column.of(Core.kept["table.order"].orEmpty().removePrefix("-"))?.let { it to Core.kept.getValue("table.order").startsWith("-") }) }
    val widths = remember { mutableStateMapOf<Column, Dp>().apply { for (one in Core.kept["table.widths"].orEmpty().split(" ")) Column.of(one.substringBefore("="))?.let { column -> one.substringAfter("=").toFloatOrNull()?.let { put(column, it.dp) } } } }
    var hidden by remember { mutableStateOf(Core.kept["table.hidden"]?.split(" ")?.mapNotNull(Column::of)?.toSet() ?: setOf(Column.Engine)) }
    LaunchedEffect(Unit) {
        // Not at every step while a column is drawn wider.
        snapshotFlow { Triple(order, widths.toMap(), hidden) }.collectLatest { (order, widths, hidden) ->
            delay(500)
            Core.keep("table.order", order?.let { (column, down) -> (if (down) "-" else "") + column.name }.orEmpty())
            Core.keep("table.widths", widths.entries.sortedBy { it.key }.joinToString(" ") { "${it.key.name}=${it.value.value}" })
            Core.keep("table.hidden", hidden.sorted().joinToString(" ") { it.name })
        }
    }
    val sorted = remember(tasks, order) {
        val by: Comparator<TaskLine>? = when (order?.first) {
            Column.Name -> compareBy(String.CASE_INSENSITIVE_ORDER) { it.title }
            Column.Size -> compareBy { it.bytes }
            Column.Created -> compareBy { it.time }
            else -> null
        }
        if (by == null) tasks else tasks.sortedWith(if (order?.second == true) by.reversed() else by)
    }
    // The click shows at once; Swift says the same a moment later.
    var picked by remember { mutableStateOf(pickedIds.toSet()) }
    LaunchedEffect(pickedIds) { picked = pickedIds.toSet() }
    var anchor by remember { mutableStateOf<String?>(null) }
    fun pick(ids: Set<String>) {
        picked = ids
        Core.send("pick", "tasks" to ids)
    }
    val list = rememberLazyListState()

    val keys = LocalKeys.current
    keys.List { event ->
        val chosen = sorted.filter { it.id in picked }
        when (event.key) {
            Key.DirectionDown, Key.DirectionUp -> {
                val at = sorted.indexOfFirst { it.id == anchor }
                val next = if (at < 0) 0 else (at + if (event.key == Key.DirectionDown) 1 else -1).coerceIn(0, sorted.lastIndex.coerceAtLeast(0))
                val row = sorted.getOrNull(next) ?: return@List false
                anchor = row.id
                pick(if (event.isShiftPressed) picked + row.id else setOf(row.id))
                list.requestScrollToItem((next - 4).coerceAtLeast(0))
            }
            Key.A -> if (event.isCtrlPressed || event.isMetaPressed) pick(sorted.map { it.id }.toSet()) else return@List false
            Key.Enter -> if (chosen.isNotEmpty() && !keys.isRepeat) open(chosen)
            Key.Delete -> if (chosen.isNotEmpty() && !keys.isRepeat) Core.send("remove", "tasks" to chosen.map { it.id }, "files" to event.isShiftPressed)
            else -> return@List false
        }
        true
    }

    val columns = Column.entries.filter { it !in hidden }
    val stripe = Colors.stripe
    Column(Modifier.fillMaxSize()) {
        // Which there are, with the other mouse button.
        ContextMenu(trigger = { Header(columns, order, widths) { column -> order = if (order?.first != column) column to false else if (order?.second == false) column to true else null } }) {
            ContextEntries(Column.entries.drop(1).map { column -> MenuEntry((if (column in hidden) "     " else "\u2713  ") + t(column.title)) { hidden = if (column in hidden) hidden - column else hidden + column } })
        }
        ContextMenu(Modifier.weight(1f), trigger = {
            Box(Modifier.fillMaxSize().clickable(remember { MutableInteractionSource() }, null) { pick(emptySet()) }) {
                LazyColumn(Modifier.fillMaxSize().padding(top = 4.dp).drawBehind {
                    // The Mac goes on with the stripes to the end.
                    val height = rowHeight.toPx()
                    val edge = 10.dp.toPx()
                    for (i in sorted.size until (size.height / height).toInt()) if (i % 2 == 1) drawRoundRect(stripe, Offset(edge, i * height), Size(size.width - 2 * edge, height), CornerRadius(6.dp.toPx()))
                }, list) {
                    itemsIndexed(sorted, key = { _, task -> task.id }) { i, task ->
                        TaskRow(task, columns, widths, task.id in picked, i % 2 == 1) { ctrl, shift, other, twice ->
                            val from = sorted.indexOfFirst { it.id == anchor }
                            when {
                                twice -> open(listOf(task))
                                // The other button leaves several picked, when it is on one of them.
                                other -> if (task.id !in picked) pick(setOf(task.id))
                                shift && from >= 0 -> pick(sorted.subList(minOf(from, i), maxOf(from, i) + 1).map { it.id }.toSet())
                                ctrl -> pick(if (task.id in picked) picked - task.id else picked + task.id)
                                else -> pick(setOf(task.id))
                            }
                            if (!shift) anchor = task.id
                        }
                    }
                }
                if (sorted.isEmpty()) Nothing(t("No Downloads"), "arrow.down.circle")
                VerticalScrollbar(rememberScrollbarState(list), Modifier.align(Alignment.CenterEnd).fillMaxHeight())
            }
        }) { ContextEntries(taskMenu(sorted.filter { it.id in picked })) }
    }
}

/** How wide each column is. The names get what is left, and where that is not enough the others give some; then the last ones are left out (0). */
private fun fit(columns: List<Column>, wanted: Map<Column, Dp>, all: Dp): Map<Column, Dp> {
    var sum = 0.dp
    val shown = columns.takeWhile { column -> sum += column.least; column == Column.Name || sum <= all }
    val others = shown.filter { it != Column.Name }.associateWith { wanted[it] ?: it.width }
    val missing = Column.Name.least - (all - others.values.fold(0.dp) { sum, width -> sum + width })
    val spare = others.entries.fold(0.dp) { sum, (column, width) -> sum + (width - column.least).coerceAtLeast(0.dp) }
    val given = if (missing <= 0.dp || spare <= 0.dp) others else {
        val share = (missing / spare).coerceAtMost(1f)
        others.mapValues { (column, width) -> width - (width - column.least).coerceAtLeast(0.dp) * share }
    }
    return columns.associateWith { 0.dp } + given + (Column.Name to (all - given.values.fold(0.dp) { sum, width -> sum + width }))
}

/** Two clicks: the file, or what there is to know while there is none. */
private fun open(tasks: List<TaskLine>) = if (tasks.any { it.path != null }) Core.send("openTasks", "tasks" to tasks.map { it.id }) else Core.send("showsDetails", "on" to true)

/** What can be done with the picked tasks. */
private fun taskMenu(picked: List<TaskLine>): List<MenuEntry> {
    fun send(name: String, tasks: List<TaskLine> = picked, vararg more: Pair<String, Any?>): () -> Unit = { Core.send(name, "tasks" to tasks.map { it.id }, *more) }
    val there = picked.filter { it.path != null }
    val running = picked.filter { it.runs }
    val stopped = picked.filter { it.stopped }
    val seeding = picked.filter { it.state == "seeding" }
    return buildList {
        add(MenuEntry(t("Open"), there.isNotEmpty(), onClick = send("openTasks", there)))
        add(MenuEntry(t("Show in File Explorer"), there.isNotEmpty(), onClick = send("revealTasks", there)))
        add(menuLine)
        if (seeding.isNotEmpty()) add(MenuEntry(t("Stop Seeding"), onClick = send("stopSeeding", seeding)))
        add(MenuEntry(t("Pause"), running.isNotEmpty(), onClick = send("pause", running)))
        add(MenuEntry(t("Resume"), stopped.isNotEmpty(), onClick = send("resume", stopped)))
        add(menuLine)
        add(MenuEntry(t("Copy Link"), picked.any { it.hasLink }, onClick = send("copyLinks")))
        add(menuLine)
        add(MenuEntry(t("Remove Task (Keep Files)"), picked.isNotEmpty(), onClick = send("remove", picked, "files" to false)))
        add(MenuEntry(t("Remove Task and Files"), picked.isNotEmpty(), isBad = true, onClick = send("remove", picked, "files" to true)))
    }
}

@Composable
private fun Modifier.stripe(on: Boolean, color: Color? = null) = padding(horizontal = 10.dp).clip(RoundedCornerShape(6.dp)).background(color ?: if (on) Colors.stripe else Color.Transparent)

/** What stands in a row, each as wide as its column. It is worked out when the row is laid out: no row is behind the others while the window
 *  changes its size. */
@Composable
private fun Cells(columns: List<Column>, wanted: Map<Column, Dp>, modifier: Modifier = Modifier, cell: @Composable (Column) -> Unit) =
    Layout({ for (column in columns) Box(Modifier.fillMaxSize(), Alignment.CenterStart) { cell(column) } }, modifier) { cells, room ->
        val widths = fit(columns, wanted, room.maxWidth.toDp())
        var x = 0
        val placed = cells.mapIndexed { i, cell ->
            val width = widths.getValue(columns[i]).roundToPx().coerceAtLeast(0)
            (cell.measure(Constraints.fixed(width, room.maxHeight)) to x).also { x += width }
        }
        layout(room.maxWidth, room.maxHeight) { for ((cell, left) in placed) if (cell.width > 0) cell.place(left, 0) }
    }

@Composable
private fun Header(columns: List<Column>, order: Pair<Column, Boolean>?, widths: MutableMap<Column, Dp>, onClick: (Column) -> Unit) {
    val density = LocalDensity.current
    var whole by remember { mutableStateOf(0) }
    Cells(columns, widths, Modifier.fillMaxWidth().height(28.dp).lineBelow().padding(horizontal = 10.dp).onSizeChanged { whole = it.width }) { column ->
        val sorts = column == Column.Name || column == Column.Size || column == Column.Created
        Row(Modifier.fillMaxSize().clickable(remember { MutableInteractionSource() }, null, sorts) { onClick(column) }.padding(horizontal = 8.dp), Arrangement.SpaceBetween, Alignment.CenterVertically) {
            Text(t(column.title), style = Fonts.caption, weight = if (order?.first == column) FontWeight.SemiBold else null, lines = 1)
            if (order?.first == column) Symbol(if (order.second) "chevron.down" else "chevron.up", size = 10.dp)
        }
        // Its left edge moves.
        if (column != columns.first()) Box(Modifier.fillMaxSize()) {
            Box(Modifier.fillMaxHeight().width(8.dp).draggable(rememberDraggableState { moved ->
                val now = with(density) { fit(columns, widths, whole.toDp()).getValue(column) - moved.toDp() }
                widths[column] = now.coerceIn(column.least, 400.dp)
            }, Orientation.Horizontal)) { Box(Modifier.align(Alignment.CenterStart).width(1.dp).height(16.dp).background(Colors.line)) }
        }
    }
}

@Composable
private fun TaskRow(task: TaskLine, columns: List<Column>, widths: Map<Column, Dp>, isPicked: Boolean, isStriped: Boolean, onPress: (ctrl: Boolean, shift: Boolean, other: Boolean, twice: Boolean) -> Unit) {
    val isInFront = inFront
    val press by rememberUpdatedState(onPress)
    val pause = LocalViewConfiguration.current.doubleTapTimeoutMillis
    // White on blue where the user works.
    val ink = if (isPicked && isInFront) Color.White else Colors.text
    val second = if (isPicked && isInFront) Color.White.copy(alpha = 0.8f) else Colors.second
    Cells(columns, widths, Modifier.stripe(isStriped, if (!isPicked) null else if (isInFront) Colors.accent else Colors.pickedBehind).fillMaxWidth().height(rowHeight).semantics { selected = isPicked }
        .pointerInput(task.id) {
            var last = 0L
            awaitPointerEventScope {
                while (true) {
                    // Before the list, which picks nothing at a click beside the rows, and opens the menu.
                    val event = awaitPointerEvent(PointerEventPass.Initial)
                    if (event.type != PointerEventType.Press) continue
                    val time = event.changes.first().uptimeMillis
                    val other = event.buttons.isSecondaryPressed
                    val keys = event.keyboardModifiers
                    press(keys.isCtrlPressed || keys.isMetaPressed, keys.isShiftPressed, other, !other && time - last < pause)
                    last = if (other) 0 else time
                    if (!other) event.changes.forEach { it.consume() }
                }
            }
        }) { column ->
        Box(Modifier.padding(horizontal = 8.dp)) {
            when (column) {
                Column.Name -> Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                    Symbol(fileSymbol(task.title, task.isFolder), size = 16.dp, tint = if (isPicked && isInFront) ink else if (task.isFolder) Colors.accent else Colors.second)
                    Text(task.title, color = ink, lines = 1, overflow = TextOverflow.MiddleEllipsis)
                }
                Column.Status -> if (task.state == "downloading" && task.fraction != null) Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    Bar(task.fraction, Modifier.weight(1f), if (isPicked && isInFront) Color.White else Colors.accent)
                    Caption(task.rate.orEmpty(), color = second, lines = 1)
                } else Text(task.stateText, color = if (isPicked && isInFront) ink else Colors.of(task.state), lines = 1)
                Column.Size -> Text(task.size, color = second, lines = 1)
                Column.Created -> Text(task.created, color = second, lines = 1)
                Column.Engine -> Text(task.engine, color = second, lines = 1)
            }
        }
    }
}

private val kinds = mapOf(
    "film" to setOf("mp4", "mkv", "mov", "avi", "webm", "m4v", "ts", "wmv", "flv"), "music.note" to setOf("mp3", "m4a", "flac", "wav", "ogg", "opus", "aac"),
    "photo" to setOf("jpg", "jpeg", "png", "gif", "webp", "heic", "avif", "svg", "bmp"), "shippingbox" to setOf("zip", "7z", "rar", "tar", "gz", "xz", "zst", "bz2", "iso", "dmg"),
    "doc.text" to setOf("pdf", "txt", "md", "epub", "doc", "docx", "rtf"),
)

/** What stands for a file, by its name. */
fun fileSymbol(name: String, isFolder: Boolean): String =
    if (isFolder) "folder.fill" else kinds.entries.firstOrNull { name.substringAfterLast('.', "").lowercase() in it.value }?.key ?: "doc.fill"
