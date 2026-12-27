package org.hujk.indium

import android.annotation.SuppressLint
import android.app.Application
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Uri
import android.provider.DocumentsContract
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.webkit.MimeTypeMap
import org.hujk.indium.ui.strings
import org.hujk.indium.web.Web
import org.json.JSONObject
import java.io.File
import java.security.KeyStore
import java.text.DateFormat
import java.util.Date
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** What the core asks of Android (AndroidPlatform.swift). */
object AndroidSystem {
    lateinit var app: Application
    /** Where a question to the user goes while there is a screen. */
    var ask: ((JSONObject) -> Unit)? = null

    fun answer(what: String, values: JSONObject): Any? {
        if (what.startsWith("web/")) return Web.answer(what.removePrefix("web/"), values)
        if (what.startsWith("player/")) return FilmPlayer.answer(what.removePrefix("player/"), values).let { null }
        when (what) {
            "shareText" -> shareText(values.getString("text"))
            "open" -> open(Intent(Intent.ACTION_VIEW, Uri.parse(values.getString("url"))))
            "view" -> view(File(values.getString("path")))
            "copy" -> {
                val text = values.getString("text")
                val clip = if (values.optBoolean("html")) ClipData.newHtmlText("", text, text) else ClipData.newPlainText("", text)
                app.getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
            }
            "mediaType" -> return mediaType(values.getString("ending"))
            "date" -> return DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date((values.getDouble("time") * 1000).toLong()))
            "proxy" -> return proxy()
            "secret" -> return Secrets.read(values.getString("key"))
            "setSecret" -> Secrets.write(values.getString("key"), if (values.isNull("value")) null else values.getString("value"))
            "background" -> Background.show(values)
            "remind" -> Background.remind(values)
            "pick" -> Picking.begin(values)
            "keepFolders" -> Content.keep(values.getJSONArray("paths").strings().toSet())
            "ask" -> ask?.invoke(values) ?: app.mainExecutor.execute { Core.send("answered", "reply" to values.getInt("reply"), "value" to null) }
        }
        return null
    }

    // Of another app's, copied: the core reads files by their path. Each has a folder of its own around it.

    fun copyFile(address: Uri): File {
        val name = app.contentResolver.query(address, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null } ?: "file"
        val file = File(app.cacheDir, "Opened/${java.util.UUID.randomUUID()}/${name.replace('/', '_')}")
        file.parentFile!!.mkdirs()
        app.contentResolver.openInputStream(address)!!.use { input -> file.outputStream().use { input.copyTo(it) } }
        return file
    }

    fun copyFolder(tree: Uri): File {
        val into = File(app.cacheDir, "Opened/${java.util.UUID.randomUUID()}")
        fun copy(document: String, to: File) {
            to.mkdirs()
            val columns = arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME, DocumentsContract.Document.COLUMN_MIME_TYPE)
            app.contentResolver.query(DocumentsContract.buildChildDocumentsUriUsingTree(tree, document), columns, null, null, null)!!.use {
                while (it.moveToNext()) {
                    val file = File(to, it.getString(1).replace('/', '_'))
                    if (it.getString(2) == DocumentsContract.Document.MIME_TYPE_DIR) copy(it.getString(0), file)
                    else app.contentResolver.openInputStream(DocumentsContract.buildDocumentUriUsingTree(tree, it.getString(0)))!!.use { input -> file.outputStream().use { out -> input.copyTo(out) } }
                }
            }
        }
        val id = DocumentsContract.getTreeDocumentId(tree)
        return File(into, id.substringAfterLast('/').substringAfterLast(':').ifEmpty { "folder" }).also { copy(id, it) }
    }

    /** The text that was copied last. Only while the app is in front. */
    fun clipboard(): String? = app.getSystemService(ClipboardManager::class.java).primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(app)?.toString()

    /**
     * The path of a folder the user picked; null: it is none of this device's. The core, like every program in it, knows
     * files by their paths; `Content` opens what is there.
     */
    fun path(tree: Uri): String? {
        DownloadsProvider.path(tree)?.let { return it }
        if (tree.authority != "com.android.externalstorage.documents") return null
        val (volume, path) = DocumentsContract.getTreeDocumentId(tree).split(':', limit = 2).let { it[0] to it.getOrElse(1) { "" } }
        val root = when (volume) {
            "primary" -> android.os.Environment.getExternalStorageDirectory()
            "home" -> File(android.os.Environment.getExternalStorageDirectory(), "Documents")
            else -> File("/storage/$volume")
        }
        return File(root, path).path
    }

    fun mediaType(ending: String): String? = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ending.lowercase())
    fun mediaType(file: File): String = if (file.isDirectory) DocumentsContract.Document.MIME_TYPE_DIR else mediaType(file.extension) ?: "application/octet-stream"

    /** The system's proxy, if the network has one. */
    private fun proxy(): String? = app.getSystemService(ConnectivityManager::class.java).defaultProxy
        ?.takeIf { !it.host.isNullOrEmpty() }?.let { "http://${it.host}:${it.port}" }

    // Files: other apps get them from the same provider as the Files app, or from the system's if the user picked their folder.

    private fun address(file: File) = Content.address(file) ?: DownloadsProvider.address(file)

    fun view(file: File) = open(Intent(Intent.ACTION_VIEW).setDataAndType(address(file), mediaType(file)).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))

    /** The Files app, at this folder, or at the folder a file is in. */
    fun show(file: File) = view(if (file.isDirectory) file else file.parentFile!!)

    fun share(file: File) {
        val address = address(file)
        val send = Intent(Intent.ACTION_SEND).setType(mediaType(file)).putExtra(Intent.EXTRA_STREAM, address).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        send.clipData = ClipData.newRawUri("", address)
        open(Intent.createChooser(send, null))
    }

    fun shareText(text: String) = open(Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text), null))

    private fun open(intent: Intent) {
        try {
            app.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (e: android.content.ActivityNotFoundException) {
            Core.send("say", "text" to t("Not supported by this version"))
        }
    }
}

/** Plug-ins' secret settings, encrypted with a key that never leaves the system's keystore. */
private object Secrets {
    private const val KEY = "secrets"
    private val saved by lazy { AndroidSystem.app.getSharedPreferences("secrets", Application.MODE_PRIVATE) }

    @get:Synchronized
    private val key: SecretKey by lazy {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        store.getKey(KEY, null) as SecretKey? ?: KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(KEY, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
            generateKey()
        }
    }

    fun read(name: String): String? {
        val bytes = saved.getString(name, null)?.let { Base64.decode(it, Base64.NO_WRAP) } ?: return null
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes, 0, 12))
            cipher.doFinal(bytes, 12, bytes.size - 12).toString(Charsets.UTF_8)
        } catch (e: java.security.GeneralSecurityException) {
            android.util.Log.e("Indium", "a secret cannot be read", e)
            null
        }
    }

    @SuppressLint("ApplySharedPref")
    fun write(name: String, value: String?) {
        if (value == null) return saved.edit().remove(name).apply()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        saved.edit().putString(name, Base64.encodeToString(cipher.iv + cipher.doFinal(value.toByteArray()), Base64.NO_WRAP)).commit()
    }
}
