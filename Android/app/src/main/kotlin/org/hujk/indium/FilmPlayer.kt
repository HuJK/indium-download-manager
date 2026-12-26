@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package org.hujk.indium

import android.app.PendingIntent
import android.content.Intent
import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.*
import androidx.media3.common.*
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.extractor.DefaultExtractorsFactory
import androidx.media3.session.DefaultMediaNotificationProvider
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService
import com.google.common.util.concurrent.ListenableFuture
import org.json.JSONObject

/**
 * Plays what the core gives it (FilePlayer.swift): over the whole screen or in the small window (PlayerActivity.kt), and on
 * while the app is away, with the system's controls. What comes next, and what to do about a film it cannot read, is the core's.
 */
object FilmPlayer : Player.Listener {
    class Film(val number: Int, val title: String, val isSound: Boolean)

    /** What plays, or is about to; none: the player is closed. */
    var film by mutableStateOf<Film?>(null)
        private set
    /** The film has begun: until then nothing of it is there to be moved. */
    var hasBegun by mutableStateOf(false)
        private set
    var player: ExoPlayer? = null
        private set
    var session: MediaSession? = null
        private set
    private var steps: Steps? = null
    private val clock = Handler(Looper.getMainLooper())
    private val app get() = AndroidSystem.app

    fun answer(what: String, values: JSONObject) {
        when (what) {
            "wait" -> {
                begin()
                film = Film(values.getInt("number"), values.getString("title"), values.getBoolean("isSound"))
                hasBegun = false
                player!!.stop()
            }
            "open" -> {
                val player = player ?: return
                val item = MediaItem.Builder().setUri(values.getString("url")).setMediaMetadata(MediaMetadata.Builder().setTitle(film?.title).build())
                    // Of a recording that goes on it plays what was asked for, not the newest.
                    .setLiveConfiguration(MediaItem.LiveConfiguration.Builder().setMinPlaybackSpeed(1f).setMaxPlaybackSpeed(1f).build()).build()
                player.setMediaItem(item, (values.getDouble("at") * 1000).toLong())
                player.playWhenReady = !values.getBoolean("isPaused")
                player.prepare()
            }
            "steps" -> steps?.set(values.getBoolean("next"), values.getBoolean("previous"))
            "show" -> app.startActivity(Intent(app, PlayerActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            "close" -> end()
        }
    }

    private fun begin() {
        if (player != null) return
        // What is not there yet is waited for, however long it takes.
        val source = DefaultHttpDataSource.Factory().setReadTimeoutMs(0)
        val extractors = DefaultExtractorsFactory().setConstantBitrateSeekingEnabled(true)
        val player = ExoPlayer.Builder(app, DefaultMediaSourceFactory(source, extractors)).setHandleAudioBecomingNoisy(true).setWakeMode(C.WAKE_MODE_NETWORK)
            .setAudioAttributes(AudioAttributes.Builder().setUsage(C.USAGE_MEDIA).setContentType(C.AUDIO_CONTENT_TYPE_MOVIE).build(), true)
            .setSeekBackIncrementMs(10_000).setSeekForwardIncrementMs(10_000).build()
        this.player = player
        player.addListener(this)
        val steps = Steps(player).also { steps = it }
        val open = PendingIntent.getActivity(app, 0, Intent(app, PlayerActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        session = MediaSession.Builder(app, steps).setSessionActivity(open).build()
        app.startService(Intent(app, PlayerService::class.java))
        clock.post(object : Runnable {
            override fun run() {
                if (FilmPlayer.player !== player) return
                say("state")
                clock.postDelayed(this, 1000)
            }
        })
    }

    private fun end() {
        film = null
        hasBegun = false
        app.stopService(Intent(app, PlayerService::class.java))
        session?.release()
        player?.release()
        session = null
        steps = null
        player = null
    }

    /** The user closed the player. */
    fun close() { if (film != null) Core.send("player", "what" to "closed") }

    private fun say(what: String, message: String? = null) {
        val player = player ?: return
        val film = film ?: return
        Core.send("player", "what" to what, "number" to film.number, "message" to message, "time" to player.currentPosition / 1000.0,
            "isPaused" to !player.playWhenReady, "isWaiting" to (player.playbackState == Player.STATE_BUFFERING))
    }

    // MARK: What the player says

    override fun onPlaybackStateChanged(state: Int) {
        // (Emptied: between two films.)
        if (state == Player.STATE_IDLE) return
        if (state == Player.STATE_READY && !hasBegun) {
            hasBegun = true
            return say("opened")
        }
        say(if (state == Player.STATE_ENDED) "ended" else "state")
    }

    override fun onPlayWhenReadyChanged(plays: Boolean, reason: Int) = say("state")
    override fun onPlayerError(error: PlaybackException) = say("failed", "${error.errorCodeName}: ${error.cause ?: error.message}")

    /** It says nothing of a sound or a picture it has no decoder for, and plays the rest. */
    override fun onTracksChanged(tracks: Tracks) {
        val missing = listOf(C.TRACK_TYPE_VIDEO, C.TRACK_TYPE_AUDIO).filter { tracks.containsType(it) && !tracks.isTypeSupported(it, true) }
        if (missing.isNotEmpty()) say("failed", "no decoder for " + tracks.groups.filter { it.type in missing }.joinToString { it.getTrackFormat(0).sampleMimeType ?: "?" })
    }

    /** The player as the system's controls have it: the next film and the one before are the core's. */
    private class Steps(player: Player) : ForwardingSimpleBasePlayer(player) {
        private var next = false
        private var previous = false

        fun set(next: Boolean, previous: Boolean) {
            this.next = next
            this.previous = previous
            invalidateState()
        }

        override fun getState(): State = super.getState().let { state ->
            val commands = state.availableCommands.buildUpon()
            for (command in NEXT) if (next) commands.add(command) else commands.remove(command)
            for (command in PREVIOUS) if (previous) commands.add(command) else commands.remove(command)
            state.buildUpon().setAvailableCommands(commands.build()).build()
        }

        override fun handleSeek(item: Int, position: Long, command: Int): ListenableFuture<*> {
            val step = if (command in NEXT) 1 else if (command in PREVIOUS) -1 else return super.handleSeek(item, position, command)
            Core.send("player", "what" to "step", "step" to step)
            return com.google.common.util.concurrent.Futures.immediateVoidFuture()
        }

        private companion object {
            val NEXT = listOf(COMMAND_SEEK_TO_NEXT, COMMAND_SEEK_TO_NEXT_MEDIA_ITEM)
            val PREVIOUS = listOf(COMMAND_SEEK_TO_PREVIOUS, COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM)
        }
    }
}

/** Keeps the app running while something plays, and shows it: Media3 makes the notification. */
class PlayerService : MediaSessionService() {
    override fun onCreate() {
        super.onCreate()
        setMediaNotificationProvider(DefaultMediaNotificationProvider.Builder(this).build().apply { setSmallIcon(R.drawable.notification) })
    }

    override fun onGetSession(controller: MediaSession.ControllerInfo) = FilmPlayer.session

    override fun onStartCommand(intent: Intent?, flags: Int, id: Int): Int {
        val session = FilmPlayer.session
        if (session == null) stopSelf() else if (!isSessionAdded(session)) addSession(session)
        super.onStartCommand(intent, flags, id)
        return START_NOT_STICKY
    }

    /** The app was swept away. */
    override fun onTaskRemoved(intent: Intent?) { if (FilmPlayer.player?.isPlaying != true) FilmPlayer.close() }
}
