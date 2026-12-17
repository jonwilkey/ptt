plugins {
    `kotlin-dsl`
}

repositories {
    // Google's Central mirror first, as in settings.gradle.kts (ADR 0026).
    maven("https://maven-central.storage-download.googleapis.com/maven2/") {
        name = "MavenCentralMirror"
    }
    mavenCentral()
}

dependencies {
    testImplementation("junit:junit:4.13.2")
}

dependencyLocking {
    lockAllConfigurations()
}
