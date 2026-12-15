// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "LinuxCoreLink",
    targets: [
        .binaryTarget(
            name: "PowerSyncLinuxCore",
            path: ".build/PowerSyncLinuxCore.artifactbundle.zip"
        ),
        .systemLibrary(
            name: "CSQLite",
            pkgConfig: "sqlite3",
            providers: [.apt(["libsqlite3-dev"])]
        ),
        .executableTarget(
            name: "LinuxCoreLink",
            dependencies: ["PowerSyncLinuxCore", "CSQLite"],
            linkerSettings: [.linkedLibrary("dl", .when(platforms: [.linux]))]
        ),
    ]
)
