import java.util.Properties
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.kotlin.serialization)
    alias(libs.plugins.detekt)
}

// Read signing creds from local.properties first, then env vars (CI).
val signingProps = Properties().apply {
    val f = rootProject.file("local.properties")
    if (f.exists()) f.inputStream().use { load(it) }
}
fun signingCred(key: String): String? =
    signingProps.getProperty(key)?.takeIf { it.isNotBlank() }
        ?: System.getenv(key)?.takeIf { it.isNotBlank() }

android {
    namespace = "com.openclaw.ghostcrab"
    // 37.1: Compose UI 1.13 (compose-bom 2026.11.01) and CameraX 1.7 require compiling
    // against API 37.1. Compile-time only; targetSdk and minSdk are unchanged.
    compileSdk {
        version = release(37) {
            minorApiLevel = 1
        }
    }

    val gitSha: String = try {
        providers.exec { commandLine("git", "rev-parse", "--short", "HEAD") }
            .standardOutput.asText.get().trim()
    } catch (_: Exception) { "unknown" }

    defaultConfig {
        applicationId = "com.openclaw.ghostcrab"
        minSdk = 26
        targetSdk = 36
        versionCode = 2
        versionName = "0.2.0"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        // AI recommendations: OpenClaw has no recommendation API (ADR-0007). Hidden until a chat.send-based
        // design (or a gateway skill) gets its own ADR; the Dashboard action and the nav route stay gated on it.
        buildConfigField("Boolean", "AI_PRO_ENABLED", "false")
        // Git SHA baked in at build time — exposed on the About screen.
        buildConfigField("String", "GIT_SHA", "\"$gitSha\"")
        // Skill install foundation — dark in release until we ship it.
        buildConfigField("Boolean", "SKILLS_INSTALL_ENABLED", "false")
    }

    signingConfigs {
        create("release") {
            val keystorePath = signingCred("KEYSTORE_PATH")
            if (keystorePath != null) {
                storeFile = file(keystorePath)
                storePassword = signingCred("KEYSTORE_PASSWORD")
                keyAlias = signingCred("KEY_ALIAS")
                keyPassword = signingCred("KEY_PASSWORD") ?: signingCred("KEYSTORE_PASSWORD")
            }
        }
    }

    buildTypes {
        debug {
            applicationIdSuffix = ".debug"
            buildConfigField("Boolean", "DEBUG_BUILD", "true")
            buildConfigField("Boolean", "SKILLS_INSTALL_ENABLED", "true")
        }
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
            signingConfig = if (signingCred("KEYSTORE_PATH") != null) {
                signingConfigs.getByName("release")
            } else {
                null
            }
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    testOptions {
        unitTests.all {
            it.useJUnitPlatform()
            it.jvmArgs("-Xmx1g")
            // Use a unique binary results path per invocation to avoid Windows file-lock issues.
            // The old directories accumulate in TEMP but are small; clean them manually as needed.
            it.binaryResultsDirectory.set(
                file("${System.getProperty("java.io.tmpdir")}/ghostcrab-test-results-${System.nanoTime()}")
            )
        }
    }
    // Frames captured from the real gateway (ADR-0007). One copy, shared with the iOS tests
    // (ios/project.yml) and the mock gateway's conformance tests. On the classpath as /2026.10.3/<name>.json.
    sourceSets {
        getByName("test") {
            resources.srcDir(rootProject.file("fixtures/gateway-protocol"))
        }
    }
    buildToolsVersion = "36.0.0"
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

// Convenience: print the AAB path after a successful bundle task
tasks.whenTaskAdded {
    if (name == "bundleRelease") {
        doLast {
            val aab = file("$buildDir/outputs/bundle/release/app-release.aab")
            if (aab.exists()) println("AAB: ${aab.absolutePath}")
        }
    }
}

// Force minimum safe versions for vulnerable transitive dependencies.
// None of these are direct dependencies; all are pulled in by Ktor, MLKit, or build tooling.
// Reviewed against Dependabot alerts 2026-08-21. Revisit when bumping major deps.
configurations.all {
    resolutionStrategy.eachDependency {
        when {
            // alerts through 4.1.135: request smuggling, HTTP/2 DoS, SslHandler crash,
            // netty-codec/-http/-http2 advisories fixed in 4.1.136 (2026-07 wave);
            // GHSA-8c42-7qj2-3j46 (netty-codec-http <= 4.1.136.Final) fixed in 4.1.137.
            // Reached only through AGP's Unified Test Platform harness
            // (com.android.tools.utp:* -> io.grpc:grpc-netty). Host-side test tooling,
            // never packaged into the APK. This pin is what sets the resolved version,
            // so it must lead the advisory, not trail it.
            requested.group == "io.netty" ->
                useVersion("4.1.137.Final")
            // bcprov/bcpkix/bcutil < 1.85: CVE-2026-8763 Name Constraints bypass via a
            // trailing dot in rfc822Name/URI (critical, alert 66) and GHSA-qp49-qgx5-5m26,
            // a lazy ASN.1 sequence resetting the nesting-depth guard (high, alert 67).
            // Earlier waves were timing channel, LDAP injection, broken crypto.
            // Never an APK dependency: AGP drags Bouncy Castle in for host-side APK v1
            // signing via com.android.tools.build:apkzlib / :builder and
            // com.android.tools:sdk-common, all of which request 1.79.
            // Pin the whole -jdk18on family together -- bcpkix 1.85 needs bcutil 1.85.
            // This pin is what sets the resolved version, so it must lead the advisory,
            // not trail it: the stale 1.84 pin is what kept alerts 66/67 open.
            requested.group == "org.bouncycastle" && requested.name.endsWith("-jdk18on") ->
                useVersion("1.85")
            // guava <= 33.7.1 (-jre flavour): GHSA-xxph-c9ww-hj94, uncontrolled memory
            // allocation when deserializing CompactHashMap/CompactHashSet/MapMakerInternalMap
            // (high, alert 89). The app's own Guava is 33.7.2-android from the version
            // catalog; this rule only catches the 33.4.0-jre that AGP 9.4.1's lint and
            // test tooling (com.android.tools.lint:*, com.android.tools:common, jimfs,
            // protobuf-java-util) request into lintClassPath and the UTP configurations.
            // Host-side only, never packaged into the APK. The root build.gradle.kts
            // carries the same floor for the plugin classpath, which this block cannot
            // reach. This pin sets the resolved version, so it must lead the advisory.
            requested.group == "com.google.guava" && requested.name == "guava" &&
                requested.version?.endsWith("-jre") == true ->
                useVersion("33.7.2-jre")
            // jose4j < 0.9.6: DoS via compressed JWE
            requested.group == "org.bitbucket.b_c" && requested.name == "jose4j" ->
                useVersion("0.9.6")
            // jdom2 < 2.0.6.1: XXE injection
            requested.group == "org.jdom" && requested.name == "jdom2" ->
                useVersion("2.0.6.1")
            // commons-lang3 < 3.18.0: uncontrolled recursion
            requested.group == "org.apache.commons" && requested.name == "commons-lang3" ->
                useVersion("3.18.0")
            // httpclient < 4.5.13: XSS
            requested.group == "org.apache.httpcomponents" && requested.name == "httpclient" ->
                useVersion("4.5.13")
        }
    }
}

detekt {
    config.setFrom(rootProject.file("config/detekt.yml"))
    buildUponDefaultConfig = true
    baseline = rootProject.file("config/detekt-baseline.xml")
}

tasks.withType<io.gitlab.arturbosch.detekt.Detekt>().configureEach {
    baseline.set(rootProject.file("config/detekt-baseline.xml"))
}
tasks.withType<io.gitlab.arturbosch.detekt.DetektCreateBaselineTask>().configureEach {
    baseline.set(rootProject.file("config/detekt-baseline.xml"))
}

dependencies {
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.lifecycle.viewmodel.ktx)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(libs.androidx.activity.compose)
    implementation(platform(libs.compose.bom))
    implementation(libs.compose.ui)
    implementation(libs.compose.ui.graphics)
    implementation(libs.compose.ui.tooling.preview)
    implementation(libs.compose.material3)
    implementation(libs.compose.material.icons.extended)
    implementation(libs.navigation.compose)
    implementation(libs.splashscreen)

    // Ktor
    implementation(libs.ktor.client.core)
    implementation(libs.ktor.client.okhttp)
    implementation(libs.ktor.client.content.negotiation)
    implementation(libs.ktor.client.logging)
    implementation(libs.ktor.serialization.kotlinx.json)
    implementation(libs.ktor.client.websockets)

    // Koin
    implementation(libs.koin.android)
    implementation(libs.koin.androidx.compose)

    // DataStore + Security
    implementation(libs.datastore.preferences)
    implementation(libs.androidx.security.crypto)
    // Ed25519 device identity (ADR-0007). Same version security-crypto already pulls in.
    implementation(libs.tink.android)

    // Serialization
    implementation(libs.kotlinx.serialization.json)

    // Coroutines
    implementation(libs.kotlinx.coroutines.android)

    // Coil
    implementation(libs.coil.compose)

    // Google Fonts (Inter, JetBrains Mono)
    implementation(libs.compose.ui.text.google.fonts)

    // CameraX
    implementation(libs.camerax.camera2)
    implementation(libs.camerax.lifecycle)
    implementation(libs.camerax.view)
    // CameraX 1.6 dropped the transitive Guava ListenableFuture; restore it.
    implementation(libs.guava)

    // ML Kit QR decode (on-device, no network call)
    implementation(libs.mlkit.barcode.scanning)

    debugImplementation(libs.compose.ui.tooling)
    debugImplementation(libs.compose.ui.test.manifest)
    debugImplementation(libs.leakcanary.android)

    testImplementation(libs.junit.jupiter)
    testRuntimeOnly(libs.junit.jupiter.engine)
    testRuntimeOnly(libs.junit.platform.launcher)
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.turbine)
    testImplementation(libs.mockk)
    testImplementation(libs.ktor.client.mock)
    testImplementation(libs.koin.test)

    androidTestImplementation(libs.androidx.test.ext.junit)
    androidTestImplementation(libs.androidx.espresso.core)
    androidTestImplementation(platform(libs.compose.bom))
    androidTestImplementation(libs.compose.ui.test.junit4)
}
