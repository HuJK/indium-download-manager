package org.hujk.indium

import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.DocumentsContract.Root
import android.provider.DocumentsProvider
import java.io.File
import java.io.FileNotFoundException

/** The downloads as a place in the system's Files app, under the app's name, as on the iPhone. A document's id is its path in there. */
class DownloadsProvider : DocumentsProvider() {
    companion object {
        private const val ROOT = "downloads"
        private const val TOP = "/"
        fun root(context: Context) = File(context.getExternalFilesDir(null) ?: context.filesDir, "Downloads")
        private val authority get() = AndroidSystem.app.packageName + ".documents"

        fun address(file: File): Uri = DocumentsContract.buildDocumentUri(authority, id(file, root(AndroidSystem.app)))
        /** Of a folder in here that the user picked in the system's window; null: it is somebody else's. */
        fun path(tree: Uri): String? = if (tree.authority == authority) File(root(AndroidSystem.app), DocumentsContract.getTreeDocumentId(tree)).canonicalPath else null
        private fun id(file: File, root: File) = TOP + file.canonicalFile.relativeTo(root.canonicalFile).path
    }

    private val top get() = root(context!!)

    /** Never outside of the downloads. */
    private fun file(id: String): File {
        val file = File(top, id).canonicalFile
        if (file != top.canonicalFile && !file.path.startsWith(top.canonicalPath + "/") || !file.exists()) throw FileNotFoundException(id)
        return file
    }

    override fun onCreate() = true

    override fun queryRoots(columns: Array<String>?): Cursor {
        val all = columns ?: arrayOf(Root.COLUMN_ROOT_ID, Root.COLUMN_DOCUMENT_ID, Root.COLUMN_TITLE, Root.COLUMN_ICON, Root.COLUMN_FLAGS, Root.COLUMN_AVAILABLE_BYTES)
        top.mkdirs()
        return MatrixCursor(all).apply {
            newRow().add(Root.COLUMN_ROOT_ID, ROOT).add(Root.COLUMN_DOCUMENT_ID, TOP).add(Root.COLUMN_TITLE, "Indium")
                .add(Root.COLUMN_ICON, R.mipmap.icon).add(Root.COLUMN_FLAGS, Root.FLAG_LOCAL_ONLY or Root.FLAG_SUPPORTS_IS_CHILD).add(Root.COLUMN_AVAILABLE_BYTES, top.usableSpace)
        }
    }

    override fun queryDocument(id: String, columns: Array<String>?): Cursor = cursor(columns).apply { add(file(id)) }
    override fun queryChildDocuments(parent: String, columns: Array<String>?, order: String?): Cursor =
        cursor(columns).apply { file(parent).listFiles()?.filter { !it.name.startsWith(".") }?.forEach { add(it) } }

    /** So that the Files app can open a folder of it. */
    override fun findDocumentPath(parent: String?, id: String): DocumentsContract.Path {
        val from = file(parent ?: TOP)
        val folders = generateSequence(file(id)) { it.parentFile }.takeWhile { it.path.startsWith(from.path) }.toList().reversed()
        return DocumentsContract.Path(if (parent == null) ROOT else null, folders.map { id(it, top) })
    }

    override fun isChildDocument(parent: String, id: String) = file(id).path.startsWith(file(parent).path)
    override fun getDocumentType(id: String) = AndroidSystem.mediaType(file(id))
    override fun openDocument(id: String, mode: String, signal: CancellationSignal?): ParcelFileDescriptor {
        // The core knows its files by what it wrote.
        if (mode != "r") throw UnsupportedOperationException(mode)
        return ParcelFileDescriptor.open(file(id), ParcelFileDescriptor.MODE_READ_ONLY)
    }

    private fun cursor(columns: Array<String>?) = MatrixCursor(columns
        ?: arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED, Document.COLUMN_FLAGS))

    private fun MatrixCursor.add(file: File) {
        val isTop = file.canonicalFile == top.canonicalFile
        newRow().add(Document.COLUMN_DOCUMENT_ID, id(file, top)).add(Document.COLUMN_DISPLAY_NAME, if (isTop) "Indium" else file.name)
            .add(Document.COLUMN_MIME_TYPE, AndroidSystem.mediaType(file)).add(Document.COLUMN_SIZE, if (file.isDirectory) null else file.length())
            .add(Document.COLUMN_LAST_MODIFIED, file.lastModified()).add(Document.COLUMN_FLAGS, 0)
    }
}
