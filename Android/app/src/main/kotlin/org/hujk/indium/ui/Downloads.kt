package org.hujk.indium.ui

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.items
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.unit.dp
import org.hujk.indium.*
import org.json.JSONObject
import zone.ien.hig.*
import java.io.File

/** App/iOS/DownloadsView.swift */
@Composable
fun DownloadsPage(home: JSONObject, pickFile: () -> Unit, isNarrowed: Boolean = false) {
    val listed = if (isNarrowed) home.strings("listed").toSet() else null
    val tasks = home.list("tasks").let { all -> if (listed == null) all else all.filter { it.getString("id") in listed } }
    val title = if (listed == null) null else home.list("filters").firstOrNull { it.getString("id") == home.getString("filter") }?.getString("title")
    Page(title ?: t("Downloads"), isGrouped = false, empty = if (tasks.isEmpty()) ({ Nothing("arrow.down.circle", t("No Downloads")) }) else null, actions = {
        if (home.isOn("opensFiles")) BarButton("document.badge.plus", t("Open File"), onClick = pickFile)
        BarButton("plus", t("New Download")) { Core.send("newTask") }
    }) {
        items(tasks, key = { it.getString("id") }) { task ->
            TaskRow(task) { Core.send("openTask", "task" to task.getString("id")) }
            CupertinoDivider(Modifier.padding(start = 56.dp))
        }
    }
}

private class TaskAction(val title: String, val symbol: String, val color: String)
private val taskActions = mapOf("pause" to TaskAction("Pause", "pause", "orange"), "resume" to TaskAction("Resume", "play", "green"), "stopSeeding" to TaskAction("Stop Seeding", "stop", "orange"))

/** App/UI/TaskRow.swift. What deletes comes from the trailing edge, the rest from the leading one; all of it is in the menu, too. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun TaskRow(task: JSONObject, onClick: (() -> Unit)?) {
    val id = task.getString("id")
    var showsMenu by remember { mutableStateOf(false) }
    var deleting by remember { mutableStateOf<Boolean?>(null) }
    val path = task.text("path")?.let(::File)
    val leading = task.strings("actions").map { name -> taskActions.getValue(name).let { SwipeAction(t(it.title), it.symbol, tint(it.color)) { Core.send(name, "task" to id) } } } + path?.let { fileSwipes(it) }.orEmpty()
    val trailing = listOf(SwipeAction(t("Remove Task (Keep Files)"), "minus.circle", tint("orange")) { deleting = false }, SwipeAction(t("Remove Task and Files"), "trash", tint("red")) { deleting = true })
    Swipes(if (onClick == null) emptyList() else leading, if (onClick == null) emptyList() else trailing) {
        Row(Modifier.fillMaxWidth().background(if (onClick == null) androidx.compose.ui.graphics.Color.Transparent else colors.systemBackground)
            .combinedClickable(enabled = onClick != null, onLongClick = { showsMenu = true }, onClick = onClick ?: {}).padding(horizontal = 16.dp, vertical = 10.dp), Arrangement.spacedBy(12.dp)) {
            val isFolder = task.isOn("isFolder")
            Box {
                Symbol(if (isFolder) "folder.fill" else "doc.fill", tint = if (isFolder) tint("blue") else colors.secondaryLabel, size = 28.dp)
                TaskMenu(task, showsMenu, { showsMenu = false }) { deleting = it }
            }
            Column(Modifier.weight(1f), Arrangement.spacedBy(6.dp)) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(task.getString("title"), Modifier.weight(1f), lines = 2)
                    EngineBadge(task.getJSONObject("engine"))
                }
                // No size, no bar: an empty one looks like 0%.
                task.fraction("fraction")?.let { Progress(it) }
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Caption(task.getString("stateText"), color = tint(task.text("state")))
                    Caption("\u00B7 " + task.getString("detail"))
                }
                task.text("rate")?.let { Caption(it) }
                task.text("trouble")?.let { Caption(it, color = tint(task.text("state")), lines = 2) }
            }
        }
    }
    deleting?.let { Remove(task, it) { deleting = null } }
}

@Composable
fun TaskMenu(task: JSONObject, isOpen: Boolean, close: () -> Unit, delete: (Boolean) -> Unit) = Menu(isOpen, close) {
    for (name in task.strings("actions")) taskActions.getValue(name).let { Entry(t(it.title), it.symbol, close) { Core.send(name, "task" to task.getString("id")) } }
    task.text("path")?.let { FileEntries(File(it), close) }
    Entry(t("Remove Task (Keep Files)"), "minus.circle", close, isDangerous = true) { delete(false) }
    Entry(t("Remove Task and Files"), "trash", close, isDangerous = true) { delete(true) }
}

@Composable
fun Remove(task: JSONObject, withFiles: Boolean, close: () -> Unit) =
    Confirm(filled("Remove \"%@\"?", task.getString("title")), t(if (withFiles) "Remove Task and Files" else "Remove Task (Keep Files)"), close) { Core.send("delete", "task" to task.getString("id"), "files" to withFiles) }

/** A text with one word in it. */
fun filled(key: String, word: String) = t(key).replace("%@", word)

/** What can be done with a file or a folder that is there. */
@Composable
fun CupertinoMenuScope.FileEntries(file: File, close: () -> Unit) {
    if (!file.isDirectory) {
        Entry(t("Open"), "eye", close) { AndroidSystem.view(file) }
        Entry(t("Share"), "square.and.arrow.up", close) { AndroidSystem.share(file) }
    }
    Entry(t("Show in Files"), "folder", close) { AndroidSystem.show(file) }
}

@Composable
fun fileSwipes(file: File): List<SwipeAction> = (if (file.isDirectory) emptyList() else listOf(SwipeAction(t("Share"), "square.and.arrow.up", tint("blue")) { AndroidSystem.share(file) })) +
    SwipeAction(t("Show in Files"), "folder", tint("indigo")) { AndroidSystem.show(file) }

/** Which engine runs the task: a moon for one that goes on in the background, a sun for one that needs the app open. */
@Composable
fun EngineBadge(engine: JSONObject) = Chip(engine.getString("name"), tint(if (engine.isOn("background")) "blue" else "orange"), if (engine.isOn("background")) "moon.zzz.fill" else "sun.max.fill")
