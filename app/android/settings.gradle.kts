pluginManagement {
    val localProps = file("local.properties")
    val flutterSdkPath: String? = if (localProps.exists()) {
        val properties = java.util.Properties()
        java.io.FileInputStream(localProps).use { properties.load(it) }
        properties.getProperty("flutter.sdk")
    } else {
        null
    }

    if (flutterSdkPath != null) {
        includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")
    }

    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    versionCatalogs {
        create("libs") {
            from(files("../../native/gradle/libs.versions.toml"))
        }
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "9.1.1" apply false
    id("com.android.library") version "9.1.1" apply false
    id("org.jetbrains.kotlin.android") version "2.4.0" apply false
}

include(":app")

// Módulos nativos integrados para o SenzuTerm
include(":emulatorview")
project(":emulatorview").projectDir = file("../../native/emulatorview")

include(":libtermexec")
project(":libtermexec").projectDir = file("../../native/libtermexec")

include(":garden-common")
project(":garden-common").projectDir = file("../../native/garden-common")




