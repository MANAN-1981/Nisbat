allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

subprojects {
    plugins.withId("com.android.library") {
        val fallbackNamespaces = mapOf(
            "flutter_windowmanager" to "io.adaptant.labs.flutter_windowmanager",
            "qr_code_scanner" to "net.touchcapture.qr.flutterqr",
        )

        val fallbackNamespace = fallbackNamespaces[name] ?: return@withId
        val androidExt = extensions.findByName("android") ?: return@withId

        val currentNamespace = runCatching {
            androidExt.javaClass.getMethod("getNamespace").invoke(androidExt) as? String
        }.getOrNull()

        if (currentNamespace.isNullOrBlank()) {
            runCatching {
                androidExt.javaClass
                    .getMethod("setNamespace", String::class.java)
                    .invoke(androidExt, fallbackNamespace)
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
