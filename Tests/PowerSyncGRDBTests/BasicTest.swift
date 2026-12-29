@testable import GRDB
@testable import PowerSync
@testable import PowerSyncGRDB

import XCTest

struct User: Codable, Equatable, Identifiable, FetchableRecord, PersistableRecord {
    var id: String
    var name: String

    static let databaseTableName = "users"

    enum Columns {
        static let id = Column(CodingKeys.id)
        static let name = Column(CodingKeys.name)
    }
}

struct Pet: Codable, Identifiable, FetchableRecord, PersistableRecord {
    var id: String
    var name: String
    var ownerId: String

    static let databaseTableName = "pets"

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case ownerId = "owner_id"
    }

    enum Columns {
        static let ownerId = Column(CodingKeys.ownerId)
    }

    static let user = belongsTo(
        User.self,
        key: "user",
        using: ForeignKey([Columns.ownerId], to: [User.Columns.id])
    )
}

final class GRDBTests: XCTestCase {
    private var database: PowerSyncDatabaseProtocol!
    private var schema: Schema!
    private var pool: DatabasePool!
    private var logs: TestLogWriterAdapter!

    override func setUp() async throws {
        try await super.setUp()

        // Use a unique identifier per test instance to avoid conflicts during parallel test execution
        let dbIdentifier = "test-\(UUID().uuidString).sqlite"

        schema = Schema(tables: [
            Table(name: "users", columns: [
                .text("name")
            ]),
            Table(name: "pets", columns: [
                .text("name"),
                .text("owner_id")
            ])
        ])

        var config = Configuration()

        try config.configurePowerSync(
            schema: schema
        )

        guard let documentsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw XCTestError(
                .failureWhileWaiting,
                userInfo: [NSLocalizedDescriptionKey: "Could not access documents directory"]
            )
        }

        // Ensure the documents directory exists
        try FileManager.default.createDirectory(at: documentsDir, withIntermediateDirectories: true, attributes: nil)

        let dbURL = documentsDir.appendingPathComponent(dbIdentifier)
        pool = try DatabasePool(
            path: dbURL.path,
            configuration: config
        )

        logs = TestLogWriterAdapter()
        let logger = DefaultLogger(minSeverity: LogSeverity.debug, writers: [logs])
        database = openPowerSyncWithGRDB(
            pool: pool,
            schema: schema,
            identifier: dbIdentifier,
            logger: logger
        )

        try await database.disconnectAndClear()
    }

    override func tearDown() async throws {
        try? await database?.disconnectAndClear()
        try? await database.close(deleteDatabase: true)
        database = nil
        try? pool?.close()
        pool = nil
        try await super.tearDown()
    }

    func testBasicOperations() async throws {
        // Create users with the PowerSync SDK
        let initialUserName = "Bob"

        try await database.execute(
            sql: "INSERT INTO users(id, name) VALUES(uuid(), ?)",
            parameters: [initialUserName]
        )

        // Fetch those users
        let initialUserNames = try await database.getAll(
            "SELECT * FROM users"
        ) { cursor in
            try cursor.getString(name: "name")
        }

        XCTAssertTrue(initialUserNames.first == initialUserName)

        // Now define a GRDB struct for query purposes
        // Query the Users with GRDB, this should have the same result as with PowerSync
        let grdbUserNames = try await pool.read { database in
            try User.fetchAll(database)
        }

        XCTAssertTrue(grdbUserNames.first?.name == initialUserName)

        // Insert a user with GRDB
        try await pool.write { database in
            try User(
                id: UUID().uuidString,
                name: "another",
            ).insert(database)
        }

        let grdbUserNames2 = try await pool.read { database in
            try User.order(User.Columns.name.asc).fetchAll(database)
        }
        XCTAssert(grdbUserNames2.count == 2)
        XCTAssert(grdbUserNames2[1].name == "another")
    }

    func testJoins() async throws {
        // Create users with the PowerSync SDK
        try await pool.write { database in
            let userId = UUID().uuidString
            try User(
                id: userId,
                name: "Bob"
            ).insert(database)

            try Pet(
                id: UUID().uuidString,
                name: "Fido",
                ownerId: userId
            ).insert(database)
        }

        struct PetWithUser: Decodable, FetchableRecord {
            struct PartialUser: Decodable {
                var name: String
            }

            var pet: Pet // The base record
            var user: PartialUser // The partial associated record
        }

        let petsWithUsers = try await pool.read { db in
            try Pet
                .including(required: Pet.user)
                .asRequest(of: PetWithUser.self)
                .fetchAll(db)
        }

        XCTAssert(petsWithUsers.count == 1)
        XCTAssert(petsWithUsers[0].pet.name == "Fido")
        XCTAssert(petsWithUsers[0].user.name == "Bob")
    }

    func testTableUpdatesSurviveSubscriberCancellation() async throws {
        let connections = try XCTUnwrap(database as? PowerSyncDatabaseImpl).pool
        let existing = connections.tableUpdates

        // Disconnect cancels the upload loop's subscription while the database stays open.
        let first = connections.tableUpdates
        let upload = Task {
            for await _ in first {}
        }
        upload.cancel()
        await upload.value

        let reconnected = connections.tableUpdates
        let received = XCTestExpectation(description: "Both subscribers receive both writes")
        received.expectedFulfillmentCount = 2
        let subscribers = [existing, reconnected].map { updates in
            Task {
                var crud = updates.filter { $0.contains("ps_crud") }.makeAsyncIterator()
                let fromGRDB = await crud.next()
                let fromPowerSync = await crud.next()
                XCTAssertTrue(fromGRDB?.contains("ps_data__users") == true)
                XCTAssertTrue(fromPowerSync?.contains("ps_data__pets") == true)
                received.fulfill()
            }
        }
        defer { subscribers.forEach { $0.cancel() } }

        try await pool.write { db in
            try User(id: "owner", name: "Bob").insert(db)
        }
        try await database.execute(
            sql: "INSERT INTO pets(id, name, owner_id) VALUES('pet', 'Fido', 'owner')",
            parameters: []
        )
        await fulfillment(of: [received], timeout: 5)
    }

    func testPowerSyncUpdates() async throws {
        let expectation = XCTestExpectation(description: "Watch changes")

        // Create an actor to handle concurrent mutations
        actor ResultsStore {
            private var results: Set<String> = []

            func append(_ names: [String]) {
                results.formUnion(names)
            }

            func getResults() -> Set<String> {
                results
            }

            func count() -> Int {
                results.count
            }
        }

        let resultsStore = ResultsStore()

        let watchTask = Task { [database] in
            guard let database = database else {
                XCTFail("Database is nil")
                return
            }

            let stream = try database.watch(
                options: WatchOptions(
                    sql: "SELECT name FROM users ORDER BY id",
                    mapper: { cursor in
                        try cursor.getString(index: 0)
                    }
                ))
            for try await names in stream {
                await resultsStore.append(names)
                if await resultsStore.count() == 2 {
                    expectation.fulfill()
                }
            }
        }

        try await database.execute(
            sql: "INSERT INTO users(id, name) VALUES(uuid(), ?)",
            parameters: ["one"]
        )

        try await database.execute(
            sql: "INSERT INTO users(id, name) VALUES(uuid(), ?)",
            parameters: ["two"]
        )
        await fulfillment(of: [expectation], timeout: 5)
        watchTask.cancel()
    }

    func testPowerSyncUpdatesFromGRDB() async throws {
        let expectation = XCTestExpectation(description: "Watch changes")

        // Create an actor to handle concurrent mutations
        actor ResultsStore {
            private var results: Set<String> = []

            func append(_ names: [String]) {
                results.formUnion(names)
            }

            func getResults() -> Set<String> {
                results
            }

            func count() -> Int {
                results.count
            }
        }

        let resultsStore = ResultsStore()

        let watchTask = Task { [database] in
            guard let database = database else {
                XCTFail("Database is nil")
                return
            }
            let stream = try database.watch(
                options: WatchOptions(
                    sql: "SELECT name FROM users ORDER BY id",
                    mapper: { cursor in
                        try cursor.getString(index: 0)
                    }
                ))
            for try await names in stream {
                await resultsStore.append(names)
                if await resultsStore.count() == 2 {
                    expectation.fulfill()
                }
            }
        }

        try await pool.write { database in
            try User(
                id: UUID().uuidString,
                name: "one",
            ).insert(database)
        }

        try await pool.write { database in
            try User(
                id: UUID().uuidString,
                name: "two",
            ).insert(database)
        }

        await fulfillment(of: [expectation], timeout: 5)
        watchTask.cancel()
    }

    func testGRDBUpdatesFromPowerSync() async throws {
        let expectation = XCTestExpectation(description: "Watch changes")

        // Create an actor to handle concurrent mutations
        actor ResultsStore {
            private var results: Set<String> = []

            func append(_ names: [String]) {
                results.formUnion(names)
            }

            func getResults() -> Set<String> {
                results
            }

            func count() -> Int {
                results.count
            }
        }

        let resultsStore = ResultsStore()

        let watchTask = Task { [pool] in
            guard let pool = pool else {
                XCTFail("Database pool is nil")
                return
            }
            let observation = ValueObservation.tracking {
                try User.order(User.Columns.name.asc).fetchAll($0)
            }

            for try await users in observation.values(in: pool) {
                await resultsStore.append(users.map { $0.name })
                if await resultsStore.count() == 2 {
                    expectation.fulfill()
                }
            }
        }

        try await database.execute(
            sql: "INSERT INTO users(id, name) VALUES(uuid(), ?)",
            parameters: ["one"]
        )

        try await database.execute(
            sql: "INSERT INTO users(id, name) VALUES(uuid(), ?)",
            parameters: ["two"]
        )

        await fulfillment(of: [expectation], timeout: 5)
        watchTask.cancel()
    }

    func testGRDBUpdatesFromIndirectPowerSyncFunction() async throws {
        try await database.execute(
            sql: "INSERT INTO users(id, name) VALUES(uuid(), ?)",
            parameters: ["a user"]
        )

        // GRDB repeats the initial value of a pool observation on platforms without WAL snapshots
        // (Linux). Without removing duplicates that repeat would be read here as the value after
        // the clear.
        var events = ValueObservation.tracking {
            try User.order(User.Columns.name.asc).fetchAll($0)
        }.removeDuplicates().values(in: pool).makeAsyncIterator()
        let first = try await events.next()
        XCTAssertEqual(first?.count, 1)

        // We want to assert that internal statements from the core extension still
        // update GRDB value observations.
        try await database.disconnectAndClear()
        let second = try await events.next()
        XCTAssertEqual(second?.count, 0)
    }

    func testShouldThrowErrorsFromPowerSync() async throws {
        do {
            try await database.execute(
                sql: "INSERT INTO non_existent_table(id, name) VALUES(uuid(), ?)",
                parameters: ["one"]
            )
            XCTFail("Should throw error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("non_existent_table")) // Expected
        }
    }

    func testGRDBUpdatesFromGRDB() async throws {
        let expectation = XCTestExpectation(description: "Watch changes")

        // Create an actor to handle concurrent mutations
        actor ResultsStore {
            private var results: Set<String> = []

            func append(_ names: [String]) {
                results.formUnion(names)
            }

            func getResults() -> Set<String> {
                results
            }

            func count() -> Int {
                results.count
            }
        }

        let resultsStore = ResultsStore()

        let watchTask = Task { [pool] in
            guard let pool = pool else {
                XCTFail("Database pool is nil")
                return
            }

            let observation = ValueObservation.tracking {
                try User.order(User.Columns.name.asc).fetchAll($0)
            }

            for try await users in observation.values(in: pool) {
                await resultsStore.append(users.map { $0.name })
                if await resultsStore.count() == 2 {
                    expectation.fulfill()
                }
            }
        }

        try await pool.write { database in
            try User(
                id: UUID().uuidString,
                name: "one",
            ).insert(database)
        }

        try await pool.write { database in
            try User(
                id: UUID().uuidString,
                name: "two",
            ).insert(database)
        }

        await fulfillment(of: [expectation], timeout: 5)
        watchTask.cancel()
    }
    
    func testCustomLogger() async throws {
        try await database.get("SELECT 1", mapper: { row in })

        let warningIndex = logs.getLogs().firstIndex(
            where: { value in
                value.contains("debug: Opened connection. SQLite version")
            }
        )

        XCTAssert(warningIndex! >= 0)
    }

    func testBindValues() async throws {
        try await database.readLock { lease in
            try lease.get(
                sql: "SELECT ?, ?, ?, ?, ?, ?, typeof(?), typeof(?)",
                parameters: [
                    nil,
                    false,
                    Int32(32),
                    Int64(64),
                    3.14,
                    "hello",
                    Data(),
                    Data([1, 2, 3])
                ],
                mapper: { cursor in
                    XCTAssertEqual(cursor.getStringOptional(index: 0), nil)
                    XCTAssertEqual(try cursor.getBoolean(index: 1), false)
                    XCTAssertEqual(try cursor.getInt(index: 2), 32)
                    XCTAssertEqual(try cursor.getInt(index: 3), 64)
                    XCTAssertEqual(try cursor.getDouble(index: 4), 3.14)
                    XCTAssertEqual(try cursor.getString(index: 5), "hello")
                    XCTAssertEqual(try cursor.getString(index: 6), "blob")
                    XCTAssertEqual(try cursor.getString(index: 7), "blob")
                }
            )
        }
    }
}

final class TestLogWriterAdapter: LogWriterProtocol,
    // The shared state is guarded by the DispatchQueue
    @unchecked Sendable
{
    private let queue = DispatchQueue(label: "TestLogWriterAdapter")

    private var logs = [String]()

    func getLogs() -> [String] {
        queue.sync {
            logs
        }
    }

    func log(severity: LogSeverity, message: String, tag: String?) {
        queue.sync {
            logs.append("\(severity): \(message) \(tag != nil ? "\(tag!)" : "")")
        }
    }
}
