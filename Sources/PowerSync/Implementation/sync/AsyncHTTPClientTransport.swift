#if os(Linux)
import AsyncHTTPClient
import Foundation
import FoundationNetworking
import NIOCore
import NIOHTTP1

/// The transport matches `URLSession.shared`'s request timeout: a request that goes 60 seconds
/// without producing data fails. `timeout.connect` bounds connection setup, `timeout.read` bounds
/// the wait for the response head and for each chunk after it, and the deadline passed to
/// `execute` bounds the whole wait for the response head of one request.
private let requestTimeout = TimeAmount.seconds(60)

/// The largest body ``AsyncHTTPClientTransport/readFully(request:)`` buffers. Checkpoint responses
/// are a few bytes of JSON, so this only bounds what a misbehaving service can make the client
/// allocate.
private let maximumResponseBodyBytes = 1024 * 1024

/// How many redirects are followed before giving up.
private let maximumRedirects = 5

/// The sync client's HTTP transport on Linux, backed by AsyncHTTPClient.
///
/// This is the counterpart of `URLSession`, which the SDK uses on Apple platforms. It is not
/// configurable from the outside: `SyncClientConfiguration` has no `urlSession` on Linux, so
/// there is no public transport type callers could pass in.
///
/// Response bodies are streamed on demand and never buffered in full. The transport does not
/// advertise `Accept-Encoding`, so servers send uncompressed responses.
///
/// Redirects are followed only while they stay on the origin of the original request (same
/// scheme, host and port). A redirect to another origin, or from `https` to `http`, is returned
/// to the caller as the response it is: the sync request carries credentials and a body that
/// must not be replayed to another server or in the clear.
struct AsyncHTTPClientTransport: PowerSyncUrlSession {
    typealias Response = StreamedResponseBytes

    /// The transport used by connections that don't provide an HTTP client of their own.
    ///
    /// Like `URLSession.shared`, it lives as long as the process does. Its connections are
    /// pooled per host and closed once they are idle.
    static let shared = AsyncHTTPClientTransport(
        httpClient: HTTPClient(eventLoopGroupProvider: .singleton, configuration: .powerSync)
    )

    let httpClient: HTTPClient

    func readStreamed(request: URLRequest) async throws -> (HTTPURLResponse, StreamedResponseBytes) {
        let (response, url) = try await execute(request)
        return (try Self.httpResponse(from: response, url: url), StreamedResponseBytes(response: response))
    }

    func readFully(request: URLRequest) async throws -> (HTTPURLResponse, Data) {
        let (response, url) = try await execute(request)
        let httpResponse = try Self.httpResponse(from: response, url: url)
        guard (200 ..< 300).contains(httpResponse.statusCode) else {
            // Callers only use the status code of a failed request. Not reading the body ends the
            // request right away, instead of waiting for a body that may never end.
            return (httpResponse, Data())
        }

        let body = try await response.body.collect(upTo: maximumResponseBodyBytes)
        return (httpResponse, Data(body.readableBytesView))
    }

    /// Sends `request` and returns the response with the URL it came from, following redirects
    /// that stay on the request's origin.
    private func execute(_ request: URLRequest) async throws -> (HTTPClientResponse, URL) {
        guard let origin = request.url else {
            throw PowerSyncError.operationFailed(message: "Cannot send a request without a URL")
        }

        var url = origin
        var clientRequest = Self.clientRequest(from: request, url: origin)
        for _ in 0 ... maximumRedirects {
            let response = try await httpClient.execute(clientRequest, deadline: .now() + requestTimeout)
            guard let target = Self.redirectTarget(of: response, relativeTo: url) else {
                return (response, url)
            }
            guard Self.isSameOrigin(origin, target) else {
                return (response, url)
            }

            clientRequest = Self.clientRequest(for: clientRequest, redirectedTo: target, status: response.status)
            url = target
        }

        throw PowerSyncError.operationFailed(message: "Too many redirects while sending a request to \(origin)")
    }

    private static func clientRequest(from request: URLRequest, url: URL) -> HTTPClientRequest {
        var clientRequest = HTTPClientRequest(url: url.absoluteString)
        clientRequest.method = .init(rawValue: request.httpMethod ?? "GET")
        for (name, value) in request.allHTTPHeaderFields ?? [:] {
            clientRequest.headers.add(name: name, value: value)
        }
        if let body = request.httpBody {
            clientRequest.body = .bytes(body)
        }
        return clientRequest
    }

    /// The location a redirect response points at, if the response is one.
    private static func redirectTarget(of response: HTTPClientResponse, relativeTo url: URL) -> URL? {
        let redirectStatuses: Set<HTTPResponseStatus> = [
            .movedPermanently, .found, .seeOther, .temporaryRedirect, .permanentRedirect
        ]
        guard redirectStatuses.contains(response.status),
              let location = response.headers.first(name: "Location")
        else {
            return nil
        }
        return URL(string: location, relativeTo: url)?.absoluteURL
    }

    /// Whether `target` has the same scheme, host and port as `origin`.
    ///
    /// Requiring the same scheme is what keeps an `https` request from being redirected to
    /// `http`; requiring the same host and port keeps credentials and the request body from
    /// being replayed to another server.
    static func isSameOrigin(_ origin: URL, _ target: URL) -> Bool {
        func port(of url: URL) -> Int? {
            url.port ?? (url.scheme == "https" ? 443 : url.scheme == "http" ? 80 : nil)
        }
        return origin.scheme == target.scheme && origin.host == target.host && port(of: origin) == port(of: target)
    }

    /// The request to send to `target`, applying the method rules `URLSession` applies: 303 turns
    /// the request into a GET, 301 and 302 turn a POST into a GET, and 307 and 308 repeat the
    /// request as it was.
    private static func clientRequest(
        for request: HTTPClientRequest,
        redirectedTo target: URL,
        status: HTTPResponseStatus
    ) -> HTTPClientRequest {
        let becomesGet: Bool
        switch status {
        case .seeOther:
            becomesGet = request.method != .HEAD
        case .movedPermanently, .found:
            becomesGet = request.method == .POST
        default:
            becomesGet = false
        }

        var redirected = HTTPClientRequest(url: target.absoluteString)
        redirected.headers = request.headers
        if becomesGet {
            redirected.method = .GET
            redirected.headers.remove(name: "Content-Length")
            redirected.headers.remove(name: "Content-Type")
        } else {
            redirected.method = request.method
            redirected.body = request.body
        }
        return redirected
    }

    private static func httpResponse(from response: HTTPClientResponse, url: URL) throws -> HTTPURLResponse {
        var headerFields: [String: String] = [:]
        for header in response.headers where headerFields[header.name] == nil {
            // Repeated headers keep their first value, which is what `HTTPURLResponse` exposes.
            headerFields[header.name] = header.value
        }

        guard let httpResponse = HTTPURLResponse(
            url: url,
            statusCode: Int(response.status.code),
            httpVersion: "HTTP/\(response.version.major).\(response.version.minor)",
            headerFields: headerFields
        ) else {
            throw PowerSyncError.operationFailed(
                message: "Received an invalid HTTP response (status code \(response.status.code))"
            )
        }
        return httpResponse
    }
}

extension HTTPClient.Configuration {
    fileprivate static let powerSync: HTTPClient.Configuration = {
        var configuration = HTTPClient.Configuration()
        configuration.timeout = .init(connect: requestTimeout, read: requestTimeout)
        // The transport follows redirects itself, to keep them on the request's origin.
        configuration.redirectConfiguration = .disallow
        return configuration
    }()
}

/// The bytes of a streamed response body, as they are read from the network.
///
/// AsyncHTTPClient delivers the body in chunks and only asks the connection for the next one
/// once the previous chunk has been consumed, so this never holds more than a single chunk.
struct StreamedResponseBytes: AsyncSequence, Sendable {
    typealias Element = UInt8

    private let response: HTTPClientResponse

    init(response: HTTPClientResponse) {
        self.response = response
    }

    func makeAsyncIterator() -> Iterator {
        Iterator(response: response)
    }

    struct Iterator: AsyncIteratorProtocol {
        // Holding the response keeps the request, and the connection it is using, alive for as
        // long as the body is being read.
        private let response: HTTPClientResponse
        private var chunks: HTTPClientResponse.Body.AsyncIterator
        private var chunk: ByteBufferView?
        private var offset = 0

        init(response: HTTPClientResponse) {
            self.response = response
            self.chunks = response.body.makeAsyncIterator()
        }

        mutating func next() async throws -> UInt8? {
            while true {
                // A cancelled consumer must not keep applying buffered sync lines.
                try Task.checkCancellation()

                if let chunk, offset < chunk.count {
                    defer { offset += 1 }
                    return chunk[chunk.startIndex + offset]
                }

                guard let next = try await chunks.next() else {
                    return nil
                }
                chunk = next.readableBytesView
                offset = 0
            }
        }
    }
}
#endif
