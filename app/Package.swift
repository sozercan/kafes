// swift-tools-version: 5.10
import PackageDescription

// The Rust core is built first by `scripts/build.sh`, which also picks the profile.
let coreLibraryDirectory = Context.environment["KAFES_CORE_LIB_DIR"]
    ?? "\(Context.packageDirectory)/../target/release"

// The MSAL binary requires macOS 14. Keep basic builds and the generated
// Dock executables independent of the framework and its Keychain group.
let broker = Context.environment["KAFES_ENTRA_BROKER"] == "1"
let package = Package(
    name: "Kafes",
    platforms: [.macOS(broker ? .v14 : .v13)],
    dependencies: broker ? [.package(path: "../broker")] : [],
    targets: [
        .target(
            name: "CKafes",
            linkerSettings: [
                .unsafeFlags(["-L\(coreLibraryDirectory)"]),
                .linkedLibrary("kafes_core"),
                .linkedLibrary("z"),
                .linkedLibrary("iconv"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Foundation"),
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioUnit"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreText"),
                .linkedFramework("ScreenCaptureKit"),
            ]
        ),
        .executableTarget(
            name: "Kafes",
            dependencies: broker ? ["CKafes", .product(name: "KafesBrokerKit", package: "broker")] : ["CKafes"],
            swiftSettings: broker ? [.define("KAFES_ENTRA_BROKER")] : [],
            linkerSettings: broker ? [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])] : []
        ),
        .testTarget(
            name: "KafesTests",
            dependencies: ["Kafes"]
        ),
    ]
)
