// This gradle project is part of a conventional Skip app project.
pluginManagement {
    // Initialize the Skip plugin folder and perform a pre-build for non-Xcode builds
    val pluginPath = File.createTempFile("skip-plugin-path", ".tmp")

    // overriding outputs for an Android IDE can be done by un-commenting and setting the Xcode path:
    //System.setProperty("BUILT_PRODUCTS_DIR", "${System.getProperty("user.home")}/Library/Developer/Xcode/DerivedData/MySkipProject-HASH/Build/Products/Debug-iphonesimulator")

    val skipPluginResult = providers.exec {
        commandLine("/bin/sh", "-c", "skip plugin --prebuild --package-path '${settings.rootDir.parent}' --plugin-ref '${pluginPath.absolutePath}'")
        environment("PATH", "${System.getenv("PATH")}:/opt/homebrew/bin")
    }
    val skipPluginOutput = skipPluginResult.standardOutput.asText.get()
    print(skipPluginOutput)
    val skipPluginError = skipPluginResult.standardError.asText.get()
    print(skipPluginError)

    includeBuild(pluginPath.readText()) {
        name = "skip-plugins"
    }
}

plugins {
    id("skip-plugin") apply true
}

// Дополнительные Maven-репозитории для app-модуля.
//
// Skip-плагин сам объявляет repositories через dependencyResolutionManagement,
// а в сгенерированных settings.gradle.kts фреймворков используется
// RepositoriesMode.FAIL_ON_PROJECT_REPOS (project-level repositories — ошибка).
// Поэтому JitPack добавляется здесь, на уровне settings, а не в
// app/build.gradle.kts.
//
// JitPack нужен LiveKit Android SDK: его зависимость
// com.github.davidliu:audioswitch опубликована только там (коммит
// 039a35aefab7747c557242fa216c9ea11743b604). Остальные зависимости
// (io.livekit:livekit-android, io.github.webrtc-sdk:android-prefixed,
// io.livekit:livekit-ffi-android и т.д.) лежат на Maven Central.
dependencyResolutionManagement {
    repositories {
        maven("https://jitpack.io")
    }
}
