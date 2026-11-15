// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "briglia-cli",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
        // Linux stand-ins for Apple-only frameworks: swift-crypto replaces
        // CryptoKit, OpenCombine replaces Combine. macOS keeps the system
        // frameworks (the products below are Linux-conditional).
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
        .package(url: "https://github.com/OpenCombine/OpenCombine.git", from: "0.14.0"),
        // Phone channel (experimental, BRIGLIA_EXPERIMENTAL_PHONE=1): the
        // WebSocket transport to Nostr relays on macOS AND Linux (Foundation's
        // WebSocket needs a libcurl feature our Linux targets lack), and
        // secp256k1 (BIP-340 Schnorr, x-only ECDH) for BrigliaLink.
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.105.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.37.6"),
        // Pre-1.0 and not Apple's: pinned to one exact release.
        .package(url: "https://github.com/21-DOT-DEV/swift-secp256k1.git", exact: "0.25.1"),
    ],
    targets: [
        // The phone link's crypto and wire protocol, shared with the iOS
        // app. No I/O, no networking, nothing from the `briglia` target.
        .target(
            name: "BrigliaLink",
            dependencies: [
                .product(name: "P256K", package: "swift-secp256k1"),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ],
            path: "BrigliaLink/Sources/BrigliaLink"
        ),
        .executableTarget(
            name: "briglia",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
                // SIWC ID-token verification (RS256) on Linux; macOS uses Security.
                // Underscored API: the resolved swift-crypto version is pinned (Package.resolved).
                .product(name: "_CryptoExtras", package: "swift-crypto", condition: .when(platforms: [.linux])),
                .product(name: "OpenCombine", package: "OpenCombine", condition: .when(platforms: [.linux])),
                .product(name: "OpenCombineDispatch", package: "OpenCombine", condition: .when(platforms: [.linux])),
                "BrigliaLink",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ],
            path: "TelegramConcierge",
            resources: [
                .copy("Resources/BundledSkills"),
                .copy("Resources/MCPBundles"),
                .copy("Resources/QuickSetup"),
                .copy("Resources/PythonEnv"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
    ]
)
