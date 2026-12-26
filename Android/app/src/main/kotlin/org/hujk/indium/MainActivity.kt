package org.hujk.indium

import android.Manifest
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.mutableStateOf
import org.hujk.indium.ui.App
import org.hujk.indium.ui.picksFolder
import org.hujk.indium.web.Web
import org.json.JSONObject
import java.io.File
import java.util.UUID
import kotlin.concurrent.thread

class MainActivity : ComponentActivity() {
    private val permission = registerForActivityResult(ActivityResultContracts.RequestPermission()) {}
    private val picker = registerForActivityResult(ActivityResultContracts.OpenDocument()) { it?.let(::open) }
    private var isScript = false
    private val scripts = registerForActivityResult(ActivityResultContracts.OpenDocument()) { isScript = true; it?.let(::open) }
    private var picked: ((String) -> Unit)? = null
    private var worksThere = false
    private val folders = registerForActivityResult(ActivityResultContracts.OpenDocumentTree()) { address ->
        val then = picked
        picked = null
        if (address == null || then == null) return@registerForActivityResult
        if (!worksThere) return@registerForActivityResult then(address.toString())
        val path = AndroidSystem.path(address) ?: return@registerForActivityResult Core.send("say", "text" to t("Not supported by this version")).let {}
        val give = { then(Uri.fromFile(File(path)).toString()) }
        // Its own files the app reaches anyway.
        if (path.startsWith(getExternalFilesDir(null)!!.path) || mayReachAll()) give() else { afterAccess = give; askForAll() }
    }

    /** What waits for the right to all files. */
    private var afterAccess: (() -> Unit)? = null
    private val access = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { accessAnswered() }
    private val oldAccess = registerForActivityResult(ActivityResultContracts.RequestPermission()) { accessAnswered() }
    private fun mayReachAll() = if (Build.VERSION.SDK_INT >= 30) android.os.Environment.isExternalStorageManager()
        else checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) == android.content.pm.PackageManager.PERMISSION_GRANTED
    private fun askForAll() = if (Build.VERSION.SDK_INT >= 30) access.launch(Intent(android.provider.Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, Uri.parse("package:$packageName")))
        else oldAccess.launch(Manifest.permission.WRITE_EXTERNAL_STORAGE)
    private fun accessAnswered() {
        // Without it the core says why: the folder cannot be written to.
        afterAccess?.invoke()
        afterAccess = null
    }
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
        AndroidSystem.pickScript = { scripts.launch(arrayOf("*/*")) }
        picksFolder = { works, then -> worksThere = works; picked = then; folders.launch(null) }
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
        AndroidSystem.pickScript = null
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
        val name = contentResolver.query(address, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null } ?: "file"
        val file = File(cacheDir, "Opened/${UUID.randomUUID()}/${name.replace('/', '_')}")
        val failure = runCatching {
            file.parentFile!!.mkdirs()
            contentResolver.openInputStream(address)!!.use { input -> file.outputStream().use { input.copyTo(it) } }
        }.exceptionOrNull()
        val command = if (isScript) "importScript" else "openFile"
        isScript = false
        runOnUiThread { if (failure == null) Core.send(command, "path" to file.path) else Core.send("say", "text" to (failure.localizedMessage ?: "$failure")) }
    }.let {}
}
