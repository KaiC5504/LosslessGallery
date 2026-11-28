// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "GalleryStore",
    platforms: [.iOS("26.0"), .macOS(.v14)],
    products: [
        .library(name: "GalleryStore", targets: ["GalleryStore"]),
    ],
    dependencies: [
        .package(path: "../GalleryCore"),
        // Exact because the app build resolves through Xcode, which ignores this package's Package.resolved.
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.0"),
    ],
    targets: [
        .target(
            name: "GalleryStore",
            dependencies: [
                .product(name: "GalleryCore", package: "GalleryCore"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(
            name: "GalleryStoreTests",
            dependencies: [
                "GalleryStore",
                .product(name: "GalleryCore", package: "GalleryCore"),
            ]
        ),
    ],
    swiftLanguageVersions: [.v5]
)
