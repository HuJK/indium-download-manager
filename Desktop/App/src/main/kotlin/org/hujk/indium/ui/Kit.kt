package org.hujk.indium.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.hoverable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsHoveredAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.PathParser
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isAltPressed
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import dev.nucleusframework.macoscompose.components.ContextMenuItem
import dev.nucleusframework.macoscompose.components.ContextMenuSeparator
import dev.nucleusframework.macoscompose.components.DropdownMenu
import dev.nucleusframework.macoscompose.components.DropdownMenuItem
import dev.nucleusframework.macoscompose.components.Switch
import dev.nucleusframework.macoscompose.components.VerticalScrollbar
import dev.nucleusframework.macoscompose.components.rememberScrollbarState
import dev.nucleusframework.macoscompose.icons.Icon
import dev.nucleusframework.macoscompose.theme.ControlSize
import dev.nucleusframework.macoscompose.theme.LocalContentColor
import dev.nucleusframework.macoscompose.theme.LocalControlSize
import dev.nucleusframework.macoscompose.theme.LocalTextStyle
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.launch
import org.hujk.indium.t

private val pictures = HashMap<String, ImageVector>()

/** The Mac has these empty in a toolbar. */
private val own = mapOf("play" to "M7 4.5v15l12-7.5z", "pause" to "M9 5v14M15 5v14")

internal val isLinux = System.getProperty("os.name") == "Linux"

/** What the system's own program for files is called; on Linux every desktop has another. */
val showInFolder get() = if (isLinux) t("Show in Folder") else t("Show in File Explorer")

/** There is a picture for it. Plug-ins may name any of Apple's: a row goes without one that is not known here. */
fun isDrawn(symbol: String) = symbol in own || symbol in symbols

/** The picture for one of the shared code's symbols (Symbols.kt). */
fun picture(name: String): ImageVector = pictures.getOrPut(name) {
    val data = own[name] ?: symbols[name] ?: symbols.getValue("questionmark.circle")
    val nodes = PathParser().parsePathString(data.removePrefix("+")).toNodes()
    val ink = SolidColor(Color.Black)
    // Thinner than Lucide has them: beside the Mac's text.
    ImageVector.Builder(name, 24.dp, 24.dp, 24f, 24f)
        .addPath(nodes, fill = if (data.startsWith("+")) ink else null, stroke = ink, strokeLineWidth = 1.6f, strokeLineCap = StrokeCap.Round, strokeLineJoin = StrokeJoin.Round).build()
}

@Composable
fun Symbol(name: String, modifier: Modifier = Modifier, tint: Color = LocalContentColor.current, says: String? = null, size: Dp = 16.dp) =
    Icon(picture(name), says, modifier.size(size), tint)

@Composable
fun Text(text: String, modifier: Modifier = Modifier, style: TextStyle = LocalTextStyle.current, color: Color = LocalContentColor.current, lines: Int = Int.MAX_VALUE,
         align: TextAlign? = null, weight: FontWeight? = null, overflow: TextOverflow = TextOverflow.Ellipsis) =
    dev.nucleusframework.macoscompose.components.Text(text, modifier, color, style = style, maxLines = lines, textAlign = align, fontWeight = weight, overflow = overflow)

/** Small and grey, below or beside something. */
@Composable
fun Caption(text: String, modifier: Modifier = Modifier, color: Color = Colors.second, lines: Int = Int.MAX_VALUE) = Text(text, modifier, Fonts.caption, color, lines)

/** How far it is. */
@Composable
fun Bar(fraction: Double, modifier: Modifier = Modifier, color: Color = Colors.accent) {
    val track = if (Colors.dark) Color.White.copy(alpha = 0.12f) else Color.Black.copy(alpha = 0.08f)
    Box(modifier.height(6.dp).drawBehind {
        val round = CornerRadius(size.height / 2)
        drawRoundRect(track, cornerRadius = round)
        drawRoundRect(color, size = Size(maxOf(size.height, size.width * fraction.toFloat().coerceIn(0f, 1f)), size.height), cornerRadius = round)
    })
}

@Composable
fun Modifier.lineBelow(start: Dp = 0.dp, end: Dp = 0.dp, on: Boolean = true): Modifier {
    val color = Colors.line
    return if (!on) this else drawBehind { drawLine(color, Offset(start.toPx(), size.height - 0.5f), Offset(size.width - end.toPx(), size.height - 0.5f), 1f) }
}

// MARK: Buttons

/** The Mac's push button. */
@Composable
fun PushButton(text: String, modifier: Modifier = Modifier, enabled: Boolean = true, isMain: Boolean = false, isBad: Boolean = false, symbol: String? = null, onClick: () -> Unit) {
    val source = remember { MutableInteractionSource() }
    val isHovered by source.collectIsHoveredAsState()
    // The main one is blue only in the window in front.
    val fills = isMain && inFront && enabled
    val ink = if (!enabled) Colors.third else if (fills) Color.White else if (isBad) Colors.red else Colors.text
    Row(modifier.height(24.dp).clip(RoundedCornerShape(6.dp))
        .background(if (fills) Colors.accent else Colors.button).background(if (isHovered && enabled) Colors.button else Color.Transparent)
        .hoverable(source).clickable(source, null, enabled, role = Role.Button, onClick = onClick).padding(horizontal = 14.dp), Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally), Alignment.CenterVertically) {
        symbol?.let { Symbol(it, size = 14.dp, tint = ink) }
        Text(text, color = ink, lines = 1, weight = if (isMain) FontWeight.Medium else null)
    }
}

/** A symbol one can click. */
@Composable
fun SymbolButton(symbol: String, says: String, modifier: Modifier = Modifier, enabled: Boolean = true, size: Dp = 16.dp, tint: Color = Colors.second, onClick: () -> Unit) {
    val source = remember { MutableInteractionSource() }
    val isHovered by source.collectIsHoveredAsState()
    Box(modifier.size(size + 10.dp).clip(RoundedCornerShape(6.dp)).background(if (isHovered && enabled) Colors.button else Color.Transparent)
        .hoverable(source).clickable(source, null, enabled, role = Role.Button, onClick = onClick), Alignment.Center) {
        Symbol(symbol, says = says, size = size, tint = if (enabled) tint else Colors.third)
    }
}

/** Which engine runs the task: a moon for one that goes on in the background, a sun for one that needs the app open. */
@Composable
fun EngineBadge(name: String, background: Boolean) = Chip(name, if (background) Colors.accent else Colors.orange, if (background) "moon.zzz.fill" else "sun.max.fill")

@Composable
fun Chip(text: String, color: Color, symbol: String? = null) =
    Row(Modifier.clip(CircleShape).background(color.copy(alpha = 0.13f)).padding(horizontal = 7.dp, vertical = 3.dp), Arrangement.spacedBy(3.dp), Alignment.CenterVertically) {
        if (symbol != null) Symbol(symbol, size = 11.dp, tint = color)
        Text(text, style = Fonts.captionStrong, color = color, lines = 1)
    }

// MARK: Menus

/** What a menu has; `onClick` null: a line between others. */
class MenuEntry(val text: String, val enabled: Boolean = true, val isBad: Boolean = false, val isOn: Boolean? = null, val onClick: (() -> Unit)?)

val menuLine = MenuEntry("", onClick = null)

/** (The kit's menus forget the window's font.) */
@Composable
private fun EntryText(entry: MenuEntry) = Text(entry.text, style = Fonts.body, color = LocalTextStyle.current.color, lines = 1)

@Composable
fun ContextEntries(entries: List<MenuEntry>) = entries.forEach { entry ->
    if (entry.onClick == null) ContextMenuSeparator() else ContextMenuItem(entry.onClick, entry.enabled, entry.isBad) { EntryText(entry) }
}

/** What opens a menu below itself. */
@Composable
fun MenuOpener(entries: () -> List<MenuEntry>, opener: @Composable (open: () -> Unit) -> Unit) {
    var isOpen by remember { mutableStateOf(false) }
    var height by remember { mutableStateOf(0) }
    if (isOpen) CoversPages()
    Box(Modifier.onSizeChanged { height = it.height }) {
        opener { isOpen = true }
        DropdownMenu(isOpen, { isOpen = false }, offset = IntOffset(0, height)) {
            val all = remember { entries() }
            val hasMarks = all.any { it.isOn != null }
            all.forEach { entry ->
                if (entry.onClick == null) ContextMenuSeparator() else DropdownMenuItem({ isOpen = false; entry.onClick.invoke() }, entry.enabled, entry.isBad,
                    leadingIcon = if (hasMarks) ({ Symbol("checkmark", Modifier.alpha(if (entry.isOn == true) 1f else 0f), size = 12.dp, tint = LocalTextStyle.current.color) }) else null) { EntryText(entry) }
            }
        }
    }
}

/** One of several: what is chosen, and a round button that shows the others. */
@Composable
fun Chooser(shown: String, modifier: Modifier = Modifier, isPlace: Boolean = false, entries: () -> List<MenuEntry>) = MenuOpener(entries) { open ->
    Row(modifier.clickable(remember { MutableInteractionSource() }, null, role = Role.DropdownList, onClick = open), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        Text(shown, Modifier.weight(1f, fill = false), lines = 1)
        Box(Modifier.size(20.dp).clip(CircleShape).background(Colors.button), Alignment.Center) { Symbol(if (isPlace) "chevron.down" else "chevron.up.down", size = 12.dp, tint = Colors.text) }
    }
}

// MARK: Rows in groups, as in the settings

@Composable
fun Group(title: String? = null, note: String? = null, noteColor: Color = Colors.second, symbol: String? = null, rows: List<@Composable () -> Unit>) = Column(Modifier.fillMaxWidth().padding(bottom = 20.dp)) {
    if (title != null) Row(Modifier.padding(start = 10.dp, bottom = 10.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        symbol?.let { Symbol(it) }
        Text(title, style = Fonts.strong)
    }
    if (rows.isNotEmpty()) Column(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(Colors.group)) {
        rows.forEachIndexed { i, row -> Box(Modifier.fillMaxWidth().lineBelow(10.dp, 10.dp, i < rows.lastIndex)) { row() } }
    }
    if (note != null) Caption(note, Modifier.padding(start = 10.dp, end = 10.dp, top = 8.dp), noteColor)
}

/** "name: something". */
@Composable
fun FormRow(title: String, symbol: String? = null, content: @Composable RowScope.() -> Unit) = Row(Modifier.fillMaxWidth().heightIn(min = 38.dp).padding(horizontal = 10.dp, vertical = 6.dp), Arrangement.spacedBy(16.dp), Alignment.CenterVertically) {
    if (symbol == null) Text(title) else Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        Symbol(symbol, tint = Colors.accent)
        Text(title)
    }
    Row(Modifier.weight(1f), Arrangement.End, Alignment.CenterVertically, content)
}

@Composable
fun ToggleRow(title: String, isOn: Boolean, enabled: Boolean = true, onChange: (Boolean) -> Unit) = FormRow(title) {
    CompositionLocalProvider(LocalControlSize provides ControlSize.Small) { Switch(isOn, onChange, enabled = enabled, showStateIndicators = false) }
}

// MARK: Text the user writes

/** What stands in a field now, also before it is drawn, and how to change it. */
class Written(private val field: MutableState<TextFieldValue>, private val change: (TextFieldValue) -> Unit) {
    val now get() = field.value
    operator fun component1() = field.value
    operator fun component2() = change
}

/** What is written here goes to Swift, and comes back a little later: what the user wrote meanwhile stays.
 *  @param isPicked all of it is picked at first, to write something else. */
@Composable
fun rememberWritten(value: String, isPicked: Boolean, send: (String) -> Unit): Written {
    val state = remember { mutableStateOf(TextFieldValue(value, if (isPicked) TextRange(0, value.length) else TextRange(value.length))) }
    var field by state
    val onTheWay = remember { ArrayDeque<String>() }
    val first = remember { arrayOf<String?>(value) }
    LaunchedEffect(value) {
        // What it was made with is in it. (The user may have written since.)
        if (first[0].also { first[0] = null } == value) return@LaunchedEffect
        val i = onTheWay.indexOf(value)
        if (i >= 0) repeat(i + 1) { onTheWay.removeFirst() } else if (value != field.text) {
            onTheWay.clear()
            field = TextFieldValue(value, TextRange(value.length))
        }
    }
    return Written(state) { new ->
        if (new.text != field.text) {
            onTheWay.addLast(new.text)
            send(new.text)
        }
        field = new
    }
}

@Composable
@Suppress("DEPRECATION") // The new clipboard has no plain text that is the same on all systems.
fun Field(value: String, says: String, modifier: Modifier = Modifier, hint: String = "", align: TextAlign = TextAlign.Start, lines: IntRange = 1..1, focus: FocusRequester? = null,
          isSecret: Boolean = false, isCode: Boolean = false, enabled: Boolean = true, onEnter: (() -> Unit)? = null, onChange: (String) -> Unit) {
    val written = rememberWritten(value, focus != null, onChange)
    val (field, change) = written
    val keys = LocalKeys.current
    val write by rememberUpdatedState { cut: Int, keyed: String ->
        var (has, from, to) = written.now.run { Triple(this.text, selection.min, selection.max) }
        repeat(cut) {
            if (from == to && from > 0) from = has.offsetByCodePoints(from, -1)
            has = has.removeRange(from, to)
            to = from
        }
        var text = if (onEnter != null) keyed.substringBefore(ENTER) else keyed.replace("$ENTER", if (lines.last > 1) "\n" else "")
        if (lines.last == 1) text = text.trimEnd('\n').replace('\n', ' ')
        change(TextFieldValue(has.replaceRange(from, to, text), TextRange(from + text.length)))
        if (ENTER in keyed) onEnter?.invoke()
    }
    if (focus != null) {
        DisposableEffect(focus) {
            keys.fields[focus] = { cut, text -> write(cut, text) }
            onDispose { keys.fields.remove(focus) }
        }
    }
    val hears = if (focus == null) Modifier else Modifier.onFocusChanged { if (it.isFocused) keys.focused = focus else if (keys.focused === focus) keys.focused = null }
    val held = remember { Held() }
    // Compose goes on from what is drawn. A letter right after Ctrl+V took the place of all that was pasted, and Backspace right after a letter did nothing.
    val clipboard = LocalClipboardManager.current
    val scope = rememberCoroutineScope()
    val early = remember { arrayOf<Early?>(null) }
    val first = Modifier.onPreviewKeyEvent { event ->
        val repeats = held.repeats(event)
        val pasted = { clipboard.getText()?.text }
        early[0]?.let { return@onPreviewKeyEvent it.hears(event, pasted) }
        if (event.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
        if (if (event.isPaste) pasted() != null else event.key == Key.Backspace && !event.isCtrlPressed && !event.isAltPressed && written.now !== field) {
            val now = Early(isThere = true).also { early[0] = it }
            now.hears(event, pasted)
            scope.launch(start = CoroutineStart.UNDISPATCHED) { try { now.writeTo { cut, text -> write(cut, text) } } finally { early[0] = null } }
            return@onPreviewKeyEvent true
        }
        (event.key == Key.Enter && onEnter != null).also { if (it && !repeats) onEnter?.invoke() }
    }
    BasicTextField(field, change, modifier.then(hears).then(if (focus != null) Modifier.focusRequester(focus) else Modifier).then(first).semantics { contentDescription = says },
        enabled = enabled, visualTransformation = if (isSecret) PasswordVisualTransformation() else VisualTransformation.None,
        textStyle = (if (isCode) Fonts.mono else Fonts.body).copy(color = if (enabled) Colors.text else Colors.second, textAlign = align), singleLine = lines.last == 1, minLines = lines.first, maxLines = lines.last, cursorBrush = SolidColor(Colors.accent)) { inner ->
        Box(contentAlignment = if (align == TextAlign.End) Alignment.TopEnd else Alignment.TopStart) {
            if (field.text.isEmpty()) Text(hint, color = Colors.third, lines = 1)
            inner()
        }
    }
}

/** A field with an edge, where it stands alone. */
@Composable
fun BoxedField(value: String, says: String, focus: FocusRequester, onEnter: () -> Unit, onChange: (String) -> Unit) =
    Box(Modifier.fillMaxWidth().clip(RoundedCornerShape(6.dp)).background(Colors.page).border(1.dp, Colors.line, RoundedCornerShape(6.dp)).padding(horizontal = 8.dp, vertical = 5.dp)) {
        Field(value, says, Modifier.fillMaxWidth(), focus = focus, onEnter = onEnter, onChange = onChange)
    }

// MARK: What scrolls, and what lies over the window

@Composable
fun Scrolling(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) = Box(modifier) {
    val state = rememberScrollState()
    Column(Modifier.fillMaxSize().verticalScroll(state), content = content)
    VerticalScrollbar(rememberScrollbarState(state), Modifier.align(Alignment.CenterEnd).fillMaxHeight())
}

/** A window over the window. */
@Composable
fun Sheet(width: Dp, height: Dp?, onClose: () -> Unit, content: @Composable ColumnScope.() -> Unit) {
    CoversPages()
    OnEscape(onClose)
    Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = if (Colors.dark) 0.45f else 0.2f))
        // Nothing below gets the clicks.
        .clickable(remember { MutableInteractionSource() }, null) {}.padding(24.dp), Alignment.Center) {
        val shape = RoundedCornerShape(20.dp)
        Column(Modifier.widthIn(max = width).fillMaxWidth().then(if (height != null) Modifier.heightIn(max = height).fillMaxHeight() else Modifier)
            .shadow(30.dp, shape).clip(shape).background(if (Colors.dark) Color(0xFF242424) else Color.White).border(0.5.dp, Colors.line, shape)
            .clickable(remember { MutableInteractionSource() }, null) {}, content = content)
    }
}

/** The buttons at the bottom of a sheet. */
@Composable
fun SheetButtons(content: @Composable RowScope.() -> Unit) = Row(Modifier.fillMaxWidth().padding(16.dp), Arrangement.spacedBy(8.dp, Alignment.End), Alignment.CenterVertically, content)

/** Nothing to show. */
@Composable
fun Nothing(text: String, symbol: String) = Column(Modifier.fillMaxSize(), Arrangement.Center, Alignment.CenterHorizontally) {
    Symbol(symbol, size = 44.dp, tint = Colors.third)
    Spacer(Modifier.height(10.dp))
    Text(text, style = Fonts.title, color = Colors.second)
}

@Composable
fun Gap(size: Dp) = Spacer(Modifier.size(size))

@Composable
fun WideGap(size: Dp) = Spacer(Modifier.width(size))
