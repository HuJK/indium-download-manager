package org.hujk.indium

import android.app.Application
import android.icu.util.ULocale
import android.os.Build
import android.system.Os
import android.util.Base64
import org.json.JSONObject
import java.io.File
import java.security.KeyStore

class IndiumApplication : Application() {
    /** The language all of it is in, from the start of the process on. */
    private lateinit var language: String

    override fun onCreate() {
        super.onCreate()
        AndroidSystem.app = this
        val files = unpacked()
        language = language(files)
        // Foundation does not know what language Android is in: the texts it finds are the right ones.
        File(files, "Texts/$language.strings").copyTo(File(files, "Localizable.strings"), overwrite = true)
        // Foundation keeps its files where these say.
        Os.setenv("HOME", filesDir.path, true)
        Os.setenv("TMPDIR", cacheDir.path, true)
        Core.start(JSONObject()
            .put("system", "Android ${Build.VERSION.RELEASE}")
            .put("resources", files.path)
            .put("support", File(filesDir, "Indium").path)
            .put("downloads", DownloadsProvider.root(this).path)
            .put("certificates", certificates().path)
            .put("language", language))
    }

    /**
     * The user chose another language: the app begins anew, as on an iPhone, because all that was read is in the one before.
     * Downloads go on with it.
     */
    fun beginsAnew(activity: android.app.Activity): Boolean {
        if (language(File(noBackupFilesDir, "resources"), activity.resources) == language) return false
        Core.send("onScreen", "on" to false)
        startActivity(android.content.Intent.makeRestartActivityTask(android.content.ComponentName(this, MainActivity::class.java)))
        Runtime.getRuntime().exit(0)
        return true
    }

    /** Which of the app's languages the user reads best ("zh-TW" gets "zh-Hant"). */
    private fun language(files: File, resources: android.content.res.Resources = this.resources): String {
        val all = File(files, "Texts").list().orEmpty().map { it.removeSuffix(".strings") }
        val user = ULocale.addLikelySubtags(ULocale.forLocale(resources.configuration.locales.getFirstMatch(all.toTypedArray()) ?: return "en"))
        return all.firstOrNull { ULocale.addLikelySubtags(ULocale.forLanguageTag(it)).let { its -> its.language == user.language && its.script == user.script } } ?: "en"
    }

    /** The app's files (app/build.gradle.kts), once for each installed version. */
    private fun unpacked(): File {
        val version = packageManager.getPackageInfo(packageName, 0).lastUpdateTime.toString()
        val folder = File(noBackupFilesDir, "resources")
        val mark = File(folder, ".version")
        if (mark.exists() && mark.readText() == version) return folder
        folder.deleteRecursively()
        fun copy(from: String, to: File) {
            val names = assets.list(from).orEmpty()
            if (names.isEmpty()) {
                to.parentFile!!.mkdirs()
                assets.open(from).use { input -> to.outputStream().use { input.copyTo(it) } }
            } else for (name in names) copy("$from/$name", File(to, name))
        }
        copy("files", folder)
        mark.writeText(version)
        return folder
    }

    /** The certificates the system trusts, for libcurl. Made again when the system was updated. */
    private fun certificates(): File {
        val file = File(noBackupFilesDir, "certificates-${Build.FINGERPRINT.hashCode()}.pem")
        if (file.exists()) return file
        noBackupFilesDir.listFiles { _, name -> name.startsWith("certificates-") }?.forEach { it.delete() }
        val store = KeyStore.getInstance("AndroidCAStore").apply { load(null) }
        val text = StringBuilder()
        for (name in store.aliases()) {
            // Not those somebody installed.
            if (!name.startsWith("system:")) continue
            text.append("-----BEGIN CERTIFICATE-----\n").append(Base64.encodeToString(store.getCertificate(name).encoded, Base64.DEFAULT)).append("-----END CERTIFICATE-----\n")
        }
        val part = File(file.path + ".part")
        part.writeText(text.toString())
        part.renameTo(file)
        return file
    }
}
