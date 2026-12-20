@testable import GRDB
@testable import PowerSync
@testable import PowerSyncGRDB
import XCTest

/// GRDB links the system SQLite while PowerSync links its own vendored copy. The integration only
/// works when both end up using the same library: the PowerSync core extension is registered with
/// `sqlite3_auto_extension`, which is per SQLite library, so a GRDB connection on another copy
/// would have neither the `powersync_*` functions nor PowerSync's CRUD tracking.
final class SQLiteIdentityTests: XCTestCase {
    private var path: String!
    private var schema: Schema!
    private var pool: DatabasePool!
    /// PowerSync on GRDB's pool.
    private var database: PowerSyncDatabaseProtocol!
    /// PowerSync on its own pool over the same file.
    private var native: PowerSyncDatabaseProtocol!

    override func setUp() async throws {
        try await super.setUp()

        path = FileManager.default.temporaryDirectory
            .appendingPathComponent("sqlite-identity-\(UUID().uuidString).db").path
        schema = Schema(tables: [Table(name: "users", columns: [.text("name")])])
        let logger = DefaultLogger(minSeverity: .warning)

        var config = Configuration()
        // A SQL function that exists only because this configuration registers it.
        config.prepareDatabase { db in
            db.add(function: DatabaseFunction("double_value", argumentCount: 1, pure: true) { arguments in
                Int.fromDatabaseValue(arguments[0]).map { $0 * 2 }
            })
        }
        try config.configurePowerSync(schema: schema)
        pool = try DatabasePool(path: path, configuration: config)
        database = openPowerSyncWithGRDB(
            pool: pool,
            schema: schema,
            identifier: "grdb-\(UUID().uuidString)",
            logger: logger
        )
        native = PowerSyncDatabaseImpl(
            identifier: "native-\(UUID().uuidString)",
            activeInstanceStore: DatabaseGroupCollection(),
            logger: logger,
            pool: AsyncConnectionPool(location: .atPath(path), logger: logger),
            customHttpClient: nil,
            schema: schema
        )
    }

    override func tearDown() async throws {
        try await native.close()
        try await database.close()
        native = nil
        database = nil
        pool = nil
        try await super.tearDown()
    }

    /// The writer, the readers and readers opened after the pool dropped them all report the same
    /// SQLite as a connection from PowerSync's own pool, with the core extension loaded.
    func testWriterAndReadersSharePowerSyncSQLite() async throws {
        let nativeIdentity = try await native.get("SELECT sqlite_source_id()") { try $0.getString(index: 0) }
        let nativeCoreVersion = try await native.get("SELECT powersync_rs_version()") { try $0.getString(index: 0) }
        XCTAssertFalse(nativeIdentity.isEmpty)
        XCTAssertFalse(nativeCoreVersion.isEmpty)

        let writer = try await pool.write { db in
            try Self.identity(of: db)
        }
        XCTAssertEqual(writer.sqlite, nativeIdentity, "the writer uses a different SQLite than PowerSync")
        XCTAssertEqual(writer.coreVersion, nativeCoreVersion, "the writer does not have the core extension loaded")

        let reader = try await pool.read { db in
            try Self.identity(of: db)
        }
        XCTAssertEqual(reader.sqlite, nativeIdentity, "readers use a different SQLite than PowerSync")
        XCTAssertEqual(reader.coreVersion, nativeCoreVersion, "readers do not have the core extension loaded")

        // `withAllConnections` drops the read-only connections; connections opened afterwards
        // must again be the same SQLite with the extension loaded.
        pool.invalidateReadOnlyConnections()
        let reopened = try await pool.read { db in
            try Self.identity(of: db)
        }
        XCTAssertEqual(reopened.sqlite, nativeIdentity)
        XCTAssertEqual(reopened.coreVersion, nativeCoreVersion)
    }

    /// PowerSync queries the connections GRDB configured for it, and not connections of its own:
    /// a SQL function that only the GRDB configuration registers is callable through PowerSync.
    func testPowerSyncUsesTheConnectionsGRDBConfigured() async throws {
        let doubled = try await database.get(sql: "SELECT double_value(21)", parameters: []) { try $0.getInt(index: 0) }
        XCTAssertEqual(doubled, 42)

        let coreVersion = try await database.get(sql: "SELECT powersync_rs_version()", parameters: []) {
            try $0.getString(index: 0)
        }
        XCTAssertFalse(coreVersion.isEmpty)

        // The control: PowerSync's own pool never saw the GRDB configuration.
        do {
            _ = try await native.get(sql: "SELECT double_value(21)", parameters: []) { try $0.getInt(index: 0) }
            XCTFail("PowerSync's own pool should not have the function GRDB registered")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("double_value"), "unexpected error: \(error)")
        }
    }

    /// Writes made through either side are visible to the other, and GRDB writes are tracked by
    /// PowerSync for upload.
    func testPoolIsSharedBetweenPowerSyncAndGRDB() async throws {
        try await database.execute(
            sql: "INSERT INTO users(id, name) VALUES(uuid(), ?)",
            parameters: ["from-powersync"]
        )
        let viaGRDB = try await pool.read { db in try String.fetchAll(db, sql: "SELECT name FROM users") }
        XCTAssertEqual(viaGRDB, ["from-powersync"])

        try await pool.write { db in
            let id = UUID().uuidString
            try db.execute(sql: "INSERT INTO users(id, name) VALUES (?, ?)", arguments: [id, "from-grdb"])
        }
        let viaPowerSync = try await database.getAll("SELECT name FROM users ORDER BY name") {
            try $0.getString(index: 0)
        }
        XCTAssertEqual(viaPowerSync, ["from-grdb", "from-powersync"])

        let crud = try await database.getAll("SELECT data FROM ps_crud") { try $0.getString(index: 0) }
        XCTAssertEqual(crud.count, 2, "both writes should be queued for upload")
        XCTAssertTrue(crud.contains { $0.contains("from-grdb") })
    }

    private static func identity(of db: Database) throws -> (sqlite: String?, coreVersion: String?) {
        (
            try String.fetchOne(db, sql: "SELECT sqlite_source_id()"),
            try String.fetchOne(db, sql: "SELECT powersync_rs_version()")
        )
    }
}
