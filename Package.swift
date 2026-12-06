// swift-tools-version: 6.1
// This is a Skip (https://skip.dev) package.
//
// The Android app is not a rewrite: NexusCore is the same source directory the
// iOS target compiles (ios/Nexus/Core), restricted to the files that only need
// Foundation. Everything Apple-specific — Keychain, CryptoKit, UIImage
// helpers — stays out of this target and reaches Android through a platform
// adapter instead of being duplicated.
import PackageDescription

let package = Package(
    name: "nexus-android",
    defaultLocalization: "en",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "NexusAndroid", type: .dynamic, targets: ["NexusAndroid"]),
        .library(name: "NexusCore", type: .dynamic, targets: ["NexusCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/skiptools/skip.git", from: "1.9.21"),
        .package(url: "https://github.com/skiptools/skip-fuse-ui.git", from: "1.0.0")
    ],
    targets: [
        // Shared, platform-neutral layer: the REST client, the wire models, the
        // realtime socket and the media descriptor. These files are compiled by
        // the iOS app as well, so a change here lands on both platforms at once.
        .target(name: "NexusCore", path: "ios/Nexus/Core", exclude: [
            // Apple-only: Keychain, CryptoKit, UIKit rendering, device attestation.
            "Core.swift",
            "Cache.swift",
            "DeviceAttestation.swift",
            "FeedStore.swift",
            "MediaCipher.swift",
            "MediaStore.swift",
        ]),
        // The Rust MLS core. Same header the iOS target uses through its
        // bridging header; on Android the .so comes from jniLibs.
        .systemLibrary(name: "NexusCryptoBridge", path: "Sources/NexusCryptoBridge"),
        .target(name: "NexusAndroid", dependencies: [
            "NexusCore",
            "NexusCryptoBridge",
            .product(name: "SkipFuseUI", package: "skip-fuse-ui")
        ], resources: [.process("Resources")],
           linkerSettings: [
            // Gradle packages jniLibs into the APK; the linker needs the same
            // directory to record DT_NEEDED against libnexus_crypto.so.
            .unsafeFlags(["-L", "\(Context.packageDirectory)/Android/app/src/main/jniLibs/arm64-v8a"])
           ],
           plugins: [.plugin(name: "skipstone", package: "skip")]),
    ]
)
