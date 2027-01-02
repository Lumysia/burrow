// swift-tools-version: 6.2

import PackageDescription

#if os(Linux)
let shimArtifact = "BurrowShimFFI.artifactbundle"
#else
let shimArtifact = "BurrowShimFFI.xcframework"
#endif

let shimRelease: (tag: String, checksums: [String: String])? = (
    tag: "shim-v0.1.14",
    checksums: [
        "BurrowShimFFI.artifactbundle": "f371263be127ad0e8ef1d78fc882419628d457a64970069b5111c415526dca81",
        "BurrowShimFFI.xcframework": "72eda3a3b1b39a5b3c5931a3f9b8e2a58affcca75ee696a2a6a51433ee97efb3",
    ]
)

let shim: Target = {
    guard let release = shimRelease, Context.environment["BURROW_SHIM"] != "source", let checksum = release.checksums[shimArtifact] else {
        return .binaryTarget(name: "BurrowShimFFI", path: "shim/build/\(shimArtifact)")
    }
    return .binaryTarget(
        name: "BurrowShimFFI",
        url: "https://github.com/potoo-app/burrow/releases/download/\(release.tag)/\(shimArtifact).zip",
        checksum: checksum
    )
}()

let package = Package(
    name: "Burrow",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "BurrowCore", targets: ["BurrowCore"]),
        .library(name: "BurrowFake", targets: ["BurrowFake"]),
        .library(name: "BurrowAssembly", targets: ["BurrowAssembly"]),
        .library(name: "BurrowVoice", targets: ["BurrowVoice"]),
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
        .target(
            name: "COpus",
            exclude: ["COPYING"],
            cSettings: [
                .define("OPUS_BUILD"),
                .define("VAR_ARRAYS"),
                .define("HAVE_LRINT"),
                .define("HAVE_LRINTF"),
                .define("PACKAGE_VERSION", to: "\"1.6.1\""),
                .headerSearchPath("."),
                .headerSearchPath("celt"),
                .headerSearchPath("silk"),
                .headerSearchPath("silk/float"),
            ]
        ),
        .target(name: "BurrowVoice", dependencies: ["BurrowCore", "COpus"]),
        .target(name: "BurrowFake", dependencies: ["BurrowCore", "BurrowTestSupport"]),
        .target(name: "BurrowTestSupport", dependencies: ["BurrowCore"]),
        .executableTarget(name: "BurrowFuzz", dependencies: ["BurrowCore", "BurrowSync", "BurrowPeople", "BurrowFriends", "BurrowChats", "BurrowLive", "BurrowCarriers", "BurrowNetwork"]),
        .target(name: "BurrowSync", dependencies: ["BurrowCore", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "BurrowPeople", dependencies: ["BurrowCore", "BurrowSync", "BurrowNetwork", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "BurrowFriends", dependencies: ["BurrowCore", "BurrowSync", "BurrowPeople", "BurrowNetwork", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "BurrowChats", dependencies: ["BurrowCore", "BurrowSync", "BurrowPeople", "BurrowFriends", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "BurrowLive", dependencies: ["BurrowCore", "BurrowSync", "BurrowPeople", "BurrowFriends", "BurrowNetwork"]),
        .target(name: "BurrowCarriers", dependencies: ["BurrowCore", "BurrowSync", "BurrowPeople", "BurrowFriends", "BurrowChats", "BurrowNetwork", .product(name: "Crypto", package: "swift-crypto"), .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "BurrowAssembly", dependencies: ["BurrowCore", "BurrowSync", "BurrowPeople", "BurrowFriends", "BurrowChats", "BurrowLive", "BurrowCarriers", "BurrowNetwork", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "BurrowTestWorld", dependencies: ["BurrowCore", "BurrowSync", "BurrowPeople", "BurrowFriends", "BurrowChats", "BurrowNetwork", "BurrowTestSupport"]),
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
        .target(name: "BurrowTestShim", dependencies: ["BurrowShimFFI", "BurrowShim"]),
        .target(name: "BurrowNetwork", dependencies: ["BurrowCore", "BurrowShim"]),
        .target(name: "BurrowTestNetwork", dependencies: ["BurrowCore", "BurrowNetwork", "BurrowTestShim"]),
        .testTarget(
            name: "BurrowCoreTests",
            dependencies: ["BurrowCore", "BurrowSync", "BurrowPeople", "BurrowFriends", "BurrowChats", "BurrowLive", "BurrowNetwork", "BurrowTestSupport", .product(name: "SwiftCBOR", package: "SwiftCBOR")],
            resources: [.copy("Vectors")]
        ),
        .testTarget(name: "BurrowVoiceTests", dependencies: ["BurrowCore", "BurrowVoice"]),
        .testTarget(name: "BurrowFakeTests", dependencies: ["BurrowCore", "BurrowFake"]),
        .testTarget(name: "BurrowPeopleTests", dependencies: ["BurrowCore", "BurrowNetwork", "BurrowPeople", "BurrowSync", "BurrowTestNetwork", "BurrowTestSupport"]),
        .testTarget(name: "BurrowFriendsTests", dependencies: ["BurrowCore", "BurrowFriends", "BurrowNetwork", "BurrowPeople", "BurrowSync", "BurrowTestNetwork", "BurrowTestSupport", "BurrowTestWorld"]),
        .testTarget(name: "BurrowChatsTests", dependencies: ["BurrowChats", "BurrowCore", "BurrowFriends", "BurrowNetwork", "BurrowPeople", "BurrowSync", "BurrowTestNetwork", "BurrowTestSupport", "BurrowTestWorld"]),
        .testTarget(name: "BurrowLiveTests", dependencies: ["BurrowCore", "BurrowFriends", "BurrowLive", "BurrowNetwork", "BurrowPeople", "BurrowSync", "BurrowTestNetwork", "BurrowTestSupport", "BurrowTestWorld"]),
        .testTarget(
            name: "BurrowCarriersTests",
            dependencies: ["BurrowCarriers", "BurrowChats", "BurrowCore", "BurrowFriends", "BurrowNetwork", "BurrowPeople", "BurrowSync", "BurrowTestNetwork", "BurrowTestSupport", "BurrowTestWorld", .product(name: "Crypto", package: "swift-crypto"), .product(name: "GRDB", package: "GRDB.swift")],
            exclude: ["Vectors"]
        ),
        .testTarget(name: "BurrowAssemblyTests", dependencies: ["BurrowAssembly", "BurrowCore", "BurrowFriends", "BurrowNetwork", "BurrowTestNetwork", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "BurrowSyncTests", dependencies: ["BurrowCore", "BurrowNetwork", "BurrowSync", "BurrowTestNetwork", "BurrowTestSupport", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(
            name: "BurrowNetworkTests",
            dependencies: ["BurrowCore", "BurrowNetwork", "BurrowTestNetwork", "BurrowTestShim", "BurrowTestSupport"],
            exclude: ["Vectors"]
        ),
    ]
)
