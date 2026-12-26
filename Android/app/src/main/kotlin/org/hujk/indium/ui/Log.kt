package org.hujk.indium.ui

import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import org.hujk.indium.*
import org.json.JSONObject
import java.text.DateFormat
import java.util.Date

/** The last entries of a plug-in's log, or of the app's, newest first (App/UI/LogView.swift). */
@Composable
fun LogPage(plugin: String? = null, back: () -> Unit) {
    var lines by remember { mutableStateOf(Core.send("log", "plugin" to plugin)?.let { JSONObject(it).list("lines") }.orEmpty()) }
    val time = remember { DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.MEDIUM) }
    Page(t("Log"), back, actions = {
        if (lines.isNotEmpty()) {
            BarButton("square.and.arrow.up", t("Share")) { AndroidSystem.shareText(lines.reversed().joinToString("\n") { it.getString("shared") }) }
            BarText(t("Clear")) { Core.send("clearLog", "plugin" to plugin); lines = emptyList() }
        }
    }) {
        group {
            if (lines.isEmpty()) note(t("No Log Entries"))
            for (line in lines) row {
                Column(Modifier.weight(1f).padding(vertical = 4.dp)) {
                    Text(listOf(time.format(Date((line.getDouble("time") * 1000).toLong())), line.getString("by"), line.getString("level")).joinToString("  "), style = fonts.caption2, color = colors.secondaryLabel)
                    androidx.compose.foundation.text.selection.SelectionContainer {
                        Text(line.getString("text"), style = fonts.caption1.copy(fontFamily = FontFamily.Monospace), color = if (line.getString("level") in listOf("debug", "info")) colors.label else tint(line.getString("level")))
                    }
                }
            }
        }
    }
}
