// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacSCP",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "MacSCPCore",
            targets: ["MacSCPCore"]
        ),
        .executable(
            name: "MacSCP",
            targets: ["MacSCPApp"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.2.0"),
        .package(url: "https://github.com/Lakr233/libssh2-spm.git", from: "2.0.3"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.12.3")
    ],
    targets: [
        .target(
            name: "MacSCPCore",
            dependencies: [
                .product(name: "CSSH2", package: "libssh2-spm"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "_CryptoExtras", package: "swift-crypto")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "MacSCPApp",
            dependencies: [
                "MacSCPCore",
                .product(name: "SwiftTerm", package: "SwiftTerm")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "MacSCPCoreTests",
            dependencies: [
                "MacSCPCore"
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
