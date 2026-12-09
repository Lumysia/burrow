// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "BurrowKit",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [
        .library(name: "BurrowKit", targets: ["BurrowKit"]),
        .library(name: "BurrowModel", targets: ["BurrowModel"])
    ],
    targets: [
        .binaryTarget(name: "BurrowFFI", path: "BurrowFFI.xcframework"),
        .target(name: "BurrowKit", dependencies: ["BurrowFFI"]),
        .target(name: "BurrowModel", dependencies: ["BurrowKit"], swiftSettings: [.enableUpcomingFeature("IsolatedDefaultValues")]),
        .testTarget(name: "BurrowKitTests", dependencies: ["BurrowKit"]),
        .testTarget(name: "BurrowModelTests", dependencies: ["BurrowModel", "BurrowKit"])
    ]
)
