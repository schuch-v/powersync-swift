// swift-tools-version: 6.1
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let packageName = "PowerSync"

// Set this to the absolute path of your powersync-sqlite-core checkout if you want to use a
// local build of the core extension.
let localCoreExtension: String? = nil

// The package providing the PowerSync SQLite core extension.
//
// This is a fork of `powersync-ja/powersync-sqlite-core-swift`, pinned by revision because it
// ships a Linux artifact bundle next to the Apple XCFramework. The pin is the only place that
// knows about the fork: swap it back for `exact: "0.5.5"` on the upstream URL once upstream
// publishes Linux artifacts.
//
// The revision is a development pin. A release replaces it with a tagged version of the wrapper.
let coreExtensionPackageURL = "https://github.com/schuch-v/powersync-sqlite-core-swift.git"
let coreExtensionPackageRevision = "750e33ea5c2c641aa35fd68b6945f1640fdac64a"

// Our dependency setup is different when a local core extension is used. Without it, we depend on
// the `powersync-sqlite-core-swift` package, which downloads the core extension XCFramework from
// `powersync-sqlite-core` releases.
// With a local build, we point to the `Package.swift` within the `powersync-sqlite-core` checkout.
var conditionalDependencies: [Package.Dependency] = []
var conditionalTargets: [Target] = []

var corePackageName = "powersync-sqlite-core-swift"
if let corePath = localCoreExtension {
    conditionalDependencies.append(.package(path: corePath))
    corePackageName = "powersync-sqlite-core"
} else {
    // Not using a local build, so download from releases
    conditionalDependencies.append(
        .package(
            url: coreExtensionPackageURL,
            revision: coreExtensionPackageRevision,
        ))
}

// The sync client streams over URLSession on Apple platforms and over AsyncHTTPClient on Linux.
// The manifest is evaluated on the host, so the dependency is only declared (and therefore only
// resolved) when the package is built on Linux.
#if os(Linux)
let linuxDependencies: [Package.Dependency] = [
    // 1.26.0 is the lowest version the transport has been verified against.
    .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.26.0"),
    // The transport adapter builds requests and reads response chunks with NIO's types.
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0")
]
let linuxTargetDependencies: [Target.Dependency] = [
    .product(name: "AsyncHTTPClient", package: "async-http-client", condition: .when(platforms: [.linux])),
    .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: [.linux])),
    .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: [.linux]))
]
let linuxTestDependencies: [Target.Dependency] = [
    .product(name: "AsyncHTTPClient", package: "async-http-client", condition: .when(platforms: [.linux]))
]
#else
let linuxDependencies: [Package.Dependency] = []
let linuxTargetDependencies: [Target.Dependency] = []
let linuxTestDependencies: [Target.Dependency] = []
#endif

let package = Package(
    name: packageName,
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
        .watchOS(.v9),
        .tvOS(.v15),
    ],
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: packageName,
            targets: ["PowerSync"]
        ),
        .library(
            name: "\(packageName)Dynamic",
            // The default value normally specifies that the library is compatible with both static and dynamic linking,
            // where the value used is typically specified by the consumer - which is usually defaulted to static linking.
            // It's not straight forward to configure the linking option used by XCode consumers - specifying
            // this additional product allows consumers to add it to their project, forcing dynamic linking.
            // Dynamic linking is particularly important for XCode previews.
            type: .dynamic,
            targets: ["PowerSync"]
        ),
        .library(
            name: "PowerSyncGRDB",
            targets: ["PowerSyncGRDB"]
        )
    ],
    dependencies: conditionalDependencies + [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.11.0"),
        .package(url: "https://github.com/powersync-ja/CSQLite.git", exact: "3.53.4"),
        .package(url: "https://github.com/apple/swift-async-algorithms.git", from: "1.1.0"),
        .package(url: "https://github.com/apple/swift-collections.git", from: "1.4.0")
    ] + linuxDependencies,
    targets: [
        // Targets are the basic building blocks of a package, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        .target(
            name: packageName,
            dependencies: [
                .target(name: "PowerSyncCoreShim"),
                .product(name: "CSQLite", package: "CSQLite"),
                .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
                .product(name: "BasicContainers", package: "swift-collections"),
                .product(name: "DequeModule", package: "swift-collections")
            ] + linuxTargetDependencies
        ),
        .target(
            name: "PowerSyncCoreShim",
            dependencies: [
                .product(name: "PowerSyncSQLiteCore", package: corePackageName),
            ],
            linkerSettings: [
                // The Linux core extension resolves symbols at runtime with `dlsym`.
                .linkedLibrary("dl", .when(platforms: [.linux])),
            ],
        ),
        .target(
            name: "PowerSyncGRDB",
            dependencies: [
                .target(name: "PowerSync"),
                .product(name: "GRDB", package: "GRDB.swift")
            ]
        ),
        .executableTarget(
            name: "CustomCheckpointDemo",
            dependencies: [
                .target(name: "PowerSync"),
            ],
            path: "Demos/CustomCheckpointDemo/Sources/CustomCheckpointDemo"
        ),
        .testTarget(
            name: "PowerSyncTests",
            dependencies: [
                "PowerSync",
                .product(name: "CSQLite", package: "CSQLite")
            ] + linuxTestDependencies
        ),
        .testTarget(
            name: "PowerSyncGRDBTests",
            dependencies: ["PowerSync", "PowerSyncGRDB"]
        )
    ] + conditionalTargets
)
