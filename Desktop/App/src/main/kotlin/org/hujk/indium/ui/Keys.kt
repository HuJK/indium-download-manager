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
    /** What the user wrote when a field was about to open, and was not there yet. */
    private var early: StringBuilder? = null
    private var isEarlyUntil = 0L
    /** How to write in the fields that something opens with. */
    internal val fields = mutableMapOf<FocusRequester, (String) -> Unit>()
    /** The field that is written in is left. */
    private var leave: () -> Unit = {}

    fun onKey(event: KeyEvent): Boolean {
        isRepeat = held.repeats(event)
        if (event.type != KeyEventType.KeyUp && keeps(event)) return true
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
        early = StringBuilder()
        isEarlyUntil = System.nanoTime() + 5_000_000_000
    }

    /** Whether such a field is still to come. */
    val isOpening get() = early != null && System.nanoTime() < isEarlyUntil

    /** Keeps a text for it. */
    fun keep(text: String) = isOpening.also { if (it) early?.append(text) }

    private fun keeps(event: KeyEvent): Boolean {
        if (event.key == Key.Escape) early = null
        val kept = early?.takeIf { isOpening } ?: return false
        if (event.type == KeyEventType.KeyDown) when {
            event.isCtrlPressed || event.isAltPressed -> return false
            event.key == Key.Backspace -> kept.setLength(maxOf(0, kept.length - 1))
            event.key == Key.Enter -> kept.append('\n')
        } else event.utf16CodePoint.takeIf { it >= 32 && it != 127 }?.let { kept.appendCodePoint(it) }
        return true
    }

    /** What has just opened has the keys now: its field (null: it has none), with what was written before it was there. */
    suspend fun giveTo(field: FocusRequester?) {
        while (field != null && isOpening && early?.isEmpty() == false) {
            // (It says how only when all of what has opened is there.)
            fields[field]?.let { write ->
                val text = early.toString()
                early?.clear()
                write(text)
            }
            // A field goes on from what it has drawn.
            repeat(2) { withFrameNanos {} }
        }
        early = null
        field?.requestFocus()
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
