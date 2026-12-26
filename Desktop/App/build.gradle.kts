import groovy.json.JsonSlurper
import org.gradle.api.artifacts.component.ModuleComponentIdentifier

// The screens of Windows and Linux. The program itself is ../Core, which starts Java for these.
plugins {
    kotlin("jvm") version "2.4.10"
    kotlin("plugin.serialization") version "2.4.10"
    id("org.jetbrains.kotlin.plugin.compose") version "2.4.10"
    id("org.jetbrains.compose") version "1.12.0"
}

version = "0.1"
val repository: File = rootDir.parentFile.parentFile

kotlin { jvmToolchain(25) }

dependencies {
    implementation(compose.desktop.currentOs)
    // The Mac's look. What is wrong in it is mended in a fork of ours (README.md).
    implementation("dev.nucleusframework:compose-macos-ui:1.1.0")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.11.0")
    // Compose has it with it: ui/EscapeKey.kt.
    implementation("androidx.navigationevent:navigationevent-compose:1.1.1")
}

/// The app's own files, as the core looks for them (`DesktopPlatform.Places`): texts by language, scripts, plug-ins, licences.
abstract class AppFiles : DefaultTask() {
    @get:InputFile abstract val texts: RegularFileProperty
    @get:InputFiles abstract val copied: ConfigurableFileCollection
    @get:Input abstract val places: MapProperty<String, String>
    @get:Input abstract val version: Property<String>
    @get:OutputDirectory abstract val out: DirectoryProperty

    @TaskAction
    fun make() {
        val files = out.get().asFile
        files.deleteRecursively()
        for ((from, to) in places.get()) File(from).copyRecursively(files.resolve(to), overwrite = true)

        val quote = { text: String -> "\"" + text.replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", "\\n") + "\"" }
        val tables = sortedMapOf<String, StringBuilder>("en" to StringBuilder())
        @Suppress("UNCHECKED_CAST")
        for ((key, entry) in (JsonSlurper().parse(texts.get().asFile) as Map<String, Map<String, Map<String, Any?>>>).getValue("strings")) {
            for ((language, value) in (entry["localizations"] as Map<String, Map<String, Any?>>?).orEmpty()) {
                // Off Apple's systems there are no plural forms (LocalText.fill): the general one is used.
                val plural = (value["variations"] as Map<String, Map<String, Map<String, Any?>>>?)?.get("plural")?.get("other")
                val text = ((value["stringUnit"] ?: plural?.get("stringUnit")) as Map<String, String>?)?.get("value") ?: continue
                tables.getOrPut(language) { StringBuilder() }.append(quote(key)).append(" = ").append(quote(text)).append(";\n")
            }
        }
        val about = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
            <key>CFBundleDisplayName</key><string>Indium</string>
            <key>CFBundleShortVersionString</key><string>${version.get()}</string>
            </dict></plist>
            """.trimIndent()
        for ((language, table) in tables) {
            val folder = files.resolve("Languages/$language").apply { mkdirs() }
            folder.resolve("Localizable.strings").writeText(table.toString())
            folder.resolve("Info.plist").writeText(about)
        }
    }
}

val appFiles = tasks.register<AppFiles>("appFiles") {
    val app = "$repository/App"
    val shared = "$repository/Packages"
    texts = file("$repository/Translations/App/Localizable.xcstrings")
    places = mapOf(
        "$app/BuiltinPlugins" to "BuiltinPlugins",
        "$app/PreinstalledPlugins" to "PreinstalledPlugins",
        "$app/Licenses" to "Licenses",
        "$projectDir/licenses" to "Licenses",
    )
    copied.from(places.map { it.keys })
    version = project.version.toString()
    out = layout.buildDirectory.dir("app/files")
}

/// The screens and all they use. Two of the libraries' files have the same name: each gets its group's before it.
abstract class Libraries : DefaultTask() {
    @get:InputFiles abstract val files: ConfigurableFileCollection
    @get:Input abstract val names: MapProperty<String, String>
    @get:OutputDirectory abstract val out: DirectoryProperty

    @TaskAction
    fun make() {
        val folder = out.get().asFile
        folder.deleteRecursively()
        folder.mkdirs()
        for (file in files) if (file.extension == "jar") file.copyTo(folder.resolve(names.get()[file.path] ?: file.name))
    }
}

/// All that ../Core needs of this: build/app/lib and build/app/files.
val libraries = tasks.register<Libraries>("libraries") {
    files.from(tasks.jar, configurations.runtimeClasspath)
    names = configurations.runtimeClasspath.flatMap { it.incoming.artifacts.resolvedArtifacts }.map { all ->
        all.mapNotNull { found -> (found.id.componentIdentifier as? ModuleComponentIdentifier)?.let { found.file.path to "${it.group}.${found.file.name}" } }.toMap()
    }
    out = layout.buildDirectory.dir("app/lib")
}
tasks.register("app") { dependsOn(appFiles, libraries) }

/// The same with the tests: Stage.kt shows the program's screens where there is no desktop (Windows/scripts/stage.ps1).
val testJar = tasks.register<Jar>("testJar") {
    archiveClassifier = "test"
    from(sourceSets.test.get().output)
}
tasks.register<Sync>("stage") {
    from(libraries, testJar)
    into(layout.buildDirectory.dir("stage"))
}

/// Pictures of the screens with made-up contents, without the program: gradle pictures, in build/pictures.
tasks.register<JavaExec>("pictures") {
    classpath = sourceSets.test.get().runtimeClasspath
    mainClass = "org.hujk.indium.PicturesKt"
    args(layout.buildDirectory.dir("pictures").get().asFile.path, providers.gradleProperty("texts").getOrElse(""))
    jvmArgs("-Djava.awt.headless=true", "--enable-native-access=ALL-UNNAMED")
}
