package org.hujk.indium

import androidx.compose.runtime.Composable
import androidx.compose.ui.ImageComposeScene
import androidx.compose.ui.unit.Density
import org.hujk.indium.ui.FormWindowContent
import org.hujk.indium.ui.IndiumTheme
import org.hujk.indium.ui.Keys
import org.hujk.indium.ui.MainWindow
import org.hujk.indium.ui.SettingsWindow
import org.jetbrains.skia.EncodedImageFormat
import java.io.File

/** Pictures of the screens, with what the Mac's own pictures show: to lay side by side. Arguments: a folder, and a table of texts. */
fun main(args: Array<String>) {
    val folder = File(args[0]).apply { mkdirs() }
    val texts = args.getOrNull(1)?.takeIf { it.isNotEmpty() }?.let { file ->
        Regex("^\"(.*)\" = \"(.*)\";$", RegexOption.MULTILINE).findAll(File(file).readText()).associate { it.groupValues[1].replace("\\\"", "\"") to it.groupValues[2].replace("\\\"", "\"") }
    }.orEmpty()
    fun text(key: String) = texts[key] ?: key.substringBefore("||")
    Core.stage = ::text

    val done = TaskLine("a", "file.bin", "completed", text("Done"), "300 KB", "Dec 26, 2026 at 2:06 PM", "HTTP", 300_000, 1.0, false, true, path = "x", isActive = false, hasLink = true)
    val runs = TaskLine("b", "slow.bin", "downloading", text("Downloading"), "41.9 MB", "Dec 26, 2026 at 2:07 PM", "HTTP", 41_900_000, 2.0, false, true, fraction = 0.35, rate = "2.1 MB/s", isActive = true, hasLink = true)
    val folderTask = TaskLine("c", "Big Buck Bunny", "paused", text("Paused"), "691 MB", "Dec 25, 2026 at 9:12 AM", "HTTP", 691_000_000, 0.5, true, false, fraction = 0.6, isActive = false, hasLink = true)
    val failed = TaskLine("d", "\u96FB\u5F71\u9810\u544A\u7247.mp4", "failed", text("Failed"), "12 MB", "Dec 24, 2026 at 9:12 AM", "HTTP", 12_000_000, 0.4, false, true, isActive = false, hasLink = true)
    val tasks = listOf(runs, done, folderTask, failed)
    val home = HomeScreen("all", listOf(HomeScreen.Filter("all", text("All"), "tray.full", 4), HomeScreen.Filter("unfinished", text("Downloading"), "arrow.down.circle", 2),
        HomeScreen.Filter("waiting", text("Needs You"), "exclamationmark.circle", 1), HomeScreen.Filter("done", text("Done"), "checkmark.circle", 1)), 0, tasks, listOf("b"), true,
        "2.1 MB/s", emptyList(), true, true, text("Download added: %@").replace("%@", "slow.bin"), false, running = 1, mainCalls = 0)
    val places = SavePlace(text("Downloads"), "", listOf(SavePlace.Known(null, text("Downloads"), true)))
    // A task with stages, of an engine that has fields of its own.
    val progress = FormGroup(rows = listOf(FormLine("card", "progress", text("Downloading"), detail = "14.7 MB / 41.9 MB \u00B7 \u2193 2.1 MB/s", fraction = 0.35, buttons = listOf(FormAction(text("Task Options"), "gearshape", act = "x")))))
    val details = DetailsScreen("b", "slow.bin", "", null, listOf(FileLine("1", "slow.bin", "slow.bin", false, "doc.fill", "14.7 MB", text("Downloading"), "downloading", null, 0.35, null, canChange = true, canDelete = true, canFetchAgain = false, isFirst = false, canPlay = false, isAll = true, facts = emptyList())),
        listOf(Fact(text("Upload Speed"), "120 KB/s")), "HTTP", true, listOf(Fact(text("Type"), text("File")), Fact(text("From Address"), "http://127.0.0.1.nip.io:8791/slow.bin"), Fact(text("Created"), "Dec 26, 2026 at 2:06 PM")), places, null, emptyList(), above = listOf(progress))
    // Pages as Swift would send them.
    fun fact(title: String, value: String) = FormLine("fact", title, title, value = value)
    fun field(title: String, value: String, hint: String = "", lines: Int = 1) = FormLine("field", title, title, act = "x", value = value, hint = hint, lines = lines)
    fun toggle(title: String, on: Boolean) = FormLine("toggle", title, title, act = "x", on = on)
    fun pick(title: String, value: String) = FormLine("pick", title, title, act = "x", value = value, choices = listOf(FormLine.Choice(value, value)))
    val pages = mapOf(
        "new" to FormScreen(text("New Download||window"), FormAction(text("Cancel"), act = "x"), listOf(FormAction(text("Download"), bold = true, act = "x")), groups = listOf(
            FormGroup(text("Links (One per Line)"), rows = listOf(field("", "http://127.0.0.1.nip.io:8791/file.bin?c", lines = 2).copy(buttons = listOf(FormAction(text("Paste"), "clipboard", paste = true, act = "x"))))),
            FormGroup(text("Task"), text("Saved to: %@").replace("%@", text("Downloads") + " \u203A file.bin"), rows = listOf(field(text("Task Name"), "", "file.bin"), field(text("File Name"), "", "file.bin"),
                FormLine("menu", "in", text("Save In"), value = text("Downloads")), FormLine("link", "fw", text("Firewall"), act = "x", value = text("Unrestricted")))),
            FormGroup(rows = listOf(pick(text("Engine"), text("Automatic - %@").replace("%@", text("HTTP (background download)"))))),
            FormGroup(text("Parameters for the Engine"), rows = listOf(FormLine("button", "more", text("Fill In Other Parameters (%lld)").replace("%lld", "7"), act = "x"))))),
        "plugins" to FormScreen(text("Plug-ins"), bar = listOf(FormAction(text("Manage"), act = "x")), list = true, groups = listOf(FormGroup(rows = listOf(
            FormLine("card", "1", "ed2k", symbol = "puzzlepiece.extension", color = "blue", aside = "0.1.0", detail = "Download ed2k links", buttons = listOf(FormAction(text("Settings"), "slider.horizontal.3", act = "x"))),
            FormLine("card", "2", "Web Downloads", symbol = "safari", color = "blue", aside = "0.5.0", detail = "Download files from web pages", chips = listOf(FormLine.FormChip(text("Browser"), "blue"), FormLine.FormChip(text("Unsigned"), "orange")),
                buttons = listOf(FormAction(text("Settings"), "slider.horizontal.3", act = "x"), FormAction(text("Run"), bold = true, act = "x"))))))),
        "options" to FormScreen(text("Task Options"), FormAction(text("Close"), act = "x"), groups = listOf(
            FormGroup("Download limit for this task (KB/s)", "0 or empty = only the overall limit applies.", "arrow.down.circle", rows = listOf(field("", ""))),
            FormGroup(rows = listOf(toggle("Download in order (watch while downloading)", true).copy(symbol = "list.bullet.below.rectangle"))),
            FormGroup(rows = listOf(pick("When done", "Follow settings").copy(symbol = "arrow.up.arrow.down"))))),
        "general" to FormScreen(text("General"), groups = listOf(FormGroup(text("Downloads"), rows = listOf(pick(text("Simultaneous Downloads"), "5"), pick(text("Simultaneous Files per Task"), "16"))),
            FormGroup(text("Plug-ins"), rows = listOf(toggle(text("Search Uninstalled Plug-ins"), true), toggle(text("Show Uninstalled Plug-ins"), false))))),
        "question" to FormScreen("Archive password", FormAction(text("Cancel"), act = "x"), listOf(FormAction(text("Send"), bold = true, act = "x")), groups = listOf(
            FormGroup(note = text("Asked by the plug-in \"%@\"").replace("%@", "Asker"), rows = listOf(FormLine("note", "m", "This file has a password"))), FormGroup("Password", rows = listOf(field("", "abc").copy(secret = true))))))
    Core.pages.putAll(pages)

    for (dark in listOf(false, true)) {
        val shade = if (dark) "-dark" else ""
        Core.home = home; Core.details = details; Core.places = PlacesScreen(listOf("plugins"), listOf("general"), emptyList())
        picture(folder, "main$shade", 1100, 680, dark) { MainWindow(Core.home!!) }
        Core.places = Core.places!!.copy(sheets = listOf(PlacesScreen.Sheet(listOf("new"), "main", false)))
        picture(folder, "newtask$shade", 1100, 680, dark) { MainWindow(Core.home!!) }
        Core.places = Core.places!!.copy(sheets = emptyList()); Core.details = null
        Core.home = home.copy(deletion = HomeScreen.Remove(text("Remove \"%@\"?").replace("%@", "slow.bin"), text("Remove Task and Files")), banner = null)
        picture(folder, "delete$shade", 1100, 680, dark) { MainWindow(Core.home!!) }
        Core.home = home.copy(page = "plugins", tasks = null, picked = emptyList(), banner = null, rate = null)
        picture(folder, "plugins$shade", 1100, 680, dark) { MainWindow(Core.home!!) }
        val settings = SettingsScreen(listOf(Triple("general", "General", "gearshape"), Triple("firewall", "Firewall", "flame"), Triple("sources", "Sources", "shippingbox"), Triple("log", "Log", "doc.text"), Triple("about", "About", "info.circle"))
            .map { SettingsScreen.Page(it.first, text(it.second), it.third) }, listOf(SettingsScreen.Page("plugin/1", "ed2k"), SettingsScreen.Page("plugin/2", "Web Downloads")), "general", 0)
        picture(folder, "settings$shade", 860, 580, dark) { SettingsWindow(settings) }
        picture(folder, "options$shade", 520, 560, dark) { FormWindowContent(PlacesScreen.Sheet(listOf("options"), null, true), "options", pages.getValue("options")) }
        picture(folder, "question$shade", 520, 560, dark) { FormWindowContent(PlacesScreen.Sheet(listOf("question"), null, true), "question", pages.getValue("question")) }
    }
}

private fun picture(folder: File, name: String, width: Int, height: Int, dark: Boolean, content: @Composable () -> Unit) {
    val scene = ImageComposeScene(width * 2, height * 2, Density(2f)) { IndiumTheme(Keys(), dark, content) }
    // What moves gets a start, and then all the time it wants.
    for (time in listOf(0L, 20, 40, 2000, 2020, 4000)) scene.render(time * 1_000_000)
    File(folder, "$name.png").writeBytes(scene.render(4_020_000_000L).encodeToData(EncodedImageFormat.PNG)!!.bytes)
    println(name)
    scene.close()
}
