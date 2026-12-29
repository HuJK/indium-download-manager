package org.hujk.indium.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import dev.nucleusframework.macoscompose.components.ContextMenu
import org.hujk.indium.Core
import org.hujk.indium.DetailsScreen
import org.hujk.indium.FileLine
import org.hujk.indium.SavePlace
import org.hujk.indium.TaskLine
import org.hujk.indium.t

/** What there is to know of the picked task, and its files. */
@Composable
fun Details(task: DetailsScreen) = Box(Modifier.fillMaxSize()) {
    var renaming by remember(task.task) { mutableStateOf<FileLine?>(null) }
    var showing by remember(task.task) { mutableStateOf<FileLine?>(null) }
    Scrolling(Modifier.fillMaxSize()) {
        Column(Modifier.padding(horizontal = 16.dp, vertical = 8.dp)) {
            val deeds = rememberDeeds("task")
            if (task.folder.isEmpty()) FormGroups(task.above, deeds)
            Row(verticalAlignment = Alignment.CenterVertically) {
                if (task.folderTitle != null) SymbolButton("chevron.backward", t("Back"), size = 14.dp) {
                    Core.send("openFolder", "task" to task.task, "folder" to task.folder.substringBeforeLast('/', ""))
                }
                Head(task.folderTitle ?: t("Files"))
            }
            for (file in task.files) FileRow(task.task, file, { renaming = file }, { showing = file })
            if (task.folder.isEmpty()) {
                Gap(18.dp)
                Head(t("Details"))
                for (fact in task.says) Line(fact.title) { Value(fact.value) }
                Line(t("Engine")) { EngineBadge(task.engine, task.background) }
                for (fact in task.facts) Line(fact.title) { Value(fact.value) }
                task.saveIn?.let { place -> Line(t("Save In")) { PlaceChooser(place) { Core.send("saveTaskIn", "task" to task.task, *it) } } }
                task.manager?.let { manager ->
                    Gap(18.dp)
                    Line(t("Control")) { Value(t("Managed by \"%@\"", manager)) }
                    Row(Modifier.padding(vertical = 8.dp)) { PushButton(t("Take Back Control"), isBad = true) { Core.send("release", "task" to task.task) } }
                    Caption(t("If you take back control, the task stays and the plug-in can't touch it any more."))
                }
                if (task.below.isNotEmpty()) {
                    Gap(18.dp)
                    FormGroups(task.below, deeds)
                }
                if (task.subtasks.isNotEmpty()) {
                    Gap(18.dp)
                    Head(t("Subtasks"))
                    for (subtask in task.subtasks) SubtaskRow(subtask)
                }
            }
        }
    }
    renaming?.let { file -> RenameSheet(file.name, { renaming = null }) { Core.send("renameFile", "task" to task.task, "path" to file.path, "item" to file.id, "name" to it) } }
    // As the file is now, not as it was when this was opened.
    showing?.let { file -> FactsSheet(task.files.firstOrNull { it.id == file.id } ?: file) { showing = null } }
}

@Composable
private fun Head(title: String) = Text(title, Modifier.fillMaxWidth().padding(vertical = 6.dp), Fonts.captionStrong, Colors.second, 1)

@Composable
private fun Value(text: String) = SelectionContainer { Text(text, color = Colors.second, align = TextAlign.End) }

@Composable
private fun Line(title: String, content: @Composable () -> Unit) =
    Row(Modifier.fillMaxWidth().heightIn(min = 26.dp).lineBelow().padding(vertical = 4.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
        Text(title)
        Box(Modifier.weight(1f), Alignment.CenterEnd) { content() }
    }

@Composable
private fun FileRow(task: String, file: FileLine, onRename: () -> Unit, onDetails: () -> Unit) {
    fun send(name: String): () -> Unit = { Core.send(name, "task" to task, "path" to file.path, "item" to file.id) }
    ContextMenu(Modifier.fillMaxWidth(), trigger = {
        Row(Modifier.fillMaxWidth().lineBelow(36.dp).clickable(remember { MutableInteractionSource() }, null) {
            if (file.isFolder) Core.send("openFolder", "task" to task, "folder" to file.path) else if (file.place != null) send("openFile")() else onDetails()
        }.padding(vertical = 7.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
            Box(Modifier.width(24.dp), Alignment.Center) { Symbol(file.symbol, size = 17.dp, tint = if (file.isFolder) Colors.accent else Colors.second) }
            Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
                Text(file.name, lines = 2)
                file.fraction?.let { Bar(it, Modifier.fillMaxWidth()) }
                if (!file.isFolder) Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    file.stateText?.let { Caption(it, Modifier.alignByBaseline(), Colors.of(file.state)) }
                    file.size?.let { Caption(it, Modifier.alignByBaseline()) }
                    file.error?.let { Caption(it, Modifier.alignByBaseline(), Colors.red, 1) }
                }
            }
            if (file.isFolder) Symbol("chevron.forward", size = 12.dp, tint = Colors.third)
            if (file.canPlay) SymbolButton("play.circle.fill", t("Play"), size = 18.dp, onClick = send("play"))
        }
    }) {
        ContextEntries(listOf(
            MenuEntry(t("Open"), file.place != null, onClick = send("openFile")),
            MenuEntry(t("Show in File Explorer"), file.place != null, onClick = send("revealFile")),
            menuLine,
            *listOfNotNull(
                file.isFirst?.let { first -> MenuEntry(t(if (first) "Don't Download First" else "Download First")) { Core.send("fileFirst", "task" to task, "path" to file.path, "item" to file.id, "on" to !first) } },
                if (file.canFetchAgain) MenuEntry(t("Download Again"), onClick = send("fetchAgain")) else null,
            ).toTypedArray(),
            MenuEntry(t("Rename"), file.canChange, onClick = onRename),
            MenuEntry(t("Details"), onClick = onDetails),
            menuLine,
            MenuEntry(t("Delete"), file.canDelete, isBad = true, onClick = send("deleteFile")),
        ))
    }
}

@Composable
private fun SubtaskRow(task: TaskLine) = Column(Modifier.fillMaxWidth().lineBelow().padding(vertical = 7.dp), Arrangement.spacedBy(4.dp)) {
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(task.title, Modifier.weight(1f), lines = 2)
        EngineBadge(task.engine, task.background)
    }
    task.fraction?.let { Bar(it, Modifier.fillMaxWidth()) }
    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        Caption(task.stateText, color = Colors.of(task.state))
        Caption(task.size)
        task.trouble?.let { Caption(it, color = Colors.red, lines = 1) }
    }
}

/** The Downloads folder, a folder picked before, or another. */
@Composable
fun PlaceChooser(place: SavePlace, choose: (Array<Pair<String, Any?>>) -> Unit) = Chooser(place.name, isPlace = true) {
    place.places.map { known -> MenuEntry(known.name, known.isThere) { choose(arrayOf("place" to known.id)) } } + menuLine +
        MenuEntry(t("Choose Another Folder")) { choose(arrayOf("pick" to true)) }
}

@Composable
fun RenameSheet(name: String, onClose: () -> Unit, onRename: (String) -> Unit) = Sheet(360.dp, null, onClose) {
    var new by remember { mutableStateOf(name) }
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { focus.requestFocus() }
    fun done() {
        if (new.isNotBlank() && new != name) onRename(new)
        onClose()
    }
    Column(Modifier.padding(start = 20.dp, end = 20.dp, top = 20.dp), Arrangement.spacedBy(12.dp)) {
        Text(t("Rename"), style = Fonts.strong)
        BoxedField(name, t("Name"), focus, ::done) { new = it }
    }
    SheetButtons {
        PushButton(t("Cancel"), onClick = onClose)
        PushButton(t("Rename"), isMain = true, enabled = new.isNotBlank(), onClick = ::done)
    }
}

@Composable
private fun FactsSheet(file: FileLine, onClose: () -> Unit) = Sheet(440.dp, null, onClose) {
    Column(Modifier.padding(start = 20.dp, end = 20.dp, top = 20.dp)) {
        Text(t("Details"), Modifier.padding(bottom = 12.dp), Fonts.strong, weight = FontWeight.SemiBold)
        Lines { for (fact in file.facts) Line(fact.title) { Value(fact.value) } }
    }
    SheetButtons { PushButton(t("Done"), isMain = true, onClick = onClose) }
}

@Composable
private fun Lines(content: @Composable ColumnScope.() -> Unit) = Column(Modifier.fillMaxWidth(), content = content)
