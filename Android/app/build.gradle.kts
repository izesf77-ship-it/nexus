import java.util.Properties

plugins {
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.android.application)
    id("skip-build-plugin")
}

// ABIs packaged into this APK.
//
// Skip Fuse builds and links one Android ABI per Swift pass. The Rust C ABI
// (libnexus_crypto.so) is linked with -L, and lld takes the first matching
// library in the search path without checking its ELF machine, so a single
// Swift pass cannot link both ABIs. The release workflow therefore runs two
// passes - SKIP_EXPORT_ARCHS=aarch64 and SKIP_EXPORT_ARCHS=x86_64 - and copies
// the matching Rust .so into Android/link-libs before each one. Deriving
// abiFilters from SKIP_EXPORT_ARCHS keeps each APK ABI-pure; the workflow then
// merges the x86_64 native libraries into the arm64 APK (or publishes the two
// labeled APKs if that is not possible). Without the env var, both release
// ABIs are selected (which requires a single-ABI Rust link staging per pass;
// use scripts/build-android-rust.sh + the workflow for real builds).
val skipArchAbis: List<String> = System.getenv("SKIP_EXPORT_ARCHS").orEmpty()
    .split(",")
    .map { it.trim() }
    .filter { it.isNotEmpty() }
    .flatMap { arch ->
        when (arch) {
            "aarch64" -> listOf("arm64-v8a")
            "x86_64" -> listOf("x86_64")
            "armv7" -> listOf("armeabi-v7a")
            "all" -> listOf("arm64-v8a", "x86_64", "armeabi-v7a")
            else -> emptyList()
        }
    }
    .distinct()
val nexusAbis: List<String> = (findProperty("nexusAbis") as String?)
    ?.split(",")
    ?.map { it.trim() }
    ?.filter { it.isNotEmpty() }
    ?: skipArchAbis.ifEmpty { listOf("arm64-v8a", "x86_64") }

skip {
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.fromTarget(libs.versions.jvm.get().toString())
    }
}

android {
    namespace = group as String
    // Skip's current SkipUI/SkipModel AARs are built against Android API 37.1.
    // `compileSdk = 37` alone is 37.0; AGP 9 takes the minor API level from
    // this block, which is what checkReleaseAarMetadata validates.
    compileSdk {
        version = release(37) {
            minorApiLevel = 1
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.toVersion(libs.versions.jvm.get())
        targetCompatibility = JavaVersion.toVersion(libs.versions.jvm.get())
    }
    packaging {
        jniLibs {
            keepDebugSymbols.add("**/*.so")
            pickFirsts.add("**/*.so")
            // Skip Fuse ships ~200 MB of uncompressed Swift runtime .so files.
            // Compressing them cuts the download roughly in half; the price is
            // that the installer has to extract them at install time.
            useLegacyPackaging = true
        }
    }

    defaultConfig {
        // Keep local builds possible without a Firebase project. Never embed
        // service-account credentials, only Android client configuration.
        val config = project.file("google-services.json")
        if (config.isFile) {
            val root = groovy.json.JsonSlurper().parse(config) as Map<*, *>
            val info = root["project_info"] as Map<*, *>
            val clients = root["client"] as List<*>
            val client = clients.map { it as Map<*, *> }.single {
                val meta = it["client_info"] as Map<*, *>
                (meta["android_client_info"] as Map<*, *>)["package_name"] == "com.nexus.messenger.android"
            }
            val key = (client["api_key"] as List<*>).first() as Map<*, *>
            val app = client["client_info"] as Map<*, *>
            resValue("string", "google_app_id", app["mobilesdk_app_id"] as String)
            resValue("string", "google_api_key", key["current_key"] as String)
            resValue("string", "project_id", info["project_id"] as String)
            resValue("string", "gcm_defaultSenderId", info["project_number"] as String)
        }
        minSdk = libs.versions.android.sdk.min.get().toInt()
        targetSdk = 37
        // skip.tools.skip-build-plugin will automatically use Skip.env properties for:
        // applicationId = ANDROID_APPLICATION_ID ?? PRODUCT_BUNDLE_IDENTIFIER
        // versionCode = CURRENT_PROJECT_VERSION
        // versionName = MARKETING_VERSION

        // 64-bit only: arm64-v8a (phones) and x86_64 (emulators / Chromebooks).
        // 32-bit armeabi-v7a is intentionally not shipped (see
        // docs/android/STAGE16_2.md). The values come from SKIP_EXPORT_ARCHS
        // (or -PnexusAbis=...) so each release pass produces one pure ABI; the
        // workflow merges them into the universal APK.
        ndk {
            abiFilters += nexusAbis
        }
    }

    buildFeatures {
        buildConfig = true
        resValues = true
    }

    lint {
        disable.add("Instantiatable")
        disable.add("MissingPermission")
    }

    dependenciesInfo {
        // Disables dependency metadata when building APKs.
        includeInApk = false
        // Disables dependency metadata when building Android App Bundles.
        includeInBundle = false
    }

    // default signing configuration tries to load from keystore.properties
    // see: https://skip.dev/docs/deployment/#export-signing
    signingConfigs {
        val keystorePropertiesFile = file("keystore.properties")
        create("release") {
            if (keystorePropertiesFile.isFile) {
                val keystoreProperties = Properties()
                keystoreProperties.load(keystorePropertiesFile.inputStream())
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
                storeFile = file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
            } else {
                // when there is no keystore.properties file, fall back to signing with debug config
                keyAlias = signingConfigs.getByName("debug").keyAlias
                keyPassword = signingConfigs.getByName("debug").keyPassword
                storeFile = signingConfigs.getByName("debug").storeFile
                storePassword = signingConfigs.getByName("debug").storePassword
            }
        }
    }

    buildTypes {
        release {
            applicationIdSuffix = ".designqa"
            signingConfig = signingConfigs.findByName("release")
            // R8 stays off on purpose: Skip's JNI bridge and Compose call into
            // Kotlin/Swift by name, and a stripped build that we cannot run on a
            // device is a crash waiting to happen. Size is handled by compressing
            // the native libraries instead.
            isMinifyEnabled = false
            isShrinkResources = false
            isDebuggable = false // can be set to true for debugging release build, but needs to be false when uploading to store
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }
}

// Кружки: CameraX даёт живой предпросмотр, выбор размера и кодирование
// H.264/AAC без ручной возни с Camera2 и ориентацией.
dependencies {
    implementation("com.google.firebase:firebase-messaging:24.1.2")
    // Full-size QR codes for themes exceed the shared profile encoder's limit.
    implementation("com.google.zxing:core:3.5.3")
    implementation("com.google.mlkit:translate:17.0.3")
    implementation("com.alphacephei:vosk-android:0.3.75@aar") { isTransitive = false }
    implementation("net.java.dev.jna:jna:5.18.1@aar")
    // Round-note camera changes use on-device composition, including the
    // display rotation of each lens. A single take needs no transcoding.
    implementation("androidx.media3:media3-transformer:1.5.1")
    implementation("androidx.media3:media3-effect:1.5.1")
    val cameraX = "1.4.2"
    implementation("androidx.camera:camera-core:$cameraX")
    implementation("androidx.camera:camera-camera2:$cameraX")
    implementation("androidx.camera:camera-lifecycle:$cameraX")
    implementation("androidx.camera:camera-video:$cameraX")
    implementation("androidx.camera:camera-view:$cameraX")

    // Звонки: официальный LiveKit Android SDK, версия прибита. Внутри
    // транзитивно:
    //   io.github.webrtc-sdk:android-prefixed:150.7871.10
    //     -> jni/arm64-v8a/liblkjingle_peerconnection_so.so (~12 MB)
    //   io.livekit:livekit-ffi-android:0.13.2 -> lib/arm64-v8a/liblivekit_ffi.so
    // ABI остаётся arm64-v8a (defaultConfig.ndk.abiFilters + SKIP_EXPORT_ARCHS
    // в CI), упаковка .so — прежняя (jniLibs.useLegacyPackaging).
    val liveKit = "2.32.0"
    implementation("io.livekit:livekit-android:$liveKit")

    // Room.connect/setCameraEnabled/setMicrophoneEnabled — suspend-функции
    // kotlinx.coroutines. В Gradle-метаданных LiveKit они в runtime-варианте,
    // поэтому на compile classpath их нужно объявить явно. 1.10.x собрана
    // Kotlin 2.1 и читается Kotlin-компилятором Skip; если Skip уже тянет
    // более новую версию, Gradle выберет её.
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")
}
