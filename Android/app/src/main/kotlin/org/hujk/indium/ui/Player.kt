@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package org.hujk.indium.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.*
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.horizontalDrag
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.*
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.*
import androidx.media3.ui.PlayerView
import kotlinx.coroutines.delay
import org.hujk.indium.FilmPlayer
import org.hujk.indium.t
import java.util.Locale
import androidx.media3.ui.R as Words

/** What the controls show of the player, read anew when it changes. */
private class Controls(val player: Player) {
    var isPaused by mutableStateOf(true)
    var isWaiting by mutableStateOf(true)
    var time by mutableLongStateOf(0)
    var ahead by mutableLongStateOf(0)
    /** 0: nobody knows. */
    var length by mutableLongStateOf(0)
    var speed by mutableFloatStateOf(1f)
    var tracks by mutableStateOf(Tracks.EMPTY)

    fun read() {
        isPaused = !player.playWhenReady || player.playbackState == Player.STATE_ENDED
        isWaiting = player.playbackState == Player.STATE_BUFFERING || player.playbackState == Player.STATE_IDLE
        time = player.currentPosition.coerceAtLeast(0)
        ahead = player.bufferedPosition
        length = player.duration.takeIf { it != C.TIME_UNSET } ?: 0
        speed = player.playbackParameters.speed
        tracks = player.currentTracks
    }

    fun toggle() {
        if (player.playbackState == Player.STATE_ENDED) player.seekTo(0)
        if (isPaused) player.play() else player.pause()
    }
}

/** The film with its controls, laid out as the iPhone's own player has them. */
@Composable
fun PlayerScreen(film: FilmPlayer.Film, isSmall: Boolean, bars: (Boolean) -> Unit, small: (() -> Unit)?, close: () -> Unit) {
    val player = FilmPlayer.player ?: return
    val state = remember(player) { Controls(player) }
    var isShown by remember { mutableStateOf(true) }
    /** Counts what the user does with the controls: they stay for a while after it. */
    var touches by remember { mutableIntStateOf(0) }
    var isBusy by remember { mutableStateOf(false) }

    DisposableEffect(player) {
        val listener = object : Player.Listener { override fun onEvents(player: Player, events: Player.Events) = state.read() }
        player.addListener(listener)
        state.read()
        onDispose { player.removeListener(listener) }
    }
    LaunchedEffect(player, state.isPaused) { while (true) { state.read(); delay(250) } }
    val stays = state.isPaused || film.isSound || isBusy || !FilmPlayer.hasBegun
    LaunchedEffect(isShown, stays, touches) { if (isShown && !stays) { delay(3000); isShown = false } }
    LaunchedEffect(stays) { if (stays) isShown = true }
    LaunchedEffect(isShown, isSmall) { bars(isShown || isSmall) }
    BackHandler { close() }

    Box(Modifier.fillMaxSize().background(Color.Black).pointerInput(Unit) { detectTapGestures { if (!stays) isShown = !isShown; touches++ } }) {
        AndroidView({ context ->
            PlayerView(context).apply {
                useController = false
                setShowBuffering(PlayerView.SHOW_BUFFERING_NEVER)
                // Taps are the controls'.
                isClickable = false
            }
        }, Modifier.fillMaxSize(), update = { it.player = player }, onRelease = { it.player = null })
        if (film.isSound && !isSmall) Symbol("music.note", Modifier.align(Alignment.Center).offset(y = (-120).dp), Color.White.copy(alpha = 0.35f), size = 96.dp)
        CompositionLocalProvider(zone.ien.hig.LocalContentColor provides Color.White) {
            AnimatedVisibility(isShown && !isSmall, Modifier.fillMaxSize(), fadeIn(), fadeOut()) {
                Box(Modifier.background(Color.Black.copy(alpha = 0.35f)).safeDrawingPadding().padding(16.dp)) {
                    Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
                        Round("xmark", t("Close"), onClick = close)
                        if (small != null) Round("pip.enter", t("Picture in Picture"), onClick = small)
                        Spacer(Modifier.weight(1f))
                        Choices(state) { isBusy = it; touches++ }
                    }
                    Row(Modifier.align(Alignment.Center), Arrangement.spacedBy(36.dp), Alignment.CenterVertically) {
                        Skip(false) { player.seekBack(); touches++ }
                        Box(Modifier.size(80.dp), Alignment.Center) {
                            if (state.isWaiting && !state.isPaused || !FilmPlayer.hasBegun) Spinner()
                            else Round(if (state.isPaused) "play" else "pause", t(if (state.isPaused) "Play" else "Pause"), 80.dp, 40.dp) { state.toggle(); touches++ }
                        }
                        Skip(true) { player.seekForward(); touches++ }
                    }
                    Column(Modifier.align(Alignment.BottomCenter).widthIn(max = 900.dp), Arrangement.spacedBy(10.dp)) {
                        Text(film.title, style = fonts.headline, color = Color.White, lines = 2)
                        Scrubber(state) { isBusy = it; touches++ }
                    }
                }
            }
        }
    }
}

@Composable
private fun Round(symbol: String, says: String, size: Dp = 44.dp, picture: Dp = 22.dp, onClick: () -> Unit) =
    Box(Modifier.size(size).clip(CircleShape).background(Color(0x66404040)).clickable(onClickLabel = says, role = Role.Button, onClick = onClick), Alignment.Center) { Symbol(symbol, tint = Color.White, says = says, size = picture) }

@Composable
private fun Skip(forward: Boolean, onClick: () -> Unit) {
    val says = pluralStringResource(if (forward) Words.plurals.exo_controls_fastforward_by_amount_description else Words.plurals.exo_controls_rewind_by_amount_description, 10, 10)
    Box(Modifier.size(56.dp).clip(CircleShape).background(Color(0x66404040)).clickable(onClickLabel = says, role = Role.Button, onClick = onClick), Alignment.Center) {
        Symbol(if (forward) "goforward.10" else "gobackward.10", tint = Color.White, says = says, size = 34.dp)
        Text("10", Modifier.clearAndSetSemantics {}, fonts.caption2, Color.White, weight = FontWeight.Bold)
    }
}

/** Sounds, words and speed, where there is something to choose. */
@Composable
private fun Choices(state: Controls, isOpen: (Boolean) -> Unit) {
    @Composable
    fun choice(symbol: String, says: String, entries: List<Triple<String, Boolean, () -> Unit>>) = Box {
        var isShown by remember { mutableStateOf(false) }
        fun set(shown: Boolean) { isShown = shown; isOpen(shown) }
        Round(symbol, says) { set(true) }
        Menu(isShown, { set(false) }) { entries.forEach { (title, isChosen, act) -> Entry(title, if (isChosen) "checkmark" else null, { set(false) }) { act() } } }
    }
    fun of(type: Int) = state.tracks.groups.filter { it.type == type && it.isSupported }
    fun choose(type: Int, group: Tracks.Group?) {
        val now = state.player.trackSelectionParameters.buildUpon().clearOverridesOfType(type).setTrackTypeDisabled(type, group == null)
        if (group != null) now.addOverride(TrackSelectionOverride(group.mediaTrackGroup, 0))
        state.player.trackSelectionParameters = now.build()
    }
    val sounds = of(C.TRACK_TYPE_AUDIO)
    val texts = of(C.TRACK_TYPE_TEXT)
    if (sounds.size > 1) choice("waveform", stringResource(Words.string.exo_track_selection_title_audio), sounds.mapIndexed { number, group -> Triple(name(group, number), group.isSelected) { choose(C.TRACK_TYPE_AUDIO, group) } })
    if (texts.isNotEmpty()) choice("captions.bubble", stringResource(if (texts.any { it.isSelected }) Words.string.exo_controls_cc_enabled_description else Words.string.exo_controls_cc_disabled_description),
        listOf(Triple(t("None"), texts.none { it.isSelected }) { choose(C.TRACK_TYPE_TEXT, null) }) + texts.mapIndexed { number, group -> Triple(name(group, number), group.isSelected) { choose(C.TRACK_TYPE_TEXT, group) } })
    choice("ellipsis", stringResource(Words.string.exo_controls_playback_speed), listOf(0.5f, 1f, 1.25f, 1.5f, 2f).map { speed ->
        Triple("${if (speed % 1 == 0f) speed.toInt() else speed}\u00d7", state.speed == speed) { state.player.setPlaybackSpeed(speed) }
    })
}

private fun name(group: Tracks.Group, number: Int): String {
    val format = group.getTrackFormat(0)
    return format.label ?: format.language?.takeIf { it != "und" }?.let { Locale.forLanguageTag(it).displayLanguage } ?: "${number + 1}"
}

/** Where the film is; it becomes thicker under the finger, and the film follows when that lets go. */
@Composable
private fun Scrubber(state: Controls, holds: (Boolean) -> Unit) {
    var held by remember { mutableStateOf<Float?>(null) }
    val length = state.length
    val at = held ?: if (length > 0) (state.time.toFloat() / length).coerceIn(0f, 1f) else 0f
    val height by animateDpAsState(if (held != null) 12.dp else 7.dp)
    val time = if (held != null) (at * length).toLong() else state.time
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        BoxWithConstraints(Modifier.fillMaxWidth().height(28.dp).semantics {
            progressBarRangeInfo = ProgressBarRangeInfo(at, 0f..1f)
            setProgress { if (length > 0) state.player.seekTo((it * length).toLong()); length > 0 }
        }.pointerInput(length) {
            if (length > 0) awaitEachGesture {
                val down = awaitFirstDown()
                val began = state.time.toFloat() / length
                fun move(x: Float) { held = (began + (x - down.position.x) / size.width).coerceIn(0f, 1f) }
                move(down.position.x)
                holds(true)
                horizontalDrag(down.id) { move(it.position.x); it.consume() }
                held?.takeIf { it != began }?.let { state.player.seekTo((it * length).toLong()); state.read() }
                held = null
                holds(false)
            }
        }, Alignment.CenterStart) {
            val wide = maxWidth
            Box(Modifier.fillMaxWidth().height(height).clip(CircleShape).background(Color.White.copy(alpha = 0.25f))) {
                if (length > 0) Box(Modifier.width(wide * (state.ahead.toFloat() / length).coerceIn(0f, 1f)).fillMaxHeight().background(Color.White.copy(alpha = 0.25f)))
                Box(Modifier.width(wide * at).fillMaxHeight().background(Color.White))
            }
        }
        Row(Modifier.fillMaxWidth(), Arrangement.SpaceBetween) {
            Text(clock(time), style = fonts.caption1, color = Color.White.copy(alpha = 0.7f))
            if (length > 0) Text("-" + clock(length - time), style = fonts.caption1, color = Color.White.copy(alpha = 0.7f))
        }
    }
}

private fun clock(milliseconds: Long): String {
    val all = (milliseconds / 1000).coerceAtLeast(0)
    return if (all >= 3600) "%d:%02d:%02d".format(Locale.ROOT, all / 3600, all / 60 % 60, all % 60) else "%02d:%02d".format(Locale.ROOT, all / 60, all % 60)
}
