package org.hujk.indium

import kotlinx.serialization.Serializable

// What Swift sends (../Core/Sources/Indium/Screens.swift). What is missing there is null here.

@Serializable
data class TaskLine(
    val id: String, val title: String, val state: String, val stateText: String, val size: String, val created: String, val engine: String,
    val bytes: Long, val time: Double, val isFolder: Boolean, val background: Boolean, val fraction: Double? = null, val rate: String? = null,
    val trouble: String? = null, val path: String? = null, val isActive: Boolean, val hasLink: Boolean,
) {
    val runs get() = isActive && state != "seeding"
    val stopped get() = state == "paused" || state == "failed" || state == "needsForeground"
}

@Serializable
data class HomeScreen(
    val page: String, val filters: List<Filter>, val pluginUpdates: Int, val tasks: List<TaskLine>? = null, val picked: List<String>,
    val showsDetails: Boolean, val rate: String? = null, val fileEndings: List<String>, val canPauseAll: Boolean, val canResumeAll: Boolean,
    val banner: String? = null, val bannerTappable: Boolean, val notice: Notice? = null, val deletion: Remove? = null, val running: Int, val mainCalls: Int,
) {
    @Serializable data class Filter(val id: String, val title: String, val icon: String, val count: Int)
    @Serializable data class Notice(val title: String, val text: String, val action: String? = null)
    @Serializable data class Remove(val title: String, val button: String)
}

@Serializable
data class Fact(val title: String, val value: String)

@Serializable
data class FileLine(
    val id: String, val name: String, val path: String, val isFolder: Boolean, val symbol: String, val size: String? = null, val stateText: String? = null,
    val state: String? = null, val error: String? = null, val fraction: Double? = null, val place: String? = null, val canChange: Boolean, val canDelete: Boolean, val canFetchAgain: Boolean, val isFirst: Boolean? = null,
    val canPlay: Boolean, val isAll: Boolean, val facts: List<Fact>,
)

@Serializable
data class SavePlace(val name: String, val path: String, val places: List<Known>) {
    @Serializable data class Known(val id: String? = null, val name: String, val isThere: Boolean)
}

@Serializable
data class DetailsScreen(
    val task: String, val title: String, val folder: String, val folderTitle: String? = null, val files: List<FileLine>,
    val says: List<Fact> = emptyList(), val engine: String, val background: Boolean, val facts: List<Fact>, val saveIn: SavePlace? = null,
    val manager: String? = null, val subtasks: List<TaskLine>, val above: List<FormGroup> = emptyList(), val below: List<FormGroup> = emptyList(),
)

/** The settings' list; what is beside it is a page of its own. */
@Serializable
data class SettingsScreen(val pages: List<Page>, val plugins: List<Page>, val page: String, val calls: Int) {
    @Serializable data class Page(val id: String, val title: String, val symbol: String? = null)
}

/** Which pages are open: names in `Core.pages`. */
@Serializable
data class PlacesScreen(val plugins: List<String>, val settings: List<String>, val sheets: List<Sheet>) {
    /** `window`: the one it lies over; null: it has a window of its own. `isHeld`: only its own buttons close it. */
    @Serializable data class Sheet(val pages: List<String>, val window: String? = null, val isHeld: Boolean) { val id get() = pages.first() }
}

// Pages made of rows (Packages/DMApp/Sources/DMApp/Rows/Form.swift).

@Serializable
data class FormScreen(
    val title: String, val leading: FormAction? = null, val bar: List<FormAction> = emptyList(), val search: FormLine? = null, val segments: FormLine? = null,
    val empty: Empty? = null, val web: Web? = null, val log: List<LogLine>? = null, val file: String? = null, val list: Boolean = false, val groups: List<FormGroup> = emptyList(),
) {
    @Serializable data class Empty(val symbol: String, val title: String, val detail: String? = null)
    @Serializable data class LogLine(val time: String, val by: String, val bad: Boolean, val text: String)
    @Serializable data class Web(
        val page: String? = null, val host: String? = null, val secure: Boolean, val loading: Boolean, val progress: Double, val action: FormAction? = null,
        val note: String? = null, val detail: String? = null,
    )
}

/** `movable`: so many rows from the first can change their places. */
@Serializable
data class FormGroup(val title: String? = null, val note: String? = null, val symbol: String? = null, val bad: Boolean = false, val rows: List<FormLine>, val movable: Int = 0, val move: String? = null)

@Serializable
data class FormLine(
    val kind: String, val key: String, val title: String, val act: String? = null, val value: String? = null, val detail: String? = null, val more: List<String> = emptyList(),
    val symbol: String? = null, val color: String? = null, val picture: String? = null, val aside: String? = null, val pale: Boolean = false, val busy: Boolean = false,
    val switch: Toggle? = null, val on: Boolean = false, val disabled: Boolean = false, val dangerous: Boolean = false, val secret: Boolean = false, val code: Boolean = false,
    val choices: List<Choice> = emptyList(), val hint: String = "", val says: String = "", val lines: Int = 1, val chips: List<FormChip> = emptyList(), val fraction: Double? = null,
    val confirm: FormAction.Confirm? = null, val buttons: List<FormAction> = emptyList(), val menu: List<FormAction> = emptyList(), val swipes: List<FormAction> = emptyList(),
) {
    @Serializable data class Toggle(val title: String, val on: Boolean, val act: String)
    @Serializable data class Choice(val id: String? = null, val title: String)
    @Serializable data class FormChip(val text: String, val color: String, val symbol: String? = null)
}

@Serializable
data class FormAction(
    val title: String, val symbol: String? = null, val detail: String? = null, val disabled: Boolean = false, val dangerous: Boolean = false, val bold: Boolean = false,
    val paste: Boolean = false, val confirm: Confirm? = null, val ask: Ask? = null, val act: String? = null, val menu: List<FormAction> = emptyList(),
) {
    @Serializable data class Confirm(val title: String, val message: String? = null, val button: String)
    @Serializable data class Ask(val title: String, val message: String? = null, val value: String, val hint: String, val button: String, val secret: Boolean)
}

@Serializable
data class QuestionScreen(val id: String, val message: String, val title: String? = null, val buttons: List<Button>, val window: String? = null) {
    @Serializable data class Button(val text: String, val isYes: Boolean)
}

/** The window of a plug-in that runs. */
@Serializable
data class PluginWindowScreen(
    val id: String, val title: String, val calls: Int, val page: String? = null, val browser: BrowserScreen? = null, val showsBrowser: Boolean, val names: List<String>? = null,
    val banner: String? = null, val bannerTappable: Boolean,
)

@Serializable
data class BrowserScreen(
    val tabs: List<Tab>, val active: String? = null, val isSingle: Boolean, val isPopup: Boolean, val view: String? = null, val host: String? = null, val address: String, val security: String,
    val progress: Double? = null, val canGoBack: Boolean, val canGoForward: Boolean, val tools: List<Tool>, val panel: String? = null, val panelTitle: String? = null,
    val scripts: List<Script>? = null, val hasScripts: Boolean, val failure: Failure? = null, val warning: Warning? = null,
) {
    @Serializable data class Tab(val id: String, val title: String)
    @Serializable data class Tool(val id: String, val symbol: String, val title: String, val badge: String? = null, val enabled: Boolean, val isOn: Boolean)
    @Serializable data class Script(val id: String, val name: String, val isOn: Boolean)
    @Serializable data class Failure(val host: String, val message: String, val canRetry: Boolean)
    @Serializable data class Warning(val host: String, val explanation: String, val fingerprint: String, val facts: List<Fact>, val changed: Boolean, val canProceed: Boolean, val isRevoked: Boolean)
}

/** What a web page would like the mouse to look like over it: "hand", "text", "crosshair", or "". */
@Serializable
data class PointerScreen(val page: String, val shape: String)

/** The web page that took the keys from what had them in its window, and how often one did. */
@Serializable
data class KeyTakerScreen(val page: String, val count: Int)

/** The player's window. */
@Serializable
data class PlayerScreen(val title: String, val view: String? = null, val isFull: Boolean, val calls: Int)
