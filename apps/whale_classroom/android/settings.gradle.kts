// settings.gradle.kts locates Flutter and resolves the Android build plugins. A
// developer may supply a Google Maven mirror when the default repository is
// unreachable; other dependencies keep their normal repositories and versions.
pluginManagement {
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val flutterSdkPath = properties.getProperty("flutter.sdk")
            require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
            flutterSdkPath
        }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        // The build environment can supply a reachable mirror for Google artifacts.
        val mirror = System.getenv("CLASSROOM_GOOGLE_MAVEN")
        if (mirror == null) {
            google()
        } else {
            maven(url = uri(mirror)) {
                content {
                    includeGroupByRegex("com\\.android(\\..*)?")
                    includeGroupByRegex("androidx(\\..*)?")
                    includeGroupByRegex("com\\.google\\.(android|testing)(\\..*)?")
                }
            }
        }
        mavenCentral()
        gradlePluginPortal()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "9.0.1" apply false
    id("org.jetbrains.kotlin.android") version "2.3.20" apply false
}

include(":app")
