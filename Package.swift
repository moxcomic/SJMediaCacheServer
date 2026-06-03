// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "SJMediaCacheServer",
    platforms: [.iOS(.v15)],
    products: [.library(name: "SJMediaCacheServer", targets: ["SJMediaCacheServer"])],
    dependencies: [
        .package(url: "https://github.com/moxcomic/SJUIKit.git", branch: "main"),
        .package(url: "https://github.com/robbiehanson/CocoaAsyncSocket.git", from: "7.6.5"),
    ],
    targets: [
        .target(
            name: "SJMediaCacheServer",
            dependencies: [
                .product(name: "SJUIKit", package: "SJUIKit"),
                .product(name: "CocoaAsyncSocket", package: "CocoaAsyncSocket"),
            ],
            path: "Sources/SJMediaCacheServer",
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)
