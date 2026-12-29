@file:OptIn(ExperimentalCupertinoApi::class, ExperimentalFoundationApi::class)

package org.hujk.indium.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.tween
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.*
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.draw.*
import androidx.compose.ui.focus.*
import androidx.compose.ui.graphics.*
import androidx.compose.ui.graphics.vector.*
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.*
import androidx.compose.ui.text.style.*
import androidx.compose.ui.unit.*
import androidx.compose.ui.window.DialogProperties
import com.kyant.backdrop.Backdrop
import com.kyant.backdrop.backdrops.*
import org.hujk.indium.t
import org.json.*
import zone.ien.hig.*
import zone.ien.hig.section.*
import zone.ien.hig.swipebox.*
import zone.ien.hig.theme.*

// The iPhone's look: what every screen is made of. Only this file knows the library it comes from (Compose-HIG), except for
// the few parts that have one place.

// MARK: Colours and pictures

private val accents = Color(0xFF2E6BF2)

@Composable
fun IndiumTheme(isDark: Boolean = isSystemInDarkTheme(), content: @Composable () -> Unit) {
    val scheme = if (isDark) darkColorScheme(accent = accents) else lightColorScheme(accent = accents)
    CupertinoTheme(scheme) { ProvideSectionStyle(SectionStyle.InsetGrouped, content) }
}

/** The bar of the tabs. The library darkens the chosen one so much in the dark that it cannot be seen, and not at all in a light bar: it is that, with the colours of a dark one. */
@Composable
fun TabBar(modifier: Modifier, backdrop: LayerBackdrop, chosen: () -> Int, count: Int, onChoose: (Int) -> Unit, content: @Composable RowScope.() -> Unit) {
    val isDark = isSystemInDarkTheme()
    val blue = if (isDark) Color(0xFF5B8CFF) else accents
    CupertinoTheme(if (isDark) lightColorScheme(accent = blue, label = Color.White, secondaryLabel = Color.White) else lightColorScheme(accent = blue)) {
        CupertinoNavigationBar(modifier, if (!isDark) CupertinoNavigationBarDefaults.colors() else CupertinoNavigationBarDefaults.colors(containerColor = Color(0xFF6C7076).copy(alpha = 0.36f), unselectedIconColor = Color.White, unselectedTextColor = Color.White),
            backdrop = backdrop, selectedTabIndex = chosen, onTabSelected = onChoose, tabsCount = count, content = content)
    }
}

val colors @Composable get() = CupertinoTheme.colorScheme
val fonts @Composable get() = CupertinoTheme.typography

/** The system's colours by name, as Swift sends them. */
@Composable
fun tint(name: String?): Color = when (name) {
    "blue", "downloading", "seeding" -> CupertinoColors.systemBlue
    "green", "completed" -> CupertinoColors.systemGreen
    "red", "failed", "error", "fatal" -> CupertinoColors.systemRed
    "orange", "needsForeground", "needsUser", "warn" -> CupertinoColors.systemOrange
    "indigo" -> CupertinoColors.systemIndigo
    "gray" -> CupertinoColors.systemGray
    "accent" -> colors.accent
    "primary" -> colors.label
    else -> colors.secondaryLabel
}

private val pictures = HashMap<String, ImageVector>()

/** There is a picture for it. Plug-ins may name any of Apple's: a row goes without one that is not known here. */
fun isDrawn(symbol: String) = symbol in symbols

/** The picture for one of the shared code's symbols (Symbols.kt). */
fun picture(name: String): ImageVector = pictures.getOrPut(name) {
    val data = symbols[name] ?: symbols.getValue("questionmark.circle")
    val nodes = PathParser().parsePathString(data.removePrefix("+")).toNodes()
    val ink = SolidColor(Color.Black)
    ImageVector.Builder(name, 24.dp, 24.dp, 24f, 24f)
        .addPath(nodes, fill = if (data.startsWith("+")) ink else null, stroke = ink, strokeLineWidth = 2f, strokeLineCap = StrokeCap.Round, strokeLineJoin = StrokeJoin.Round).build()
}

@Composable
fun Symbol(name: String, modifier: Modifier = Modifier, tint: Color = LocalContentColor.current, says: String? = null, size: Dp = 22.dp) =
    CupertinoIcon(picture(name), says, modifier.size(size), tint)

@Composable
fun Text(text: String, modifier: Modifier = Modifier, style: TextStyle = LocalTextStyle.current, color: Color = Color.Unspecified, lines: Int = Int.MAX_VALUE, align: TextAlign = TextAlign.Unspecified, weight: FontWeight? = null) =
    CupertinoText(text, modifier, color = color, style = style, maxLines = lines, overflow = TextOverflow.Ellipsis, textAlign = align, fontWeight = weight)

/** Small and grey, below or beside something. */
@Composable
fun Caption(text: String, modifier: Modifier = Modifier, color: Color = colors.secondaryLabel, lines: Int = Int.MAX_VALUE) = Text(text, modifier, fonts.footnote, color, lines)

// What Swift sent.
fun JSONObject.text(key: String): String? = if (isNull(key)) null else optString(key)
fun JSONObject.isOn(key: String): Boolean = optBoolean(key)
fun JSONObject.list(key: String): List<JSONObject> = optJSONArray(key)?.let { all -> List(all.length()) { all.getJSONObject(it) } }.orEmpty()
fun JSONObject.strings(key: String): List<String> = optJSONArray(key).strings()
fun JSONObject.fraction(key: String): Float? = if (isNull(key)) null else optDouble(key).toFloat()
fun JSONArray?.strings(): List<String> = this?.let { all -> List(all.length()) { all.getString(it) } }.orEmpty()

// MARK: Pages

private val LocalBar = compositionLocalOf<LayerBackdrop?> { null }
/** How much the tab bar covers of a page. */
val LocalBottomBar = compositionLocalOf { 0.dp }

/** A page of its own, with its title above it: rows, or something that fills it (`fill`). */
@Composable
fun Page(title: String, back: (() -> Unit)? = null, isLarge: Boolean = back == null, isGrouped: Boolean = true, backTitle: String = t("Back"),
         leading: (@Composable () -> Unit)? = null, actions: (@Composable RowScope.() -> Unit)? = null, state: LazyListState = rememberLazyListState(),
         empty: (@Composable () -> Unit)? = null, fill: (@Composable ColumnScope.() -> Unit)? = null, content: LazyListScope.() -> Unit) {
    if (back != null) BackHandler(onBack = back)
    val sidebar = LocalSidebar.current
    val isLarge = isLarge && !isWide
    val ground = if (isGrouped) colors.systemGroupedBackground else colors.systemBackground
    val backdrop = rememberLayerBackdrop {
        drawRect(ground)
        drawContent()
    }
    CupertinoScaffold(containerColor = ground, hasNavigationTitle = isLarge, topBar = {
        CompositionLocalProvider(LocalBar provides backdrop) {
            CupertinoTopAppBar(title = { Text(title, lines = 1) }, backdrop = backdrop,
                navigationIcon = if (leading != null) leading else if (back != null) ({ BarButton("chevron.backward", backTitle, onClick = back) })
                    else if (sidebar != null) ({ BarButton("sidebar.leading", t("Sidebar"), onClick = sidebar) }) else null, actions = actions)
        }
    }) { space ->
        if (fill != null) return@CupertinoScaffold Column(Modifier.fillMaxSize().padding(top = space.calculateTopPadding()), content = fill)
        Box(Modifier.fillMaxSize().layerBackdrop(backdrop)) {
            val bottom = maxOf(space.calculateBottomPadding(), LocalBottomBar.current) + 16.dp
            LazyColumn(Modifier.fillMaxSize().cupertinoScrollEdge(state).imePadding(), state, PaddingValues(top = space.calculateTopPadding(), bottom = bottom)) {
                if (isLarge) item(key = "title") { CupertinoNavigationTitle { Text(title) } }
                if (empty == null) content()
            }
            if (empty != null) Box(Modifier.fillMaxSize().padding(space), Alignment.Center) { empty() }
        }
    }
}

/** What a page shows when there is nothing. */
@Composable
fun Nothing(symbol: String, title: String, detail: String? = null, action: (@Composable () -> Unit)? = null) =
    CupertinoEmptyState(title = { Text(title) }, icon = { Symbol(symbol, size = 48.dp, tint = colors.secondaryLabel) }, description = if (detail == null && action == null) null else ({
        Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(16.dp)) {
            detail?.let { Text(it) }
            action?.invoke()
        }
    }))

/** A round button in a page's bar. */
@Composable
fun BarButton(symbol: String, says: String, isEnabled: Boolean = true, onClick: () -> Unit) {
    val backdrop = LocalBar.current ?: rememberLayerBackdrop()
    CupertinoLiquidIconButton(onClick, Modifier.padding(horizontal = 4.dp).semantics { contentDescription = says }, isEnabled, backdrop = backdrop) { Symbol(symbol) }
}

/** The same with a word in it. */
@Composable
fun BarText(title: String, isEnabled: Boolean = true, isBold: Boolean = false, onClick: () -> Unit) {
    val backdrop = LocalBar.current ?: rememberLayerBackdrop()
    CupertinoLiquidButton(onClick, Modifier.padding(horizontal = 4.dp), isEnabled, backdrop = backdrop) { Text(title, lines = 1, weight = if (isBold) FontWeight.SemiBold else null) }
}

/** A button of a bar that opens a menu. */
@Composable
fun BarMenu(symbol: String, says: String, content: @Composable CupertinoMenuScope.(close: () -> Unit) -> Unit) = Box {
    var isOpen by remember { mutableStateOf(false) }
    BarButton(symbol, says) { isOpen = true }
    Menu(isOpen, { isOpen = false }) { content { isOpen = false } }
}

/** Over the whole page, from below. It closes with the system's gesture, too. */
@Composable
fun Sheet(close: () -> Unit, content: @Composable () -> Unit) {
    // In the dark what lies over something is a little lighter.
    val scheme = if (isSystemInDarkTheme()) darkColorScheme(accent = accents, systemBackground = Color(0xFF1C1C1E), systemGroupedBackground = Color(0xFF1C1C1E), secondarySystemGroupedBackground = Color(0xFF2C2C2E)) else colors
    CupertinoTheme(scheme) { ProvideSectionStyle(SectionStyle.InsetGrouped) { SheetWindow(close, content) } }
}

@Composable
private fun SheetWindow(close: () -> Unit, content: @Composable () -> Unit) {
    val offset = remember { Animatable(1f) }
    // Nobody writes on the page behind it.
    val focus = LocalFocusManager.current
    LaunchedEffect(Unit) {
        focus.clearFocus()
        offset.animateTo(0f, tween(320))
    }
    BackHandler(onBack = close)
    Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.3f * (1 - offset.value))).pointerInput(Unit) {}) {
        CompositionLocalProvider(LocalBottomBar provides 0.dp) {
            val slide = Modifier.graphicsLayer { translationY = offset.value * size.height }
            // Where there is room, a window in the middle.
            if (isWide) Box(Modifier.align(Alignment.Center).safeDrawingPadding().padding(24.dp).widthIn(max = 600.dp).heightIn(max = 760.dp).fillMaxSize().then(slide).clip(RoundedCornerShape(34.dp)).background(colors.systemGroupedBackground)) {
                CompositionLocalProvider(LocalSidebar provides null) { content() }
            } else Box(Modifier.statusBarsPadding().padding(top = 6.dp).fillMaxSize().then(slide)
                .clip(RoundedCornerShape(topStart = 34.dp, topEnd = 34.dp)).background(colors.systemGroupedBackground).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)).consumeWindowInsets(WindowInsets.statusBars)) { content() }
        }
    }
}

// MARK: Rows of a grouped list

/** Rows on a card, with a heading above and a remark below. */
fun LazyListScope.group(title: String? = null, note: String? = null, isBad: Boolean = false, symbol: String? = null, content: LazySectionScope.() -> Unit) =
    section(title = title?.let { { Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        symbol?.let { Symbol(it, tint = colors.secondaryLabel, size = 18.dp) }
        Text(it)
    } } }, caption = note?.let { { Text(it, color = if (isBad) CupertinoColors.systemRed else Color.Unspecified) } }, content = content)

/** A row that is made for one place. */
fun LazySectionScope.row(key: Any? = null, onClick: (() -> Unit)? = null, onHold: (() -> Unit)? = null, isEnabled: Boolean = true, content: @Composable RowScope.() -> Unit) = item(key) { space ->
    val click = if (onClick == null && onHold == null) Modifier else Modifier.combinedClickable(enabled = isEnabled, onLongClick = onHold, onClick = onClick ?: {})
    Row(Modifier.fillMaxWidth().then(click).heightIn(min = 44.dp).padding(space).alpha(if (isEnabled) 1f else 0.4f), Arrangement.spacedBy(12.dp), Alignment.CenterVertically, content = content)
}

@Composable
private fun RowScope.Value(value: String, lines: Int = 4) = androidx.compose.foundation.text.selection.SelectionContainer(Modifier.weight(1f)) {
    Text(value, Modifier.fillMaxWidth(), color = colors.secondaryLabel, align = TextAlign.End, lines = lines)
}

fun LazySectionScope.fact(title: String, value: String, color: String? = null) = row {
    Text(title)
    if (color == null) Value(value) else Text(value, Modifier.weight(1f), color = tint(color), align = TextAlign.End)
}
fun LazySectionScope.facts(all: List<JSONObject>) = all.forEach { fact(it.getString("title"), it.getString("value"), it.text("color")) }

fun LazySectionScope.link(title: String, value: String? = null, symbol: String? = null, detail: String? = null, isEnabled: Boolean = true, onClick: () -> Unit) = row(onClick = onClick, isEnabled = isEnabled) {
    symbol?.let { Symbol(it, tint = colors.accent) }
    Column(Modifier.weight(1f)) {
        Text(title)
        detail?.let { Caption(it) }
    }
    value?.let { Text(it, color = colors.secondaryLabel, lines = 1) }
    Symbol("chevron.forward", tint = colors.tertiaryLabel, size = 16.dp)
}

fun LazySectionScope.toggle(title: String, isOn: Boolean, detail: String? = null, isEnabled: Boolean = true, symbol: String? = null, onChange: (Boolean) -> Unit) = row(isEnabled = isEnabled) {
    symbol?.let { Symbol(it, tint = tint("accent")) }
    Column(Modifier.weight(1f)) {
        Text(title)
        detail?.let { Caption(it) }
    }
    Toggle(title, isOn, isEnabled, onChange)
}

/**
 * The drawn one only shows how it is. By itself it would also take a touch that scrolls the page for one that was meant for it, and
 * leave every touch to the row it is in as well.
 * @param says what it is for whoever has the screen read out.
 */
@Composable
fun Toggle(says: String, isOn: Boolean, isEnabled: Boolean = true, onChange: (Boolean) -> Unit) = Box {
    val haptic = LocalHapticFeedback.current
    var way by remember { mutableFloatStateOf(0f) }
    fun change(on: Boolean) {
        haptic.performHapticFeedback(if (on) HapticFeedbackType.ToggleOn else HapticFeedbackType.ToggleOff)
        onChange(on)
    }
    CupertinoSwitch(isOn, {}, Modifier.clearAndSetSemantics {}, enabled = isEnabled)
    Box(Modifier.matchParentSize()
        .draggable(rememberDraggableState { way += it }, Orientation.Horizontal, isEnabled, onDragStarted = { way = 0f }, onDragStopped = { if (way != 0f && way > 0 != isOn) change(!isOn) })
        .toggleable(isOn, null, null, isEnabled, Role.Switch) { change(it) }
        .semantics { contentDescription = says })
}

/** One of several, in a menu. */
fun <T> LazySectionScope.pick(title: String, choices: List<Pair<T, String>>, chosen: T, isEnabled: Boolean = true, symbol: String? = null, onPick: (T) -> Unit) = item(null) { space ->
    var isOpen by remember { mutableStateOf(false) }
    Row(Modifier.fillMaxWidth().clickable(isEnabled) { isOpen = true }.heightIn(min = 44.dp).padding(space), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
        symbol?.let { Symbol(it, Modifier.padding(end = 6.dp), tint = tint("accent")) }
        Text(title, Modifier.weight(1f))
        Text(choices.firstOrNull { it.first == chosen }?.second ?: "", Modifier.widthIn(max = 220.dp), color = colors.secondaryLabel, align = TextAlign.End, lines = 2)
        Box {
            Symbol("chevron.up.down", tint = colors.tertiaryLabel, size = 16.dp)
            Menu(isOpen, { isOpen = false }) {
                for ((value, name) in choices) MenuPickerAction(value == chosen, { isOpen = false; onPick(value) }, selectionIcon = { if (value == chosen) Symbol("checkmark", size = 16.dp) }) { Text(name) }
            }
        }
    }
}

fun LazySectionScope.button(title: String, symbol: String? = null, isDangerous: Boolean = false, isEnabled: Boolean = true, onClick: () -> Unit) = row(onClick = onClick, isEnabled = isEnabled) {
    val color = if (isDangerous) CupertinoColors.systemRed else colors.accent
    symbol?.let { Symbol(it, tint = color) }
    Text(title, Modifier.weight(1f), color = color)
}

fun LazySectionScope.note(text: String, color: String? = null) = row { Text(text, Modifier.weight(1f), color = if (color == null) colors.secondaryLabel else tint(color)) }

/** A field: with a title, its text is on the right. Swift has the text (`Echo`). */
fun LazySectionScope.field(title: String?, value: String, hint: String = "", key: Any? = null, lines: Int = 1, keyboard: KeyboardType = KeyboardType.Text, isSecret: Boolean = false,
                           isEnabled: Boolean = true, isCode: Boolean = false, above: String? = null, says: String? = null, trailing: (@Composable () -> Unit)? = null, onChange: (String) -> Unit) = row(key ?: title) {
    title?.let { Text(it) }
    Column(Modifier.weight(1f)) {
        above?.let { Caption(it, Modifier.padding(top = 6.dp)) }
        Field(value, hint, Modifier.fillMaxWidth().semantics { contentDescription = title ?: above ?: says ?: hint }, lines, keyboard, isSecret, if (title == null) TextAlign.Start else TextAlign.End, isEnabled, isCode, onChange)
    }
    trailing?.invoke()
}

/** What the user writes is there at once; its echo from Swift, which comes later, changes nothing. `lines` 0: as many as there are. */
@Composable
fun Field(value: String, hint: String, modifier: Modifier = Modifier, lines: Int = 1, keyboard: KeyboardType = KeyboardType.Text, isSecret: Boolean = false, align: TextAlign = TextAlign.Start,
          isEnabled: Boolean = true, isCode: Boolean = false, onChange: (String) -> Unit) {
    var text by remember { mutableStateOf(value) }
    val sent = remember { ArrayDeque<String>() }
    LaunchedEffect(value) {
        val echo = sent.indexOf(value)
        if (echo >= 0) repeat(echo + 1) { sent.removeFirst() } else { sent.clear(); text = value }
    }
    val style = fonts.body.copy(color = colors.label, textAlign = align, fontFamily = if (isCode) androidx.compose.ui.text.font.FontFamily.Monospace else fonts.body.fontFamily)
    BasicTextField(text, { new ->
        val old = text
        text = new
        if (new != old) { sent.addLast(new); onChange(new) }
    }, modifier.padding(vertical = 10.dp), isEnabled, textStyle = style, singleLine = lines == 1, maxLines = if (lines == 1) 1 else 8, minLines = lines.coerceAtLeast(1), cursorBrush = SolidColor(colors.accent),
        visualTransformation = if (isSecret) PasswordVisualTransformation() else VisualTransformation.None,
        keyboardOptions = KeyboardOptions(KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = if (isSecret) KeyboardType.Password else keyboard)) { inner ->
        // One line is only as wide as its text.
        Box(contentAlignment = if (align == TextAlign.End) Alignment.CenterEnd else Alignment.TopStart) {
            if (text.isEmpty()) Text(hint, Modifier.fillMaxWidth(), style, colors.placeholderText, lines = lines.coerceAtLeast(1))
            inner()
        }
    }
}

/** A box to look for something. (The library's says to a screen reader in Korean what clears it.) */
@Composable
fun Search(text: String, hint: String, onChange: (String) -> Unit) =
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp).background(colors.tertiarySystemFill, CircleShape).padding(horizontal = 14.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        Symbol("magnifyingglass", size = 18.dp, tint = colors.secondaryLabel)
        Field(text, hint, Modifier.weight(1f).semantics { contentDescription = hint }, onChange = onChange)
        if (text.isNotEmpty()) Symbol("xmark.circle.fill", Modifier.clickable { onChange("") }, colors.secondaryLabel, t("Clear"), 18.dp)
    }

@Composable
fun Segments(names: List<String>, chosen: Int, modifier: Modifier = Modifier, onPick: (Int) -> Unit) = CupertinoSegmentedControl(chosen, modifier.fillMaxWidth()) {
    names.forEachIndexed { index, name -> CupertinoSegmentedControlTab({ onPick(index) }, index == chosen) { Text(name, lines = 1) } }
}

/** A word on a colour. */
@Composable
fun Chip(text: String, color: Color, symbol: String? = null) = Row(Modifier.background(color.copy(alpha = 0.12f), CircleShape).padding(horizontal = 7.dp, vertical = 3.dp), Arrangement.spacedBy(3.dp), Alignment.CenterVertically) {
    symbol?.let { Symbol(it, tint = color, size = 11.dp) }
    Text(text, style = fonts.caption2, color = color, lines = 1, weight = FontWeight.SemiBold)
}

@Composable
fun Progress(done: Float) = CupertinoProgressIndicator(done.coerceIn(0f, 1f), Modifier.fillMaxWidth())

@Composable
fun Spinner() = CupertinoActivityIndicator()

@Composable
fun Prominent(title: String, isEnabled: Boolean = true, onClick: () -> Unit) = CupertinoButton(onClick, enabled = isEnabled, size = CupertinoButtonSize.Small) { Text(title, lines = 1) }

/** A picture that is a button, in a row. */
@Composable
fun IconAction(symbol: String, says: String, tint: Color = colors.accent, size: Dp = 24.dp, onClick: () -> Unit) =
    Box(Modifier.size(40.dp).clip(CircleShape).clickable(onClickLabel = says, onClick = onClick), Alignment.Center) { Symbol(symbol, tint = tint, says = says, size = size) }

// MARK: Menus, questions

/** Of what lies over a page. Nearly opaque: a web page behind it is not blurred. */
val floatingColor @Composable get() = colors.secondarySystemGroupedBackground.copy(alpha = 0.95f)

@Composable
fun Menu(isOpen: Boolean, close: () -> Unit, content: @Composable CupertinoMenuScope.() -> Unit) = CupertinoDropdownMenu(isOpen, close, containerColor = floatingColor, content = content)

@Composable
fun CupertinoMenuScope.Entry(title: String, symbol: String?, close: () -> Unit, isEnabled: Boolean = true, isDangerous: Boolean = false, action: () -> Unit) =
    MenuAction({ close(); action() }, enabled = isEnabled, contentColor = if (isDangerous) CupertinoColors.systemRed else colors.label, trailingIcon = symbol?.let { { Symbol(it, size = 20.dp) } }) { Text(title) }

/** A row's actions to its sides, and the row. */
class SwipeAction(val title: String, val symbol: String, val color: Color, val action: () -> Unit)

@Composable
fun Swipes(leading: List<SwipeAction>, trailing: List<SwipeAction>, content: @Composable () -> Unit) {
    if (leading.isEmpty() && trailing.isEmpty()) return content()
    // It wants to know how high the row is.
    val density = LocalDensity.current
    var height by remember { mutableStateOf(64.dp) }
    // It shows the row only once it knows how far that can go: until then the row is there without it.
    var isReady by remember { mutableStateOf(false) }
    Box {
        CupertinoSwipeBox(height = height, startToEndFullSwipeEnabled = false, endToStartFullSwipeEnabled = false, actionItemBuilder = {
            for (it in leading) start { CupertinoSwipeBoxItem(it.color, it.action, icon = picture(it.symbol), onClickLabel = it.title) }
            for (it in trailing) end { CupertinoSwipeBoxItem(it.color, it.action, icon = picture(it.symbol), onClickLabel = it.title) }
        }) { Box(Modifier.layout { row, space ->
            // The library's own margins at the sides: a row has them already.
            val margin = CupertinoSectionDefaults.PaddingValues.calculateLeftPadding(LayoutDirection.Ltr).roundToPx()
            val placed = row.measure(space.copy(minWidth = space.maxWidth + 2 * margin, maxWidth = space.maxWidth + 2 * margin))
            layout(space.maxWidth, placed.height) { placed.place(-margin, 0) }
        }.wrapContentHeight(Alignment.Top, unbounded = true).onSizeChanged { height = with(density) { it.height.toDp() }; isReady = true }) { content() } }
        if (!isReady) content()
    }
}

/** A question with its answers; the last of `buttons` does not need to be "Cancel". */
@Composable
fun Alert(title: String, message: String? = null, close: () -> Unit, buttons: AlertDialogActionsScope.() -> Unit) =
    CupertinoAlertDialog(close, title = { Text(title) }, message = message?.let { { Text(it) } }, containerColor = floatingColor, buttons = buttons)

/** Something goes only after the user said so. */
@Composable
fun Confirm(title: String, button: String, close: () -> Unit, message: String? = null, action: () -> Unit) = Alert(title, message, close) {
    cancel(close) { Text(t("Cancel")) }
    destructive({ close(); action() }) { Text(button) }
}

/** Asks for a text. */
@Composable
fun Ask(title: String, value: String, button: String, message: String? = null, hint: String = "", isSecret: Boolean = false, close: () -> Unit, action: (String) -> Unit) {
    // Of a file's name all but its ending is selected, as in the Files app.
    val stem = value.lastIndexOf('.').takeIf { it > 0 } ?: value.length
    var field by remember { mutableStateOf(TextFieldValue(value, TextRange(0, stem))) }
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { focus.requestFocus() }
    CupertinoAlertDialog(close, title = { Text(title) }, containerColor = floatingColor, message = {
        Column(horizontalAlignment = Alignment.CenterHorizontally) {
            message?.let { Text(it) }
            CupertinoBorderedTextField(field, { field = it }, Modifier.fillMaxWidth().padding(top = 8.dp).focusRequester(focus), singleLine = true, placeholder = { Text(hint) },
                visualTransformation = if (isSecret) PasswordVisualTransformation() else VisualTransformation.None, keyboardOptions = KeyboardOptions(KeyboardCapitalization.None, autoCorrectEnabled = false))
        }
    }) {
        cancel(close) { Text(t("Cancel")) }
        default({ close(); action(field.text) }, field.text.isNotBlank()) { Text(button) }
    }
}
