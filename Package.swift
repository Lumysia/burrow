// swift-tools-version: 6.2

import PackageDescription

#if os(Linux)
let shimArtifact = "BurrowShimFFI.artifactbundle"
#else
let shimArtifact = "BurrowShimFFI.xcframework"
#endif

let shimRelease: (tag: String, checksums: [String: String])? = nil

let shim: Target = {
    guard let release = shimRelease, Context.environment["BURROW_SHIM"] != "source", let checksum = release.checksums[shimArtifact] else {
        return .binaryTarget(name: "BurrowShimFFI", path: "shim/build/\(shimArtifact)")
    }
    return .binaryTarget(
        name: "BurrowShimFFI",
        url: "https://github.com/Lumysia/burrow/releases/download/\(release.tag)/\(shimArtifact).zip",
        checksum: checksum
    )
}()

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
        .executableTarget(name: "BurrowFuzz", dependencies: ["BurrowCore", "BurrowNetwork"]),
        shim,
        .target(
            name: "BurrowShim",
            dependencies: ["BurrowShimFFI"],
            linkerSettings: [
                .linkedLibrary("gcc_s", .when(platforms: [.linux])),
                .linkedLibrary("util", .when(platforms: [.linux])),
                .linkedLibrary("rt", .when(platforms: [.linux])),
                .linkedLibrary("m", .when(platforms: [.linux])),
                .linkedLibrary("dl", .when(platforms: [.linux])),
                .linkedFramework("Security", .when(platforms: [.macOS, .iOS])),
                .linkedFramework("SystemConfiguration", .when(platforms: [.macOS, .iOS])),
                .linkedFramework("Network", .when(platforms: [.macOS, .iOS])),
                .linkedLibrary("resolv", .when(platforms: [.macOS, .iOS])),
            ]
        ),
        .target(name: "BurrowNetwork", dependencies: ["BurrowCore", "BurrowShim"]),
        .target(name: "BurrowTestNetwork", dependencies: ["BurrowCore", "BurrowNetwork", "BurrowShim"]),
        .testTarget(
            name: "BurrowCoreTests",
            dependencies: ["BurrowCore", "BurrowTestSupport", .product(name: "SwiftCBOR", package: "SwiftCBOR")],
            resources: [.copy("Vectors")]
        ),
        .testTarget(name: "BurrowFakeTests", dependencies: ["BurrowCore", "BurrowFake"]),
        .testTarget(
            name: "BurrowNetworkTests",
            dependencies: ["BurrowCore", "BurrowNetwork", "BurrowTestNetwork", "BurrowTestSupport"],
            exclude: ["Vectors"]
        ),
    ]
)
