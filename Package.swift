// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "Burrow",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "BurrowCore", targets: ["BurrowCore"]),
        .library(name: "BurrowFake", targets: ["BurrowFake"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.2.0"),
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
        .package(url: "https://github.com/valpackett/SwiftCBOR.git", from: "0.7.1"),
    ],
    targets: [
        .target(
            name: "BurrowCore",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "SwiftCBOR", package: "SwiftCBOR"),
            ]
        ),
        .target(name: "BurrowFake", dependencies: ["BurrowCore"]),
        .target(name: "BurrowTestSupport", dependencies: ["BurrowCore"]),
        .executableTarget(name: "BurrowFuzz", dependencies: ["BurrowCore", "BurrowSync", "BurrowPeople"]),
        .target(name: "BurrowSync", dependencies: ["BurrowCore", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "BurrowPeople", dependencies: ["BurrowCore", "BurrowSync", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(
            name: "BurrowCoreTests",
            dependencies: ["BurrowCore", "BurrowSync", "BurrowPeople", "BurrowTestSupport", .product(name: "SwiftCBOR", package: "SwiftCBOR")],
            resources: [.copy("Vectors")]
        ),
        .testTarget(name: "BurrowFakeTests", dependencies: ["BurrowCore", "BurrowFake"]),
        .testTarget(name: "BurrowPeopleTests", dependencies: ["BurrowCore", "BurrowPeople", "BurrowSync", "BurrowTestSupport"]),
        .testTarget(name: "BurrowSyncTests", dependencies: ["BurrowCore", "BurrowSync", "BurrowTestSupport", .product(name: "GRDB", package: "GRDB.swift")]),
    ]
)
