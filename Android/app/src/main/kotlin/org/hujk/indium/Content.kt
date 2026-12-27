package org.hujk.indium

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.system.ErrnoException
import android.system.OsConstants
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileNotFoundException

/**
 * The folders the user picked, which Android gives as `content://`. The core knows files by their paths; `files.c` knows from here
 * which paths are in such a folder, and opens, renames, deletes and lists there with `ask`. Every folder that was picked stays the
 * app's until it is let go of.
 */
object Content {
    private class Folder(val path: String, val tree: Uri, val writes: Boolean) {
        val document: String = DocumentsContract.getTreeDocumentId(tree)
    }

    @Volatile private var all = emptyList<Folder>()
    private val resolver get() = AndroidSystem.app.contentResolver

    /** Tells the core which there are. Four for each: its path, its tree, its document there, "rw" or "r". */
    @JvmStatic private external fun folders(all: Array<ByteArray>)

    /** Those the system still knows, after the library was loaded. */
    fun begin() {
        all = resolver.persistedUriPermissions.filter { it.isReadPermission }.mapNotNull { one -> AndroidSystem.path(one.uri)?.let { Folder(it, one.uri, one.isWritePermission) } }
        // Android 10 has a right to all of them by their paths, which the user gave with the first one.
        val asked = if (Build.VERSION.SDK_INT >= 30) all else emptyList()
        folders(asked.flatMap { listOf(it.path, it.tree.toString(), it.document, if (it.writes) "rw" else "r") }.map { it.toByteArray() }.toTypedArray())
    }

    /** The user just picked it. */
    fun take(tree: Uri) {
        resolver.takePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        begin()
    }

    /** Lets go of those the core has no use for any more. */
    fun keep(paths: Set<String>) {
        val gone = all.filter { it.path !in paths }.ifEmpty { return }
        for (one in gone) runCatching { resolver.releasePersistableUriPermission(one.tree, Intent.FLAG_GRANT_READ_URI_PERMISSION or if (one.writes) Intent.FLAG_GRANT_WRITE_URI_PERMISSION else 0) }
        begin()
    }

    /** What another app can open a file in one of them by; null: it is in none. */
    fun address(file: File): Uri? = all.filter { file.path == it.path || file.path.startsWith(it.path + "/") }.maxByOrNull { it.path.length }?.let {
        val rest = file.path.removePrefix(it.path).trimStart('/')
        DocumentsContract.buildDocumentUriUsingTree(it.tree, if (rest.isEmpty()) it.document else it.document + (if (it.document.endsWith(":")) "" else "/") + rest)
    }

    // files.c, on threads of its own.

    private class Refused(val why: Int) : Exception()

    /** @param result a descriptor, 0, or an errno below zero. */
    @JvmStatic
    fun ask(what: Int, tree: ByteArray, document: ByteArray, other: ByteArray?, third: ByteArray?, result: IntArray): ByteArray? {
        val top = Uri.parse(tree.toString(Charsets.UTF_8))
        fun at(id: String) = DocumentsContract.buildDocumentUriUsingTree(top, id)
        val id = document.toString(Charsets.UTF_8)
        val here = at(id)
        val name = other?.toString(Charsets.UTF_8).orEmpty()
        result[0] = 0
        try {
            when (what) {
                OPEN -> result[0] = resolver.openFileDescriptor(here, name)!!.detachFd()
                CREATE -> {
                    check(name)
                    val made = DocumentsContract.createDocument(resolver, here, "application/octet-stream", name) ?: throw Refused(OsConstants.EIO)
                    if (last(made) != name) {
                        DocumentsContract.deleteDocument(resolver, made)
                        throw Refused(OsConstants.EEXIST)
                    }
                }
                RENAME -> {
                    check(name)
                    val now = DocumentsContract.renameDocument(resolver, here, name)
                    if (now != null && last(now) != name) {
                        DocumentsContract.renameDocument(resolver, now, last(here))
                        throw Refused(OsConstants.EEXIST)
                    }
                }
                MOVE -> DocumentsContract.moveDocument(resolver, here, at(name), at(third!!.toString(Charsets.UTF_8))) ?: throw Refused(OsConstants.EIO)
                DELETE -> if (!DocumentsContract.deleteDocument(resolver, here)) throw Refused(OsConstants.EIO)
                LIST -> return ByteArrayOutputStream().also { out ->
                    val found = resolver.query(DocumentsContract.buildChildDocumentsUriUsingTree(top, id), arrayOf(Document.COLUMN_DISPLAY_NAME), null, null, null) ?: throw Refused(OsConstants.EIO)
                    found.use { while (it.moveToNext()) { out.write(it.getString(0).toByteArray()); out.write(0) } }
                }.toByteArray()
            }
        } catch (e: Exception) {
            result[0] = -((e as? Refused)?.why ?: number(e))
        }
        return null
    }

    // As in files.c.
    private const val OPEN = 0
    private const val CREATE = 1
    private const val RENAME = 2
    private const val MOVE = 3
    private const val DELETE = 4
    private const val LIST = 5

    private fun last(address: Uri) = DocumentsContract.getDocumentId(address).substringAfterLast('/').substringAfterLast(':')

    /** The system would make another name of it, and say nothing. */
    private fun check(name: String) {
        if (name.toByteArray().size > 255) throw Refused(OsConstants.ENAMETOOLONG)
        if (name.endsWith(".") || name.any { it < ' ' || it == '\u007f' || it in "\"*:<>?\\|" }) throw Refused(OsConstants.EINVAL)
    }

    private fun number(e: Exception): Int {
        generateSequence<Throwable>(e) { it.cause }.firstNotNullOfOrNull { it as? ErrnoException }?.let { return it.errno }
        // What crossed from the system's process has only its text left.
        val text = e.message.orEmpty()
        return when {
            "ENOSPC" in text || "No space" in text -> OsConstants.ENOSPC
            // (A name that a card's file system does not take.)
            "EINVAL" in text || "Invalid argument" in text -> OsConstants.EINVAL
            "EROFS" in text || "Read-only" in text -> OsConstants.EROFS
            "EACCES" in text || "Permission denied" in text || e is SecurityException -> OsConstants.EACCES
            e is FileNotFoundException || e is IllegalArgumentException -> OsConstants.ENOENT
            else -> OsConstants.EIO
        }
    }
}
