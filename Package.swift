// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "radar",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "radar", targets: ["radar"])],
    dependencies: [
        .package(url: "https://github.com/vapor/vapor.git", from: "4.122.3"),
        .package(url: "https://github.com/vapor/mysql-kit.git", from: "4.10.2"),
        .package(url: "https://github.com/tayloraswift/swift-png.git", from: "4.5.2"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.24.0"),
        // Dashboard passkeys (WebAuthn); pinned exactly, pre-release (docs/dashboard-plan.md 2.4).
        .package(url: "https://github.com/swift-server/swift-webauthn.git", exact: "1.0.0-beta.1"),
        // X.509 chain validation for the StoreKit AppTransaction JWS (device link, D14); already part of the resolved graph.
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.5.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.0.0"),
        // ZIP reading for the DWD CAP warning feed (warnings W1.2); needs zlib at run time.
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.19"),
    ],
    targets: [
        // libwebp (lossless encoder) from the system: libwebp-dev at build time, libwebp7 at run time.
        .systemLibrary(
            name: "CWebP",
            pkgConfig: "libwebp",
            providers: [.apt(["libwebp-dev"]), .brew(["webp"])]
        ),
        // libaec from the system (CCSDS packing of the ICON-D2 GRIB files): libaec-dev at build time, libaec0 at run time.
        // No pkg-config file; on macOS the shim finds the Homebrew header and RadarCore adds the Homebrew library directory.
        .systemLibrary(
            name: "CAec",
            providers: [.apt(["libaec-dev"]), .brew(["libaec"])]
        ),
        // zlib from the system (inflate of the HDF5 chunks of the OPERA composite): zlib1g-dev at build time, zlib1g at run time.
        .systemLibrary(
            name: "CInflate",
            providers: [.apt(["zlib1g-dev"])]
        ),
        .target(
            name: "RadarCore",
            dependencies: [
                "CWebP", "CAec", "CInflate",
                .product(name: "PNG", package: "swift-png"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "MySQLKit", package: "mysql-kit"),
                .product(name: "WebAuthn", package: "swift-webauthn"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ],
            linkerSettings: [.unsafeFlags(["-L/opt/homebrew/lib"], .when(platforms: [.macOS]))]
        ),
        .executableTarget(
            name: "radar",
            dependencies: [
                "RadarCore",
                .product(name: "Vapor", package: "vapor"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
            ]
        ),
        .testTarget(
            name: "RadarCoreTests",
            dependencies: [
                "RadarCore", "radar", "CAec", .product(name: "PNG", package: "swift-png"),
                .product(name: "XCTVapor", package: "vapor"),
                .product(name: "X509", package: "swift-certificates"), .product(name: "SwiftASN1", package: "swift-asn1"),
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ],
            exclude: ["Fixtures"]
        ),
    ]
)
