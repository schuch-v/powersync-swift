#if os(Linux)
import AsyncHTTPClient
import Foundation
import FoundationNetworking
@testable import PowerSync
import Testing

/// The AsyncHTTPClient-backed transport the SDK uses on Linux, tested against a real HTTP server
/// on loopback.
@Suite("AsyncHTTPClient transport", .timeLimit(.minutes(1)))
struct AsyncHTTPClientTransportTests {
    // MARK: - Sync lines

    @Test func streamsSyncLinesSplitAcrossChunks() async throws {
        let firstLineConsumed = Latch()
        let restSentTooLate = Latch()
        let server = try LoopbackHTTPServer { _, connection in
            connection.sendHead(contentType: "application/x-ndjson")
            // The first chunk ends in the middle of the second line, and the rest of that line
            // follows only once the client has read the first one. It therefore arrives in a
            // later read, and the line can only be delivered by joining the two. An empty line
            // is skipped, and a line may contain the unicode line separator the service does
            // not escape.
            connection.sendChunk("{\"n\":1}\n{\"n")
            if !firstLineConsumed.wait(timeout: 5) {
                restSentTooLate.open()
            }
            connection.sendChunk("\":2}\n")
            connection.sendChunk("\n{\"n\":3}\u{2028}tail\n")
            connection.sendEnd()
        }
        defer { server.stop() }

        let (response, lines) = try await receiveSyncLines(from: server)
        #expect(response.statusCode == 200)
        #expect(response.mimeType == "application/x-ndjson")
        var iterator = lines.makeAsyncIterator()
        #expect(text(of: try await iterator.next()) == "{\"n\":1}")
        firstLineConsumed.open()
        #expect(text(of: try await iterator.next()) == "{\"n\":2}")
        #expect(text(of: try await iterator.next()) == "{\"n\":3}\u{2028}tail")
        #expect(try await iterator.next() == nil)
        #expect(!restSentTooLate.isOpened, "the rest of the line should have followed the first line being read")
    }

    @Test func deliversEachLineBeforeTheResponseEnds() async throws {
        let firstLineConsumed = Latch()
        let consumedTooLate = Latch()
        let server = try LoopbackHTTPServer { _, connection in
            connection.sendHead(contentType: "application/x-ndjson")
            connection.sendChunk("{\"n\":1}\n")
            // The response only ends once the client has read the first line. A transport that
            // buffered the whole body before handing out lines would get here only after the
            // timeout, which fails the test instead of hanging it.
            if !firstLineConsumed.wait(timeout: 5) {
                consumedTooLate.open()
            }
            connection.sendChunk("{\"n\":2}\n")
            connection.sendEnd()
        }
        defer { server.stop() }

        let (_, lines) = try await receiveSyncLines(from: server)
        var iterator = lines.makeAsyncIterator()
        #expect(text(of: try await iterator.next()) == "{\"n\":1}")
        firstLineConsumed.open()
        #expect(text(of: try await iterator.next()) == "{\"n\":2}")
        #expect(try await iterator.next() == nil)
        #expect(!consumedTooLate.isOpened, "the first line was not delivered before the response ended")
    }

    @Test func sendsTheSyncRequest() async throws {
        let server = try LoopbackHTTPServer { _, connection in
            connection.sendHead(contentType: "application/x-ndjson")
            connection.sendEnd()
        }
        defer { server.stop() }

        _ = try await receiveSyncLines(from: server)

        let request = try #require(server.receivedRequests.first)
        #expect(request.method == "POST")
        #expect(request.target == "/sync/stream")
        #expect(request.header("Authorization") == "Token test-token")
        #expect(request.header("Content-Type") == "application/json")
        #expect(request.header("Accept") == "application/x-ndjson")
        #expect(request.header("User-Agent")?.hasPrefix("powersync-swift/") == true)
        #expect(String(decoding: request.body, as: UTF8.self) == "{\"buckets\":[]}")
    }

    @Test func requiresTheNdjsonContentType() async throws {
        let withParameters = try LoopbackHTTPServer { _, connection in
            connection.sendHead(contentType: "application/x-ndjson; charset=utf-8")
            connection.sendChunk("{\"n\":1}\n")
            connection.sendEnd()
        }
        defer { withParameters.stop() }

        let (_, lines) = try await receiveSyncLines(from: withParameters)
        #expect(try await collect(lines) == ["{\"n\":1}"])

        let json = try LoopbackHTTPServer { _, connection in
            connection.sendResponse(contentType: "application/json", body: "{}")
        }
        defer { json.stop() }

        let error = await #expect(throws: UnexpectedResponseError.self) {
            try await receiveSyncLines(from: json)
        }
        #expect(error?.response.statusCode == 200)
    }

    @Test func reportsUnauthorizedResponses() async throws {
        let server = try LoopbackHTTPServer { _, connection in
            connection.sendResponse(status: 401, contentType: "application/json", body: "{\"error\":\"nope\"}")
        }
        defer { server.stop() }

        // The sync client recognizes the 401 from this error and resets the credentials.
        let error = await #expect(throws: UnexpectedResponseError.self) {
            try await receiveSyncLines(from: server)
        }
        #expect(error?.response.statusCode == 401)

        let (response, body) = try await AsyncHTTPClientTransport.shared.client.readFully(
            request: syncRequest(to: server),
            logger: nil
        )
        #expect(response.statusCode == 401)
        #expect(body.isEmpty, "the body of a failed request is not read")
    }

    @Test func readsCheckpointResponses() async throws {
        let server = try LoopbackHTTPServer { _, connection in
            connection.sendResponse(
                contentType: "application/json",
                body: "{\"data\":{\"checkpoint_request_id\":\"7\"}}"
            )
        }
        defer { server.stop() }

        let request = syncRequest(to: server, path: "/sync/checkpoint-request")
        let (response, data) = try await AsyncHTTPClientTransport.shared.client.readFully(request: request, logger: nil)

        #expect(response.statusCode == 200)
        let decoded = try StreamingSyncClient.jsonDecoder.decode(CheckpointRequestResponse.self, from: data)
        #expect(decoded.data.checkpoint_request_id == 7)
    }

    @Test func rejectsOversizedCheckpointResponses() async throws {
        let server = try LoopbackHTTPServer { _, connection in
            // Announces more than the transport buffers, and never sends it.
            connection.sendHeadWithPendingBody(status: 200, contentType: "application/json", length: 2 * 1024 * 1024)
            connection.waitForClose(timeout: 10)
        }
        defer { server.stop() }

        let request = syncRequest(to: server, path: "/sync/checkpoint-request")
        await #expect(throws: (any Error).self) {
            try await AsyncHTTPClientTransport.shared.client.readFully(request: request, logger: nil)
        }
    }

    @Test func returnsErrorCheckpointResponsesWithoutReadingTheBody() async throws {
        let connectionClosed = Latch()
        let server = try LoopbackHTTPServer { _, connection in
            // An error response whose body never ends.
            connection.sendHead(status: 500, contentType: "application/json")
            connection.sendChunk("{\"error\":")
            if connection.waitForClose(timeout: 10) {
                connectionClosed.open()
            }
        }
        defer { server.stop() }

        let request = syncRequest(to: server, path: "/sync/checkpoint-request")
        let (response, body) = try await withTimeout(seconds: 5) {
            try await AsyncHTTPClientTransport.shared.client.readFully(request: request, logger: nil)
        }
        #expect(response.statusCode == 500)
        #expect(body.isEmpty)
        #expect(connectionClosed.wait(timeout: 5), "the request should have been ended")
    }

    // MARK: - Failures

    @Test func failsWhenTheStreamEndsMidLine() async throws {
        let server = try LoopbackHTTPServer { _, connection in
            connection.sendHead(contentType: "application/x-ndjson")
            connection.sendChunk("{\"n\":1}\n{\"n\":")
            connection.sendEnd()
        }
        defer { server.stop() }

        let (_, lines) = try await receiveSyncLines(from: server)
        await #expect(throws: UnexpectedEndOfStreamError.self) {
            try await collect(lines)
        }
    }

    @Test func failsWhenTheConnectionDrops() async throws {
        let server = try LoopbackHTTPServer { _, connection in
            connection.sendHead(contentType: "application/x-ndjson")
            connection.sendChunk("{\"n\":1}\n")
            // Drop the connection without terminating the chunked body.
            connection.close()
        }
        defer { server.stop() }

        let (_, lines) = try await receiveSyncLines(from: server)
        var iterator = lines.makeAsyncIterator()
        #expect(text(of: try await iterator.next()) == "{\"n\":1}")
        await #expect(throws: (any Error).self) {
            try await iterator.next()
        }
    }

    @Test func failsWhenTheServerStopsSending() async throws {
        let server = try LoopbackHTTPServer { _, connection in
            connection.sendHead(contentType: "application/x-ndjson")
            connection.sendChunk("{\"n\":1}\n")
            // Stay connected but silent, like a stalled service.
            connection.waitForClose(timeout: 10)
        }
        defer { server.stop() }

        var configuration = HTTPClient.Configuration()
        configuration.timeout = .init(read: .milliseconds(300))
        let httpClient = HTTPClient(eventLoopGroupProvider: .singleton, configuration: configuration)
        let transport = AsyncHTTPClientTransport(httpClient: httpClient)

        let (_, lines) = try await transport.client.receiveSyncLines(request: syncRequest(to: server), logger: nil)
        var iterator = lines.makeAsyncIterator()
        #expect(text(of: try await iterator.next()) == "{\"n\":1}")
        await #expect(throws: HTTPClientError.self) {
            try await iterator.next()
        }

        try await httpClient.shutdown()
    }

    // MARK: - Cancellation and early exit

    @Test func cancellationClosesTheConnection() async throws {
        let connectionClosed = Latch()
        let server = try LoopbackHTTPServer { _, connection in
            connection.sendHead(contentType: "application/x-ndjson")
            connection.sendChunk("{\"n\":1}\n")
            if connection.waitForClose(timeout: 10) {
                connectionClosed.open()
            }
        }
        defer { server.stop() }

        let request = syncRequest(to: server)
        let firstLineRead = Latch()
        let reader = Task {
            let (_, lines) = try await AsyncHTTPClientTransport.shared.client.receiveSyncLines(
                request: request,
                logger: nil
            )
            var iterator = lines.makeAsyncIterator()
            _ = try await iterator.next()
            firstLineRead.open()
            while try await iterator.next() != nil {}
        }

        #expect(firstLineRead.wait(timeout: 10))
        reader.cancel()
        await #expect(throws: CancellationError.self) {
            try await reader.value
        }
        #expect(connectionClosed.wait(timeout: 5))
    }

    @Test func droppingTheStreamClosesTheConnection() async throws {
        let connectionClosed = Latch()
        let server = try LoopbackHTTPServer { _, connection in
            connection.sendHead(contentType: "application/x-ndjson")
            connection.sendChunk("{\"n\":1}\n")
            if connection.waitForClose(timeout: 10) {
                connectionClosed.open()
            }
        }
        defer { server.stop() }

        let (_, lines) = try await receiveSyncLines(from: server)
        do {
            var iterator = lines.makeAsyncIterator()
            #expect(text(of: try await iterator.next()) == "{\"n\":1}")
        }

        #expect(connectionClosed.wait(timeout: 5))
    }

    @Test func reusesConnectionsForCompleteResponses() async throws {
        let server = try LoopbackHTTPServer { _, connection in
            connection.sendHead(contentType: "application/x-ndjson")
            connection.sendChunk("{\"n\":1}\n")
            connection.sendEnd()
        }
        defer { server.stop() }

        for _ in 0 ..< 2 {
            let (_, lines) = try await receiveSyncLines(from: server)
            _ = try await collect(lines)
        }

        #expect(server.receivedRequests.count == 2)
        #expect(server.acceptedConnections == 1)
    }

    // MARK: - Backpressure

    /// The consumer reads one line, waits until the server has sent the whole response, and then
    /// reads on: nothing sent while it was not reading is lost or reordered.
    @Test func keepsEveryLineWhenTheConsumerPauses() async throws {
        let lineCount = 400
        let everythingSent = Latch()
        let server = try LoopbackHTTPServer { _, connection in
            connection.sendHead(contentType: "application/x-ndjson")
            connection.sendChunk((0 ..< lineCount).map { "{\"n\":\($0)}\n" }.joined())
            connection.sendEnd()
            // The client only carries on once all of it is on the wire.
            everythingSent.open()
        }
        defer { server.stop() }

        let (_, lines) = try await receiveSyncLines(from: server)
        var iterator = lines.makeAsyncIterator()
        var received: [String] = []
        if let first = try await iterator.next() {
            received.append(text(of: first))
        }
        #expect(everythingSent.wait(timeout: 10), "the server should have sent the whole response")
        while let line = try await iterator.next() {
            received.append(text(of: line))
        }

        #expect(received == (0 ..< lineCount).map { "{\"n\":\($0)}" })
    }

    @Test func doesNotBufferTheWholeResponse() async throws {
        let totalBytes = 64 * 1024 * 1024
        let progress = ByteCounter()
        let server = try LoopbackHTTPServer { _, connection in
            connection.sendHead(contentType: "application/x-ndjson")
            let line = "{\"pad\":\"" + String(repeating: "x", count: 64 * 1024 - 16) + "\"}\n"
            var sent = 0
            while sent < totalBytes {
                guard connection.sendChunk(line) else {
                    return
                }
                sent += line.utf8.count
                progress.set(sent)
            }
            connection.sendEnd()
        }
        defer { server.stop() }

        // Without reading any of the body, the server must run out of room to send: the transport
        // only asks the connection for more once the previous chunk has been consumed.
        //
        // This is the one check that needs a real time window. A blocked writer is the absence
        // of progress, and the connection reports nothing while a write is blocked, so a stall
        // can only be seen as a byte count that stands still. The first window lets the buffers
        // fill; the second shows the server stays blocked instead of merely being slow, which is
        // what a transport reading ahead as fast as it can would not do.
        let (_, lines) = try await receiveSyncLines(from: server)
        try await Task.sleep(for: .milliseconds(500))
        let stalledAt = progress.value
        try await Task.sleep(for: .milliseconds(300))

        #expect(progress.value == stalledAt, "the server should be blocked on backpressure")
        #expect(stalledAt > 0, "the server should have sent something before stalling")
        #expect(stalledAt < totalBytes, "the response must not be buffered in full")

        // Reading the stalled response lets the server continue, with the stream still open. It
        // takes a few chunks before the transport asks the connection for more.
        var consumed = 0
        for try await _ in lines {
            consumed += 1
            if progress.value > stalledAt || consumed == 32 {
                break
            }
        }
        #expect(progress.value > stalledAt, "reading the response should let the server continue")
    }

    // MARK: - Redirects

    @Test func followsSameOriginRedirects() async throws {
        let server = try LoopbackHTTPServer { request, connection in
            guard request.target == "/redirect" else {
                connection.sendHead(contentType: "application/x-ndjson")
                connection.sendChunk("{\"n\":1}\n")
                connection.sendEnd()
                return
            }
            connection.sendResponse(
                status: 307,
                contentType: "text/plain",
                body: "",
                headers: ["Location": "/sync/stream"]
            )
        }
        defer { server.stop() }

        let (response, lines) = try await receiveSyncLines(from: server, path: "/redirect")
        #expect(response.statusCode == 200)
        #expect(response.url == server.url.appendingPathComponent("sync/stream"))
        #expect(try await collect(lines) == ["{\"n\":1}"])

        // The request is repeated as it was: same method, same body, same credentials.
        let forwarded = try #require(server.receivedRequests.last)
        #expect(forwarded.target == "/sync/stream")
        #expect(forwarded.method == "POST")
        #expect(String(decoding: forwarded.body, as: UTF8.self) == "{\"buckets\":[]}")
        #expect(forwarded.header("Authorization") == "Token test-token")
    }

    @Test func followsFoundRedirectsAsGetRequests() async throws {
        let server = try LoopbackHTTPServer { request, connection in
            guard request.target == "/redirect" else {
                connection.sendHead(contentType: "application/x-ndjson")
                connection.sendEnd()
                return
            }
            connection.sendResponse(
                status: 302,
                contentType: "text/plain",
                body: "",
                headers: ["Location": "/sync/stream"]
            )
        }
        defer { server.stop() }

        let (_, lines) = try await receiveSyncLines(from: server, path: "/redirect")
        #expect(try await collect(lines) == [])

        let forwarded = try #require(server.receivedRequests.last)
        #expect(forwarded.target == "/sync/stream")
        #expect(forwarded.method == "GET")
        #expect(forwarded.body.isEmpty)
        #expect(forwarded.header("Authorization") == "Token test-token")
    }

    @Test func doesNotFollowCrossOriginRedirects() async throws {
        let target = try LoopbackHTTPServer { _, connection in
            connection.sendHead(contentType: "application/x-ndjson")
            connection.sendChunk("{\"n\":1}\n")
            connection.sendEnd()
        }
        defer { target.stop() }

        let redirector = try LoopbackHTTPServer { _, connection in
            connection.sendResponse(
                status: 307,
                contentType: "text/plain",
                body: "",
                headers: ["Location": target.url.appendingPathComponent("sync/stream").absoluteString]
            )
        }
        defer { redirector.stop() }

        // The redirect is reported as the response it is, and the request, with its credentials
        // and body, is never sent to the other origin.
        let error = await #expect(throws: UnexpectedResponseError.self) {
            try await receiveSyncLines(from: redirector)
        }
        #expect(error?.response.statusCode == 307)
        #expect(error?.response.url == redirector.url.appendingPathComponent("sync/stream"))
        #expect(target.receivedRequests.isEmpty)
    }

    @Test func onlyFollowsRedirectsWithinOneOrigin() {
        let origin = URL(string: "https://sync.example.com/sync/stream")!
        func isSameOrigin(_ target: String) -> Bool {
            AsyncHTTPClientTransport.isSameOrigin(origin, URL(string: target)!)
        }

        #expect(isSameOrigin("https://sync.example.com/other"))
        #expect(isSameOrigin("https://sync.example.com:443/other"))
        // An https request is never redirected to http.
        #expect(!isSameOrigin("http://sync.example.com/sync/stream"))
        #expect(!isSameOrigin("https://other.example.com/sync/stream"))
        #expect(!isSameOrigin("https://sync.example.com:8443/sync/stream"))
    }

    // MARK: - Helpers

    private func receiveSyncLines(
        from server: LoopbackHTTPServer,
        path: String = "/sync/stream"
    ) async throws -> (HTTPURLResponse, SyncLineResponse) {
        try await AsyncHTTPClientTransport.shared.client.receiveSyncLines(
            request: syncRequest(to: server, path: path),
            logger: nil
        )
    }

    private func syncRequest(to server: LoopbackHTTPServer, path: String = "/sync/stream") -> URLRequest {
        var request = URLRequest(url: URL(string: path, relativeTo: server.url)!.absoluteURL)
        request.httpMethod = "POST"
        request.setValue("Token test-token", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/x-ndjson", forHTTPHeaderField: "Accept")
        request.setValue("powersync-swift/test", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data("{\"buckets\":[]}".utf8)
        return request
    }

    private func collect(_ lines: SyncLineResponse) async throws -> [String] {
        var collected: [String] = []
        for try await line in lines {
            collected.append(text(of: line))
        }
        return collected
    }

    private func text(of line: PowerSync.SyncLine) -> String {
        guard case .text(let contents) = line else {
            fatalError("Unexpected sync line: \(line)")
        }
        return contents
    }

    private func text(of line: PowerSync.SyncLine?) -> String? {
        line.map(text(of:))
    }
}

/// The number of bytes a handler on another thread has sent so far.
private final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return bytes
    }

    func set(_ bytes: Int) {
        lock.lock()
        self.bytes = bytes
        lock.unlock()
    }
}
#endif
