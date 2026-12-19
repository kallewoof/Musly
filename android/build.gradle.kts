buildscript {
    repositories {
        google()
        mavenCentral()
        maven { url = java.net.URI("https://chaquo.com/maven") }
    }
    dependencies {
        classpath("com.android.tools.build:gradle:9.3.1")
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:2.4.20")
        classpath("com.chaquo.python:gradle:17.2.0")
    }
}

allprojects {
    repositories {
        google()
        mavenCentral()
        maven { url = java.net.URI("https://chaquo.com/maven") }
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
// A plugin that pins an older compileSdk than its own androidx dependencies need fails AGP 9's AAR metadata
// check; each builds against the app's compileSdk instead. Registered before the app is evaluated below.
subprojects {
    afterEvaluate {
        val app = rootProject.project(":app").extensions
            .getByType<com.android.build.api.dsl.ApplicationExtension>()
        extensions.findByType<com.android.build.api.dsl.LibraryExtension>()?.let { lib ->
            if ((lib.compileSdk ?: 0) < app.compileSdk!!) lib.compileSdk = app.compileSdk
        }
    }
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
