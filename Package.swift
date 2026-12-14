// swift-tools-version: 6.1
// This is a Skip (https://skip.dev) package.
//
// The Android app is not a rewrite: NexusCore is the same source directory the
// iOS target compiles (ios/Nexus/Core), restricted to the files that only need
// Foundation. Everything Apple-specific — Keychain, CryptoKit, UIImage
// helpers — stays out of this target and reaches Android through a platform
// adapter instead of being duplicated.
//
// The same trick is used for calls: NexusCallCore is a second target over
// ios/Nexus/CallsCore, containing the call domain, the platform protocols, the
// REST transport and the single call state machine (NXCallService). Those same
// bytes are compiled into the iOS app by XcodeGen (ios/project.yml takes the
// whole ios/Nexus folder), so there is exactly one state machine for iOS and
// Android. iOS implementations (LiveKit/CallKit/AVAudioSession/PushKit) stay in
// ios/Nexus/Features/Calls and are wired in
// ios/Nexus/CallsCore/PlatformIOS/NXCallPlatformIOS.swift — an app-only file
// deliberately not listed in the target below.
//
// Design/ThemeModel.swift is shared because AppearancePayload in API.swift
// carries an NXTheme; the three helpers it leans on (NXColorMath, NXThemeError,
// NXChatBackgroundPreset) moved to Core/ThemeSupport.swift, which is also here.
// Neither file imports SwiftUI, so both compile for Android even though the
// Android shell draws the NEXUS palette with its own NXPalette.
import PackageDescription

let package = Package(
    name: "nexus-android",
    defaultLocalization: "en",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "NexusAndroid", type: .dynamic, targets: ["NexusAndroid"]),
        // Do NOT declare NexusCore or NexusCallCore as library products.
        //
        // The whole shared layer is `internal` Swift (the iOS app compiles
        // those files in one module; Android uses -disable-access-control), so
        // a dynamic product would export no symbols and the app's references
        // would stay undefined. A static product, on the other hand, is built
        // by Swift 6.4's swiftbuild as a separate static archive; in the
        // build-9 release that archive was not linked into libNexusAndroid.so
        // at all, leaving 282 undefined NexusCore/NexusCallCore symbols and a
        // process that died in dlopen before the first frame. Keeping them as
        // plain targets makes them part of the app product's closure, so
        // their object files are linked straight into libNexusAndroid.so (the
        // same way the iOS app compiles them). Android/scripts/audit-apk.py
        // verifies that both modules are really inside the app library.
        //
        // If you ever add NexusCore/NexusCallCore products again, verify the
        // release APK with audit-apk.py before shipping.
    ],
    dependencies: [
        .package(url: "https://github.com/skiptools/skip.git", from: "1.9.21"),
        .package(url: "https://github.com/skiptools/skip-fuse-ui.git", from: "1.0.0"),
        // AnyDynamicObject: единственный способ позвать android.* из нативного
        // Swift. SkipFuseUI реэкспортирует его, но прямая зависимость делает
        // намерение явным и не ломается, если реэкспорт уберут.
        .package(url: "https://github.com/skiptools/skip-fuse.git", from: "1.0.3")
    ],
    targets: [
        // Shared, platform-neutral layer: the REST client, the wire models, the
        // realtime socket, the media descriptor and the theme format. These are
        // the same files the iOS target compiles, listed one by one so that
        // adding an Apple-only file to the folder cannot silently break
        // Android.
        // CryptoBridge lives here and speaks the C ABI, so the shared target
        // itself needs the module — not only the Android target.
        .target(name: "NexusCore", dependencies: ["NexusCryptoBridge"],
                path: "ios/Nexus", sources: [
            "Core/API.swift",
            "Core/Models.swift",
            "Core/Realtime.swift",
            "Core/FeedAPI.swift",
            "Core/CallsClient.swift",
            "Core/Media.swift",
            "Core/MediaCipher.swift",
            "Core/Log.swift",
            "Core/RecoveryTypes.swift",
            "Core/RecoveryKeyCodec.swift",
            "Core/CryptoPrimitives.swift",
            "Core/Escrow.swift",
            "Core/SecretStore.swift",
            "Core/MLSChat.swift",
            "Crypto/CryptoBridge.swift",
            "Core/ThemeSupport.swift",
            "Core/NexusPaths.swift",
            "Core/QRCode.swift",
            "Design/ThemeModel.swift",
        ], swiftSettings: [.swiftLanguageMode(.v5)]),
        // Platform-neutral call core: domain types, platform protocols, REST
        // transport and the single call state machine. Exactly the same files
        // the iOS app compiles (XcodeGen includes all of ios/Nexus/**).
        // CallsClient.swift stays in NexusCore because it is an extension of
        // APIClient and uses its internal request(); the call core only sees
        // the NXCallTransport protocol.
        .target(name: "NexusCallCore", dependencies: ["NexusCore"],
                path: "ios/Nexus", sources: [
            "CallsCore/NXCallDomain.swift",
            "CallsCore/NXCallPlatform.swift",
            "CallsCore/NXCallE2EE.swift",
            "CallsCore/NXCallTransport.swift",
            "CallsCore/NXCallService.swift",
        ], swiftSettings: [
            .swiftLanguageMode(.v5),
            // Same reason as NexusAndroid below: the shared layer is written
            // for the iOS app module, where everything is internal and the
            // NexusCore files are in the same module. Without this flag
            // splitting the call layer into its own target would force
            // `public` onto every type and its NexusCore references.
            .unsafeFlags(["-Xfrontend", "-disable-access-control"])
        ]),
        // The Rust MLS core. Same header the iOS target uses through its
        // bridging header; on Android the .so comes from jniLibs.
        .systemLibrary(name: "NexusCryptoBridge", path: "Sources/NexusCryptoBridge"),
        .target(name: "NexusAndroid", dependencies: [
            "NexusCore",
            "NexusCallCore",
            "NexusCryptoBridge",
            .product(name: "SkipFuseUI", package: "skip-fuse-ui"),
            .product(name: "SkipFuse", package: "skip-fuse")
        ], resources: [.process("Resources")],
           swiftSettings: [
            .swiftLanguageMode(.v5),
            // The shared layer is the same source the iOS app compiles in one
            // module, where everything is internal. Splitting it into a SwiftPM
            // target would otherwise force `public` onto hundreds of
            // declarations — and every public type is one more thing Skip has
            // to bridge to Kotlin. Relaxing access control here keeps the
            // shared files byte-identical to what iOS compiles.
            .unsafeFlags(["-Xfrontend", "-disable-access-control"])
           ],
           linkerSettings: [
            // Gradle packages jniLibs into the APK; the linker needs the same
            // directory to record DT_NEEDED against libnexus_crypto.so.
            // Each platform gets its own search path: the Android .so is an
            // ELF file and the metadata pass for iOS links a Mach-O archive,
            // so an unconditional path makes the Darwin linker open the .so
            // and fail with "unknown file type".
            //
            // Android/link-libs is an ABI-neutral staging directory: CI copies
            // the *matching* ABI's libnexus_crypto.so there before each Swift
            // pass. Do not list both ABI directories in -L: lld returns the
            // first existing libnexus_crypto.so and then fails with
            // "incompatible with elf_x86_64" instead of skipping it. See
            // docs/android/STAGE16_2.md.
            .unsafeFlags(["-L", "\(Context.packageDirectory)/Android/link-libs"],
                         .when(platforms: [.android])),
            // Skip also builds this target for the iOS triple to extract the
            // bridging metadata, and that link needs the same C ABI for the
            // device architecture. The workflow builds it from the same crate,
            // so the metadata pass links the real core, not a stub.
            .unsafeFlags(["-L", "\(Context.packageDirectory)/target/aarch64-apple-ios/release"],
                         .when(platforms: [.iOS]))
           ],
           plugins: [.plugin(name: "skipstone", package: "skip")]),
    ]
)
