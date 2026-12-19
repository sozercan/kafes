// swift-tools-version: 5.10
import PackageDescription

// The Rust core is built first by `scripts/build.sh`, which also picks the profile.
let coreLibraryDirectory = Context.environment["KAFES_CORE_LIB_DIR"]
    ?? "\(Context.packageDirectory)/../target/release"

let package = Package(
    name: "Kafes",
    platforms: [.macOS(.v13)],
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
            ]
        ),
        .executableTarget(
            name: "Kafes",
            dependencies: ["CKafes"]
        ),
        .testTarget(
            name: "KafesTests",
            dependencies: ["Kafes"]
        ),
    ]
)
