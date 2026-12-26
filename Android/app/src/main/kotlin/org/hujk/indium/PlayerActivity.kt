package org.hujk.indium

import android.app.PictureInPictureParams
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.os.Build
import android.os.Bundle
import android.util.Rational
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.*
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.Lifecycle
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import org.hujk.indium.ui.IndiumTheme
import org.hujk.indium.ui.PlayerScreen

/** Where the player is seen: over the whole screen, or in the small window (picture in picture). It has a task of its own, so the app can be used beside that. */
class PlayerActivity : ComponentActivity(), Player.Listener {
    private val hasSmall by lazy { packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE) }

    companion object {
        /** It is over the whole screen: the app is in use. */
        var isShown = false
            private set
        var isSmall by mutableStateOf(false)
            private set
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        val player = FilmPlayer.player ?: return finish()
        enableEdgeToEdge(SystemBarStyle.dark(0), SystemBarStyle.dark(0))
        WindowCompat.getInsetsController(window, window.decorView).systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        player.addListener(this)
        setContent {
            val film = FilmPlayer.film
            LaunchedEffect(film == null) { if (film == null) finishAndRemoveTask() }
            if (film != null) IndiumTheme(isDark = true) {
                PlayerScreen(film, isSmall, bars = ::bars, small = if (hasSmall && !film.isSound) ({ enterPictureInPictureMode(small()) }) else null, close = FilmPlayer::close)
            }
        }
        tell()
    }

    private fun bars(shown: Boolean) = WindowCompat.getInsetsController(window, window.decorView).run { if (shown) show(WindowInsetsCompat.Type.systemBars()) else hide(WindowInsetsCompat.Type.systemBars()) }

    // MARK: The small window

    private val plays get() = FilmPlayer.player?.isPlaying == true && FilmPlayer.film?.isSound == false

    private fun small(): PictureInPictureParams {
        val size = FilmPlayer.player?.videoSize ?: VideoSize.UNKNOWN
        val shape = if (size.width > 0 && size.height > 0) (size.width * size.pixelWidthHeightRatio / size.height).coerceIn(0.42f, 2.38f) else 16f / 9
        val params = PictureInPictureParams.Builder().setAspectRatio(Rational((shape * 1000).toInt(), 1000))
        if (Build.VERSION.SDK_INT >= 31) params.setAutoEnterEnabled(plays)
        return params.build()
    }

    /** What the system does when the user leaves. */
    private fun tell() { if (hasSmall) setPictureInPictureParams(small()) }
    override fun onIsPlayingChanged(isPlaying: Boolean) = tell()
    override fun onVideoSizeChanged(size: VideoSize) = tell()

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (Build.VERSION.SDK_INT < 31 && hasSmall && plays) enterPictureInPictureMode(small())
    }

    override fun onPictureInPictureModeChanged(isSmall: Boolean, configuration: Configuration) {
        super.onPictureInPictureModeChanged(isSmall, configuration)
        PlayerActivity.isSmall = isSmall
        // The user closed it there: nothing of it is on the screen any more.
        if (!isSmall && !lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) FilmPlayer.close()
        look()
    }

    // MARK: The app is in use

    private fun look() {
        val shown = !isSmall && lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
        if (shown == isShown) return
        isShown = shown
        MainActivity.look()
    }

    override fun onStart() {
        super.onStart()
        look()
    }

    override fun onStop() {
        super.onStop()
        if (isChangingConfigurations) return
        isShown = false
        MainActivity.look()
    }

    override fun onDestroy() {
        super.onDestroy()
        FilmPlayer.player?.removeListener(this)
        isSmall = false
        // Back, and the cross, close the player; the system may take the window away while something plays on.
        if (isFinishing) FilmPlayer.close()
    }
}
