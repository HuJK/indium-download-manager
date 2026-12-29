package org.hujk.indium.ui

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toComposeImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.WindowPosition
import androidx.compose.ui.window.rememberWindowState
import dev.nucleusframework.application.NucleusApplicationScope
import dev.nucleusframework.macoscompose.components.AlertDialog
import dev.nucleusframework.macoscompose.components.AlertType
import dev.nucleusframework.macoscompose.components.ContextMenu
import dev.nucleusframework.macoscompose.components.Scaffold
import dev.nucleusframework.macoscompose.components.SegmentedControl
import dev.nucleusframework.macoscompose.components.Spinner
import dev.nucleusframework.macoscompose.components.Switch
import dev.nucleusframework.macoscompose.components.TitleBar
import dev.nucleusframework.macoscompose.components.VerticalScrollbar
import dev.nucleusframework.macoscompose.components.rememberScrollbarState
import dev.nucleusframework.macoscompose.theme.ControlSize
import dev.nucleusframework.macoscompose.theme.LocalControlSize
import dev.nucleusframework.macoscompose.window.MacosDecoratedWindow
import org.hujk.indium.Core
import org.hujk.indium.FormAction
import org.hujk.indium.FormGroup
import org.hujk.indium.FormLine
import org.hujk.indium.FormScreen
import org.hujk.indium.PlacesScreen
import org.hujk.indium.fitting
import org.hujk.indium.t
import org.jetbrains.skia.Codec
import org.jetbrains.skia.Data
import java.io.File
import org.jetbrains.skia.Image as Picture

// Pages that Swift describes (Packages/DMApp/Sources/DMApp/Rows/Form.swift): rows of a few kinds, in the Mac's look.

/** What a button asks before it does something, over the whole window. */
class Asker { var question by mutableStateOf<Pair<Deeds, FormAction>?>(null) }

val LocalAsker = compositionLocalOf { Asker() }

/** Does what a name stands for on a page. */
class Deeds(private val page: String, private val asker: Asker, private val pasted: () -> String?) {
    fun act(name: String?, value: Any? = null) { if (name != null) Core.send("act", "page" to page, "act" to name, "value" to value) }

    /** What a button does: some ask first. */
    fun press(action: FormAction) {
        if (action.confirm != null || action.ask != null) asker.question = this to action
        else act(action.act, if (action.paste) pasted() ?: return else null)
    }

    fun entries(actions: List<FormAction>): List<MenuEntry> = actions.map { if (it.title.isEmpty()) menuLine else MenuEntry(it.title, !it.disabled, it.dangerous) { press(it) } }
}

@Composable
@Suppress("DEPRECATION") // The new clipboard has no plain text that is the same on all systems.
fun rememberDeeds(page: String): Deeds {
    val asker = LocalAsker.current
    val clipboard = LocalClipboardManager.current
    return remember(page, asker) { Deeds(page, asker) { clipboard.getText()?.text?.takeIf { it.isNotBlank() } } }
}

/** The question of a button. */
@Composable
fun Asked(asker: Asker) = asker.question?.let { (deeds, action) ->
    val close = { asker.question = null }
    CoversPages()
    action.confirm?.let { confirm ->
        AlertDialog(true, close, confirm.title, confirm.message.orEmpty(), AlertType.Warning, confirmText = t("Cancel"), cancelText = null, destructiveText = confirm.button,
            onConfirm = close, onDestructive = { close(); deeds.act(action.act) })
    }
    action.ask?.let { ask ->
        Sheet(380.dp, null, close) {
            var text by remember { mutableStateOf(ask.value) }
            val focus = remember { FocusRequester() }
            LaunchedEffect(Unit) { focus.requestFocus() }
            fun done() { close(); deeds.act(action.act, text) }
            Column(Modifier.padding(start = 20.dp, end = 20.dp, top = 20.dp), Arrangement.spacedBy(12.dp)) {
                Text(ask.title, style = Fonts.strong)
                ask.message?.let { Caption(it) }
                BoxedField(ask.value, ask.hint.ifEmpty { ask.title }, focus, ::done) { text = it }
            }
            SheetButtons {
                PushButton(t("Cancel"), onClick = close)
                PushButton(ask.button, isMain = true, enabled = text.isNotBlank(), onClick = ::done)
            }
        }
    }
}

@Composable
fun tint(name: String?): Color = when (name) {
    "red" -> Colors.red
    "orange" -> Colors.orange
    "green" -> Colors.green
    "blue", "accent", "indigo" -> Colors.accent
    "gray" -> Colors.second
    else -> Colors.text
}

// MARK: Pages

/** What is in a page, below its title. */
@Composable
fun FormContent(id: String, form: FormScreen, isSheet: Boolean = false) {
    form.log?.let { return Log(it) }
    form.file?.let { return LongText(it) }
    val deeds = rememberDeeds(id)
    form.web?.let { return WebPart(it, deeds) }
    form.empty?.let { empty -> return Nothing(empty.title, empty.symbol) }
    // The first thing to write is what the window is for.
    val first = remember(id) { form.groups.flatMap { it.rows }.firstOrNull()?.takeIf { it.kind == "field" && !it.disabled }?.key }
    val focus = remember(id) { FocusRequester() }
    val keys = LocalKeys.current
    if (isSheet) LaunchedEffect(id) { keys.giveTo(focus.takeIf { first != null }) }
    key(id) {
        Scrolling(Modifier.fillMaxSize()) {
            Column(if (form.list) Modifier.padding(horizontal = 16.dp, vertical = 8.dp) else Modifier.padding(start = 20.dp, end = 20.dp, top = 20.dp)) {
                form.segments?.let { all ->
                    SegmentedControl(all.choices.map { it.title }, all.choices.indexOfFirst { it.id == all.value }.coerceAtLeast(0), { deeds.act(all.act, all.choices[it].id) })
                    Gap(16.dp)
                }
                if (form.list) ListGroups(form.groups, deeds) else FormGroups(form.groups, deeds, first to focus)
            }
        }
    }
}

@Composable
fun FormGroups(groups: List<FormGroup>, deeds: Deeds, focus: Pair<String?, FocusRequester>? = null) = groups.forEach { group ->
    Group(group.title, group.note?.ifEmpty { null }, if (group.bad) Colors.red else Colors.second, group.symbol?.takeIf(::isDrawn), group.rows.mapIndexed { i, row -> {
        key(row.key) { FormLineRow(row, deeds, mover(group, i, deeds), focus?.second?.takeIf { row.key == focus.first }) }
    } })
}

/** One under another, with a line below each: as the Mac lists plug-ins. */
@Composable
private fun ListGroups(groups: List<FormGroup>, deeds: Deeds) = groups.forEach { group ->
    group.title?.let { Text(it, Modifier.padding(top = 12.dp, bottom = 4.dp), Fonts.captionStrong, Colors.second) }
    group.rows.forEachIndexed { i, row -> key(row.key) { Box(Modifier.fillMaxWidth().lineBelow(if (row.picture != null || row.color == "blue") 52.dp else 0.dp)) { FormLineRow(row, deeds, mover(group, i, deeds), null, 0.dp) } } }
    group.note?.takeIf { it.isNotEmpty() }?.let { Caption(it, Modifier.padding(top = 8.dp, bottom = 12.dp), if (group.bad) Colors.red else Colors.second) }
}

private fun mover(group: FormGroup, index: Int, deeds: Deeds): ((Int) -> Unit)? =
    if (index >= group.movable) null else ({ by -> deeds.act(group.move, mapOf("from" to index, "to" to (index + by).coerceIn(0, group.movable - 1))) })

// MARK: Rows

@Composable
private fun FormLineRow(row: FormLine, deeds: Deeds, move: ((Int) -> Unit)?, focus: FocusRequester?, edge: androidx.compose.ui.unit.Dp = 10.dp) {
    val enabled = !row.disabled
    val symbol = row.symbol?.takeIf(::isDrawn)
    when (row.kind) {
        "fact" -> FormRow(row.title) { SelectionContainer { Text(row.value.orEmpty(), style = if (row.code) Fonts.mono else Fonts.body, color = if (row.color == null) Colors.second else tint(row.color), align = TextAlign.End) } }
        "note" -> Row(Modifier.fillMaxWidth().heightIn(min = 38.dp).padding(horizontal = edge, vertical = 8.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
            if (row.busy) Spinner(size = 14.dp)
            symbol?.let { Symbol(it, tint = tint(row.color)) }
            SelectionContainer { Text(row.title, style = if (row.code) Fonts.mono else Fonts.body, color = if (row.color == null) Colors.second else tint(row.color)) }
        }
        "link" -> Row(Modifier.fillMaxWidth().clickable(remember { MutableInteractionSource() }, null, enabled) { deeds.act(row.act) }.heightIn(min = 38.dp).padding(horizontal = edge, vertical = 7.dp),
            Arrangement.spacedBy(10.dp), Alignment.CenterVertically) {
            symbol?.let { Symbol(it, tint = Colors.accent) }
            Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
                Text(row.title, color = if (enabled) Colors.text else Colors.third)
                row.detail?.let { Caption(it) }
            }
            row.value?.let { Text(it, color = Colors.second, lines = 1) }
            Symbol("chevron.forward", size = 12.dp, tint = Colors.third)
        }
        "toggle" -> Row(Modifier.fillMaxWidth().heightIn(min = 38.dp).padding(horizontal = edge, vertical = 6.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
            symbol?.let { Symbol(it, tint = Colors.accent) }
            Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
                Text(row.title)
                row.detail?.let { Caption(it) }
            }
            SmallSwitch(row.on, enabled) { deeds.act(row.act, it) }
        }
        "pick" -> FormRow(row.title, symbol) {
            val shown = row.choices.firstOrNull { it.id == row.value }?.title.orEmpty()
            if (enabled) Chooser(shown) { row.choices.map { MenuEntry(it.title, isOn = it.id == row.value) { deeds.act(row.act, it.id) } } } else Text(shown, color = Colors.second)
        }
        "menu" -> FormRow(row.title) { Chooser(row.value.orEmpty(), isPlace = true) { deeds.entries(row.menu) } }
        "button" -> Row(Modifier.padding(horizontal = edge, vertical = 7.dp)) {
            val action = FormAction(row.title, confirm = row.confirm, act = row.act)
            PushButton(row.title, enabled = enabled, isBad = row.dangerous, symbol = symbol) { deeds.press(action) }
        }
        "action" -> Row(Modifier.padding(horizontal = edge, vertical = 7.dp)) { row.buttons.firstOrNull()?.let { action -> PushButton(action.title, enabled = !action.disabled, isBad = action.dangerous) { deeds.press(action) } } }
        "field" -> FieldRow(row, deeds, focus)
        "card" -> Card(row, deeds, move, edge)
    }
}

@Composable
private fun FieldRow(row: FormLine, deeds: Deeds, focus: FocusRequester?) {
    val lines = when (row.lines) { 1 -> 1..1; 0 -> 1..8; else -> row.lines..maxOf(8, row.lines) }
    // With a name on the left the text is at the end, as the Mac has it.
    if (row.title.isNotEmpty() && row.lines == 1) return FormRow(row.title) {
        Field(row.value.orEmpty(), row.title, Modifier.fillMaxWidth(), row.hint, TextAlign.End, focus = focus, isSecret = row.secret, isCode = row.code, enabled = !row.disabled) { deeds.act(row.act, it) }
    }
    val hint = row.hint.ifEmpty { row.says }
    Column(Modifier.fillMaxWidth().padding(10.dp), Arrangement.spacedBy(5.dp)) {
        row.detail?.let { Caption(it) }
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Field(row.value.orEmpty(), row.detail ?: row.title.ifEmpty { hint }, Modifier.weight(1f), hint, lines = lines, focus = focus, isSecret = row.secret, isCode = row.code, enabled = !row.disabled) { deeds.act(row.act, it) }
            for (button in row.buttons) ActionButton(button, deeds)
        }
    }
}

@Composable
private fun SmallSwitch(isOn: Boolean, enabled: Boolean = true, onChange: (Boolean) -> Unit) =
    CompositionLocalProvider(LocalControlSize provides ControlSize.Small) { Switch(isOn, onChange, enabled = enabled, showStateIndicators = false) }

/** A button in a row, or in a bar. */
@Composable
private fun ActionButton(action: FormAction, deeds: Deeds) {
    val symbol = action.symbol
    if (action.menu.isNotEmpty()) MenuOpener({ deeds.entries(action.menu) }) { open -> SymbolButton(symbol ?: "ellipsis.circle", action.title, tint = Colors.text, onClick = open) }
    else if (symbol != null) SymbolButton(symbol, action.title, enabled = !action.disabled, tint = Colors.text) { deeds.press(action) }
    else PushButton(action.title, enabled = !action.disabled, isMain = action.bold) { deeds.press(action) }
}

/** Something with a picture, words, and what can be done with it. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun Card(row: FormLine, deeds: Deeds, move: ((Int) -> Unit)?, edge: androidx.compose.ui.unit.Dp) {
    val body = @Composable {
        Row(Modifier.fillMaxWidth().clickable(remember { MutableInteractionSource() }, null, row.act != null) { deeds.act(row.act) }.heightIn(min = 38.dp).padding(horizontal = edge, vertical = 7.dp)
            .alpha(if (row.pale) 0.55f else 1f), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
            Tile(row.picture, row.symbol, row.color)
            Column(Modifier.weight(1f), Arrangement.spacedBy(3.dp)) {
                if (row.title.isNotEmpty()) Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(row.title, Modifier.alignByBaseline(), Fonts.strong)
                    row.aside?.let { Caption(it, Modifier.alignByBaseline(), lines = 1) }
                }
                row.detail?.let { if (row.code) SelectionContainer { Text(it, style = Fonts.mono) } else Caption(it) }
                for (more in row.more) Caption(more, color = Colors.red)
                if (row.chips.isNotEmpty()) FlowRow(horizontalArrangement = Arrangement.spacedBy(5.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) { for (chip in row.chips) Chip(chip.text, tint(chip.color), chip.symbol) }
                row.fraction?.let { Bar(it, Modifier.fillMaxWidth()) }
            }
            row.value?.let { Caption(it) }
            for (button in row.buttons) ActionButton(button, deeds)
            row.switch?.let { switch -> SmallSwitch(switch.on) { deeds.act(switch.act, it) } }
            if (move != null) Handle(move)
        }
    }
    if (row.menu.isEmpty()) return body()
    ContextMenu(Modifier.fillMaxWidth(), trigger = body) { ContextEntries(deeds.entries(row.menu)) }
}

/** Dragged up or down, it takes its row along: by so many rows. */
@Composable
private fun Handle(move: (Int) -> Unit) {
    val now by rememberUpdatedState(move)
    Symbol("line.3.horizontal", Modifier.pointerInput(Unit) {
        var way = 0f
        detectDragGestures(onDragStart = { way = 0f }, onDragEnd = {
            val rows = Math.round(way / 46.dp.toPx())
            if (rows != 0) now(rows)
        }) { change, by -> change.consume(); way += by.y }
    }, size = 14.dp, tint = Colors.third)
}

@Composable
private fun Tile(picture: String?, symbol: String?, color: String?) {
    val image = remember(picture) {
        runCatching {
            // A small file can hold a huge picture.
            val bytes = File(picture ?: return@runCatching null).takeIf { it.length() in 1..4_000_000 }?.readBytes() ?: return@runCatching null
            val codec = Codec.makeFromData(Data.makeFromBytes(bytes))
            if (maxOf(codec.width, codec.height) > 4096) null else Picture.makeFromEncoded(bytes).toComposeImageBitmap()
        }.getOrNull()
    }
    val shape = RoundedCornerShape(9.dp)
    if (image != null) return Image(image, null, Modifier.size(40.dp).clip(shape), contentScale = ContentScale.Fit)
    if (symbol == null) return
    // One of the app's own symbols as large as a plug-in's picture where there could be one.
    if (color == "blue") Box(Modifier.size(40.dp).clip(shape).background(Colors.group), Alignment.Center) { Symbol(symbol, size = 22.dp, tint = Colors.accent) } else Symbol(symbol, tint = tint(color ?: "accent"))
}

// MARK: What is not made of rows

@Composable
private fun Log(lines: List<FormScreen.LogLine>) = Box(Modifier.fillMaxSize()) {
    val list = rememberLazyListState()
    SelectionContainer {
        LazyColumn(Modifier.fillMaxSize().padding(horizontal = 20.dp), list) {
            items(lines) { line ->
                Column(Modifier.fillMaxWidth().lineBelow().padding(vertical = 6.dp), Arrangement.spacedBy(2.dp)) {
                    Caption("${line.time}  ${line.by}")
                    Text(line.text, style = Fonts.mono, color = if (line.bad) Colors.red else Colors.text)
                }
            }
        }
    }
    if (lines.isEmpty()) Nothing(t("No Log Entries"), "doc.text")
    VerticalScrollbar(rememberScrollbarState(list), Modifier.align(Alignment.CenterEnd).fillMaxHeight())
}

/** A text of a file, as it is. */
@Composable
private fun LongText(file: String) = Box(Modifier.fillMaxSize()) {
    val paragraphs = remember(file) { runCatching { File(file).readText().replace("\r\n", "\n").split("\n\n") }.getOrDefault(listOf(t("(license text not found)"))) }
    val list = rememberLazyListState()
    SelectionContainer { LazyColumn(Modifier.fillMaxSize().padding(horizontal = 20.dp), list) { items(paragraphs) { Text(it, Modifier.padding(vertical = 6.dp), Fonts.mono) } } }
    VerticalScrollbar(rememberScrollbarState(list), Modifier.align(Alignment.CenterEnd).fillMaxHeight())
}

/** A web page under a bar that says where it is, which a page cannot change. */
@Composable
private fun WebPart(web: FormScreen.Web, deeds: Deeds) = Column(Modifier.fillMaxSize()) {
    if (web.note != null || web.detail != null) Column(Modifier.fillMaxWidth().lineBelow().padding(horizontal = 16.dp, vertical = 8.dp), Arrangement.spacedBy(2.dp)) {
        web.note?.let { Text(it) }
        web.detail?.let { Caption(it) }
    }
    web.host?.let { host ->
        Row(Modifier.fillMaxWidth().background(Colors.group).lineBelow().padding(horizontal = 12.dp, vertical = 5.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
            Symbol(if (web.secure) "lock.fill" else "exclamationmark.triangle", size = 13.dp, tint = if (web.secure) Colors.second else Colors.orange)
            Text(host, Modifier.weight(1f), lines = 1)
            if (web.loading) Spinner(size = 12.dp)
            web.action?.let { ActionButton(it, deeds) }
        }
    }
    Box(Modifier.weight(1f).fillMaxWidth()) { web.page?.let { WebPage(it) } }
}

// MARK: Where pages are

/** The buttons at the end of a title bar, and the field to look for something. */
@Composable
fun FormTools(id: String, form: FormScreen) = Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
    val deeds = rememberDeeds(id)
    form.search?.let { search ->
        Row(Modifier.width(230.dp).height(28.dp).clip(CircleShape).background(Colors.button).padding(horizontal = 10.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
            Symbol("magnifyingglass", size = 13.dp, tint = Colors.second)
            Field(search.value.orEmpty(), search.hint, Modifier.weight(1f), search.hint) { deeds.act(search.act, it) }
        }
    }
    form.leading?.let { ActionButton(it, deeds) }
    for (action in form.bar) ActionButton(action, deeds)
}

/** A window's bar. The title gets what the buttons leave: the library does it the other way round, and a long title cut the buttons' words off. */
@Composable
fun WindowBar(title: @Composable () -> Unit, tools: @Composable () -> Unit) = TitleBar(showBottomBorder = true, navigationActions = {
    Box(Modifier.weight(1f)) { title() }
    // (Over the gap that the library leaves for what is beside it.)
    Box(Modifier.padding(start = 8.dp).offset(x = 8.dp)) { tools() }
})

/** Its title, and the way back to the page before. */
@Composable
fun FormTitle(pages: List<String>) = Row(Modifier.padding(start = 6.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
    if (pages.size > 1) SymbolButton("chevron.backward", t("Back"), size = 15.dp, tint = Colors.text) { Core.send("closePage", "page" to pages.last()) }
    Text(Core.pages[pages.lastOrNull()]?.title.orEmpty(), style = Fonts.title, lines = 1)
}

/** The sheets over a window ("main", "settings", "plugin/..."). */
@Composable
fun FormSheets(window: String) = Core.places?.sheets.orEmpty().filter { it.window == window }.forEach { sheet -> key(sheet.id) { FormSheet(sheet) } }

@Composable
private fun FormSheet(sheet: PlacesScreen.Sheet) {
    val id = sheet.pages.last()
    val form = Core.pages[id] ?: return
    val deeds = rememberDeeds(id)
    val leave = { if (form.leading != null) deeds.press(form.leading) else Core.send("closePage", "page" to id) }
    Sheet(500.dp, 600.dp, leave) {
        Row(Modifier.fillMaxWidth().height(48.dp).lineBelow().padding(start = if (sheet.pages.size > 1) 12.dp else 24.dp, end = 16.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
            if (sheet.pages.size > 1) SymbolButton("chevron.backward", t("Back"), size = 15.dp, tint = Colors.text) { Core.send("closePage", "page" to id) }
            Text(form.title, Modifier.weight(1f), Fonts.strong, lines = 1)
            for (action in form.bar) if (action.symbol != null) ActionButton(action, deeds)
        }
        Box(Modifier.weight(1f).fillMaxWidth()) { FormContent(id, form, isSheet = true) }
        val buttons = form.bar.filter { it.symbol == null }
        if (buttons.isNotEmpty() || form.leading != null || sheet.pages.size == 1) {
            Box(Modifier.fillMaxWidth().height(1.dp).lineBelow())
            SheetButtons {
                form.leading?.let { ActionButton(it, deeds) }
                for (action in buttons) ActionButton(action, deeds)
                if (buttons.isEmpty() && form.leading == null) PushButton(t("Done"), isMain = true, onClick = leave)
            }
        }
    }
}

/** What has a window of its own: a plug-in's question, a sign-in, a page that a plug-in opened. */
@Composable
fun NucleusApplicationScope.FormWindow(sheet: PlacesScreen.Sheet) {
    val id = sheet.pages.last()
    val form = Core.pages[id] ?: return
    val keys = remember { Keys() }
    val size = remember { fitting(if (form.web != null) DpSize(560.dp, 720.dp) else DpSize(520.dp, 560.dp)) }
    MacosDecoratedWindow({ form.leading?.act?.let { Core.send("act", "page" to id, "act" to it) } ?: Core.send("closePage", "page" to id) },
        rememberWindowState(position = WindowPosition(Alignment.Center), size = size), title = form.title, icon = org.hujk.indium.icon, minimumSize = DpSize(360.dp, 280.dp), onKeyEvent = keys::onKey) {
        StaysDrawn()
        IndiumTheme(keys) { FormWindowContent(sheet, id, form) }
    }
}

@Composable
fun FormWindowContent(sheet: PlacesScreen.Sheet, id: String, form: FormScreen) = CompositionLocalProvider(LocalCovers provides remember { Covers() }) {
    Scaffold(titleBar = { WindowBar({ FormTitle(sheet.pages) }) { FormTools(id, form) } }) { edges ->
        Box(Modifier.padding(edges).fillMaxSize()) { FormContent(id, form, isSheet = true) }
    }
}
