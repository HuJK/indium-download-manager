package org.hujk.indium

import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.ImageComposeScene
import androidx.compose.ui.InternalComposeUiApi
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.pointer.PointerButton
import androidx.compose.ui.input.pointer.PointerButtons
import androidx.compose.ui.input.pointer.PointerEventType
import androidx.compose.ui.input.pointer.PointerKeyboardModifiers
import androidx.compose.ui.platform.ClipboardManager
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.unit.Density
import org.hujk.indium.ui.FormWindowContent
import org.hujk.indium.ui.IndiumTheme
import org.hujk.indium.ui.Keys
import org.hujk.indium.ui.MainWindow
import org.hujk.indium.ui.SettingsWindow
import org.hujk.indium.ui.pluginKey
import org.jetbrains.skia.EncodedImageFormat
import java.io.File
import java.util.concurrent.ConcurrentLinkedQueue

/**
 * The program's screens without a window, for a computer nobody is signed in to: all of Swift is real, and so are the screens; they are drawn
 * into pictures, and a script does what the user would (INDIUM_SCRIPT, one step on each line):
 *
 *     wait 500                 milliseconds
 *     until done               a task is in this state (20 s at most)
 *     shot NAME                a picture, in INDIUM_SHOTS
 *     click 120 90             also: right, twice; ctrl or shift after it
 *     key Delete               also with ctrl or shift after it; held: it repeats; plugin: in the first plug-in's window; soon: the next step comes at once
 *     copy TEXT                the clipboard has this
 *     type TEXT                letters, as fast as they come
 *     send pick tasks=all      a command, as the screens send them; "all" are the ids of all tasks
 *     say                      the tasks, in words
 *     rows                     what the page in front has, by the names that `do` takes
 *     do NAME value            what a row or a button of it does; the end of its name is enough ("_" for a space)
 *     back                     leaves the page in front
 *     again WORD...            the program is started once more, with these words
 *     web                      the windows of plug-ins, and what their browsers show
 *     play                     the first film of the task that is picked, and what the player shows
 *     quit
 *
 * Serve.kt runs beside it.
 *
 * All of it is on AWT's thread: Compose tidies there what it knows of the places of things, whichever thread draws them, and now and then that
 * ended the program ("not found in RectList"). In windows the window library sees to it (its RectManagerEdtGuard).
 */
fun main() = java.awt.EventQueue.invokeAndWait(::stage)

@OptIn(ExperimentalComposeUiApi::class, InternalComposeUiApi::class)
private fun stage() {
    val shots = File(System.getenv("INDIUM_SHOTS"))
    fun own() = Core.places?.sheets?.lastOrNull { it.window == null }
    val scenes = mapOf("main" to scene(1100, 680) { Core.home?.let { MainWindow(it) } }, "settings" to scene(860, 580) { Core.settings?.let { SettingsWindow(it) } },
        "own" to scene(520, 560) { own()?.let { sheet -> Core.pages[sheet.pages.last()]?.let { FormWindowContent(sheet, sheet.pages.last(), it) } } })
    // What the user sees: the settings lie over the main window, and questions over both.
    fun frontName() = if (own() != null) "own" else if (Core.settings != null) "settings" else "main"
    fun front() = scenes.getValue(frontName())
    fun hearsFirst(event: KeyEvent) = frontName() == "main" && mainPreviewKey(event, windowKeys) { copied.getText()?.text }
    // What lies over a plug-in's window is answered first.
    fun page(): String = Core.places!!.let { all -> all.sheets.lastOrNull { sheet -> Core.windows.orEmpty().any { "plugin/${it.id}" == sheet.window } }?.pages?.last() ?: own()?.pages?.last() ?: frontName().let { name -> all.sheets.lastOrNull { it.window == name }?.pages?.last() ?: (if (name == "settings") all.settings else all.plugins).last() } }
    fun run(milliseconds: Long) {
        val end = System.nanoTime() + milliseconds * 1_000_000
        do {
            while (true) (waiting.poll() ?: break)()
            scenes.values.forEach { it.render(System.nanoTime()) }
            Thread.sleep(30)
        } while (System.nanoTime() < end)
    }
    Core.begin(waiting::add)
    val begun = System.nanoTime()
    do run(500) while (Core.home == null && System.nanoTime() - begun < 20_000_000_000)
    for (line in File(System.getenv("INDIUM_SCRIPT")).readLines()) {
        val words = line.trim().split(Regex(" +"))
        val ctrl = "ctrl" in words
        val shift = "shift" in words
        fun press(button: PointerButton) {
            val place = Offset(words[1].toFloat(), words[2].toFloat())
            val keys = PointerKeyboardModifiers(isCtrlPressed = ctrl, isShiftPressed = shift)
            front().sendPointerEvent(PointerEventType.Move, place, keyboardModifiers = keys)
            front().sendPointerEvent(PointerEventType.Press, place, buttons = PointerButtons(button == PointerButton.Primary, button == PointerButton.Secondary), keyboardModifiers = keys, button = button)
            run(40)
            front().sendPointerEvent(PointerEventType.Release, place, buttons = PointerButtons(), keyboardModifiers = keys, button = button)
            run(40)
        }
        when (words[0]) {
            "", "#" -> {}
            "wait" -> run(words[1].toLong())
            "until" -> {
                val end = System.nanoTime() + 20_000_000_000
                while (Core.home?.tasks?.any { it.state == words[1] } != true && System.nanoTime() < end) run(50)
                println("until ${words[1]}: ${System.nanoTime() < end}")
            }
            "shot" -> {
                run(400)
                File(shots, "stage-${words[1]}.png").writeBytes(front().render(System.nanoTime()).encodeToData(EncodedImageFormat.PNG)!!.bytes)
            }
            "click" -> press(PointerButton.Primary)
            "twice" -> repeat(2) { press(PointerButton.Primary) }
            "right" -> press(PointerButton.Secondary)
            "key" -> {
                val key = keys.getValue(words[1])
                // The window's own, for what nothing in it took.
                val plugin = if ("plugin" in words) Core.windows.orEmpty().first() else null
                fun hear(event: KeyEvent) {
                    if (plugin != null) pluginKey(event, windowKeys, plugin)
                    else if (!hearsFirst(event) && !front().sendKeyEvent(event)) { if (frontName() == "main") mainKey(event, windowKeys, Core.home!!) { copied.getText()?.text } else windowKeys.onKey(event) }
                }
                repeat(if ("held" in words) 5 else 1) {
                    hear(KeyEvent(key, KeyEventType.KeyDown, isCtrlPressed = ctrl, isShiftPressed = shift))
                    if ("soon" !in words) run(40)
                }
                hear(KeyEvent(key, KeyEventType.KeyUp, isCtrlPressed = ctrl, isShiftPressed = shift))
            }
            "type" -> line.trim().substringAfter(" ").forEachIndexed { i, letter ->
                // The text fields take it from an event of AWT's only.
                val typed = java.awt.event.KeyEvent(object : java.awt.Component() {}, java.awt.event.KeyEvent.KEY_TYPED, 0, 0, java.awt.event.KeyEvent.VK_UNDEFINED, letter)
                val event = KeyEvent(Key.Unknown, KeyEventType.Unknown, letter.code, nativeEvent = typed)
                if (!hearsFirst(event) && !front().sendKeyEvent(event)) { if (frontName() == "main") mainKey(event, windowKeys, Core.home!!) { copied.getText()?.text } else windowKeys.onKey(event) }
                if (i % 3 == 2) run(0)
            }
            "copy" -> copied.setText(AnnotatedString(line.trim().substringAfter(" ")))
            "send" -> Core.send(words[1], *words.drop(2).map { word ->
                val (key, value) = word.split("=", limit = 2)
                key to when { value == "all" -> Core.home?.tasks.orEmpty().map { it.id }; value == "true" || value == "false" -> value == "true"; else -> value }
            }.toTypedArray())
            "rows" -> Core.pages[page()]!!.let { form ->
                println("${page()} ${form.title}")
                for (action in listOfNotNull(form.leading) + form.bar) println("  [${action.title}]${if (action.disabled) " off" else ""} ${action.act.orEmpty()}")
                for (group in form.groups) {
                    println("  -- ${group.title.orEmpty()}")
                    for (row in group.rows) println("  ${row.kind} ${row.title}: ${(row.value ?: row.detail).orEmpty().take(70)}${if (row.on) " on" else ""}${if (row.disabled) " off" else ""} ${row.more.joinToString()} [${row.buttons.joinToString { it.title }}] <${row.act.orEmpty()}>")
                    group.note?.let { println("     ($it)") }
                }
                form.file?.let { println("  text ${File(it).name} ${File(it).length()}: ${runCatching { File(it).useLines { lines -> lines.first { line -> line.isNotBlank() } }.trim().take(90) }.getOrDefault("MISSING")}") }
            }
            "do" -> {
                val form = Core.pages[page()]!!
                val rows = form.groups.flatMap { it.rows } + listOfNotNull(form.search)
                val acts = (listOfNotNull(form.leading) + form.bar + rows.flatMap { it.buttons + it.menu + it.swipes }).flatMap { listOf(it) + it.menu }.mapNotNull { it.act } + rows.mapNotNull { it.act } + rows.mapNotNull { it.switch?.act }
                val act = acts.firstOrNull { it.replace(' ', '_') == words[1] } ?: acts.firstOrNull { it.replace(' ', '_').endsWith(words[1]) }
                if (act == null) println("no ${words[1]} on ${form.title}: ${acts.joinToString()}")
                else Core.send("act", "page" to page(), "act" to act, "value" to words.drop(2).joinToString(" ").let { when (it) { "" -> null; "on" -> true; "off" -> false; else -> it.replace("\\n", "\n") } })
            }
            "back" -> Core.send("closePage", "page" to page())
            "again" -> {
                val begun = System.nanoTime()
                val other = ProcessBuilder(listOf(ProcessHandle.current().info().command().get()) + words.drop(1)).inheritIO().start()
                println("again: ${if (other.waitFor(20, java.util.concurrent.TimeUnit.SECONDS)) "exit ${other.exitValue()}" else "it stays".also { other.destroyForcibly() }} after ${(System.nanoTime() - begun) / 1_000_000} ms")
            }
            "say" -> {
                run(300)
                Core.home?.let { home -> println("${home.page} running ${home.running} picked ${home.picked.size}"); home.tasks?.forEach { println("  ${it.title}: ${it.state} ${it.size} ${it.path ?: ""} ${it.trouble ?: ""}") } }
                println("  details: ${Core.details?.title}, sheets: ${Core.places?.sheets?.map { Core.pages[it.pages.last()]?.title }}, settings: ${Core.settings?.page}")
            }
            "web" -> Core.windows.orEmpty().forEach { window ->
                println("${window.id} ${window.title} page ${window.page} ${window.banner.orEmpty()}")
                Core.places?.sheets.orEmpty().filter { it.window == "plugin/${window.id}" }.forEach { println("  over it ${Core.pages[it.pages.last()]?.title}") }
                window.browser?.let { println("  view ${it.view} ${it.address} ${it.security} ${it.progress ?: "still"} back ${it.canGoBack} ${it.tabs.map { tab -> tab.title }} ${it.failure ?: ""} ${it.warning?.explanation.orEmpty()}") }
            }
            "play" -> {
                Core.details?.let { task -> task.files.firstOrNull { it.canPlay }?.let { Core.send("play", "task" to task.task, "item" to it.id, "path" to it.path) } ?: println("nothing to play in ${task.title}") } ?: println("no task is picked")
                run(3000)
                println(Core.player)
            }
            "quit" -> Core.send("quit")
            else -> error("unknown step: $line")
        }
    }
    // Swift ends the program.
    run(10_000)
}

private val waiting = ConcurrentLinkedQueue<() -> Unit>()
private val windowKeys = Keys()
private val keys = mapOf("Delete" to Key.Delete, "Down" to Key.DirectionDown, "Up" to Key.DirectionUp, "A" to Key.A, "Enter" to Key.Enter, "Escape" to Key.Escape,
    "Backspace" to Key.Backspace, "N" to Key.N, "T" to Key.T, "V" to Key.V, "W" to Key.W)

private fun scene(width: Int, height: Int, content: @Composable () -> Unit) =
    ImageComposeScene(width, height, Density(1f)) { CompositionLocalProvider(LocalClipboardManager provides copied) { IndiumTheme(windowKeys, false, content) } }

private val copied = object : ClipboardManager {
    private var text: AnnotatedString? = null
    override fun getText() = text
    override fun setText(annotatedString: AnnotatedString) { text = annotatedString }
}
