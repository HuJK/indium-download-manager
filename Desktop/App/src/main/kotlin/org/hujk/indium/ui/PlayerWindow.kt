package org.hujk.indium.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isAltPressed
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.WindowPlacement
import androidx.compose.ui.window.WindowPosition
import androidx.compose.ui.window.rememberWindowState
import dev.nucleusframework.application.NucleusApplicationScope
import dev.nucleusframework.macoscompose.components.Scaffold
import dev.nucleusframework.macoscompose.components.TitleBar
import dev.nucleusframework.macoscompose.window.MacosDecoratedWindow
import org.hujk.indium.Core
import org.hujk.indium.PlayerScreen
import org.hujk.indium.fitting

private val keyNames = mapOf(Key.Spacebar to " ", Key.DirectionLeft to "ArrowLeft", Key.DirectionRight to "ArrowRight", Key.DirectionUp to "ArrowUp", Key.DirectionDown to "ArrowDown",
    Key.F to "f", Key.M to "m", Key.Escape to "Escape")

/** These go on as long as they are held: through the film, and louder. */
private val moving = setOf(Key.DirectionLeft, Key.DirectionRight, Key.DirectionUp, Key.DirectionDown)

/** What plays. The film and its controls are a page of the app's own (Core: Player/Player.html). */
@Composable
fun NucleusApplicationScope.PlayerWindow(player: PlayerScreen) {
    val state = rememberWindowState(position = WindowPosition(Alignment.Center), size = fitting(DpSize(960.dp, 592.dp)))
    LaunchedEffect(player.isFull) { state.placement = if (player.isFull) WindowPlacement.Fullscreen else WindowPlacement.Floating }
    val held = remember { Held() }
    MacosDecoratedWindow({ Core.send("closePlayer") }, state, title = player.title, minimumSize = DpSize(400.dp, 280.dp), onKeyEvent = { playerKey(it, held) }, titleBarHeight = if (player.isFull) 0.dp else 52.dp) {
        StaysDrawn()
        IndiumTheme(remember { Keys() }, dark = true) {
            Scaffold(titleBar = { if (!player.isFull) TitleBar(title = { Text(player.title, style = Fonts.strong, lines = 1) }) }) { edges ->
                Box(Modifier.padding(if (player.isFull) PaddingValues() else edges).fillMaxSize().background(Color.Black)) { player.view?.let { WebPage(it) } }
            }
        }
    }
}

/** The page hears them too, if it has the focus. */
fun playerKey(event: KeyEvent, held: Held): Boolean {
    val repeats = held.repeats(event)
    val name = keyNames[event.key]?.takeIf { event.type == KeyEventType.KeyDown && !event.isCtrlPressed && !event.isAltPressed } ?: return false
    if (!repeats || event.key in moving) Core.send("playerKey", "key" to name)
    return true
}
