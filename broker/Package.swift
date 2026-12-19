// swift-tools-version: 5.10
import PackageDescription

// Only broker-enabled Kafes builds and the standalone check link MSAL.
let package = Package(
    name: "KafesBroker",
    platforms: [.macOS(.v14)],
    products: [.library(name: "KafesBrokerKit", targets: ["KafesBrokerKit"])],
    targets: [
        .binaryTarget(
            name: "MSAL",
            url:
                "https://github.com/AzureAD/microsoft-authentication-library-for-objc/releases/download/2.19.2/MSAL.zip",
            checksum: "d60a7dd234042a96fe29da3a604bb98e79585a19f072fc3ee266fcafac437010"
        ),
        .target(name: "KafesBrokerKit", dependencies: ["MSAL"]),
        .executableTarget(
            name: "KafesBroker",
            dependencies: ["KafesBrokerKit"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "KafesBrokerTests", dependencies: ["KafesBroker", "KafesBrokerKit", "MSAL"]),
    ]
)
