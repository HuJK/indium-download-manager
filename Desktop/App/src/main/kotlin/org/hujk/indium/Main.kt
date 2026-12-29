package org.hujk.indium

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.graphics.decodeToImageBitmap
import androidx.compose.ui.graphics.painter.BitmapPainter
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.WindowPlacement
import androidx.compose.ui.window.WindowPosition
import androidx.compose.ui.window.WindowState
import androidx.compose.ui.window.rememberWindowState
import dev.nucleusframework.application.NucleusApplicationScope
import dev.nucleusframework.application.nucleusApplication
import dev.nucleusframework.macoscompose.components.AlertDialog
import dev.nucleusframework.macoscompose.components.AlertType
import dev.nucleusframework.macoscompose.window.MacosDecoratedWindow
import dev.nucleusframework.window.tao.TaoScreenGeometry
import java.awt.GraphicsEnvironment
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import org.hujk.indium.ui.FormWindow
import org.hujk.indium.ui.IndiumTheme
import org.hujk.indium.ui.Keys
import org.hujk.indium.ui.MainWindow
import org.hujk.indium.ui.PlayerWindow
import org.hujk.indium.ui.PluginWindow
import org.hujk.indium.ui.SettingsWindow
import org.hujk.indium.ui.StaysDrawn
import org.hujk.indium.ui.newTask

/** Swift starts this, on a thread of its own (../Core/Sources/Indium/Java.swift), and ends it: the library's own way out would not let
 *  Swift write down where the downloads are. */
fun main() {
    expectDrops()
    screens()
}

/** What is dropped on a window comes in an event of AWT's, in a place that AWT makes only where it has a screen. On Linux it is told that there is
 *  none (Java.swift); it hears otherwise while that one place is made. */
private fun expectDrops() {
    if (!GraphicsEnvironment.isHeadless()) return
    runCatching {
        Class.forName("java.awt.Component")
        val headless = GraphicsEnvironment::class.java.getDeclaredField("headless").apply { isAccessible = true }
        headless.set(null, false)
        try { Class.forName("dev.nucleusframework.window.tao.dnd.TaoSyntheticDropContext") } finally { headless.set(null, true) }
    }.onFailure { System.err.println("files cannot be dropped: $it") }
}

private fun screens() = nucleusApplication(enableSingleInstance = false) {
    val screens = rememberCoroutineScope()
    LaunchedEffect(Unit) { Core.begin { act -> screens.launch { act() } } }
    val home = Core.home ?: return@nucleusApplication
    Main(home)
    for (window in Core.windows.orEmpty()) key(window.id) { PluginWindow(window) }
    Core.player?.let { PlayerWindow(it) }
    for (sheet in Core.places?.sheets.orEmpty()) if (sheet.window == null) key(sheet.id) { FormWindow(sheet) }
    Core.settings?.let { settings ->
        val keys = remember { Keys() }
        MacosDecoratedWindow({ Core.send("closeSettings") }, rememberKept("settings", DpSize(860.dp, 580.dp)), title = t("Settings"), icon = icon,
            minimumSize = DpSize(680.dp, 420.dp), onKeyEvent = keys::onKey) {
            StaysDrawn()
            IndiumTheme(keys) { SettingsWindow(settings) }
        }
    }
}

/** Not larger than the screen: what a window is moved and closed with would lie outside of it. */
fun fitting(size: DpSize): DpSize {
    val room = TaoScreenGeometry.primaryMonitorWorkAreaPx()?.takeIf { it.size == 4 && it[2] > 0 && it[3] > 0 } ?: return size
    val scale = TaoScreenGeometry.primaryMonitorScaleFactor().takeIf { it > 0 } ?: 1f
    return DpSize(minOf(size.width, (room[2] / scale).dp), minOf(size.height, (room[3] / scale).dp))
}

/** A window is as large as the user left it. (Not where: that screen may be gone.) */
@Composable
fun rememberKept(name: String, size: DpSize): WindowState {
    val last = remember(name) { Core.kept["window.$name"].orEmpty().split(" ") }
    fun number(i: Int) = last.getOrNull(i)?.toFloatOrNull()?.takeIf { it in 200f..10_000f }?.dp
    val state = rememberWindowState(if ("max" in last) WindowPlacement.Maximized else WindowPlacement.Floating, position = WindowPosition(Alignment.Center), size = fitting(DpSize(number(0) ?: size.width, number(1) ?: size.height)))
    LaunchedEffect(state) {
        var own = state.size
        snapshotFlow { state.size to state.placement }.collectLatest { (now, placement) ->
            delay(500)
            if (placement == WindowPlacement.Floating) own = now
            Core.keep("window.$name", "${own.width.value} ${own.height.value}" + if (placement == WindowPlacement.Floating) "" else " max")
        }
    }
    return state
}

val icon by lazy { BitmapPainter(Core::class.java.getResourceAsStream("/icon.png")!!.use { it.readAllBytes() }.decodeToImageBitmap()) }

@Composable
@Suppress("DEPRECATION")
private fun NucleusApplicationScope.Main(home: HomeScreen) {
    var asksToQuit by remember { mutableStateOf(false) }
    var isOpen by remember { mutableStateOf(true) }
    fun quit() {
        isOpen = false
        Core.send("quit")
    }
    // Only what is in a window knows the clipboard.
    var pasted by remember { mutableStateOf<() -> String?>({ null }) }
    val keys = remember { Keys() }
    MacosDecoratedWindow({ if (home.running > 0) asksToQuit = true else quit() }, rememberKept("main", DpSize(1100.dp, 680.dp)), isOpen,
        title = "Indium", icon = icon, minimumSize = DpSize(720.dp, 420.dp), onPreviewKeyEvent = { mainPreviewKey(it, keys, pasted) }, onKeyEvent = { mainKey(it, keys, home, pasted) }) {
        val clipboard = LocalClipboardManager.current
        SideEffect { pasted = { clipboard.getText()?.text } }
        StaysDrawn()
        IndiumTheme(keys) {
            MainWindow(home)
            // Quitting stops the downloads.
            if (asksToQuit) AlertDialog(true, { asksToQuit = false }, t("Downloads are running. Quit anyway?"), t("They go on when you open %@ again.", "Indium"), AlertType.Warning,
                confirmText = t("Quit"), cancelText = t("Cancel"), onConfirm = { quit() }, onCancel = { asksToQuit = false })
        }
    }
}

/** What is written while the new download's window opens is for its field. */
fun mainPreviewKey(event: KeyEvent, keys: Keys, pasted: () -> String?) = keys.onPreviewKey(event, pasted) { Core.send("noNewTask") }

/** What a key does in the main window, once for each time it is pressed. */
fun mainKey(event: KeyEvent, keys: Keys, home: HomeScreen, pasted: () -> String?): Boolean {
    if (keys.onKey(event)) return true
    if (event.type != KeyEventType.KeyDown || !event.isCtrlPressed || keys.isCovered) return false
    val act: () -> Unit = when (event.key) {
        Key.N -> { -> newTask(keys) }
        Key.O -> { -> if (home.fileEndings.isNotEmpty()) Core.send("pickFiles") }
        Key.Comma -> { -> Core.send("showSettings") }
        // Not in a field, which takes it before.
        Key.V -> pasted()?.takeIf { "://" in it || ":?" in it }?.let { { Core.send("newTaskWith", "links" to it.trim()) } } ?: return false
        else -> return false
    }
    if (!keys.isRepeat) act()
    return true
}
