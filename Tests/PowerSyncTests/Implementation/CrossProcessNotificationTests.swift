#if os(Linux)
import Foundation
import Glibc
@testable import PowerSync
import Testing

/// The Linux cross-process signal is an empty marker in a per-user runtime directory, watched
/// with inotify. These tests drive it directly, and across a real process boundary, in a private
/// runtime directory of their own so they never touch the one the test process itself uses.
@Suite("Cross-process notification", .timeLimit(.minutes(2)))
struct CrossProcessNotificationTests {
    /// Where the test and the writer process it starts exchange their runtime directory.
    static let directoryEnvironmentKey = "POWERSYNC_CROSS_PROCESS_DIRECTORY"

    @Test func armsOnceAndReportsEveryPostToEveryListener() async throws {
        let directory = try makeRuntimeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let first = ReportCounter()
        let second = ReportCounter()
        let a = startSignal(databasePath: "/db/shared.db", in: directory) { first.record() }
        let b = startSignal(databasePath: "/db/shared.db", in: directory) { second.record() }
        defer { a.stop(); b.stop() }

        // Arming reports once, so changes recorded before the watch existed are read.
        #expect(first.value == 1)
        #expect(second.value == 1)

        a.post()
        try await first.waitForReports(2)
        try await second.waitForReports(2)
        #expect(first.value == 2)
        #expect(second.value == 2)
    }

    @Test func leavesOtherEntriesInTheDirectoryUntouched() async throws {
        let directory = try makeRuntimeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let unrelated = "\(directory)/someone-elses-file"
        try Data("keep me".utf8).write(to: URL(fileURLWithPath: unrelated))

        let reports = ReportCounter()
        let signal = startSignal(databasePath: "/db/shared.db", in: directory) { reports.record() }
        signal.post()
        try await reports.waitForReports(2)
        signal.stop()

        let marker = try markerPath(in: directory)
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory)
            .map { "\(directory)/\($0)" }
            .sorted()
        #expect(entries == [marker, unrelated].sorted())
        #expect(try String(contentsOfFile: unrelated, encoding: .utf8) == "keep me")
        // The marker is created empty and stays empty.
        let size = try FileManager.default.attributesOfItem(atPath: marker)[.size] as? Int
        #expect(size == 0)
    }

    @Test func reportsOnlyEventsForItsMarker() {
        let marker = "0123456789abcdef.powersync-signal"
        let other = inotifyEvent(mask: IN_CLOSE_WRITE, name: "someone-elses-file")
        let ours = inotifyEvent(mask: IN_CLOSE_WRITE, name: marker)
        let overflow = inotifyEvent(mask: IN_Q_OVERFLOW, name: "")

        #expect(CrossProcessChangeSignal.scanEvents(other, count: other.count, markerName: marker).mentionMarker == false)
        #expect(CrossProcessChangeSignal.scanEvents(ours, count: ours.count, markerName: marker).mentionMarker)
        // Lost events are unknown, so they always ask for a catch-up read.
        #expect(CrossProcessChangeSignal.scanEvents(overflow, count: overflow.count, markerName: marker).overflowed)
        // Two events in one read, for another entry and for the marker.
        let both = other + ours
        #expect(CrossProcessChangeSignal.scanEvents(both, count: both.count, markerName: marker).mentionMarker)
    }

    @Test func keepsReportingWhenTheMarkerIsReplaced() async throws {
        let directory = try makeRuntimeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let reports = ReportCounter()
        let signal = startSignal(databasePath: "/db/shared.db", in: directory) { reports.record() }
        defer { signal.stop() }

        let marker = try markerPath(in: directory)
        unlink(marker)
        signal.post()
        try await reports.waitForReports(2)
        #expect(FileManager.default.fileExists(atPath: marker))
    }

    @Test func refusesAMarkerThatIsNotARegularFile() async throws {
        let directory = try makeRuntimeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let reports = ReportCounter()
        let signal = startSignal(databasePath: "/db/shared.db", in: directory) { reports.record() }
        defer { signal.stop() }

        // Replacing the marker creates an entry under the marker's name, which the watch reports.
        // Each replacement is waited for, so what follows measures the refused post alone.
        let marker = try markerPath(in: directory)
        unlink(marker)
        mkfifo(marker, 0o600)
        try await reports.waitForReports(2)
        signal.post() // Refused without blocking: there is no reader on the FIFO.
        // A refused post opens nothing, so no event can follow it.
        #expect(reports.value == 2)

        unlink(marker)
        symlink("/etc/passwd", marker)
        try await reports.waitForReports(3)
        signal.post() // Refused: the symlink is not followed.
        #expect(reports.value == 3)

        unlink(marker)
        signal.post() // A regular marker is created again, and reported.
        try await reports.waitForReports(4)
    }

    @Test func reportsNothingAfterStop() async throws {
        let directory = try makeRuntimeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let reports = ReportCounter()
        let signal = startSignal(databasePath: "/db/shared.db", in: directory) { reports.record() }
        signal.post()
        try await reports.waitForReports(2)

        // `stop()` waits for a report in progress, and a cancelled watch cannot report, so the
        // count is final here.
        signal.stop()
        for _ in 0 ..< 50 {
            signal.post()
        }
        #expect(reports.value == 2)
    }

    @Test func isReleasedWithoutStop() throws {
        let directory = try makeRuntimeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        weak var released: CrossProcessChangeSignal?
        do {
            let signal = startSignal(databasePath: "/db/shared.db", in: directory) {}
            released = signal
        }
        // Nothing else holds the signal: the watch must not keep it alive.
        #expect(released == nil)
    }

    @Test func isReleasedOnTheWatchQueue() async throws {
        let directory = try makeRuntimeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let reports = ReportCounter()
        let holder = SignalHolder()
        // The report drops the last reference, so the signal is released on the watch's own
        // queue, right after the report.
        var signal: CrossProcessChangeSignal? = startSignal(databasePath: "/db/shared.db", in: directory) {
            reports.record()
            holder.signal = nil
        }
        let queue = try #require(signal?.watchQueue)
        holder.signal = signal
        holder.released = signal
        signal?.post()
        signal = nil
        try await reports.waitForReports(2)

        // Work submitted to the watch's queue runs after the report has finished, and so after
        // the release it causes. Were that to deadlock, this would time out.
        try await withTimeout(seconds: 5) {
            await withCheckedContinuation { continuation in
                queue.async { continuation.resume() }
            }
        }
        #expect(holder.released == nil)
    }

    @Test func refusesRuntimeDirectoriesThatAreNotPrivate() throws {
        let directory = try makeRuntimeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let unsafeModes: [mode_t] = [0o750, 0o770, 0o755, 0o701]
        for mode in unsafeModes {
            let path = "\(directory)/mode-\(String(mode, radix: 8))"
            mkdir(path, 0o700)
            chmod(path, mode)
            let logger = RecordingLogger()
            let signal = CrossProcessChangeSignal(databasePath: "/db/shared.db", logger: logger, runtimeDirectory: path)
            signal.start {}
            #expect(logger.warnings.contains { $0.contains("unavailable") }, "mode \(String(mode, radix: 8)) should be refused")
        }

        let privatePath = "\(directory)/private"
        mkdir(privatePath, 0o700)
        let logger = RecordingLogger()
        let signal = CrossProcessChangeSignal(databasePath: "/db/shared.db", logger: logger, runtimeDirectory: privatePath)
        signal.start {}
        signal.stop()
        #expect(logger.warnings.isEmpty)
    }

    @Test func saysWhenNotificationsAreUnavailable() {
        let logger = RecordingLogger()
        let signal = CrossProcessChangeSignal(
            databasePath: "/db/shared.db",
            logger: logger,
            runtimeDirectory: "/proc/powersync-does-not-exist"
        )
        signal.start {}
        signal.post()
        #expect(logger.warnings.contains { $0.contains("unavailable") })
    }

    @Test func deliversWritesFromAnotherProcess() async throws {
        let directory = try makeRuntimeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        // Both processes use this as their runtime directory, which has to be private to them.
        let runtimeDirectory = "\(directory)/runtime"
        try makePrivateDirectory(runtimeDirectory)

        // Whatever happens below, the writer and its pipes are gone when this test returns.
        let writer = try startWriter(in: directory)
        defer { writer.stop() }

        // The writer announces itself once its pool, and with it its marker, exists. Its output
        // ending without that line is a failure, not a sign that it is ready.
        try await writer.waitForReady()

        // The observer's pool arms its watch before it runs the first query, so this first value
        // means the listener is armed. Only then may the writer commit: a write that came earlier
        // would be delivered by the catch-up when the watch is armed, and would prove nothing
        // about the signal itself.
        let observer = Self.makeDatabase(path: "\(directory)/shared.db", runtimeDirectory: runtimeDirectory)
        let counts = try observer.watch(sql: "SELECT COUNT(*) FROM item", parameters: []) { try $0.getInt(index: 0) }
        #expect(try await nextValue(of: counts, within: 30) == [0])

        writer.send("go")
        #expect(try await nextValue(of: counts, within: 30) == [1])

        #expect(writer.waitForExit(within: 30) == 0)
        try await observer.close(deleteDatabase: true)
    }

    @Test func failsWhenTheWriterEndsBeforeItIsReady() async throws {
        let directory = try makeRuntimeDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        // A process that runs no test at all: its output ends without a readiness line, which
        // has to fail the wait instead of passing it.
        let writer = try startWriter(in: directory, filter: "NoSuchTest")
        defer { writer.stop() }
        await #expect(throws: WriterError.self) { try await writer.waitForReady() }
    }

    // MARK: - Helpers

    static func makeDatabase(path: String, runtimeDirectory: String?) -> any PowerSyncDatabaseProtocol {
        let logger = DefaultLogger(minSeverity: .warning)
        return PowerSyncDatabaseImpl(
            identifier: "cross-process-\(UUID().uuidString)",
            activeInstanceStore: DatabaseGroupCollection(),
            logger: logger,
            pool: AsyncConnectionPool(
                location: .atPath(path),
                logger: logger,
                crossProcessSignal: CrossProcessChangeSignal(
                    databasePath: path,
                    logger: logger,
                    runtimeDirectory: runtimeDirectory
                )
            ),
            customHttpClient: nil,
            schema: Schema(tables: [Table(name: "item", columns: [.text("title")])])
        )
    }

    private func makeRuntimeDirectory() throws -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("cross-process-\(UUID().uuidString)", isDirectory: true)
            .path
        try makePrivateDirectory(path)
        return path
    }

    /// Starts the process that writes to the shared database.
    private func startWriter(
        in directory: String,
        filter: String = "CrossProcessNotificationWriter"
    ) throws -> WriterProcess {
        try WriterProcess(in: directory, filter: filter)
    }

    /// Creates a directory that only its owner can use, whatever the umask is.
    private func makePrivateDirectory(_ path: String) throws {
        guard mkdir(path, 0o700) == 0, chmod(path, 0o700) == 0 else {
            throw TestDirectoryError(path: path, reason: String(cString: strerror(errno)))
        }
    }

    /// The next value a watch emits, or ``TimedOutError`` if none arrives within `seconds`.
    private func nextValue<Row: Sendable>(
        of stream: AsyncThrowingStream<[Row], any Error>,
        within seconds: TimeInterval
    ) async throws -> [Row]? {
        try await withTimeout(seconds: seconds) {
            var iterator = stream.makeAsyncIterator()
            return try await iterator.next()
        }
    }

    private func startSignal(
        databasePath: String,
        in directory: String,
        onChange: @escaping @Sendable () -> Void
    ) -> CrossProcessChangeSignal {
        let signal = CrossProcessChangeSignal(
            databasePath: databasePath,
            logger: DefaultLogger(minSeverity: .warning),
            runtimeDirectory: directory
        )
        signal.start(onChange: onChange)
        return signal
    }

    /// The one marker in `directory`.
    private func markerPath(in directory: String) throws -> String {
        let markers = try FileManager.default.contentsOfDirectory(atPath: directory)
            .filter { $0.hasSuffix(".powersync-signal") }
        #expect(markers.count == 1)
        return "\(directory)/\(markers[0])"
    }

    /// One inotify event as the kernel writes it: a fixed-size header, then the entry name
    /// padded with NUL bytes to a multiple of the header size.
    private func inotifyEvent(mask: Int32, name: String) -> [UInt8] {
        let nameBytes = Array(name.utf8)
        let headerSize = MemoryLayout<inotify_event>.size
        let paddedLength = (nameBytes.count + 1 + headerSize - 1) / headerSize * headerSize
        var bytes = [UInt8](repeating: 0, count: headerSize + paddedLength)
        bytes.withUnsafeMutableBytes { raw in
            let header = raw.baseAddress!.assumingMemoryBound(to: inotify_event.self)
            header.pointee.wd = 1
            header.pointee.mask = UInt32(mask)
            header.pointee.cookie = 0
            header.pointee.len = UInt32(paddedLength)
            raw.baseAddress!.advanced(by: headerSize).copyMemory(from: nameBytes, byteCount: nameBytes.count)
        }
        return bytes
    }
}

/// The other side of ``CrossProcessNotificationTests``: it only runs in the process that test
/// starts, and takes its instructions over that process's pipes.
@Suite("Cross-process notification writer")
struct CrossProcessNotificationWriter {
    @Test(.enabled(if: ProcessInfo.processInfo.environment[CrossProcessNotificationTests.directoryEnvironmentKey] != nil))
    func writesToTheSharedDatabase() async throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = try #require(environment[CrossProcessNotificationTests.directoryEnvironmentKey])
        let db = CrossProcessNotificationTests.makeDatabase(
            path: "\(directory)/shared.db",
            runtimeDirectory: "\(directory)/runtime"
        )

        // Open the pool, and with it create the marker, before announcing itself.
        _ = try await db.get(sql: "SELECT COUNT(*) FROM item", parameters: []) { try $0.getInt(index: 0) }
        FileHandle.standardOutput.write(Data("POWERSYNC-READY\n".utf8))

        let instruction = FileHandle.standardInput.availableData
        guard String(decoding: instruction.prefix { $0 != 10 }, as: UTF8.self) == "go" else {
            throw TestDirectoryError(path: "stdin", reason: "the parent did not send its go-ahead")
        }

        _ = try await db.execute(sql: "INSERT INTO item (id, title) VALUES (uuid(), ?)", parameters: ["external"])
        try await db.close()
    }
}

/// The process a test starts to write to the shared database, with the pipes it talks over.
private final class WriterProcess: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let reader: LineReader
    private let exited: DispatchSemaphore

    init(in directory: String, filter: String) throws {
        let exited = DispatchSemaphore(value: 0)
        self.exited = exited
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        process.arguments = ["--testing-library", "swift-testing", "--filter", filter]
        let writerEnvironment = [CrossProcessNotificationTests.directoryEnvironmentKey: directory]
        process.environment = ProcessInfo.processInfo.environment.merging(writerEnvironment) { _, new in new }
        let output = Pipe()
        process.standardOutput = output
        process.standardInput = input
        // The writer's own test output would otherwise be mixed into this run's.
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        reader = LineReader(handle: output.fileHandleForReading)
    }

    /// Waits for the writer's readiness line. Its output ending without one is a failure.
    func waitForReady() async throws {
        try await withTimeout(seconds: 60) {
            for await line in self.reader.lines {
                if line == "POWERSYNC-READY" {
                    return
                }
            }
            throw WriterError(message: "the writer process ended before it was ready")
        }
    }

    func send(_ line: String) {
        input.fileHandleForWriting.write(Data("\(line)\n".utf8))
    }

    /// The writer's exit status once it has exited within `seconds`, or `nil`.
    func waitForExit(within seconds: TimeInterval) -> Int32? {
        guard exited.wait(timeout: .now() + seconds) == .success else {
            return nil
        }
        return process.terminationStatus
    }

    /// Closes the pipes and ends the process, whatever state it is in. Safe to call more than
    /// once, so a test can call it from a `defer`.
    func stop() {
        try? input.fileHandleForWriting.close()
        reader.stop()
        guard process.isRunning else {
            return
        }
        process.terminate()
        if exited.wait(timeout: .now() + 5) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            exited.wait()
        }
    }
}

private struct WriterError: Error, CustomStringConvertible {
    let message: String

    var description: String {
        message
    }
}

private struct TestDirectoryError: Error, CustomStringConvertible {
    let path: String
    let reason: String

    var description: String {
        "\(path): \(reason)"
    }
}

/// Counts the reports a signal makes, and lets a test wait for the next one.
private final class ReportCounter: @unchecked Sendable {
    private let count = Mutex(0)
    private let events = BroadcastStream<Int>()

    var value: Int {
        count.withLock { $0 }
    }

    func record() {
        let next = count.withLock { count in
            count += 1
            return count
        }
        events.dispatch(event: next)
    }

    /// Waits until `expected` reports have been recorded.
    func waitForReports(_ expected: Int) async throws {
        try await withTimeout(seconds: 5) {
            // Subscribe first, so a report that happens in between is not missed.
            let events = self.events.subscribe()
            if self.value >= expected {
                return
            }
            for await report in events where report >= expected {
                return
            }
        }
    }
}

/// Holds the only strong reference to a signal, and a weak one so a test can see it go.
private final class SignalHolder: @unchecked Sendable {
    var signal: CrossProcessChangeSignal?
    weak var released: CrossProcessChangeSignal?
}

/// Collects the warnings a signal logs.
private final class RecordingLogger: LoggerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    var warnings: [String] {
        lock.lock()
        defer { lock.unlock() }
        return messages
    }

    func warning(_ message: String, tag _: String?) { record(message) }

    func error(_ message: String, tag _: String?) { record(message) }

    func info(_ message: String, tag _: String?) { record(message) }

    func debug(_ message: String, tag _: String?) { record(message) }

    func fault(_ message: String, tag _: String?) { record(message) }

    private func record(_ message: String) {
        lock.lock()
        messages.append(message)
        lock.unlock()
    }
}

/// Turns the lines a process writes to a pipe into an async sequence.
private final class LineReader: @unchecked Sendable {
    let lines: AsyncStream<String>

    private let handle: FileHandle
    private let continuation: AsyncStream<String>.Continuation
    private var buffer = Data()

    init(handle: FileHandle) {
        self.handle = handle
        var continuation: AsyncStream<String>.Continuation?
        lines = AsyncStream { continuation = $0 }
        self.continuation = continuation!

        handle.readabilityHandler = { [self] _ in
            let data = self.handle.availableData
            guard !data.isEmpty else {
                self.handle.readabilityHandler = nil
                self.continuation.finish()
                return
            }
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 10) {
                self.continuation.yield(String(decoding: buffer[..<newline], as: UTF8.self))
                buffer.removeSubrange(..<buffer.index(after: newline))
            }
        }
    }

    /// Stops reading. The pipe is closed once a read in progress has returned.
    func stop() {
        handle.readabilityHandler = nil
    }
}
#endif
