// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "BurrowKit",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [.library(name: "BurrowKit", targets: ["BurrowKit"])],
    targets: [
        .binaryTarget(name: "BurrowFFI", path: "BurrowFFI.xcframework"),
        .target(name: "BurrowKit", dependencies: ["BurrowFFI"]),
        .testTarget(name: "BurrowKitTests", dependencies: ["BurrowKit"])
    ]
)
