package org.hujk.indium

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.database.ContentObserver
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.os.storage.StorageManager
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.system.ErrnoException
import android.system.OsConstants
import java.io.ByteArrayOutputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileNotFoundException
import java.text.Normalizer
import java.util.concurrent.atomic.AtomicLong

/** Also in a folder the user picked, which the system does not know by its path. */
val File.isFolder get() = Content.isFolder(this) ?: isDirectory

/**
 * The folders the user picked, which Android gives as `content://`: files are asked for by ids that only their provider
 * understands, and there are no paths. Here they are known by their place in the folder ("Films/one.mkv"), which is what `ask`
 * takes from the core (`files.c`).
 *
 * To have a path all the same, for what knows files by nothing else, each has an empty folder of the app's own that stands for it:
 * `files.c` knows by it which calls to bring here.
 */
object Content {
    private class Folder(val tree: Uri, val stand: File, val writes: Boolean) {
        val key = numbers.incrementAndGet()
        val id: String = DocumentsContract.getTreeDocumentId(tree)
        /** The system's own storage, which does not tell upper from lower case, and says at once what others change. */
        val isSystems = tree.authority == SYSTEM
        /** The card or the stick it is on was taken out. */
        @Volatile var isAway = false
        val top = Node(null, "", id, true)
        /** Of names that are made, changed or taken away; two that have the same one wait for each other. */
        val locks = Array(64) { Any() }
        fun at(id: String): Uri = DocumentsContract.buildDocumentUriUsingTree(tree, id)
        fun below(id: String): Uri = DocumentsContract.buildChildDocumentsUriUsingTree(tree, id)
    }

    /** What is known of a file or a folder. */
    private class Node(@Volatile var parent: Node?, @Volatile var name: String, @Volatile var id: String, val isFolder: Boolean) {
        val number = numbers.incrementAndGet()
        @Volatile var size = 0L
        @Volatile var time = 0L
        /** It was opened for writing: how large it is only the provider knows. */
        @Volatile var isWritten = false
        /** When we changed it, on the clock of `changes`. */
        @Volatile var changed = 0L
        /** Of the picked folder: when the provider said last that it is there. */
        @Volatile var seen = 0L
        /** Of a folder; null: nobody has asked what is in it. */
        @Volatile var list: Listing? = null
    }

    /** What is in a folder. While its cursor is open the provider tells of every change there, whoever makes it. */
    private class Listing(val cursor: Cursor?, val took: Long) {
        val names = LinkedHashMap<String, Node>()
        val folded = HashMap<String, Node>()
        /** What we took away since, on the clock of `changes`. */
        val gone = HashMap<String, Long>()
        val since = SystemClock.uptimeMillis()
        /** It is not to be used any more, only to be compared with. */
        @Volatile var isOld = false
        @Volatile var isAwaited = false
    }
    private class Row(val id: String, val name: String, val isFolder: Boolean, val size: Long, val time: Long)

    private const val SYSTEM = "com.android.externalstorage.documents"
    private const val KEPT = 24
    private val COLUMNS = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED)
    private val numbers = AtomicLong(1)
    private val changes = AtomicLong(0)
    @Volatile private var all = emptyList<Folder>()
    private val resolver get() = AndroidSystem.app.contentResolver
    /** As the core writes it, too: the system has two names for the app's own folder. */
    private val stands by lazy { File(AndroidSystem.app.filesDir, "Folders").canonicalFile }
    private val ears by lazy { Handler(HandlerThread("Content").apply { start() }.looper) }
    /** The folders whose cursors are open, the last one used at the end. */
    private val open = LinkedHashSet<Node>()

    /** Tells the core which there are: the folders that stand for them, and by what number it asks. */
    @JvmStatic private external fun folders(stands: Array<ByteArray>, keys: LongArray)
    /** Nothing is open in it any more, whoever opened it. */
    @JvmStatic private external fun shut(key: Long)

    // MARK: Which there are

    /** Those the system still knows, after the library was loaded. */
    fun begin() {
        val old = all.associateBy { it.tree }
        all = resolver.persistedUriPermissions.filter { it.isReadPermission }.mapNotNull { one ->
            old[one.uri]?.takeIf { it.writes == one.isWritePermission } ?: stand(one.uri)?.let { Folder(one.uri, it, one.isWritePermission) }
        }
        folders(all.map { it.stand.path.toByteArray() }.toTypedArray(), all.map { it.key }.toLongArray())
        // Whoever looks for something there first need not wait for the list.
        for (one in all) if (one.top.list == null) ears.post { runCatching { list(one, one.top) } }
    }

    /** Cards and sticks come and go. The system ends an app that still has a file open on one a few seconds after it said that it goes. */
    fun watch() {
        val watcher = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                val volume = intent.data?.lastPathSegment ?: return
                val there = all.filter { it.isSystems && volume(it.tree).equals(volume, true) }.ifEmpty { return }
                if (intent.action == Intent.ACTION_MEDIA_MOUNTED) for (one in there) {
                    // Another system may have changed what is on it.
                    moved(one.top)
                    one.isAway = false
                } else {
                    for (one in there) one.isAway = true
                    // (Again: a file may just have been opening.)
                    for (round in 0 until 3) {
                        for (one in there) shut(one.key)
                        SystemClock.sleep(200)
                    }
                }
            }
        }
        val filter = IntentFilter(Intent.ACTION_MEDIA_EJECT).apply {
            for (one in listOf(Intent.ACTION_MEDIA_UNMOUNTED, Intent.ACTION_MEDIA_BAD_REMOVAL, Intent.ACTION_MEDIA_REMOVED, Intent.ACTION_MEDIA_MOUNTED)) addAction(one)
            addDataScheme("file")
        }
        AndroidSystem.app.registerReceiver(watcher, filter, null, ears)
    }

    /** The user just picked it. The path that stands for it. */
    fun take(tree: Uri): String? {
        resolver.takePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        val top = DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree))
        var name = resolver.query(top, arrayOf(Document.COLUMN_DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null }
        // "Card > Films", as on a Mac; the card itself has its own name.
        val card = if (tree.authority == SYSTEM) AndroidSystem.app.getSystemService(StorageManager::class.java).storageVolumes.firstOrNull { it.uuid.equals(volume(tree), true) }?.getDescription(AndroidSystem.app) else null
        if (card != null && card != name) name = "$card \u203A $name"
        if (stand(tree) == null) {
            // Nothing can be made in any of them: what does not come by here fails, also when the folder is not the app's any more.
            val place = File(place(tree), name.orEmpty().replace('/', '_').ifEmpty { "folder" })
            val all = listOf(stands, place.parentFile!!, place)
            for (one in all) one.setWritable(true)
            place.mkdirs()
            for (one in all) one.setWritable(false)
        }
        begin()
        return stand(tree)?.path
    }

    /** Lets go of those the core has no use for any more. */
    fun keep(paths: Set<String>) {
        val gone = all.filter { it.stand.path !in paths }.ifEmpty { return }
        for (one in gone) runCatching { resolver.releasePersistableUriPermission(one.tree, Intent.FLAG_GRANT_READ_URI_PERMISSION or if (one.writes) Intent.FLAG_GRANT_WRITE_URI_PERMISSION else 0) }
        begin()
        for (one in gone) {
            close(one.top)
            // There are only empty folders in it, and nothing else is taken away.
            val all = one.stand.parentFile!!.walkTopDown().onEnter { it.setWritable(true) }.toList()
            stands.setWritable(true)
            for (it in all.reversed()) if (it.isDirectory) it.delete()
            stands.setWritable(false)
        }
    }
    private fun close(node: Node) {
        synchronized(open) { open.remove(node) }
        val list = node.list ?: return
        list.cursor?.close()
        for (one in synchronized(list) { list.names.values.toList() }) if (one.isFolder) close(one)
    }

    /** What is on a disk that other systems read has a name of its own (FolderAbilities.swift). */
    private fun place(tree: Uri): File {
        val volume = volume(tree)
        val kind = if (tree.authority == SYSTEM && (volume == "primary" || volume == "home")) "shared" else "card"
        val hash = java.security.MessageDigest.getInstance("SHA-256").digest(tree.toString().toByteArray()).take(8).joinToString("") { "%02x".format(it) }
        return File(stands, "$kind-$hash")
    }
    private fun volume(tree: Uri) = DocumentsContract.getTreeDocumentId(tree).substringBefore(':')
    private fun stand(tree: Uri): File? = place(tree).listFiles()?.firstOrNull { it.isDirectory }

    /** What another app can open a file in one of them by, or the folder it was in; null: it is in none. */
    fun address(file: File): Uri? = inside(file) { folder, path ->
        val places = generateSequence(path) { it.substringBeforeLast('/', "") }.takeWhile { it.isNotEmpty() }
        folder.at((places.firstNotNullOfOrNull { find(folder, it) } ?: folder.top).id)
    }
    /** Null: it is in none of them. */
    fun isFolder(file: File): Boolean? = inside(file) { folder, path -> find(folder, path)?.isFolder }

    private fun <T> inside(file: File, look: (Folder, String) -> T?): T? {
        val folder = all.firstOrNull { file.path == it.stand.path || file.path.startsWith(it.stand.path + "/") } ?: return null
        return runCatching { look(folder, file.path.removePrefix(folder.stand.path).trim('/')) }.getOrNull()
    }

    // MARK: What the core asks (files.c), on threads of its own

    private class Refused(val why: Int) : Exception()

    // As in files.c.
    private const val STAT = 0
    private const val OPEN = 1
    private const val LIST = 2
    private const val MKDIR = 3
    private const val REMOVE = 4
    private const val RENAME = 5
    private const val SPACE = 6
    private const val PATH = 7

    /**
     * @param path in the folder, without a slash at either end; "" is the folder itself.
     * @param flags OPEN: open(2)'s; REMOVE: 1 for a folder; RENAME: 1 when nothing may be replaced; PATH: the number.
     * @param result a descriptor, 0, or an errno below zero; STAT and OPEN: then whether it is a folder, its number, size and time (ms),
     * and whether it may be written to.
     * @return LIST: for each its kind, number and name; PATH: where the one with the number is now.
     */
    @JvmStatic
    fun ask(what: Int, folder: Long, path: ByteArray, other: ByteArray?, flags: Long, result: LongArray): ByteArray? {
        try {
            val at = all.firstOrNull { it.key == folder && !it.isAway } ?: throw Refused(OsConstants.ENOENT)
            val place = path.toString(Charsets.UTF_8)
            when (what) {
                STAT -> tell(at, status(at, place), result)
                OPEN -> open(at, place, flags.toInt(), result)
                LIST -> return names(at, place)
                MKDIR -> make(at, place, true)
                REMOVE -> remove(at, place, flags == 1L)
                RENAME -> rename(at, place, other!!.toString(Charsets.UTF_8), flags == 1L)
                SPACE -> result[0] = resolver.openFileDescriptor(at.at(at.id), "r")!!.detachFd().toLong()
                PATH -> return path(at, flags)
            }
        } catch (e: Exception) {
            result[0] = -((e as? Refused)?.why ?: number(e)).toLong()
        }
        return null
    }

    private fun tell(folder: Folder, node: Node, result: LongArray) {
        result[1] = if (node.isFolder) 1 else 0
        result[2] = node.number
        result[3] = node.size
        result[4] = node.time
        result[5] = if (folder.writes) 1 else 0
    }

    private fun status(folder: Folder, path: String): Node {
        val node = find(folder, path) ?: throw Refused(OsConstants.ENOENT)
        // Whether a stick is still there, and how large a file has become, only the provider knows.
        if (node.isWritten || node === folder.top && SystemClock.uptimeMillis() - node.seen > 1000) renew(folder, node)
        return node
    }

    private fun names(folder: Folder, path: String): ByteArray {
        val node = find(folder, path) ?: throw Refused(OsConstants.ENOENT)
        if (!node.isFolder) throw Refused(OsConstants.ENOTDIR)
        val bytes = ByteArrayOutputStream()
        val out = DataOutputStream(bytes)
        val list = list(folder, node)
        synchronized(list) {
            for (one in list.names.values) {
                out.writeByte(if (one.isFolder) 1 else 0)
                out.writeLong(one.number)
                out.write(one.name.toByteArray())
                out.writeByte(0)
            }
        }
        return bytes.toByteArray()
    }

    private fun path(folder: Folder, number: Long): ByteArray? {
        fun look(node: Node): Node? {
            if (node.number == number) return node
            val list = node.list ?: return null
            val inside = synchronized(list) { list.names.values.toList() }
            return inside.firstOrNull { it.number == number } ?: inside.firstNotNullOfOrNull { if (it.isFolder) look(it) else null }
        }
        val found = look(folder.top) ?: throw Refused(OsConstants.ENOENT)
        return generateSequence(found) { it.parent }.map { it.name }.filter { it.isNotEmpty() }.toList().reversed().joinToString("/").toByteArray()
    }

    private fun open(folder: Folder, path: String, flags: Int, result: LongArray) {
        val creates = flags and OsConstants.O_CREAT != 0
        val writes = flags and OsConstants.O_ACCMODE != OsConstants.O_RDONLY || creates || flags and OsConstants.O_TRUNC != 0
        // Another app may take it away, or make it, in between.
        for (round in 0 until 5) {
            var node = find(folder, path)
            if (node == null && !creates) throw Refused(OsConstants.ENOENT)
            if (node != null && creates && flags and OsConstants.O_EXCL != 0) throw Refused(OsConstants.EEXIST)
            if (node?.isFolder == true) throw Refused(OsConstants.EISDIR)
            if (writes && !folder.writes) throw Refused(OsConstants.EACCES)
            if (node == null) node = try { make(folder, path, false) } catch (e: Refused) {
                if (e.why == OsConstants.EEXIST && flags and OsConstants.O_EXCL == 0) continue
                throw e
            }
            val mode = when {
                !folder.writes -> "r"
                // Android 10 forgets that a file is only added to, unless that is said here.
                flags and OsConstants.O_ACCMODE == OsConstants.O_WRONLY && flags and OsConstants.O_APPEND != 0 -> "wa"
                // For reading, too: "r" has the system look through the file first, and it may answer with a converted copy.
                else -> "rw"
            }
            val fd = try { resolver.openFileDescriptor(folder.at(node.id), mode)!!.detachFd() } catch (e: Exception) {
                if (number(e) != OsConstants.ENOENT) throw e
                forget(node)
                if (creates && flags and OsConstants.O_EXCL == 0) continue
                throw e
            }
            if (writes) node.isWritten = true
            result[0] = fd.toLong()
            tell(folder, node, result)
            return
        }
        throw Refused(OsConstants.EAGAIN)
    }

    // MARK: Finding

    /** Null: it is not there. */
    private fun find(folder: Folder, path: String): Node? {
        var node = folder.top
        for (part in path.split('/')) {
            if (part.isEmpty()) continue
            if (!node.isFolder) throw Refused(OsConstants.ENOTDIR)
            node = child(folder, node, part) ?: return null
        }
        return node
    }

    private fun child(folder: Folder, parent: Node, name: String): Node? {
        val list = list(folder, parent)
        return synchronized(list) { list.names[name] ?: if (folder.isSystems) list.folded[fold(name)] else null }
    }

    /** As the system's storage tells names apart. */
    private fun fold(name: String): String = when {
        name.all { it < '\u0080' } -> name.lowercase()
        Build.VERSION.SDK_INT >= 30 -> Normalizer.normalize(name, Normalizer.Form.NFD).lowercase()
        else -> buildString { for (c in name) append(if (c in 'A'..'Z') c + 32 else c) }
    }

    /**
     * What is in a folder, as the provider last said it, and with what we did since. It is slow to ask (on Android 16 about 0.6 ms
     * for each name), so nobody waits for it but the first: what others change is asked for when the provider tells of it.
     */
    private fun list(folder: Folder, node: Node): Listing {
        // (Another provider than the system's need not tell.)
        fun isGood(list: Listing) = !list.isOld && (folder.isSystems || SystemClock.uptimeMillis() - list.since < maxOf(2000, 4 * list.took))
        val list = node.list?.takeIf { isGood(it) } ?: synchronized(node) { node.list?.takeIf { isGood(it) } ?: read(folder, node) }
        used(node)
        return list
    }

    /** The provider told of a change, maybe one of ours. Many come at once, and it is not kept busy with them. */
    private fun hear(folder: Folder, node: Node, list: Listing) {
        if (list.isAwaited || list.isOld || node.list !== list) return
        list.isAwaited = true
        ears.postDelayed({
            if (node.list === list && !list.isOld) try { synchronized(node) { read(folder, node) } } catch (e: Exception) { list.isOld = true }
        }, maxOf(30, 4 * list.took - (SystemClock.uptimeMillis() - list.since)))
    }

    /** Under the folder's own lock. */
    private fun read(folder: Folder, node: Node): Listing {
        val old = node.list
        val clock = changes.get()
        val start = SystemClock.uptimeMillis()
        val cursor = resolver.query(folder.below(node.id), COLUMNS, null, null, null) ?: throw Refused(OsConstants.ENOENT)
        try {
            val rows = ArrayList<Row>(cursor.count)
            while (cursor.moveToNext()) rows.add(Row(cursor.getString(0), cursor.getString(1) ?: continue, cursor.getString(2) == Document.MIME_TYPE_DIR, cursor.getLong(3), cursor.getLong(4)))
            val new = Listing(cursor, SystemClock.uptimeMillis() - start)
            fun fill() {
                for (row in rows) {
                    // What we did while the provider was at it may or may not be in what it says.
                    if ((old?.gone?.get(row.name) ?: 0) > clock) continue
                    val before = old?.names?.get(row.name)
                    if (before != null && before.changed > clock) continue
                    // The same one as before keeps its number, and a folder what is known of it.
                    val one = before?.takeIf { it.isFolder == row.isFolder } ?: Node(node, row.name, row.id, row.isFolder)
                    if (one.id != row.id) moved(one)
                    one.id = row.id
                    one.size = row.size
                    one.time = row.time
                    add(new, one)
                }
                if (old == null) return
                for (one in old.names.values) if (one.changed > clock) add(new, one)
                for ((name, at) in old.gone) if (at > clock) new.gone[name] = at
            }
            if (old == null) { fill(); node.list = new } else synchronized(old) { fill(); node.list = new }
            cursor.registerContentObserver(object : ContentObserver(ears) { override fun onChange(self: Boolean) = hear(folder, node, new) })
            old?.cursor?.close()
            return new
        } catch (e: Exception) {
            cursor.close()
            throw e
        }
    }

    private fun add(list: Listing, node: Node) {
        list.names[node.name] = node
        val fold = fold(node.name)
        if (list.folded[fold]?.name.let { it == null || it == node.name }) list.folded[fold] = node
    }

    private fun used(node: Node) {
        val rest = synchronized(open) {
            open.remove(node)
            open.add(node)
            if (open.size > KEPT) open.first().also { open.remove(it) } else null
        } ?: return
        // Nobody tells of changes there any more.
        rest.list?.let { it.isOld = true; it.cursor?.close() }
    }

    /** Asks the provider for its size and time, and whether it is there. */
    private fun renew(folder: Folder, node: Node) {
        val found = resolver.query(folder.at(node.id), COLUMNS, null, null, null)?.use {
            if (!it.moveToFirst()) return@use false
            node.size = it.getLong(3)
            node.time = it.getLong(4)
            node.seen = SystemClock.uptimeMillis()
            true
        }
        if (found == true) return
        forget(node)
        throw Refused(OsConstants.ENOENT)
    }

    // MARK: Changing

    /** Changes the list of a folder, which may be replaced by a new one meanwhile. */
    private inline fun change(parent: Node, change: (Listing, Long) -> Unit) {
        while (true) {
            val list = parent.list ?: return
            synchronized(list) {
                if (parent.list === list) return change(list, changes.incrementAndGet())
            }
        }
    }

    /** It is there now, by our doing. */
    private fun put(parent: Node, node: Node) = change(parent) { list, now ->
        node.changed = now
        node.parent = parent
        list.gone.remove(node.name)
        add(list, node)
    }

    /** It is there no more. */
    private fun forget(node: Node): Unit = change(node.parent ?: return) { list, now ->
        val fold = fold(node.name)
        if (list.names[node.name] === node) list.names.remove(node.name)
        if (list.folded[fold] === node) list.folded.remove(fold)
        list.gone[node.name] = now
    }

    /** The folder a path is in, and its last part. */
    private fun split(folder: Folder, path: String): Pair<Node, String> {
        val name = path.substringAfterLast('/')
        if (name.isEmpty()) throw Refused(OsConstants.EBUSY)
        val parent = find(folder, path.substringBeforeLast('/', "")) ?: throw Refused(OsConstants.ENOENT)
        if (!parent.isFolder) throw Refused(OsConstants.ENOTDIR)
        return parent to name
    }
    private fun lock(folder: Folder, parent: Node, name: String): Any = folder.locks[Math.floorMod(parent.hashCode() * 31 + fold(name).hashCode(), folder.locks.size)]

    private fun make(folder: Folder, path: String, isFolder: Boolean): Node {
        if (path.isEmpty()) throw Refused(OsConstants.EEXIST)
        val (parent, name) = split(folder, path)
        synchronized(lock(folder, parent, name)) {
            if (child(folder, parent, name) != null) throw Refused(OsConstants.EEXIST)
            if (!folder.writes) throw Refused(OsConstants.EACCES)
            check(name)
            val made = DocumentsContract.createDocument(resolver, folder.at(parent.id), if (isFolder) Document.MIME_TYPE_DIR else "application/octet-stream", name) ?: throw Refused(OsConstants.EIO)
            val node = Node(parent, name, DocumentsContract.getDocumentId(made), isFolder)
            // With a name that is taken the provider makes another one, and does not say so.
            if (nameNow(folder, node) != name) {
                parent.list?.isOld = true
                DocumentsContract.deleteDocument(resolver, made)
                throw Refused(OsConstants.EEXIST)
            }
            put(parent, node)
            return node
        }
    }

    private fun nameNow(folder: Folder, node: Node): String? = resolver.query(folder.at(node.id), COLUMNS, null, null, null)?.use {
        if (!it.moveToFirst()) return@use null
        node.size = it.getLong(3)
        node.time = it.getLong(4)
        it.getString(1)
    }

    private fun remove(folder: Folder, path: String, isFolder: Boolean) {
        val node = find(folder, path) ?: throw Refused(OsConstants.ENOENT)
        val parent = node.parent
        val name = node.name
        when {
            isFolder && !node.isFolder -> throw Refused(OsConstants.ENOTDIR)
            !isFolder && node.isFolder -> throw Refused(OsConstants.EISDIR)
            !folder.writes -> throw Refused(OsConstants.EACCES)
            parent == null -> throw Refused(OsConstants.EBUSY)
        }
        synchronized(lock(folder, parent!!, name)) {
            // (Two may take it away at once.)
            if (child(folder, parent, name) !== node) throw Refused(OsConstants.ENOENT)
            // The provider takes a folder away with all that is in it.
            if (isFolder && !isEmpty(folder, node)) throw Refused(OsConstants.ENOTEMPTY)
            discard(folder, node)
        }
    }

    private fun isEmpty(folder: Folder, node: Node): Boolean {
        resolver.query(folder.below(node.id), arrayOf(Document.COLUMN_DOCUMENT_ID), null, null, null)?.use { return it.count == 0 }
        throw Refused(OsConstants.ENOENT)
    }

    /** A file that was large and just written may refuse to go once (seen in Android 16). */
    private fun discard(folder: Folder, node: Node) {
        for (round in 0..5) {
            val why = try { if (DocumentsContract.deleteDocument(resolver, folder.at(node.id))) null else Refused(OsConstants.EIO) } catch (e: Exception) { e }
            if (why == null || number(why) == OsConstants.ENOENT || runCatching { nameNow(folder, node) }.getOrDefault("") == null) return forget(node)
            if (round == 5) throw why
            SystemClock.sleep(20L shl round)
        }
    }

    private fun rename(folder: Folder, from: String, to: String, keepsOthers: Boolean) {
        if (from.isEmpty() || to.isEmpty()) throw Refused(OsConstants.EBUSY)
        val (parent, name) = split(folder, from)
        val (into, new) = split(folder, to)
        if (!folder.writes) throw Refused(OsConstants.EACCES)
        val locks = listOf(lock(folder, parent, name), lock(folder, into, new)).distinct().sortedBy { folder.locks.indexOf(it) }
        synchronized(locks.first()) { synchronized(locks.last()) {
            val node = child(folder, parent, name) ?: throw Refused(OsConstants.ENOENT)
            if (generateSequence(into) { it.parent }.any { it === node }) throw Refused(OsConstants.EINVAL)
            var there = child(folder, into, new)
            if (there != null && keepsOthers) throw Refused(OsConstants.EEXIST)
            if (there === node) {
                if (node.name == new) return
                there = null // only another case
            }
            check(new)
            if (there != null) {
                if (node.isFolder && !there.isFolder) throw Refused(OsConstants.ENOTDIR)
                if (!node.isFolder && there.isFolder) throw Refused(OsConstants.EISDIR)
                if (there.isFolder && !isEmpty(folder, there)) throw Refused(OsConstants.ENOTEMPTY)
                // Out of the way, not deleted: it comes back if the other cannot take its place.
                name(folder, there, aside())
            }
            try {
                if (parent === into && fold(node.name) != fold(new)) name(folder, node, new)
                else {
                    // By a name that is free in both folders.
                    name(folder, node, aside())
                    try {
                        if (parent !== into) move(folder, node, into)
                        try { name(folder, node, new) } catch (e: Exception) {
                            if (parent !== into) move(folder, node, parent)
                            throw e
                        }
                    } catch (e: Exception) {
                        name(folder, node, name)
                        throw e
                    }
                }
            } catch (e: Exception) {
                there?.let { runCatching { name(folder, it, new) } }
                throw e
            }
            there?.let { discard(folder, it) }
        } }
    }
    private fun aside() = ".indium-" + java.util.UUID.randomUUID().toString().take(17)

    /** Gives it another name in the same folder. */
    private fun name(folder: Folder, node: Node, name: String) {
        val old = node.name
        val now = DocumentsContract.renameDocument(resolver, folder.at(node.id), name)
        val parent = node.parent!!
        forget(node)
        now?.let { node.id = DocumentsContract.getDocumentId(it) }
        node.name = name
        // The provider took another one.
        if (nameNow(folder, node) != name) {
            parent.list?.isOld = true
            DocumentsContract.renameDocument(resolver, folder.at(node.id), old)?.let { node.id = DocumentsContract.getDocumentId(it) }
            node.name = old
            put(parent, node)
            throw Refused(OsConstants.EEXIST)
        }
        moved(node)
        put(parent, node)
    }

    private fun move(folder: Folder, node: Node, into: Node) {
        val now = try { DocumentsContract.moveDocument(resolver, folder.at(node.id), folder.at(node.parent!!.id), folder.at(into.id)) } catch (e: UnsupportedOperationException) { throw Refused(OsConstants.EXDEV) }
        forget(node)
        node.id = DocumentsContract.getDocumentId(now ?: throw Refused(OsConstants.EIO))
        moved(node)
        put(into, node)
    }

    /** What is in a folder may have other ids, or have changed; which file is which its old list still says. */
    private fun moved(node: Node) {
        val list = node.list ?: return
        list.isOld = true
        for (one in synchronized(list) { list.names.values.toList() }) if (one.isFolder) moved(one)
    }

    /** The system would make another name of it, and say nothing. */
    private fun check(name: String) {
        if (name.toByteArray().size > 255) throw Refused(OsConstants.ENAMETOOLONG)
        if (name.endsWith(".") || name.any { it < ' ' || it == '\u007f' || it in "\"*:<>?\\|" }) throw Refused(OsConstants.EINVAL)
    }

    private fun number(e: Exception): Int {
        (e as? Refused)?.let { return it.why }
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
