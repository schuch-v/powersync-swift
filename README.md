<p align="center">
  <a href="https://www.powersync.com" target="_blank"><img src="https://github.com/powersync-ja/.github/assets/7372448/d2538c43-c1a0-4c47-9a76-41462dba484f"/></a>
</p>

_[PowerSync](https://www.powersync.com) keeps a client-side SQLite database in sync with your backend database. Changes appear across users and devices in real-time, user interactions feel instant and your app continues to work even when offline. Supports Postgres, MongoDB, MySQL, and SQL Server. Client SDKs are available for a wide range of environments including web, mobile, desktop, headless and embedded._

# PowerSync Swift

This is the PowerSync SDK for Swift clients. The SDK reference is available [here](https://docs.powersync.com/client-sdk-references/swift), API references are [documented here](https://powersync-ja.github.io/powersync-swift/documentation/powersync/).

## Available Products

The SDK provides two main products:

- **PowerSync**: Core SDK with SQLite support for data synchronization.
- **PowerSyncDynamic**: Forced dynamically linked version of `PowerSync` - useful for XCode previews.
- **PowerSyncGRDB [ALPHA]**: GRDB integration allowing PowerSync to work with GRDB databases. This product is currently in an alpha release.

## Demo Apps / Example Projects

The easiest way to test the PowerSync Swift SDK is to run our demo application.

- [Demos/PowerSyncExample](./Demos/PowerSyncExample/README.md): A simple to-do list application demonstrating the use of the PowerSync Swift SDK using a Supabase connector.

- [Demos/GRDBDemo](./Demos/GRDBDemo/README.md): A simple to-do list application demonstrating the use of the PowerSync Swift SDK using a Supabase connector and GRDB connections.

- [Demos/SwiftEncryptionDemo](./Demos/SwiftEncryptionDemo/README.md): A simple app opening an encrypted local PowerSync database.

- [Demos/CustomCheckpointDemo](./Demos/CustomCheckpointDemo/README.md): A basic SwiftPM executable demonstrating custom write checkpoint requests against a Node.js backend.

## Installation

Add

```swift
    dependencies: [
        ...
        .package(url: "https://github.com/powersync-ja/powersync-swift", from: "1.0.0")
    ],
    targets: [
        .target(
            name: "YourTargetName",
            dependencies: [
                ...
                .product(
                    name: "PowerSync",
                    package: "powersync-swift"
                ),
                // Optional: Add if using GRDB
                .product(
                    name: "PowerSyncGRDB",
                    package: "powersync-swift"
                )
            ]
        )
    ]
```

to your `Package.swift` file.

## Usage

### Basic PowerSync Setup

```swift
import PowerSync

let mySchema = Schema(
    tables: [
        Table(
            name: "users",
            columns: [
                .text("count"),
                .integer("is_active"),
                .real("weight"),
                .text("description")
            ]
        )
    ]
)

let powerSync = PowerSyncDatabase(
    schema: mySchema,
    logger: DefaultLogger(minSeverity: .debug)
)
```

### GRDB Integration

If you're using [GRDB.swift](https://github.com/groue/GRDB.swift) by [Gwendal Roué](https://github.com/groue), you can integrate PowerSync with your existing database. Special thanks to Gwendal for their help in developing this integration.

**⚠️ Note:** The GRDB integration is currently in **alpha** release and the API may change significantly. While functional, it should be used with caution in production environments.

```swift
import PowerSync
import PowerSyncGRDB
import GRDB

// Configure GRDB with PowerSync support
var config = Configuration()
try config.configurePowerSync(schema: mySchema)

// Create database with PowerSync enabled
let dbPool = try DatabasePool(
    path: dbPath,
    configuration: config
)

let powerSync = try openPowerSyncWithGRDB(
    pool: dbPool,
    schema: mySchema,
    identifier: "app-db.sqlite"
)
```

Feel free to use the `DatabasePool` for view logic and the `PowerSyncDatabase` for PowerSync operations.

#### Limitations

- Updating the PowerSync schema, with `updateSchema`, is not currently fully supported with GRDB connections.
- This integration currently requires statically linking PowerSync and GRDB.
- This implementation requires defining the PowerSync Schema and GRDB data types. This results in some duplication.

## Linux

The `PowerSync` and `PowerSyncGRDB` products build and run on Linux x86-64 with glibc. This support
is experimental: only x86-64 with glibc has been run, and the core extension is also packaged for
AArch64 but has not been run there.

Requirements:

- A Swift 6.2.3 or later toolchain. The core extension package selects its Linux build from a
  version-specific manifest, which older toolchains ignore, and the HTTP transport's dependencies
  need Swift 6.2.3. Builds and tests have been verified with Swift 6.2.3 and 6.4.3.
- `libsqlite3-dev` for `PowerSyncGRDB`: it supplies the SQLite headers and link flags that GRDB's
  system library target asks for. GRDB and PowerSync still resolve to one effective SQLite in the
  tested, statically linked binaries (the copy PowerSync vendors), which is what makes the core
  extension available on GRDB's connections.
- `zlib1g-dev`, which the HTTP transport's dependencies link.

Differences from Apple platforms:

- **No custom `URLSession`.** `SyncClientConfiguration.urlSession` and its initializer parameter do
  not exist on Linux. The SDK streams over [AsyncHTTPClient](https://github.com/swift-server/async-http-client)
  instead, which is resolved as a dependency when the package is built on Linux. It follows
  redirects only within the origin of the original request (same scheme, host and port), so
  credentials and the request body are never replayed to another server and an `https` request is
  never redirected to `http`. It fails a request after 60 seconds without data, like
  `URLSession.shared`. It does not negotiate compression, and it cannot be customized.
- **Logging.** `PrintLogWriter` writes to standard output. Its `subsystem` and `category` are only
  used by `os.Logger` on Apple platforms.
- **Cross-process changes.** There are no Darwin notifications on Linux. Processes sharing a
  database signal each other through an empty marker file in a per-user runtime directory
  (`$XDG_RUNTIME_DIR/powersync`, or `/tmp/powersync-<uid>` when that is not set): a write opens
  and closes the marker, and listeners watch that directory with inotify. The processes have to
  run as the same user, with the same runtime directory (owned by that user, mode 0700), on a
  filesystem inotify can watch. It does not work across users, or on Windows mounts under WSL.
  When the runtime directory cannot be used, the SDK logs a warning and changes from other
  processes do not wake `watch` queries. The runtime directory has to stay where it is: if it
  is moved, deleted or replaced, a listener keeps watching the directory it was armed on and
  sees no further signals until the database is reopened. Every process also has to open the
  database with the same absolute path: two paths that reach the same file through a symlink
  do not share a marker. A process that has not read the update log for 15 seconds re-queries
  every watched table once on the next signal, since rows older than that may have been
  pruned. Pools supplied to `openPowerSyncWithGRDB` neither signal nor record cross-process
  updates.

`Package.resolved` is shared between platforms and carries the pins of the Linux-only
dependencies. Resolving on Linux adds them and resolving on macOS prunes them again, so commit
the lockfile only when a pin itself changes.

## Attachments

See the attachments [README](./Sources/PowerSync/attachments/README.md) for more information.

## XCode Previews

XCode previews currently fail to load in a reasonable time after adding PowerSync to an XCode project. XCode requires dynamic linking for previews. This is enabled by enabling `ENABLE_DEBUG_DYLIB` in the XCode project. It seems like the previews fail to load due to PowerSync providing a `binaryTarget` which is linked statically by default.

XCode previews can be enabled by either:

Enabling `Editor -> Canvas -> Use Legacy Previews Execution` in XCode.

Or adding the `PowerSyncDynamic` product when adding PowerSync to your project. This product will assert that PowerSync should be dynamically linked, which restores XCode previews.
