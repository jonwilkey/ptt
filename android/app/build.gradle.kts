import com.android.build.api.variant.HostTestBuilder
import org.gradle.api.tasks.testing.logging.TestExceptionFormat

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.kotlin.serialization)
    alias(libs.plugins.ksp)
    alias(libs.plugins.hilt)
    alias(libs.plugins.detekt)
    alias(libs.plugins.ktlint)
}

// version.txt is bumped by release-please; AppVersion (buildSrc) rejects a malformed file.
val appVersion = AppVersion.parse(
    providers.fileContents(rootProject.layout.projectDirectory.file("version.txt")).asText.get()
)

// Firebase settings come from Gradle properties (ptt.firebase.*, e.g. in ~/.gradle/gradle.properties)
// or the environment (PTT_FIREBASE_*). All empty when absent, and the app then skips Firebase.
fun firebaseSetting(name: String): String = providers.gradleProperty("ptt.firebase.$name")
    .orElse(providers.environmentVariable("PTT_FIREBASE_${name.uppercase().replace('-', '_')}"))
    .getOrElse("")
    .trim()

// Release signing comes from the environment, never the repo (docs/operations.md, "Publishing an APK"). With none
// of the variables set the release build stays unsigned, which is what CI's release check builds. A partial set
// fails the build: a half-configured release must not quietly produce an unsigned APK.
val signingVariables = listOf(
    "PTT_RELEASE_KEYSTORE_FILE",
    "PTT_RELEASE_KEYSTORE_PASSWORD",
    "PTT_RELEASE_KEY_ALIAS"
)
fun signingEnv(name: String): String? = providers.environmentVariable(name).orNull?.takeIf { it.isNotEmpty() }
val releaseSigningConfigured = signingVariables.all { signingEnv(it) != null }
if (!releaseSigningConfigured && (signingVariables + "PTT_RELEASE_KEY_PASSWORD").any { signingEnv(it) != null }) {
    throw GradleException(
        "Release signing needs all of ${signingVariables.joinToString()} (PTT_RELEASE_KEY_PASSWORD is optional)"
    )
}

android {
    namespace = "com.example.ptt"
    compileSdk = 37
    compileSdkMinor = 2

    defaultConfig {
        applicationId = "com.example.ptt"
        minSdk = 29
        targetSdk = 37
        // Android requires a positive versionCode; 0.0.0 (before the first release) maps to 1.
        versionCode = maxOf(appVersion.code, 1)
        versionName = appVersion.name

        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"

        for ((field, key) in mapOf(
            "FIREBASE_PROJECT_ID" to "project-id",
            "FIREBASE_APP_ID" to "app-id",
            "FIREBASE_API_KEY" to "api-key",
            "FIREBASE_SENDER_ID" to "sender-id"
        )) {
            buildConfigField("String", field, "\"${firebaseSetting(key)}\"")
        }
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    signingConfigs {
        if (releaseSigningConfigured) {
            create("release") {
                storeFile = file(signingEnv("PTT_RELEASE_KEYSTORE_FILE")!!)
                storePassword = signingEnv("PTT_RELEASE_KEYSTORE_PASSWORD")
                keyAlias = signingEnv("PTT_RELEASE_KEY_ALIAS")
                // A PKCS12 keystore uses one password for both.
                keyPassword = signingEnv("PTT_RELEASE_KEY_PASSWORD") ?: signingEnv("PTT_RELEASE_KEYSTORE_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("release")
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_21
        targetCompatibility = JavaVersion.VERSION_21
    }

    lint {
        abortOnError = true
        warningsAsErrors = true
        checkDependencies = true
        lintConfig = file("lint.xml")
    }

    testOptions {
        unitTests {
            isIncludeAndroidResources = true
        }
    }
}

// AGP builds unit tests for the debug variant only; the release run proves the debug-only impairment is absent.
androidComponents {
    beforeVariants(selector().withBuildType("release")) { variant ->
        variant.hostTests[HostTestBuilder.UNIT_TEST_TYPE]?.enable = true
    }
}

kotlin {
    jvmToolchain(21)
    compilerOptions {
        allWarningsAsErrors.set(true)
    }
}

// Room writes its schema JSON here (checked in), so migrations can be reviewed and tested.
ksp {
    arg("room.schemaLocation", "$projectDir/schemas")
}

ktlint {
    version.set(libs.versions.ktlint.get())
    android.set(true)
}

detekt {
    config.setFrom(rootProject.file("config/detekt/detekt.yml"))
    buildUponDefaultConfig = true
    source.setFrom("src/main/kotlin", "src/test/kotlin")
}

// Robolectric's android-all jar, resolved by Gradle so it is locked and checksum-verified.
val robolectricAndroidAll = configurations.create("robolectricAndroidAll") {
    isCanBeConsumed = false
    isCanBeResolved = true
}

// The same module at other API levels needs its own configurations: one configuration would pick only the
// highest version.
val robolectricAndroidAll33 = configurations.create("robolectricAndroidAll33") {
    isCanBeConsumed = false
    isCanBeResolved = true
}
val robolectricAndroidAll34 = configurations.create("robolectricAndroidAll34") {
    isCanBeConsumed = false
    isCanBeResolved = true
}

val robolectricDepsDir = layout.buildDirectory.dir("robolectric-deps")

val syncRobolectricDeps = tasks.register<Sync>("syncRobolectricDeps") {
    from(robolectricAndroidAll, robolectricAndroidAll33, robolectricAndroidAll34)
    into(robolectricDepsDir)
}

// Cross-language protocol vectors, generated by the Go server module (see testdata/README.md).
val protocolVectors = rootProject.layout.projectDirectory.file("../testdata/protocol-vectors.json")

// The network security configs, parsed by NetworkSecurityConfigTest.
val networkSecurityConfigs = layout.projectDirectory.files(
    "src/main/res/xml/network_security_config.xml",
    "src/debug/res/xml/network_security_config.xml"
)

tasks.withType<Test>().configureEach {
    dependsOn(syncRobolectricDeps)
    // A changed Robolectric jar, or changed vectors, must rerun the tests.
    inputs.files(syncRobolectricDeps).withPropertyName("robolectricDeps")
    inputs.file(protocolVectors).withPropertyName("protocolVectors")
    systemProperty("ptt.protocolVectors", protocolVectors.asFile.path)
    inputs.files(networkSecurityConfigs).withPropertyName("networkSecurityConfigs")
    systemProperty("ptt.appSrcDir", layout.projectDirectory.dir("src").asFile.path)
    // Offline: Robolectric reads the jar from this directory instead of downloading it itself.
    systemProperty("robolectric.offline", "true")
    systemProperty("robolectric.dependency.dir", robolectricDepsDir.get().asFile.path)
    // Robolectric's sandbox (API 36+) reaches into java.base internals (FileDescriptor).
    jvmArgs(
        "--add-opens=java.base/jdk.internal.access=ALL-UNNAMED",
        "--add-exports=java.base/jdk.internal.access=ALL-UNNAMED"
    )
    testLogging {
        events("failed")
        exceptionFormat = TestExceptionFormat.FULL
    }
}

dependencies {
    implementation(platform(libs.androidx.compose.bom))
    implementation(libs.androidx.compose.ui)
    implementation(libs.androidx.compose.ui.tooling.preview)
    implementation(libs.androidx.compose.material3)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.glance.appwidget)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.hilt.navigation.compose)
    implementation(libs.hilt.android)
    ksp(libs.hilt.compiler)
    implementation(libs.kotlinx.serialization.json)
    implementation(libs.kotlinx.coroutines.core)
    implementation(libs.okhttp)
    implementation(libs.androidx.room.runtime)
    implementation(libs.androidx.room.ktx)
    ksp(libs.androidx.room.compiler)
    implementation(libs.androidx.datastore.preferences)
    implementation(libs.androidx.work.runtime.ktx)
    implementation(libs.androidx.hilt.work)
    ksp(libs.androidx.hilt.compiler)
    implementation(libs.tink.android)
    // Renders the add-device enrollment QR (core only: no Android or camera code).
    implementation(libs.zxing.core)
    // Google code scanner: no camera permission; the scanner UI is delivered by Play services.
    implementation(libs.play.services.code.scanner)
    // See gradle/libs.versions.toml: keeps dependency locking consistent with AGP's second resolution.
    runtimeOnly(libs.kotlin.stdlib.common)
    implementation(platform(libs.firebase.bom))
    implementation(libs.firebase.messaging)

    debugImplementation(libs.androidx.compose.ui.tooling)

    testImplementation(libs.junit)
    testImplementation(libs.androidx.glance.appwidget.testing)
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.okhttp.mockwebserver)
    testImplementation(libs.androidx.work.testing)
    testImplementation(libs.robolectric)
    robolectricAndroidAll(libs.robolectric.android.all.api36)
    robolectricAndroidAll33(libs.robolectric.android.all.api33)
    robolectricAndroidAll34(libs.robolectric.android.all.api34)
    testImplementation(libs.androidx.test.ext.junit)
    testImplementation(platform(libs.androidx.compose.bom))
    testImplementation(libs.androidx.compose.ui.test.junit4)
}
