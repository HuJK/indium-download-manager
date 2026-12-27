package org.hujk.indium

import android.Manifest
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContract
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.mutableStateOf
import org.hujk.indium.ui.App
import org.hujk.indium.web.Web
import org.json.JSONObject
import kotlin.concurrent.thread

/** The system's window for a folder. One to work in (true) has to be on the device; one that is only copied may be anywhere. */
private class PickFolder : ActivityResultContract<Boolean, Uri?>() {
    private val system = ActivityResultContracts.OpenDocumentTree()
    override fun createIntent(context: Context, input: Boolean) = system.createIntent(context, null).putExtra(Intent.EXTRA_LOCAL_ONLY, input)
    override fun parseResult(resultCode: Int, intent: Intent?) = system.parseResult(resultCode, intent)
}

class MainActivity : ComponentActivity() {
    private val permission = registerForActivityResult(ActivityResultContracts.RequestPermission()) {}
    private val picker = registerForActivityResult(ActivityResultContracts.OpenDocument()) { it?.let(::open) }
    // For the core (`Picking`).
    private val files = registerForActivityResult(ActivityResultContracts.OpenDocument()) { Picking.picked(it, null) }
    private val folders = registerForActivityResult(PickFolder()) { Picking.picked(it, if (mayReachFiles()) null else ::askForFiles) }
    private val access = registerForActivityResult(ActivityResultContracts.RequestPermission()) { Picking.accessAnswered() }
    private fun mayReachFiles() = Build.VERSION.SDK_INT >= 30 || checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) == android.content.pm.PackageManager.PERMISSION_GRANTED
    private fun askForFiles() = access.launch(Manifest.permission.WRITE_EXTERNAL_STORAGE)
    /** Files for a page (`<input type=file>`). */
    private var chosen: ((Array<Uri>?) -> Unit)? = null
    private val chooser = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        chosen?.invoke(android.webkit.WebChromeClient.FileChooserParams.parseResult(it.resultCode, it.data) ?: it.data?.clipData?.let { all -> Array(all.itemCount) { i -> all.getItemAt(i).uri } })
        chosen = null
    }
    companion object {
        private var isShown = false
        private var isInUse = false
        private var asked = false

        /** Whether the app is in use: this window, or the player's. (One goes before the other has come.) */
        fun look() {
            if (asked) return
            asked = true
            Handler(Looper.getMainLooper()).post {
                asked = false
                val now = isShown || PlayerActivity.isShown
                if (now != isInUse) Core.send("onScreen", "on" to now)
                isInUse = now
            }
        }
    }

    private val question = mutableStateOf<JSONObject?>(null)

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        if ((application as IndiumApplication).beginsAnew(this)) return
        enableEdgeToEdge()
        setContent { App(question.value, ::answer) { picker.launch(arrayOf("*/*")) } }
        if (state == null) take(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        take(intent)
    }

    override fun onStart() {
        super.onStart()
        AndroidSystem.ask = { question.value = it }
        Background.asksPermission = { if (Build.VERSION.SDK_INT >= 33) permission.launch(Manifest.permission.POST_NOTIFICATIONS) }
        Picking.open = { if (it == "file") files.launch(arrayOf("*/*")) else folders.launch(it == "folder") }
        Web.picksFiles = { intent, then -> chosen?.invoke(null); chosen = then; chooser.launch(intent) }
        isShown = true
        look()
        // The player lies over the whole app, unless it is small.
        if (FilmPlayer.film != null && !PlayerActivity.isSmall) startActivity(Intent(this, PlayerActivity::class.java))
    }

    override fun onStop() {
        super.onStop()
        // It only turns, or changes its size.
        if (isChangingConfigurations) return
        AndroidSystem.ask = null
        Background.asksPermission = null
        Picking.open = null
        isShown = false
        look()
    }

    override fun onDestroy() {
        super.onDestroy()
        if (!isChangingConfigurations) answer(null)
    }

    private fun answer(button: Int?) {
        val asked = question.value ?: return
        question.value = null
        Core.send("answered", "reply" to asked.getInt("reply"), "value" to button)
    }

    /** A link from another app. */
    private fun take(intent: Intent) {
        if (BuildConfig.DEBUG && intent.hasExtra("testWeb")) Core.send("testWeb", "only" to intent.getStringExtra("testWeb")?.ifEmpty { null })
        if (BuildConfig.DEBUG) intent.getStringExtra("testFiles")?.let { Core.send("testFiles", "folder" to it, "only" to intent.getStringExtra("only")) }
        intent.getStringExtra("remind")?.let { Core.send("remind", "task" to it) }
        // A file of another app: opened, or shared.
        val file = if (intent.action == Intent.ACTION_VIEW) intent.data?.takeIf { it.scheme == "content" } else intent.clipData?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.uri
        if (file != null) return open(file)
        val link = when (intent.action) {
            Intent.ACTION_VIEW -> intent.dataString
            Intent.ACTION_SEND -> intent.getStringExtra(Intent.EXTRA_TEXT)?.let { text ->
                val links = Regex("""(?:[A-Za-z][A-Za-z0-9+.-]*://|magnet:|ed2k:)\S+""").findAll(text).map { "url=" + Uri.encode(it.value) }
                links.joinToString("&").takeIf { it.isNotEmpty() }?.let { "indium://add?$it" }
            }
            else -> null
        }
        if (link != null) Core.send("openURL", "url" to link)
    }

    /** A file of another app is copied: the core reads files by their path. */
    private fun open(address: Uri) = thread {
        val copy = runCatching { AndroidSystem.copyFile(address) }
        runOnUiThread { copy.fold({ Core.send("openFile", "path" to it.path) }, { Core.send("say", "text" to (it.localizedMessage ?: "$it")) }) }
    }.let {}
}
