@testable import PowerSync
import XCTest

final class AttachmentTests: XCTestCase {
    private var database: PowerSyncDatabaseProtocol!
    private var schema: Schema!

    override func setUp() async throws {
        try await super.setUp()
        schema = Schema(tables: [
            Table(name: "users", columns: [
                .text("name"),
                .text("email"),
                .text("photo_id")
            ]),
            createAttachmentTable(name: "attachments")
        ])

        database = PowerSyncDatabase(
            schema: schema,
            dbFilename: ":memory:"
        )
        try await database.disconnectAndClear()
    }

    override func tearDown() async throws {
        try await database.disconnectAndClear()
        database = nil
        try await super.tearDown()
    }

    func getAttachmentDirectory() -> String {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("attachments").path
    }

    func testAttachmentDownload() async throws {
        let queue = AttachmentQueue(
            db: database,
            remoteStorage: {
                struct MockRemoteStorage: RemoteStorageAdapter {
                    func uploadFile(
                        fileData _: Data,
                        attachment _: Attachment
                    ) async throws {}

                    /**
                     * Download a file from remote storage
                     */
                    func downloadFile(attachment _: Attachment) async throws -> Data {
                        return Data([1, 2, 3])
                    }

                    /**
                     * Delete a file from remote storage
                     */
                    func deleteFile(attachment _: Attachment) async throws {}
                }

                return MockRemoteStorage()
            }(),
            attachmentsDirectory: getAttachmentDirectory(),
            watchAttachments: { [database = database!] in
                try database.watch(options: WatchOptions(
                    sql: "SELECT photo_id FROM users WHERE photo_id IS NOT  NULL",
                    mapper: { cursor in try WatchedAttachmentItem(
                        id: cursor.getString(name: "photo_id"),
                        fileExtension: "jpg"
                    ) }
                ))
            }
        )

        try await queue.startSync()

        // Create a user which has a photo_id associated.
        // This will be treated as a download since no attachment record was created.
        // saveFile creates the attachment record before the updates are made.
        _ = try await database.execute(
            sql: "INSERT INTO users (id, name, email, photo_id) VALUES (uuid(), 'steven', 'steven@example.com', uuid())",
            parameters: []
        )

        let attachmentRecord = try await waitForMatch(
            iteratorGenerator: { [database = database!] in try database.watch(
                options: WatchOptions(
                    sql: "SELECT * FROM attachments",
                    mapper: { cursor in try Attachment.fromCursor(cursor) }
                )) },
            where: { results in results.first?.state == AttachmentState.synced },
            timeout: 5
        ).first

//         The file should exist
        let localData = try await queue.localStorage.readFile(filePath: attachmentRecord!.localUri!)
        XCTAssertEqual(localData.count, 3)

        try await queue.clearQueue()
        try await queue.close()
    }

    func testAttachmentUpload() async throws {
        actor MockRemoteStorage: RemoteStorageAdapter {
            public var uploadCalled = false

            func wasUploadCalled() -> Bool {
                return uploadCalled
            }

            func uploadFile(
                fileData _: Data,
                attachment _: Attachment
            ) async throws {
                uploadCalled = true
            }

            /**
             * Download a file from remote storage
             */
            func downloadFile(attachment _: Attachment) async throws -> Data {
                return Data([1, 2, 3])
            }

            /**
             * Delete a file from remote storage
             */
            func deleteFile(attachment _: Attachment) async throws {}
        }

        let mockedRemote = MockRemoteStorage()

        let queue = AttachmentQueue(
            db: database,
            remoteStorage: mockedRemote,
            attachmentsDirectory: getAttachmentDirectory(),
            watchAttachments: { [database = database!] in try database.watch(options: WatchOptions(
                sql: "SELECT photo_id FROM users WHERE photo_id IS NOT  NULL",
                mapper: { cursor in try WatchedAttachmentItem(
                    id: cursor.getString(name: "photo_id"),
                    fileExtension: "jpg"
                ) }
            )) }
        )

        try await queue.startSync()

        _ = try await queue.saveFile(
            data: Data([3, 4, 5]),
            mediaType: "image/jpg",
            fileExtension: "jpg"
        ) { transaction, attachment in
            _ = try transaction.execute(
                sql: "INSERT INTO users (id, name, email, photo_id) VALUES (uuid(), 'john', 'j@j.com', ?)",
                parameters: [attachment.id]
            )
        }

        _ = try await waitForMatch(
            iteratorGenerator: { [database = database!] in
                try database.watch(
                    options: WatchOptions(
                        sql: "SELECT * FROM attachments",
                        mapper: { cursor in try Attachment.fromCursor(cursor) }
                    ))
            },
            where: { results in results.first?.state == AttachmentState.synced },
            timeout: 5
        ).first

        let uploadCalled = await mockedRemote.wasUploadCalled()
        // Upload should have been called
        XCTAssertTrue(uploadCalled)

        try await queue.clearQueue()
        try await queue.close()
    }

    func testAttachmentInitVerification() async throws {
        actor MockRemoteStorage: RemoteStorageAdapter {
            func uploadFile(
                fileData _: Data,
                attachment _: Attachment
            ) async throws {}

            func downloadFile(attachment _: Attachment) async throws -> Data {
                return Data([1, 2, 3])
            }

            func deleteFile(attachment _: Attachment) async throws {}
        }

        // Create an attachments record which has an invalid local_uri
        let attachmentsDirectory = getAttachmentDirectory()

        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: attachmentsDirectory),
            withIntermediateDirectories: true,
            attributes: nil
        )

        let filename = "test.jpeg"

        try Data("1".utf8).write(
            to: URL(fileURLWithPath: attachmentsDirectory).appendingPathComponent(filename)
        )
        try await database.execute(
            sql: """
            INSERT OR REPLACE INTO 
                attachments (id, timestamp, filename, local_uri, media_type, size, state, has_synced, meta_data) 
            VALUES
                (uuid(), ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            parameters: [
                Date().ISO8601Format(),
                filename,
                // This is a broken local_uri
                URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("not_attachments/test.jpeg").path,
                "application/jpeg",
                1,
                AttachmentState.synced.rawValue,
                1,
                ""
            ]
        )

        let mockedRemote = MockRemoteStorage()

        let queue = AttachmentQueue(
            db: database,
            remoteStorage: mockedRemote,
            attachmentsDirectory: attachmentsDirectory,
            watchAttachments: { [database = database!] in try database.watch(options: WatchOptions(
                sql: "SELECT photo_id FROM users WHERE photo_id IS NOT  NULL",
                mapper: { cursor in try WatchedAttachmentItem(
                    id: cursor.getString(name: "photo_id"),
                    fileExtension: "jpg"
                ) }
            )) }
        )

        try await queue.waitForInit()

        // the attachment should have been corrected in the init
        let attachments = try await queue.attachmentsService.withContext { context in
            try await context.getAttachments()
        }

        guard let firstAttachment = attachments.first else {
            XCTFail("Could not find the attachment record")
            return
        }

        XCTAssert(firstAttachment.localUri == URL(fileURLWithPath: attachmentsDirectory).appendingPathComponent(filename).path)
    }

    func testSyncTriggersAreThrottled() async throws {
        let transfers = TransferRecorder()
        let gate = TransferGate()
        let service = SyncingService(
            remoteStorage: GatedRemoteStorage(transfers: transfers, gate: gate),
            localStorage: FileManagerStorageAdapter(),
            attachmentsService: SilentAttachmentService(
                inner: AttachmentServiceImpl(
                    db: database,
                    tableName: "attachments",
                    logger: DefaultLogger(minSeverity: .warning),
                    maxArchivedCount: 100
                )
            ),
            logger: DefaultLogger(minSeverity: .warning),
            getLocalUri: { filename in
                URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("attachments-throttle")
                    .appendingPathComponent(filename)
                    .path
            },
            errorHandler: RetrySyncErrorHandler(),
            syncThrottle: 1.5
        )
        try await insertAttachment(localUri: nil, state: .queuedDownload)

        do {
            try await service.startSync(period: 60)

            // The first trigger syncs right away, without waiting for the throttle interval.
            try await service.triggerSync()
            try await waitForTransfer(1, in: transfers, timeout: 0.75)

            // Triggers sent while that transfer is still running are merged into one more sync.
            for _ in 0 ..< 5 {
                try await service.triggerSync()
            }
            await gate.open()
            try await waitForTransfer(2, in: transfers, timeout: 3)

            // The merged sync waited for the throttle interval, counted from the start of the
            // first.
            XCTAssertGreaterThanOrEqual(transfers.secondsBetweenStarts(of: 1, and: 2), 1.25)

            // No third sync follows the merged one.
            try await expectNoTransfer(after: 2, in: transfers, within: 2)

            // A stopped service does not sync, and can be started again.
            try await service.stopSync()
            try await service.triggerSync()
            try await expectNoTransfer(after: 2, in: transfers, within: 2)

            try await service.startSync(period: 60)
            try await service.triggerSync()
            try await waitForTransfer(3, in: transfers, timeout: 0.75)

            try await service.close()
        } catch {
            // A failed step must not leave a transfer waiting on the gate, or the service
            // running.
            await gate.open()
            try? await service.close()
            throw error
        }
    }

    func testWaitForInitResolvesForConcurrentWaiters() async throws {
        try await insertAttachment(localUri: "/nonexistent/photo.jpg", state: .synced)
        // Initialization checks the file system, which waits here until the test lets it finish.
        let gate = TransferGate()
        let queue = makeQueue(localStorage: StubLocalStorage(exists: { _ in
            await gate.wait()
            return false
        }))

        let results = try await waitForInitResults(of: queue, waiters: 3, beforeOpening: gate)
        XCTAssertEqual(results.count, 3)
        for result in results {
            if case .failure(let error) = result {
                XCTFail("waitForInit should have succeeded, got \(error)")
            }
        }
    }

    func testWaitForInitPropagatesInitializationErrors() async throws {
        try await insertAttachment(localUri: "/nonexistent/photo.jpg", state: .synced)
        let gate = TransferGate()
        let queue = makeQueue(localStorage: StubLocalStorage(exists: { _ in
            await gate.wait()
            throw PowerSyncAttachmentError.ioError(NSError(domain: "AttachmentTests", code: 1))
        }))

        let results = try await waitForInitResults(of: queue, waiters: 3, beforeOpening: gate)
        XCTAssertEqual(results.count, 3)
        for result in results {
            guard case .failure(let error) = result else {
                XCTFail("waitForInit should have thrown")
                continue
            }
            guard case .ioError = error as? PowerSyncAttachmentError else {
                XCTFail("waitForInit should have thrown the initialization error, got \(error)")
                continue
            }
        }
    }

    private func insertAttachment(localUri: String?, state: AttachmentState) async throws {
        try await database.execute(
            sql: """
            INSERT INTO attachments (id, timestamp, filename, local_uri, media_type, size, state, has_synced, meta_data)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            parameters: ["attachment-1", 1, "attachment-1.jpg", localUri, "image/jpg", 0, state.rawValue, 0, ""]
        )
    }

    private func makeQueue(localStorage: any LocalStorageAdapter) -> AttachmentQueue {
        AttachmentQueue(
            db: database,
            remoteStorage: NoopRemoteStorage(),
            attachmentsDirectory: getAttachmentDirectory(),
            watchAttachments: { AsyncThrowingStream<[WatchedAttachmentItem], Error> { _ in } },
            localStorage: localStorage
        )
    }

    /// Starts `waiters` calls to `waitForInit` and lets initialization finish once the queue has
    /// registered every one of them, so they are all waiting when the result arrives. Bounded:
    /// a registration that never arrives fails the test instead of hanging it, and the gate is
    /// opened either way so nothing is left waiting on initialization.
    private func waitForInitResults(
        of queue: AttachmentQueue,
        waiters: Int,
        beforeOpening gate: TransferGate
    ) async throws -> [Result<Void, Error>] {
        let registrations = WaiterRegistrations(expected: waiters)
        await queue.setWaitForInitRegistrationHook { registrations.record() }

        let results = Task<[Result<Void, Error>], any Error> {
            await withTaskGroup(of: Result<Void, Error>.self, returning: [Result<Void, Error>].self) { group in
                for _ in 0 ..< waiters {
                    group.addTask {
                        do {
                            try await queue.waitForInit()
                            return .success(())
                        } catch {
                            return .failure(error)
                        }
                    }
                }

                await registrations.waitForAll()
                await gate.open()

                var results: [Result<Void, Error>] = []
                for await result in group {
                    results.append(result)
                }
                return results
            }
        }
        do {
            return try await taskResult(of: results, within: 5)
        } catch {
            await gate.open()
            throw error
        }
    }

    private func waitForTransfer(_ ordinal: Int, in transfers: TransferRecorder, timeout: TimeInterval) async throws {
        try await withTimeout(seconds: timeout) {
            // Subscribe first, so a transfer that starts in between is not missed.
            let started = transfers.events.subscribe()
            if transfers.count >= ordinal {
                return
            }
            for await transfer in started where transfer >= ordinal {
                return
            }
            throw UnexpectedTransferError(ordinal: 0)
        }
    }

    private func expectNoTransfer(after ordinal: Int, in transfers: TransferRecorder, within seconds: TimeInterval) async throws {
        do {
            try await withTimeout(seconds: seconds) {
                // Subscribe first, so a transfer that starts in between is not missed.
                let started = transfers.events.subscribe()
                // A transfer that already started is not replayed to a new subscription, so it
                // has to be read from the count. Without this it would look like a quiet window.
                if transfers.count > ordinal {
                    throw UnexpectedTransferError(ordinal: transfers.count)
                }
                for await transfer in started where transfer > ordinal {
                    throw UnexpectedTransferError(ordinal: transfer)
                }
            }
            XCTFail("the transfer stream ended")
        } catch is TimedOutError {
            // Expected: no transfer started within the window.
        } catch {
            XCTFail("unexpected transfer: \(error)")
        }
    }
}

/// The real attachment service, without its change notifications: the test drives the service
/// with explicit triggers.
private actor SilentAttachmentService: AttachmentServiceProtocol {
    private let inner: any AttachmentServiceProtocol

    init(inner: any AttachmentServiceProtocol) {
        self.inner = inner
    }

    func watchActiveAttachments() async throws -> AsyncThrowingStream<[String], Error> {
        AsyncThrowingStream { _ in }
    }

    func withContext<R: Sendable>(
        callback: @Sendable @escaping (AttachmentContext) async throws -> R
    ) async throws -> R {
        try await inner.withContext(callback: callback)
    }
}

/// Counts the transfers a service starts, and lets a test wait for them.
private final class TransferRecorder: @unchecked Sendable {
    private let state = Mutex((count: 0, starts: [Int: UInt64]()))
    let events = BroadcastStream<Int>()

    var count: Int {
        state.withLock { $0.count }
    }

    /// Records the start of a transfer and returns its ordinal.
    func record() -> Int {
        let now = DispatchTime.now().uptimeNanoseconds
        let ordinal = state.withLock { state in
            state.count += 1
            state.starts[state.count] = now
            return state.count
        }
        events.dispatch(event: ordinal)
        return ordinal
    }

    /// How much time passed between the starts of two transfers.
    func secondsBetweenStarts(of first: Int, and second: Int) -> Double {
        state.withLock { state in
            guard let first = state.starts[first], let second = state.starts[second] else {
                return 0
            }
            return Double(second - first) / 1_000_000_000
        }
    }
}

/// Counts the waiters the queue registers for its initialization result, so a test can wait
/// until all of them are waiting.
private final class WaiterRegistrations: @unchecked Sendable {
    private let expected: Int
    private let lock = NSLock()
    private var count = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(expected: Int) {
        self.expected = expected
    }

    /// Called by the queue, on the queue, once a waiter has been registered.
    func record() {
        lock.lock()
        count += 1
        let resumed = count >= expected ? waiters : []
        if !resumed.isEmpty {
            waiters.removeAll()
        }
        lock.unlock()
        for waiter in resumed {
            waiter.resume()
        }
    }

    func waitForAll() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if count >= expected {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

/// Holds transfers until a test opens it.
private actor TransferGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        for waiter in waiters {
            waiter.resume()
        }
        waiters.removeAll()
    }

    func wait() async {
        if isOpen {
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

/// A remote storage whose downloads wait for ``TransferGate`` and then fail, so every sync run
/// starts one transfer and the attachment stays queued.
private struct GatedRemoteStorage: RemoteStorageAdapter {
    let transfers: TransferRecorder
    let gate: TransferGate

    func uploadFile(fileData _: Data, attachment _: Attachment) async throws {}

    func downloadFile(attachment _: Attachment) async throws -> Data {
        _ = transfers.record()
        await gate.wait()
        throw TransferFailed()
    }

    func deleteFile(attachment _: Attachment) async throws {}
}

private struct TransferFailed: Error {}

private struct UnexpectedTransferError: Error {
    let ordinal: Int
}

/// Keeps failed transfers queued, so they are retried by the next sync run.
private struct RetrySyncErrorHandler: SyncErrorHandler {
    func onDownloadError(attachment _: Attachment, error _: Error) async -> Bool { true }

    func onUploadError(attachment _: Attachment, error _: Error) async -> Bool { true }

    func onDeleteError(attachment _: Attachment, error _: Error) async -> Bool { true }
}

/// A remote storage that does nothing.
private struct NoopRemoteStorage: RemoteStorageAdapter {
    func uploadFile(fileData _: Data, attachment _: Attachment) async throws {}

    func downloadFile(attachment _: Attachment) async throws -> Data { Data() }

    func deleteFile(attachment _: Attachment) async throws {}
}

/// A local storage adapter that answers `fileExists` with a fixed result, and does nothing else.
private struct StubLocalStorage: LocalStorageAdapter {
    let exists: @Sendable (String) async throws -> Bool

    func fileExists(filePath: String) async throws -> Bool {
        try await exists(filePath)
    }

    func saveFile(filePath _: String, data _: Data) async throws -> Int64 { 0 }

    func readFile(filePath _: String, mediaType _: String?) async throws -> Data { Data() }

    func deleteFile(filePath _: String) async throws {}

    func makeDir(path _: String) async throws {}

    func rmDir(path _: String) async throws {}

    func copyFile(sourcePath _: String, targetPath _: String) async throws {}
}

public enum WaitForMatchError: Error {
    case timeout(lastError: Error? = nil)
    case predicateFail(message: String)
}

public func waitForMatch<T: Sendable, E: Error>(
    iteratorGenerator: @Sendable @escaping () throws -> AsyncThrowingStream<T, E>,
    where predicate: @Sendable @escaping (T) -> Bool,
    timeout: TimeInterval
) async throws -> T {
    let timeoutNanoseconds = UInt64(timeout * 1_000_000_000)

    return try await withThrowingTaskGroup(of: T.self) { group in
        // Task to wait for a matching value
        group.addTask { [iteratorGenerator] in
            for try await value in try iteratorGenerator() where predicate(value) {
                return value
            }
            throw WaitForMatchError.timeout() // stream ended before match
        }

        // Task to enforce timeout
        group.addTask {
            try await Task.sleep(nanoseconds: timeoutNanoseconds)
            throw WaitForMatchError.timeout()
        }

        // First one to succeed or fail
        let result = try await group.next()
        group.cancelAll()
        return result!
    }
}
