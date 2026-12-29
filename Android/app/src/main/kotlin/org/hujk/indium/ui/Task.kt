package org.hujk.indium.ui

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.unit.dp
import org.hujk.indium.*
import org.json.JSONObject
import zone.ien.hig.section.LazySectionScope
import java.io.File

/** A task, or a folder of its files (App/UI/TaskDetailView.swift, FileList.swift). */
@Composable
fun TaskPage(page: JSONObject) {
    val id = page.getString("task")
    val line = page.optJSONObject("line")
    var isRenaming by remember { mutableStateOf(false) }
    var deleting by remember { mutableStateOf<Boolean?>(null) }
    val files = remember { FileState() }
    val path = line?.text("path")?.let(::File)
    val rows = rememberRows("task")
    // Beside the list there is nothing to go back to: the page is put away.
    val leading: (@Composable () -> Unit)? = if (isWide && line != null) ({ BarButton("sidebar.trailing", t("Hide Details")) { Core.send("back") } }) else null
    Page(page.getString("title"), { Core.send("back") }, leading = leading, empty = if (page.isOn("isGone")) ({ Nothing("trash", t("Task Removed")) }) else null, actions = if (line == null) null else ({
        when (val action = line.strings("actions").firstOrNull()) {
            "pause" -> BarButton("pause", t("Pause")) { Core.send(action, "task" to id) }
            "resume" -> BarButton("play", t("Resume")) { Core.send(action, "task" to id) }
        }
        if (path != null && !path.isFolder) BarButton("square.and.arrow.up", t("Share")) { AndroidSystem.share(path) }
        BarMenu("ellipsis", t("Options")) { close ->
            Entry(t("Rename"), "pencil", close) { isRenaming = true }
            path?.let { Entry(t("Show in Files"), "folder", close) { AndroidSystem.show(it) } }
            Entry(t("Remove Task (Keep Files)"), "minus.circle", close, isDangerous = true) { deleting = false }
            Entry(t("Remove Task and Files"), "trash", close, isDangerous = true) { deleting = true }
        }
    })) {
        rows(page.list("top"))
        group(t("Files")) { page.list("files").forEach { file(id, it, files) } }
        if (line != null) group(t("Details")) { facts(page.list("facts")) }
        rows(page.list("bottom"))
        val subtasks = page.list("subtasks")
        if (subtasks.isNotEmpty()) group(t("Subtasks")) { subtasks.forEach { row { TaskRow(it, onClick = null) } } }
    }
    if (isRenaming) Ask(t("Rename"), page.getString("title"), t("Rename"), close = { isRenaming = false }) { Core.send("renameTask", "task" to id, "name" to it) }
    deleting?.let { withFiles -> line?.let { Remove(it, withFiles) { deleting = null } } }
    files.Windows(id)
}

/** What is open about one of the files. */
private class FileState {
    var renaming by mutableStateOf<JSONObject?>(null)
    var deleting by mutableStateOf<JSONObject?>(null)
    var fetching by mutableStateOf<JSONObject?>(null)
    var details by mutableStateOf<JSONObject?>(null)

    fun name(task: String, file: JSONObject) = arrayOf<Pair<String, Any?>>("task" to task, "path" to file.getString("path"), "item" to file.getString("id"))

    @Composable
    fun Windows(task: String) {
        renaming?.let { file -> Ask(t("Rename"), file.getString("name"), t("Rename"), close = { renaming = null }) { Core.send("renameFile", *name(task, file), "name" to it) } }
        deleting?.let { file -> Confirm(filled("Delete \"%@\"?", file.getString("name")), t(if (file.isOn("isAll")) "Remove Task and Files" else "Delete"), { deleting = null }) { Core.send("deleteFile", *name(task, file)) } }
        fetching?.let { file -> Confirm(filled("Delete \"%@\" and download it again?", file.getString("name")), t("Download Again"), { fetching = null }) { Core.send("fetchAgain", *name(task, file)) } }
        details?.let { file ->
            Sheet({ details = null }) { Page(t("Details"), leading = {}, isLarge = false, actions = { BarText(t("Done"), isBold = true) { details = null } }) { group { facts(file.list("facts")) } } }
        }
    }
}

private fun LazySectionScope.file(task: String, file: JSONObject, state: FileState) = item(file.getString("id")) { space ->
    var showsMenu by remember { mutableStateOf(false) }
    val place = file.text("place")?.let(::File)
    val isFolder = file.isOn("isFolder")
    val canChange = file.isOn("canChange")
    val canDelete = file.isOn("canDelete")
    Swipes(place?.let { fileSwipes(it) }.orEmpty(), listOfNotNull(if (canChange) SwipeAction(t("Rename"), "pencil", tint("orange")) { state.renaming = file } else null, if (canDelete) SwipeAction(t("Delete"), "trash", tint("red")) { state.deleting = file } else null)) {
        FileLine(file, space, { showsMenu = true }) {
            when {
                isFolder -> Core.send("openFolder", *state.name(task, file))
                place != null -> AndroidSystem.view(place)
                else -> state.details = file
            }
        }
        Menu(showsMenu, { showsMenu = false }) {
            val close = { showsMenu = false }
            place?.let { FileEntries(it, close) }
            if (!file.isNull("isFirst")) file.isOn("isFirst").let { first ->
                Entry(t(if (first) "Don't Download First" else "Download First"), if (first) "minus.circle" else "arrow.up", close) { Core.send("fileFirst", *state.name(task, file), "on" to !first) }
            }
            if (file.isOn("canFetchAgain")) Entry(t("Download Again"), "arrow.clockwise", close) { state.fetching = file }
            Entry(t("Rename"), "pencil", close, canChange) { state.renaming = file }
            Entry(t("Details"), "info.circle", close) { state.details = file }
            Entry(t("Delete"), "trash", close, canDelete, isDangerous = true) { state.deleting = file }
        }
    }
}

@OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
private fun FileLine(file: JSONObject, space: PaddingValues, onHold: () -> Unit, onClick: () -> Unit) {
    val isFolder = file.isOn("isFolder")
    Row(Modifier.fillMaxWidth().then(Modifier.background(colors.secondarySystemGroupedBackground)).combinedClickable(onLongClick = onHold, onClick = onClick).heightIn(min = 44.dp).padding(space), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
        Symbol(if (isFolder) "folder.fill" else file.text("symbol") ?: "doc.fill", tint = if (isFolder) tint("blue") else colors.secondaryLabel)
        Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
            Text(file.getString("name"), lines = 2)
            file.fraction("fraction")?.let { Progress(it) }
            if (!isFolder) Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                file.text("stateText")?.let { Caption(it, color = tint(file.text("state"))) }
                file.text("size")?.let { Caption(it) }
                file.text("error")?.let { Caption(it, color = tint("red"), lines = 1) }
            }
        }
        if (isFolder) Symbol("chevron.forward", tint = colors.tertiaryLabel, size = 16.dp)
        if (file.isOn("canPlay")) IconAction("play.circle.fill", t("Play")) { Core.send("play", "task" to file.getString("task"), "path" to file.getString("path"), "item" to file.getString("id")) }
    }
}
