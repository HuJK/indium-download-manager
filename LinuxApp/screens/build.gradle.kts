// The libraries the screens (Desktop/App) are made of, for Linux: gradle libraries -Pcpu=x64|arm64 -Pout=FOLDER. They are compiled by
// ../scripts/screens.sh, with a Kotlin that is there already.
plugins { `jvm-ecosystem` }

repositories {
    mavenCentral()
    google()
}

val screens = configurations.create("screens") {
    attributes {
        attribute(Attribute.of("org.jetbrains.kotlin.platform.type", String::class.java), "jvm")
        attribute(Usage.USAGE_ATTRIBUTE, objects.named(Usage::class.java, Usage.JAVA_RUNTIME))
        attribute(Category.CATEGORY_ATTRIBUTE, objects.named(Category::class.java, Category.LIBRARY))
        attribute(TargetJvmVersion.TARGET_JVM_VERSION_ATTRIBUTE, 21)
        attribute(TargetJvmEnvironment.TARGET_JVM_ENVIRONMENT_ATTRIBUTE, objects.named(TargetJvmEnvironment::class.java, TargetJvmEnvironment.STANDARD_JVM))
    }
}

dependencies {
    screens("dev.nucleusframework:compose-macos-ui:1.1.0")
    // Its windows. (It asks for 2.5.2: ../../Desktop/App/build.gradle.kts.)
    screens("dev.nucleusframework:nucleus.decorated-window-tao:2.5.18")
    screens("dev.nucleusframework:nucleus.nucleus-application:2.5.18")
    screens("org.jetbrains.compose.desktop:desktop-jvm-linux-${providers.gradleProperty("cpu").get()}:1.12.0")
    screens("org.jetbrains.kotlinx:kotlinx-serialization-json:1.11.0")
}

tasks.register("names") {
    doLast {
        screens.incoming.resolutionResult.allComponents.forEach { println("NAME " + it.id) }
        screens.incoming.resolutionResult.allDependencies.filterIsInstance<UnresolvedDependencyResult>().forEach { println("MISSING " + it.requested) }
    }
}
/// By group, too: two of them have a runtime-desktop-1.12.0.jar.
tasks.register("libraries") {
    doLast {
        val all = screens.incoming.artifacts.artifacts // (Before the old ones go: this fails without the network.)
        val out = file(providers.gradleProperty("out").get()).apply { deleteRecursively(); mkdirs() }
        for (library in all) {
            val id = library.id.componentIdentifier as ModuleComponentIdentifier
            library.file.copyTo(out.resolve("${id.group}.${id.module}-${id.version}.jar"))
        }
    }
}
