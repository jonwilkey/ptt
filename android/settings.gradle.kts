pluginManagement {
    repositories {
        google {
            content {
                includeGroupByRegex("com\\.android.*")
                includeGroupByRegex("com\\.google.*")
                includeGroupByRegex("androidx.*")
            }
        }
        // See dependencyResolutionManagement below: Central's artifacts (plugin markers included)
        // come from Google's mirror first.
        maven("https://maven-central.storage-download.googleapis.com/maven2/") {
            name = "MavenCentralMirror"
        }
        // The Portal before Central: a plugin hosted only on the Portal would otherwise probe
        // Central, and a 429 there fails resolution (Gradle then disables the repository for the
        // build) instead of falling through as a 404 does.
        gradlePluginPortal()
        mavenCentral()
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google {
            content {
                includeGroupByRegex("com\\.android.*")
                includeGroupByRegex("com\\.google.*")
                includeGroupByRegex("androidx.*")
            }
        }
        // Maven Central rate-limits shared CI runner IPs (HTTP 429), so every group not served by
        // google() above is fetched from Google's public Central mirror first (ADR 0026). It holds
        // the same artifacts; integrity still comes from the checksums in
        // gradle/verification-metadata.xml. Not exclusive: a 404 falls through to mavenCentral().
        maven("https://maven-central.storage-download.googleapis.com/maven2/") {
            name = "MavenCentralMirror"
        }
        mavenCentral()
    }
}

rootProject.name = "ptt"

include(":app")
