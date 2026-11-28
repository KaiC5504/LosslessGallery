// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "GalleryCore",
    platforms: [.iOS("26.0"), .macOS(.v14)],
    products: [
        .library(name: "GalleryCore", targets: ["GalleryCore"]),
    ],
    dependencies: [
        // Only for hosts without CryptoKit; Apple platforms use the OS's own implementation.
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
    ],
    targets: [
        .target(
            name: "GalleryCore",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto",
                         condition: .when(platforms: [.windows, .linux])),
            ]
        ),
        // PC-side calibration tool; no product exposes it, so the app never links it.
        .executableTarget(
            name: "ssim-cal",
            dependencies: ["GalleryCore"]
        ),
        .testTarget(
            name: "GalleryCoreTests",
            dependencies: ["GalleryCore"]
        ),
    ],
    swiftLanguageVersions: [.v5]
)
