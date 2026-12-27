package org.hujk.indium

import android.net.Uri
import android.provider.DocumentsContract
import org.json.JSONObject
import java.io.File
import kotlin.concurrent.thread

/**
 * What the user picks in the system's window for the core (`Bridge.pick`): a folder to work in, by its path, or what is only read
 * and may be a copy. It is not the activity's: that may be made anew while the window is open.
 */
object Picking {
    /** Opens the window for a folder or a file, while there is a screen. */
    var open: ((String) -> Unit)? = null
    /** Whom to answer: one at a time. */
    private var reply: Int? = null
    private var what = ""
    /** What waits for the right to files (Android 10). */
    private var afterAccess: (() -> Unit)? = null

    fun begin(values: JSONObject) {
        reply?.let { answer(it, null) }
        reply = values.getInt("reply")
        what = values.getString("what")
        open?.invoke(what) ?: end(null)
    }

    /** @param reaches asks for the right to files, which Android 10 has for all of them; `accessAnswered` is called then. Null: none is needed. */
    fun picked(address: Uri?, reaches: (() -> Unit)?) {
        val to = reply
        if (address == null || to == null) return end(null)
        when (what) {
            "folder" -> {
                val path = AndroidSystem.path(address) ?: return end(failed(t("Not supported by this version")))
                // Its own files the app reaches anyway.
                val isOwn = path.startsWith(AndroidSystem.app.getExternalFilesDir(null)!!.path)
                if (!isOwn) try { Content.take(address) } catch (e: SecurityException) { return end(failed(t("Not supported by this version"))) }
                if (isOwn || reaches == null) return end(JSONObject().put("path", path))
                afterAccess = { end(JSONObject().put("path", path)) }
                reaches()
            }
            "contents" -> thread {
                val copy = runCatching { AndroidSystem.copyFolder(address) }.getOrNull()
                finish(to, if (copy != null) JSONObject().put("path", copy.path) else failed(DocumentsContract.getTreeDocumentId(address).substringAfterLast('/').substringAfterLast(':')))
            }
            else -> thread {
                finish(to, runCatching { AndroidSystem.copyFile(address) }.fold({ JSONObject().put("path", it.path) }, { failed(it.localizedMessage ?: "$it") }))
            }
        }
    }

    /** Without the right the core says why: the folder cannot be written to. */
    fun accessAnswered() {
        afterAccess?.invoke()
        afterAccess = null
    }

    /** The page that asked says it. */
    private fun failed(why: String) = JSONObject().put("failed", why)
    private fun end(value: JSONObject?) {
        reply?.let { answer(it, value) }
        reply = null
    }
    private fun finish(to: Int, value: JSONObject?) = AndroidSystem.app.mainExecutor.execute { if (reply == to) end(value) else value?.optString("path")?.let { File(it).parentFile?.deleteRecursively() } }
    /** Later: the core may still be asking. */
    private fun answer(to: Int, value: JSONObject?) = AndroidSystem.app.mainExecutor.execute { Core.send("answered", "reply" to to, "value" to value) }
}
