package org.hujk.indium.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Box
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.remember
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.InterceptPlatformTextInput
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.intl.LocaleList
import androidx.compose.ui.text.platform.Font
import androidx.compose.ui.unit.sp
import dev.nucleusframework.macoscompose.theme.LocalContentColor
import dev.nucleusframework.macoscompose.theme.LocalTextStyle
import dev.nucleusframework.macoscompose.theme.LocalTypography
import dev.nucleusframework.macoscompose.theme.LocalWindowActive
import dev.nucleusframework.macoscompose.theme.MacosTheme
import dev.nucleusframework.window.DecoratedWindowScope
import dev.nucleusframework.window.tao.TaoDecoratedWindowScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.hujk.indium.Core

/** Inter is the free font closest to the Mac's own, which may only be used there. What it lacks (Chinese) the system's fonts have. */
private val inter: FontFamily by lazy {
    fun font(name: String, weight: FontWeight) = Font("Inter-$name", readFont(name), weight)
    FontFamily(font("Regular", FontWeight.Normal), font("Medium", FontWeight.Medium), font("SemiBold", FontWeight.SemiBold), font("Bold", FontWeight.Bold))
}

private fun readFont(name: String) = Fonts::class.java.getResourceAsStream("/fonts/Inter-$name.ttf")!!.use { it.readBytes() }

/** The Mac's text sizes. */
object Fonts {
    private fun style(size: Double, line: Int, weight: FontWeight = FontWeight.Normal) =
        // Inter is a little wider than the Mac's.
        TextStyle(fontFamily = inter, fontSize = size.sp, lineHeight = line.sp, fontWeight = weight, letterSpacing = (-0.005 * size).sp, localeList = LocaleList.current)

    val body by lazy { style(13.0, 16) }
    val strong by lazy { style(13.0, 16, FontWeight.SemiBold) }
    val title by lazy { style(15.0, 20, FontWeight.Bold) }
    val caption by lazy { style(11.0, 14) }
    val captionStrong by lazy { style(11.0, 14, FontWeight.SemiBold) }
    val mono by lazy { style(11.0, 15).copy(fontFamily = FontFamily.Monospace) }
}

/** The Mac's colours, where the kit has none of its own. */
object Colors {
    val dark @Composable @ReadOnlyComposable get() = MacosTheme.colorScheme.isDark
    val text @Composable @ReadOnlyComposable get() = MacosTheme.colorScheme.textPrimary
    val second @Composable @ReadOnlyComposable get() = MacosTheme.colorScheme.textSecondary
    val third @Composable @ReadOnlyComposable get() = MacosTheme.colorScheme.textTertiary
    val accent @Composable @ReadOnlyComposable get() = MacosTheme.colorScheme.accent
    val page @Composable @ReadOnlyComposable get() = MacosTheme.colorScheme.background
    val line @Composable @ReadOnlyComposable get() = if (dark) Color.White.copy(alpha = 0.1f) else Color.Black.copy(alpha = 0.1f)
    /** Every other row of a table. */
    val stripe @Composable @ReadOnlyComposable get() = if (dark) Color.White.copy(alpha = 0.05f) else Color(0xFFF4F5F5)
    /** A group of rows. */
    val group @Composable @ReadOnlyComposable get() = if (dark) Color.White.copy(alpha = 0.05f) else Color(0xFFF7F7F7)
    val button @Composable @ReadOnlyComposable get() = if (dark) Color.White.copy(alpha = 0.12f) else Color.Black.copy(alpha = 0.06f)
    /** What is picked, in a window that is not in front. */
    val pickedBehind @Composable @ReadOnlyComposable get() = if (dark) Color(0xFF464646) else Color(0xFFDCDCDC)
    val green @Composable @ReadOnlyComposable get() = if (dark) Color(0xFF30D158) else Color(0xFF28CD41)
    val red @Composable @ReadOnlyComposable get() = if (dark) Color(0xFFFF453A) else Color(0xFFFF3B30)
    val orange @Composable @ReadOnlyComposable get() = if (dark) Color(0xFFFF9F0A) else Color(0xFFFF9500)

    @Composable @ReadOnlyComposable
    fun of(state: String?): Color = when (state) {
        "downloading", "seeding" -> accent
        "completed" -> green
        "failed" -> red
        "needsForeground", "needsUser" -> orange
        else -> second
    }
}

@OptIn(ExperimentalComposeUiApi::class)
@Composable
fun IndiumTheme(keys: Keys, dark: Boolean = isSystemInDarkTheme(), content: @Composable () -> Unit) = MacosTheme(darkTheme = dark) {
    keys.Connected()
    // The kit's sizes are the iPhone's.
    val sizes = LocalTypography.current.copy(headline = Fonts.strong, body = Fonts.body, callout = Fonts.body, subheadline = Fonts.body, footnote = Fonts.caption, caption1 = Fonts.caption, caption2 = Fonts.caption)
    val asker = remember { Asker() }
    CompositionLocalProvider(LocalWindowActive provides inFront, LocalKeys provides keys, LocalAsker provides asker, LocalTypography provides sizes, LocalTextStyle provides Fonts.body, LocalContentColor provides Colors.text) {
        InterceptPlatformTextInput(keys.writing) {
            Box {
                content()
                Asked(asker)
            }
        }
    }
}

/** The user works in this window. (The kit's `LocalWindowActive` says so of every window, always: IndiumTheme.) */
val inFront @Composable get() = LocalWindowInfo.current.isWindowFocused

/** Tells the core whether the user works in this window. Not with what is drawn, nor where its effects run: a window that is put away is not drawn any
 *  more, they wait for that, and the core would believe that the user still looks at it, and not say that a download is done. */
@Composable
fun SaysWhenInFront(window: String) {
    val here = LocalWindowInfo.current
    LaunchedEffect(window, here) { withContext(Dispatchers.Main) { snapshotFlow { here.isWindowFocused }.collect { Core.send("front", "window" to window, "on" to it) } } }
}

private val isWayland = System.getProperty("os.name") == "Linux" && !System.getenv("WAYLAND_DISPLAY").isNullOrEmpty()

/** Some Wayland desktops (sway) put no window away, and do not say so: the window library believes that it is, and would not draw it any more. */
@Composable
fun DecoratedWindowScope.StaysDrawn() {
    val window = (this as? TaoDecoratedWindowScope)?.window?.takeIf { isWayland } ?: return
    val here = LocalWindowInfo.current
    LaunchedEffect(window, here) {
        withContext(Dispatchers.Main) {
            window.onMinimizedChanged { isAway ->
                if (isAway) launch {
                    delay(500)
                    if (window.isMinimized && here.isWindowFocused) window.setMinimized(false)
                }
            }
            awaitCancellation()
        }
    }
}
