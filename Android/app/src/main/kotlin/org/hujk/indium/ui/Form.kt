@file:OptIn(ExperimentalFoundationApi::class)

package org.hujk.indium.ui

import android.graphics.BitmapFactory
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.draw.*
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import org.hujk.indium.*
import org.json.JSONObject
import zone.ien.hig.section.LazySectionScope
import zone.ien.hig.*
import java.io.File

// Pages that Swift describes (Pages/Form.swift): rows of a few kinds, in the iPhone's look.

/** Does what a name stands for on a page. */
private class Deeds(val page: String) {
    /** A question that is open: `confirm` or `ask` of an action. */
    var question by mutableStateOf<JSONObject?>(null)
    fun act(name: String?, value: Any? = null) { if (name != null) Core.send("act", "page" to page, "act" to name, "value" to value) }
    /** What a button does: some ask first. */
    fun press(action: JSONObject) = when {
        action.has("confirm") || action.has("ask") -> question = action
        action.has("folder") -> picksFolder?.invoke(action.getString("folder") == "path") { act(action.text("act"), it) } ?: Unit
        action.isOn("paste") -> act(action.text("act"), AndroidSystem.clipboard())
        else -> act(action.text("act"))
    }
}
/** The system's own window for a folder: the activity has it. The first value: to work in it, by its path. */
var picksFolder: ((Boolean, (String) -> Unit) -> Unit)? = null

/** What a row asked before it does something. */
@Composable
private fun DeedQuestions(deeds: Deeds) = deeds.question?.let { asked ->
    val close = { deeds.question = null }
    asked.optJSONObject("confirm")?.let { Confirm(it.getString("title"), it.getString("button"), close, it.text("message")) { deeds.act(asked.text("act")) } }
    asked.optJSONObject("ask")?.let { Ask(it.getString("title"), it.getString("value"), it.getString("button"), it.text("message"), it.getString("hint"), it.isOn("secret"), close) { text -> deeds.act(asked.text("act"), text) } }
}

/** Rows of Swift's in a page of Kotlin's own, whose name is `page`. */
@Composable
fun rememberRows(page: String): androidx.compose.foundation.lazy.LazyListScope.(List<JSONObject>) -> Unit {
    val deeds = remember(page) { Deeds(page) }
    DeedQuestions(deeds)
    return { groups(it, deeds) }
}

/** One of the pages of a tab or a window: `back` is how it is left. */
@Composable
fun FormPage(id: String, back: (() -> Unit)?, isWindow: Boolean = false) {
    val form = Core.screens[id] ?: return
    form.text("log")?.let { return LogPage(it.ifEmpty { null }, back ?: {}) }
    form.text("file")?.let { return TextPage(form.getString("title"), it, back ?: {}) }
    val deeds = remember(id) { Deeds(id) }
    val state = rememberLazyListState()
    val leading = form.optJSONObject("leading")
    val web = form.optJSONObject("web")
    val leave = if (leading != null) ({ deeds.press(leading) }) else back

    Page(form.getString("title"), leave, isLarge = back == null, state = state,
        leading = if (leading != null) ({ BarAction(leading, deeds) }) else if (isWindow) ({ BarButton("xmark", t("Close")) { back?.invoke() } }) else null,
        actions = { for (action in form.list("bar")) BarAction(action, deeds) },
        fill = web?.let { { WebPart(it, deeds) } },
        empty = form.optJSONObject("empty")?.let { { Nothing(it.getString("symbol"), it.getString("title"), it.text("detail")) } }) {
        form.optJSONObject("search")?.let { search -> item("search") { Search(search.optString("value"), search.optString("hint")) { deeds.act(search.text("act"), it) } } }
        form.optJSONObject("segments")?.let { all ->
            item("segments") {
                val choices = all.list("choices")
                Segments(choices.map { it.getString("title") }, choices.indexOfFirst { it.text("id") == all.text("value") }.coerceAtLeast(0), Modifier.padding(16.dp, 8.dp)) { deeds.act(all.text("act"), choices[it].text("id")) }
            }
        }
        groups(form.list("groups"), deeds)
    }

    DeedQuestions(deeds)
}

private fun androidx.compose.foundation.lazy.LazyListScope.groups(all: List<JSONObject>, deeds: Deeds) {
    for (group in all) group(group.text("title"), group.text("note"), group.isOn("bad")) {
        val movable = group.optInt("movable")
        group.list("rows").forEachIndexed { index, it -> form(it, deeds, if (index < movable) ({ by -> deeds.act(group.text("move"), JSONObject().put("from", index).put("to", (index + by).coerceIn(0, movable - 1))) }) else null) }
    }
}

@Composable
private fun BarAction(action: JSONObject, deeds: Deeds) {
    val symbol = action.text("symbol")
    val title = action.getString("title")
    if (symbol == null) return BarText(title, !action.isOn("disabled"), action.isOn("bold")) { deeds.press(action) }
    if (!action.has("menu")) return BarButton(symbol, title, !action.isOn("disabled")) { deeds.press(action) }
    BarMenu(symbol, title) { close -> Entries(action.list("menu"), deeds, close) }
}

@Composable
private fun CupertinoMenuScope.Entries(all: List<JSONObject>, deeds: Deeds, close: () -> Unit) {
    for (entry in all) Entry(entry.getString("title"), entry.text("symbol"), close, !entry.isOn("disabled"), entry.isOn("dangerous")) { deeds.press(entry) }
}

private fun LazySectionScope.form(it: JSONObject, deeds: Deeds, move: ((Int) -> Unit)?) {
    val title = it.getString("title")
    val key = it.getString("key")
    val act = it.text("act")
    val isEnabled = !it.isOn("disabled")
    when (it.getString("kind")) {
        "fact" -> if (it.isOn("code")) row(key) {
            Text(title)
            Code(it.optString("value"), Modifier.weight(1f), TextAlign.End)
        } else fact(title, it.optString("value"), it.text("color"))
        "note" -> row(key) {
            if (it.isOn("busy")) Spinner()
            it.text("symbol")?.let { symbol -> Symbol(symbol, tint = tint(it.text("color"))) }
            if (it.isOn("code")) Code(title, Modifier.weight(1f), color = it.text("color")) else Text(title, Modifier.weight(1f).padding(vertical = 6.dp), color = tint(it.text("color")))
        }
        "link" -> link(title, it.text("value"), it.text("symbol"), it.text("detail"), isEnabled) { deeds.act(act) }
        "toggle" -> toggle(title, it.isOn("on"), it.text("detail"), isEnabled) { on -> deeds.act(act, on) }
        "pick" -> pick(title, it.list("choices").map { choice -> choice.text("id") to choice.getString("title") }, it.text("value"), isEnabled) { id -> deeds.act(act, id) }
        "button" -> button(title, it.text("symbol"), it.isOn("dangerous"), isEnabled) { deeds.press(it) }
        "action" -> it.list("buttons").first().let { action -> button(title, action.text("symbol"), action.isOn("dangerous"), !action.isOn("disabled")) { deeds.press(action) } }
        "field" -> field(title.ifEmpty { null }, it.optString("value"), it.optString("hint"), key, it.optInt("lines", 1), when (it.optString("keyboard")) { "number" -> KeyboardType.Decimal; "url" -> KeyboardType.Uri; else -> KeyboardType.Text },
            it.isOn("secret"), isEnabled, it.isOn("code"), it.text("detail"), it.text("says"), if (it.has("buttons")) ({ for (button in it.list("buttons")) Button(button, deeds) }) else null) { text -> deeds.act(act, text) }
        "card" -> card(it, key, deeds, move)
    }
}

/** Long and exact, in the letters of a typewriter. */
@Composable
private fun Code(text: String, modifier: Modifier = Modifier, align: TextAlign = TextAlign.Start, color: String? = null) = androidx.compose.foundation.text.selection.SelectionContainer(modifier) {
    Text(text, Modifier.fillMaxWidth().padding(vertical = 4.dp), fonts.footnote.copy(fontFamily = FontFamily.Monospace), tint(color), align = align)
}

/** A button in a row. */
@Composable
private fun Button(action: JSONObject, deeds: Deeds) {
    val symbol = action.text("symbol")
    val title = if (action.isOn("paste")) androidx.compose.ui.res.stringResource(android.R.string.paste) else action.getString("title")
    if (action.has("menu")) return Box {
        var isOpen by remember { mutableStateOf(false) }
        IconAction(symbol ?: "ellipsis.circle", title) { isOpen = true }
        Menu(isOpen, { isOpen = false }) { Entries(action.list("menu"), deeds) { isOpen = false } }
    }
    if (symbol != null) return IconAction(symbol, title) { deeds.press(action) }
    if (action.isOn("bold")) return Prominent(title, !action.isOn("disabled")) { deeds.press(action) }
    Text(title, Modifier.clip(CircleShape).background(colors.accent.copy(alpha = 0.12f)).clickable(!action.isOn("disabled")) { deeds.press(action) }.padding(horizontal = 14.dp, vertical = 6.dp),
        fonts.subhead, colors.accent, lines = 1, weight = FontWeight.SemiBold)
}

/** Something with a picture, words, and what can be done with it. */
private fun LazySectionScope.card(it: JSONObject, key: String, deeds: Deeds, move: ((Int) -> Unit)?) = item(key) { space ->
    val menu = it.list("menu")
    var isHeld by remember { mutableStateOf(false) }
    Box {
        Swipes(emptyList(), it.list("swipes").map { action -> SwipeAction(action.getString("title"), action.text("symbol") ?: "trash", tint(if (action.isOn("dangerous")) "red" else "indigo")) { deeds.press(action) } }) {
            Row(Modifier.fillMaxWidth().combinedClickable(enabled = it.has("act") || menu.isNotEmpty(), onLongClick = if (menu.isEmpty()) null else ({ isHeld = true })) { deeds.act(it.text("act")) }
                .heightIn(min = 44.dp).padding(space).padding(vertical = 6.dp).alpha(if (it.isOn("pale")) 0.55f else 1f), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
                Tile(it.text("picture"), it.text("symbol"), it.text("color"))
                Column(Modifier.weight(1f), Arrangement.spacedBy(3.dp)) {
                    val title = it.getString("title")
                    if (title.isNotEmpty()) FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text(title, weight = FontWeight.Medium)
                        it.text("aside")?.let { aside -> Caption(aside, Modifier.align(Alignment.Bottom)) }
                    }
                    it.text("detail")?.let { detail -> if (it.isOn("code")) Code(detail) else Caption(detail) }
                    for (more in it.strings("more")) Caption(more, color = tint("red"))
                    val chips = it.list("chips")
                    if (chips.isNotEmpty()) FlowRow(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) { for (chip in chips) Chip(chip.getString("text"), tint(chip.getString("color")), chip.text("symbol")) }
                    it.fraction("fraction")?.let { done -> Progress(done) }
                }
                it.text("value")?.let { value -> Caption(value) }
                for (button in it.list("buttons")) Button(button, deeds)
                it.optJSONObject("switch")?.let { switch -> CupertinoSwitch(switch.isOn("on"), { on -> deeds.act(switch.text("act"), on) }, Modifier.semantics { contentDescription = switch.getString("title") }) }
                if (move != null) Handle(move)
            }
        }
        Menu(isHeld, { isHeld = false }) { Entries(menu, deeds) { isHeld = false } }
    }
}

/** Dragged up or down, it takes its row along: by so many rows. */
@Composable
private fun Handle(move: (Int) -> Unit) {
    val now = rememberUpdatedState(move)
    Symbol("line.3.horizontal", Modifier.pointerInput(Unit) {
        var way = 0f
        detectDragGestures(onDragStart = { way = 0f }, onDragEnd = {
            val rows = Math.round(way / 64.dp.toPx())
            if (rows != 0) now.value(rows)
        }) { change, by -> change.consume(); way += by.y }
    }.padding(8.dp), colors.tertiaryLabel, size = 34.dp)
}

@Composable
private fun Tile(picture: String?, symbol: String?, color: String?) {
    // As small as it is shown: a small file can hold a huge picture.
    val image = remember(picture) {
        picture?.let { File(it) }?.takeIf { it.isFile }?.let { file ->
            val size = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(file.path, size)
            val most = maxOf(size.outWidth, size.outHeight)
            if (most !in 1..4096) null else BitmapFactory.decodeFile(file.path, BitmapFactory.Options().apply { inSampleSize = Integer.highestOneBit((most / 160).coerceAtLeast(1)) })?.asImageBitmap()
        }
    }
    if (image != null) return Image(image, null, Modifier.size(40.dp).clip(RoundedCornerShape(9.dp)), contentScale = ContentScale.Fit)
    if (symbol == null) return
    // One of the app's own symbols as large as a plug-in's picture where there could be one.
    if (color == "blue") Box(Modifier.size(40.dp).clip(RoundedCornerShape(9.dp)).background(colors.tertiarySystemGroupedBackground), Alignment.Center) { Symbol(symbol, tint = tint(color), size = 24.dp) }
    else Symbol(symbol, tint = tint(color ?: "accent"))
}

/** A web page with a bar that says where it is. */
@Composable
private fun ColumnScope.WebPart(web: JSONObject, deeds: Deeds) {
    if (web.text("note") != null || web.text("detail") != null) Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), Arrangement.spacedBy(2.dp)) {
        web.text("note")?.let { Text(it, style = fonts.callout) }
        web.text("detail")?.let { Caption(it) }
    }
    web.text("host")?.let { host ->
        val isSecure = web.isOn("secure")
        Row(Modifier.fillMaxWidth().background(colors.secondarySystemGroupedBackground).padding(horizontal = 14.dp, vertical = 8.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
            Symbol(if (isSecure) "lock.fill" else "exclamationmark.triangle", tint = if (isSecure) colors.secondaryLabel else tint("orange"), size = 15.dp)
            Text(host, Modifier.weight(1f), fonts.subhead, lines = 1)
            web.optJSONObject("action")?.let { action -> Text(action.getString("title"), Modifier.clickable { deeds.press(action) }, fonts.callout, colors.accent) }
            if (web.isOn("loading") && web.optDouble("progress") == 0.0) Spinner()
        }
        Box(Modifier.fillMaxWidth().height(2.dp).background(colors.separator)) {
            if (web.isOn("loading")) Box(Modifier.fillMaxWidth(web.optDouble("progress").toFloat().coerceIn(0f, 1f)).fillMaxHeight().background(colors.accent))
        }
    }
    WebView(if (web.isNull("page")) null else web.getInt("page"), Modifier.weight(1f).fillMaxWidth())
}

/** A long text, as it is. */
@Composable
private fun TextPage(title: String, file: String, back: () -> Unit) {
    val paragraphs = remember(file) { runCatching { File(file).readText().split("\n\n") }.getOrDefault(listOf(t("(license text not found)"))) }
    Page(title, back) { items(paragraphs) { Text(it, Modifier.padding(horizontal = 16.dp, vertical = 4.dp), fonts.caption1.copy(fontFamily = FontFamily.Monospace)) } }
}

/** The pages of a window over the others, one on another. */
@Composable
fun FormWindow(window: JSONObject) {
    val pages = window.strings("pages")
    val top = pages.last()
    val close = { Core.send("closePage", "page" to top); Unit }
    // A question's window closes with its own buttons only.
    val leading = Core.screens[top]?.optJSONObject("leading")
    val leave: () -> Unit = if (leading == null) close else ({ Core.send("act", "page" to top, "act" to leading.text("act"), "value" to null) })
    Sheet(leave) { key(top) { FormPage(top, close, isWindow = pages.size == 1 && leading == null) } }
}
