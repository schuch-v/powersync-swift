#if os(Linux)
import Foundation
@testable import PowerSync
import Testing

/// The sync client against a real HTTP server on loopback, over the transport the SDK uses on
/// Linux. The mocked-transport equivalents of these flows live in `SyncTests`.
@Suite("Linux sync integration", .timeLimit(.minutes(1)))
struct LinuxSyncIntegrationTests {
    @Test func appliesASyncedRow() async throws {
        let server = try LoopbackHTTPServer { request, connection in
            switch request.target {
            case "/sync/stream":
                connection.sendHead(contentType: "application/x-ndjson")
                connection.sendChunk(syncLine(.fullCheckpoint(Checkpoint(
                    last_op_id: "1",
                    buckets: [BucketChecksum(bucket: "a", checksum: 0)]
                ))))
                connection.sendChunk(syncLine(.syncDataBucket(SyncDataBucket(bucket: "a", data: [
                    OplogEntry(
                        checksum: 0,
                        op_id: "1",
                        object_id: "1",
                        object_type: "users",
                        op: .put,
                        data: "{\"name\":\"Ada\"}"
                    )
                ]))))
                connection.sendChunk(syncLine(.checkpointComplete(lastOpId: "1")))
                // A sync service keeps the stream open until the client disconnects.
                connection.waitForClose(timeout: 10)
            case "/write-checkpoint2.json":
                connection.sendResponse(
                    contentType: "application/json",
                    body: "{\"data\":{\"write_checkpoint\":\"1\"}}"
                )
            default:
                connection.sendResponse(status: 404, contentType: "application/json", body: "{}")
            }
        }
        defer { server.stop() }

        let db = openDatabase()
        let connector = LoopbackConnector(endpoint: server.url)
        try await db.connect(connector: connector, options: ConnectOptions())
        try await db.waitForFirstSync()

        #expect(db.currentStatus.connected)
        let names = try await db.getAll("SELECT name FROM users") { try $0.getString(index: 0) }
        #expect(names == ["Ada"])

        try await db.close()
    }

    @Test func invalidatesCredentialsOnUnauthorized() async throws {
        let streamRequests = Counter()
        let server = try LoopbackHTTPServer { request, connection in
            guard request.target == "/sync/stream" else {
                connection.sendResponse(status: 404, contentType: "application/json", body: "{}")
                return
            }
            guard streamRequests.increment() > 1 else {
                connection.sendResponse(status: 401, contentType: "application/json", body: "{}")
                return
            }
            connection.sendHead(contentType: "application/x-ndjson")
            connection.waitForClose(timeout: 10)
        }
        defer { server.stop() }

        let db = openDatabase()
        let connector = LoopbackConnector(endpoint: server.url)
        try await db.connect(connector: connector, options: ConnectOptions(retryDelay: 0.1))

        // The second stream request only succeeds with credentials fetched again, so being
        // connected means they were: wait for the status, then read the count once.
        await waitForStatus(db.currentStatus) { $0.connected }
        #expect(connector.fetchCredentialsCalls >= 2)

        try await db.close()
    }

    @Test func postsCheckpointRequests() async throws {
        let server = try LoopbackHTTPServer { request, connection in
            switch request.target {
            case "/sync/stream":
                connection.sendHead(contentType: "application/x-ndjson")
                connection.waitForClose(timeout: 10)
            case "/sync/checkpoint-request":
                let payload = try? StreamingSyncClient.jsonDecoder.decode(
                    CheckpointRequestPayload.self,
                    from: request.body
                )
                let id = payload?.checkpoint_request_id ?? 0
                connection.sendResponse(
                    contentType: "application/json",
                    body: "{\"data\":{\"checkpoint_request_id\":\"\(id)\"}}"
                )
            default:
                connection.sendResponse(status: 404, contentType: "application/json", body: "{}")
            }
        }
        defer { server.stop() }

        let db = openDatabase()
        let connector = LoopbackConnector(endpoint: server.url)
        try await db.connect(connector: connector, options: ConnectOptions(checkpointMode: .requests()))
        _ = try await db.requestCheckpoint()

        // The stream seeds the request counter when it is established, and the explicit request
        // is posted afterwards.
        let posted = server.receivedRequests.filter { $0.target == "/sync/checkpoint-request" }
        #expect(posted.count == 2)
        for request in posted {
            let payload = try StreamingSyncClient.jsonDecoder.decode(CheckpointRequestPayload.self, from: request.body)
            #expect(!payload.client_id.isEmpty)
            #expect(payload.checkpoint_request_id > 0)
        }

        try await db.close()
    }

    private func openDatabase() -> any PowerSyncDatabaseProtocol {
        PowerSyncDatabase(
            schema: Schema(tables: [Table(name: "users", columns: [.text("name")])]),
            dbFilename: ":memory:",
            logger: DefaultLogger(minSeverity: .warning)
        )
    }

    private func syncLine(_ line: SyncLine) -> String {
        var encoded = try! StreamingSyncClient.jsonEncoder.encode(line)
        encoded.append(10) // newline
        return String(decoding: encoded, as: UTF8.self)
    }
}

/// A backend connector for a `LoopbackHTTPServer` acting as the PowerSync service.
private final class LoopbackConnector: PowerSyncBackendConnectorProtocol {
    private let endpoint: URL
    private let fetchCount = Mutex(0)

    var fetchCredentialsCalls: Int {
        fetchCount.withLock { $0 }
    }

    init(endpoint: URL) {
        self.endpoint = endpoint
    }

    func fetchCredentials() async throws -> PowerSyncCredentials? {
        fetchCount.withLock { $0 += 1 }
        return PowerSyncCredentials(endpoint: endpoint.absoluteString, token: "test-token")
    }

    func uploadData(database: any PowerSyncDatabaseProtocol) async throws {
        let transaction = try await database.getNextCrudTransaction()
        try await transaction?.complete()
    }
}

/// A count a handler running on another thread can increment.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    /// Increments the count and returns its new value.
    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}
#endif
