package org.hujk.indium.ui

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isAltPressed
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.key.utf16CodePoint
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.PlatformTextInputInterceptor
import androidx.navigationevent.DirectNavigationEventInput
import androidx.navigationevent.NavigationEventInfo
import androidx.navigationevent.compose.LocalNavigationEventDispatcherOwner
import androidx.navigationevent.compose.NavigationBackHandler
import androidx.navigationevent.compose.rememberNavigationEventState
import org.hujk.indium.Core

/** Tells a key that is pressed from one that is held: the system sends the same for both, again and again, until it is let go. */
class Held {
    private val down = mutableMapOf<Key, Long>()

    /** Whether this comes from a key that was down already. To be asked once for each event. */
    fun repeats(event: KeyEvent, now: Long = System.nanoTime()): Boolean {
        if (event.type != KeyEventType.KeyDown) {
            if (event.type == KeyEventType.KeyUp) down.remove(event.key)
            return false
        }
        // Another window may have heard that it was let go. No system waits as long as this before it repeats a key.
        return down.put(event.key, now)?.let { now - it < 1_200_000_000 } == true
    }
}

/** The key Enter among letters. A new line is one that was pasted. */
const val ENTER = '\r'

val KeyEvent.isPaste get() = isCtrlPressed && !isAltPressed && key == Key.V || isShiftPressed && !isCtrlPressed && key == Key.Insert

/** What the user writes while a field does not hear every key yet: it is about to open, or what stands in it was changed and is not drawn.
 *  @param isThere it is open: what is no letter goes on to it. */
class Early(var isThere: Boolean = false) {
    val until = System.nanoTime() + 30_000_000_000
    /** So many letters less of what the field has already, and then this. */
    private var cut = 0
    private val text = StringBuilder()
    val isEmpty get() = cut == 0 && text.isEmpty()

    fun paste(what: String) { text.append(what.replace("\r\n", "\n").replace('\r', '\n')) }

    /** @return whether the field has nothing more to do with this key. */
    fun hears(event: KeyEvent, pasted: () -> String?): Boolean {
        if (event.type == KeyEventType.KeyUp) return false
        if (event.type != KeyEventType.KeyDown) event.utf16CodePoint.takeIf { it >= 32 && it != 127 }?.let { text.appendCodePoint(it) }
        else if (event.isPaste) pasted()?.let(::paste)
        else if (event.isCtrlPressed || event.isAltPressed) return false
        else if (event.key == Key.Enter) text.append(ENTER)
        else if (event.key != Key.Backspace) return !isThere
        else if (text.isNotEmpty()) text.setLength(text.offsetByCodePoints(text.length, -1))
        else if (isThere) cut++
        return true
    }

    /** Once this returns, all that came is drawn: a field goes on from there with the next key. */
    suspend fun writeTo(field: (Int, String) -> Unit) {
        while (!isEmpty) {
            val (cut, text) = cut to text.toString()
            this.cut = 0
            this.text.clear()
            field(cut, text)
            repeat(2) { withFrameNanos {} }
        }
    }
}

/** The keys of a window that nothing in it took: a field that is written in comes first. One for each window. */
class Keys {
    private val held = Held()
    /** The key heard last is held. What it does is done once, but for moving about. */
    var isRepeat = false
        private set
    private val back = DirectNavigationEventInput()
    /** Menus, questions and sheets that lie over the window (`CoversPages`). */
    internal var covers = 0
    /** Fields that are written in. */
    internal var writes by mutableIntStateOf(0)
    @OptIn(ExperimentalComposeUiApi::class)
    internal val writing = PlatformTextInputInterceptor { request, next ->
        writes++
        try { next.startInputMethod(request) } finally { writes-- }
    }
    /** What is open comes first: the window under it does nothing by keys. */
    val isCovered get() = covers > 0 || Core.question != null || Core.home?.let { it.deletion != null || it.notice != null } == true
    /** What the list under them does with a key. */
    private var list: ((KeyEvent) -> Boolean)? = null
    /** What the user writes while a field is about to open, or has just opened. */
    private var early: Early? = null
        // (What is asked for may never come. Once it is there, nothing of this is lost, however slow all is.)
        get() = field?.takeIf { it.isThere || System.nanoTime() < it.until }
    /** How to write in the fields that something opens with: so many letters less, and then this. */
    internal val fields = mutableMapOf<FocusRequester, (Int, String) -> Unit>()
    /** The one of them that hears the keys. */
    internal var focused: FocusRequester? = null
    /** The field that is written in is left. */
    private var leave: () -> Unit = {}

    fun onKey(event: KeyEvent): Boolean {
        isRepeat = held.repeats(event)
        if (event.type != KeyEventType.KeyDown) return false
        if (event.key == Key.Escape) {
            if (!isRepeat) back.backCompleted()
            return true
        }
        return !isCovered && list?.invoke(event) == true
    }

    /** Something is asked for that opens with a field to write in: what the user writes from now on is for that field, however long it takes to come. */
    fun opensField() {
        leave()
        early = Early()
    }

    /** Before anything in the window hears of a key.
     *  @param pasted what Ctrl+V brings.
     *  @param unwanted the user takes back what is about to open. */
    fun onPreviewKey(event: KeyEvent, pasted: () -> String?, unwanted: () -> Unit): Boolean {
        val early = early ?: return false
        if (event.type != KeyEventType.KeyDown || event.key != Key.Escape) return early.hears(event, pasted)
        this.early = null
        if (early.isThere) return false
        unwanted()
        return true
    }

    /** What has just opened has the keys now: its field (null: it has none), with what was written before it was there. */
    suspend fun giveTo(field: FocusRequester?) {
        val early = early
        early?.isThere = true
        var asked = 0L
        try {
            while (field != null && early != null && early === this.early) {
                // (It says how only when all of what has opened is there.)
                val write = fields[field]
                if (write != null && !early.isEmpty) {
                    early.writeTo(write)
                    continue
                } else if (asked != 0L && (focused === field || System.nanoTime() - asked > 5_000_000_000)) {
                    break // All that came since is written, and from now on it hears the keys itself.
                } else if (write != null && asked == 0L) {
                    field.requestFocus()
                    asked = System.nanoTime()
                }
                // It has the focus a while after it was asked for.
                repeat(2) { withFrameNanos {} }
            }
        } finally {
            if (early === this.early) this.early = null
        }
        if (asked == 0L) field?.requestFocus()
    }

    /** Escape closes what was opened last: a menu, a question, a sheet. Compose has its window tell it of the key, and the window library
     *  (Nucleus, 2.5.2 and 3.0) does not. */
    @Composable
    fun Connected() {
        val focus = LocalFocusManager.current
        SideEffect { leave = { focus.clearFocus() } }
        val dispatcher = LocalNavigationEventDispatcherOwner.current?.navigationEventDispatcher ?: return
        DisposableEffect(dispatcher) {
            dispatcher.addInput(back)
            onDispose { dispatcher.removeInput(back) }
        }
    }

    @Composable
    fun List(onKey: (KeyEvent) -> Boolean) = DisposableEffect(onKey) {
        list = onKey
        onDispose { if (list === onKey) list = null }
    }
}

/** As long as this is there, Escape closes it, not what is under it. */
@Composable
fun OnEscape(act: () -> Unit) = NavigationBackHandler(rememberNavigationEventState(NavigationEventInfo.None), onBackCompleted = act)

val LocalKeys = staticCompositionLocalOf { Keys() }
