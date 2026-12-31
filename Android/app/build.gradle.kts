import groovy.json.JsonSlurper

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

val repository = rootDir.parentFile
/// Where scripts/build-library.sh puts libIndium.so.
val libraries = providers.environmentVariable("INDIUM_HOME").get() + "/build/app/jniLibs"

/// The app's own files, as the core looks for them in a bundle: texts by language, scripts, plug-ins, licences. The app
/// unpacks them (IndiumApplication.kt).
abstract class AppFiles : DefaultTask() {
    @get:InputFile abstract val texts: RegularFileProperty
    @get:InputFiles abstract val copied: ConfigurableFileCollection
    @get:Input abstract val places: MapProperty<String, String>
    @get:Input abstract val version: Property<String>
    @get:OutputDirectory abstract val out: DirectoryProperty

    @TaskAction
    fun make() {
        val files = out.get().asFile.resolve("files")
        files.deleteRecursively()
        for ((from, to) in places.get()) File(from).copyRecursively(files.resolve(to), overwrite = true)

        val quote = { text: String -> "\"" + text.replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", "\\n") + "\"" }
        val tables = sortedMapOf<String, StringBuilder>()
        @Suppress("UNCHECKED_CAST")
        for ((key, entry) in (JsonSlurper().parse(texts.get().asFile) as Map<String, Map<String, Map<String, Any?>>>).getValue("strings")) {
            for ((language, value) in (entry["localizations"] as Map<String, Map<String, Any?>>?).orEmpty()) {
                // Off Apple's systems there are no plural forms (LocalText.fill): the general one is used.
                val plural = (value["variations"] as Map<String, Map<String, Map<String, Any?>>>?)?.get("plural")?.get("other")
                val text = ((value["stringUnit"] ?: plural?.get("stringUnit")) as Map<String, String>?)?.get("value") ?: continue
                tables.getOrPut(language) { StringBuilder() }.append(quote(key)).append(" = ").append(quote(text)).append(";\n")
            }
        }
        for ((language, table) in tables) files.resolve("Texts").apply { mkdirs() }.resolve("$language.strings").writeText(table.toString())
        files.resolve("Info.plist").writeText(
            """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>CFBundleDisplayName</key><string>Indium</string>
            <key>CFBundleShortVersionString</key><string>${version.get()}</string>
            </dict></plist>
            """.trimIndent())
    }
}

android {
    namespace = "org.hujk.indium"
    compileSdk { version = release(37) { minorApiLevel = 2 } }
    buildToolsVersion = "36.0.0"
    ndkVersion = "30.0.16248370"

    defaultConfig {
        // Not decided yet: the name, and the oldest version.
        applicationId = "org.hujk.indium"
        minSdk = 29
        targetSdk = 36
        // The same app as the others: their number says what plug-ins can count on.
        val project = file("$rootDir/../project.yml").readText()
        fun number(name: String) = Regex("""^\s*$name: "?([0-9.]+)"?""", RegexOption.MULTILINE).find(project)!!.groupValues[1]
        versionCode = number("CURRENT_PROJECT_VERSION").toInt()
        versionName = number("MARKETING_VERSION")
        // What the Linux environment is made for (scripts/build-library.sh).
        ndk { abiFilters += "arm64-v8a" }
    }
    buildTypes {
        release {
            isMinifyEnabled = true
            // The same package from a git checkout and from a copy of the sources.
            vcsInfo { include = false }
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "rules.pro")
        }
    }
    buildFeatures { buildConfig = true }
    // As Compose-HIG is built.
    compileOptions { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
    sourceSets["main"].jniLibs.srcDir(libraries)
}

val appFiles = tasks.register<AppFiles>("appFiles") {
    val app = "$repository/App"
    val shared = "$repository/Packages"
    texts = file("$repository/Translations/App/Localizable.xcstrings")
    places = mapOf(
        "$shared/DMKit/Sources/DMRuntime/JS" to "JS",
        "$shared/DMApp/Sources/DMApp/Core/Browser/MediaSourceScript.js" to "MediaSourceScript.js",
        "$shared/DMApp/Sources/DMApp/Core/Browser/FullscreenScript.js" to "FullscreenScript.js",
        "$app/BuiltinPlugins" to "BuiltinPlugins",
        "$app/PreinstalledPlugins" to "PreinstalledPlugins",
        "$app/Licenses" to "Licenses",
        "$projectDir/licenses" to "Licenses",
        "$projectDir/src/main/web" to "Web",
    )
    copied.from(places.map { it.keys })
    version = android.defaultConfig.versionName
}

androidComponents.onVariants { it.sources.assets?.addGeneratedSourceDirectory(appFiles, AppFiles::out) }

dependencies {
    // The iPhone's look (ui/Kit.kt).
    implementation("zone.ien.hig:hig:27.3.0")
    implementation("androidx.activity:activity-compose:1.13.1")
    implementation("androidx.webkit:webkit:1.18.0")
    // The player (FilmPlayer.kt).
    for (part in listOf("exoplayer", "exoplayer-hls", "session", "ui")) implementation("androidx.media3:media3-$part:1.11.2")
}
