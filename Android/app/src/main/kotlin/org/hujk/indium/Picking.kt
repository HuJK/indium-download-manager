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

    fun begin(values: JSONObject) {
        reply?.let { answer(it, null) }
        reply = values.getInt("reply")
        what = values.getString("what")
        open?.invoke(what) ?: end(null)
    }

    fun picked(address: Uri?) {
        val to = reply
        if (address == null || to == null) return end(null)
        when (what) {
            "folder" -> {
                // Its own files the app reaches anyway.
                val path = DownloadsProvider.path(address) ?: runCatching { Content.take(address) }.getOrNull()
                end(if (path != null) JSONObject().put("path", path) else failed(t("Not supported by this version")))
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
