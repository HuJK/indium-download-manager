package org.hujk.indium.ui

import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.toComposeImageBitmap
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalFocusManager
import dev.nucleusframework.window.tao.NativeView
import dev.nucleusframework.window.tao.nucleusGtkPlatformView
import dev.nucleusframework.window.tao.nucleusHwndPlatformView
import org.hujk.indium.Core
import org.jetbrains.skia.Image as Picture

private val isLinux = System.getProperty("os.name") == "Linux"

/** What lies over the web pages of a window. Their views are the system's, and may be above all that Compose draws there: each lets
 *  through what is in its way, or stands still as a picture as long as something covers it. */
class Covers {
    /** Menus, questions and sheets that are open. */
    var whole by mutableIntStateOf(0)
    /** Small things that stay a moment, in the window. */
    val small = mutableStateMapOf<Any, Rect>()
}

val LocalCovers = compositionLocalOf<Covers?> { null }

/** As long as this is there, something lies over the window and its pages. */
@Composable
fun CoversPages() {
    val keys = LocalKeys.current
    DisposableEffect(keys) {
        keys.covers++
        onDispose { keys.covers-- }
    }
    val covers = LocalCovers.current ?: return
    DisposableEffect(covers) {
        covers.whole++
        onDispose { covers.whole-- }
    }
}

/** Something small and round over them. */
@Composable
fun Modifier.overPages(): Modifier {
    val covers = LocalCovers.current ?: return this
    val me = remember { Any() }
    DisposableEffect(covers) { onDispose { covers.small.remove(me) } }
    return onGloballyPositioned { covers.small[me] = it.boundsInWindow() }
}

/** A web page: the system's web engine draws it, in a view of its own.
 *  @param page what Swift calls it (`BrowserPage.viewID`). */
@Composable
fun WebPage(page: String, modifier: Modifier = Modifier) = key(page) {
    val covers = LocalCovers.current
    val keys = LocalKeys.current
    val focus = LocalFocusManager.current
    var place by remember { mutableStateOf(Rect.Zero) }
    var still by remember { mutableStateOf<ImageBitmap?>(null) }
    val pointer = when (Core.pointer?.takeIf { it.page == page }?.shape) { "hand" -> PointerIcon.Hand; "text" -> PointerIcon.Text; "crosshair" -> PointerIcon.Crosshair; else -> PointerIcon.Default }
    Box(modifier.fillMaxSize().onGloballyPositioned { place = it.boundsInWindow() }.pointerHoverIcon(pointer)) {
        // One for this place, however often the library asks.
        val view = remember { LongArray(1) }
        // What lies over it, and a field of the window, have them first.
        fun hasKeys() = (covers?.whole ?: 0) == 0 && keys.writes == 0
        fun get(): Long {
            if (view[0] == 0L) {
                view[0] = Core.view(page)
                Core.keysToView(page, hasKeys())
            }
            return view[0]
        }
        fun leave() {
            if (view[0] != 0L) Core.leaveView(page)
            view[0] = 0
        }
        NativeView({ if (isLinux) nucleusGtkPlatformView(::get, onDispose = ::leave) else nucleusHwndPlatformView(::get, onDispose = ::leave) }, Modifier.fillMaxSize())
        val hasKeys = hasKeys()
        // The field that was written in is left.
        val taken = Core.keyTaker?.takeIf { it.page == page }?.count
        val before = remember { taken }
        LaunchedEffect(taken) { if (taken != before) focus.clearFocus() }
        // (Windows gives them to the window when the user comes back to it.)
        val isBack = !isLinux && inFront
        LaunchedEffect(hasKeys, isBack) { if (view[0] != 0L) Core.keysToView(page, hasKeys) }
        still?.let { Image(it, null, Modifier.fillMaxSize(), contentScale = ContentScale.FillBounds) }
    }
    val isCovered = (covers?.whole ?: 0) > 0
    LaunchedEffect(isCovered) {
        if (isCovered) {
            still = Core.stillOfView(page)?.let { Picture.makeFromEncoded(it).toComposeImageBitmap() }
            // It is there before the view goes.
            repeat(2) { withFrameNanos {} }
            Core.coverView(page, true)
        } else if (still != null) {
            Core.coverView(page, false)
            withFrameNanos {}
            still = null
        }
    }
    val holes = covers?.small?.values.orEmpty().filter { it.overlaps(place) }.flatMap { listOf(it.left - place.left, it.top - place.top, it.width, it.height, it.height / 2) }
    LaunchedEffect(holes, isCovered, place) { if (!isCovered) Core.coverView(page, false, holes.toFloatArray()) }
}
