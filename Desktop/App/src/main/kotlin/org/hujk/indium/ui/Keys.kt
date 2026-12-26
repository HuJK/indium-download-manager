package org.hujk.indium.ui

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type
import androidx.navigationevent.DirectNavigationEventInput
import androidx.navigationevent.NavigationEventInfo
import androidx.navigationevent.compose.LocalNavigationEventDispatcherOwner
import androidx.navigationevent.compose.NavigationBackHandler
import androidx.navigationevent.compose.rememberNavigationEventState
import org.hujk.indium.Core

/** The keys of a window that nothing in it took: a field that is written in comes first. One for each window. */
class Keys {
    private val back = DirectNavigationEventInput()
    /** Sheets lying over the window. */
    private var sheets = 0
    /** What the list under them does with a key. */
    private var list: ((KeyEvent) -> Boolean)? = null

    fun onKey(event: KeyEvent): Boolean {
        if (event.type != KeyEventType.KeyDown) return false
        if (event.key == Key.Escape) {
            back.backCompleted()
            return true
        }
        val isCovered = sheets > 0 || Core.question != null || Core.home?.let { it.deletion != null || it.notice != null } == true
        return !isCovered && list?.invoke(event) == true
    }

    /** Escape closes what was opened last: a menu, a question, a sheet. Compose has its window tell it of the key, and the window library
     *  (Nucleus, 2.5.2 and 3.0) does not. */
    @Composable
    fun Connected() {
        val dispatcher = LocalNavigationEventDispatcherOwner.current?.navigationEventDispatcher ?: return
        DisposableEffect(dispatcher) {
            dispatcher.addInput(back)
            onDispose { dispatcher.removeInput(back) }
        }
    }

    @Composable
    fun Sheet(onEscape: () -> Unit) {
        OnEscape(onEscape)
        DisposableEffect(Unit) {
            sheets++
            onDispose { sheets-- }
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
