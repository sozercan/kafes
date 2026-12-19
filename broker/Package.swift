// swift-tools-version: 5.10
import PackageDescription

// Keep the macOS 14 SDK and its dynamic framework out of the macOS 13 app.
let package = Package(
    name: "KafesBroker",
    platforms: [.macOS(.v14)],
    targets: [
        .binaryTarget(
            name: "MSAL",
            url:
                "https://github.com/AzureAD/microsoft-authentication-library-for-objc/releases/download/2.19.2/MSAL.zip",
            checksum: "d60a7dd234042a96fe29da3a604bb98e79585a19f072fc3ee266fcafac437010"
        ),
        .executableTarget(
            name: "KafesBroker",
            dependencies: ["MSAL"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "KafesBrokerTests", dependencies: ["KafesBroker"]),
    ]
)
