import java.util.Properties

plugins {
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.android.application)
    id("skip-build-plugin")
}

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
        minSdk = libs.versions.android.sdk.min.get().toInt()
        targetSdk = 37
        // skip.tools.skip-build-plugin will automatically use Skip.env properties for:
        // applicationId = ANDROID_APPLICATION_ID ?? PRODUCT_BUNDLE_IDENTIFIER
        // versionCode = CURRENT_PROJECT_VERSION
        // versionName = MARKETING_VERSION

        // A universal APK would carry four copies of the Swift runtime — about
        // 600 MB unpacked. Every phone that runs this build is arm64, so only
        // that slice is packaged; emulator builds come from the debug variant.
        ndk {
            abiFilters += listOf("arm64-v8a")
        }
    }

    buildFeatures {
        buildConfig = true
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
