pluginManagement {
    repositories {
        google {
            content {
                includeGroupByRegex("com\\.android.*")
                includeGroupByRegex("com\\.google.*")
                includeGroupByRegex("androidx.*")
            }
        }
        mavenCentral()
        gradlePluginPortal()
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
        // Maven Central rate-limits CI runners (HTTP 429) on the large Robolectric android-all jars.
        // Google's public Central mirror serves the same artifacts; integrity still comes from the
        // checksums in gradle/verification-metadata.xml. Not exclusive: a 404 falls through to
        // mavenCentral() below.
        maven("https://maven-central.storage-download.googleapis.com/maven2/") {
            name = "MavenCentralMirror"
            content { includeGroup("org.robolectric") }
        }
        mavenCentral()
    }
}

rootProject.name = "ptt"

include(":app")
