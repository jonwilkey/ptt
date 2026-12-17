// buildSrc is a separate build. Without this file its plugins (kotlin-dsl and the Kotlin plugin it
// applies) resolve from the Gradle Plugin Portal, which redirects to Maven Central and gets HTTP 429
// on shared CI runners. Like ../settings.gradle.kts, try Google's Central mirror first (ADR 0026).
pluginManagement {
    repositories {
        maven("https://maven-central.storage-download.googleapis.com/maven2/") {
            name = "MavenCentralMirror"
        }
        // The Portal before Central: Portal-only plugins (kotlin-dsl among them)
        // would otherwise probe Central, and a 429 there fails resolution instead of falling through.
        gradlePluginPortal()
        mavenCentral()
    }
}
