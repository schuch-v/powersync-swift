#if os(Linux)
import Foundation
import Glibc

/// A scripted HTTP/1.1 server on loopback, so the Linux HTTP transport can be tested against real
/// sockets.
///
/// The handler runs on a dedicated thread per connection and decides what is sent and when, which
/// is what lets tests split sync lines across chunks, stall a response, or drop a connection in
/// the middle of one.
final class LoopbackHTTPServer: @unchecked Sendable {
    /// An accepted connection.
    final class Connection: @unchecked Sendable {
        fileprivate let fd: Int32
        private let lock = NSLock()
        private var isClosed = false

        init(fd: Int32) {
            self.fd = fd
        }

        /// Sends bytes, blocking until all of them are written. Returns `false` once the peer is
        /// gone.
        @discardableResult
        func send(_ bytes: [UInt8]) -> Bool {
            var offset = 0
            return bytes.withUnsafeBytes { buffer -> Bool in
                while offset < buffer.count {
                    let written = Glibc.send(
                        fd,
                        buffer.baseAddress!.advanced(by: offset),
                        buffer.count - offset,
                        Int32(MSG_NOSIGNAL)
                    )
                    if written < 0 {
                        if errno == EINTR {
                            continue
                        }
                        return false
                    }
                    if written == 0 {
                        return false
                    }
                    offset += written
                }
                return true
            }
        }

        @discardableResult
        func send(_ string: String) -> Bool {
            send(Array(string.utf8))
        }

        /// The status line and headers of a chunked response.
        @discardableResult
        func sendHead(status: Int = 200, contentType: String? = nil, headers: [String: String] = [:]) -> Bool {
            let head = Self.head(status: status, contentType: contentType, headers: headers)
            return send(head + "Transfer-Encoding: chunked\r\n\r\n")
        }

        /// One chunk of a chunked response body.
        @discardableResult
        func sendChunk(_ string: String) -> Bool {
            let bytes = Array(string.utf8)
            return send(Array("\(String(bytes.count, radix: 16))\r\n".utf8) + bytes + Array("\r\n".utf8))
        }

        /// The terminating chunk of a chunked response body.
        @discardableResult
        func sendEnd() -> Bool {
            send("0\r\n\r\n")
        }

        /// A complete response with a `Content-Length` body.
        @discardableResult
        func sendResponse(
            status: Int = 200,
            contentType: String,
            body: String,
            headers: [String: String] = [:]
        ) -> Bool {
            let head = Self.head(status: status, contentType: contentType, headers: headers)
            return send(head + "Content-Length: \(body.utf8.count)\r\n\r\n" + body)
        }

        /// A response that announces a body of `length` bytes and then sends nothing more.
        @discardableResult
        func sendHeadWithPendingBody(status: Int, contentType: String, length: Int) -> Bool {
            let head = Self.head(status: status, contentType: contentType, headers: [:])
            return send(head + "Content-Length: \(length)\r\n\r\n")
        }

        /// Waits until the peer closes the connection. Returns `false` if it is still open after
        /// `timeout`.
        @discardableResult
        func waitForClose(timeout: TimeInterval) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            while true {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else {
                    return false
                }
                let ready = poll(&descriptor, 1, Int32(remaining * 1000))
                if ready < 0 {
                    if errno == EINTR {
                        continue
                    }
                    return true
                }
                if ready == 0 {
                    return false
                }
                descriptor.revents = 0

                var byte: UInt8 = 0
                let received = recv(fd, &byte, 1, 0)
                if received == 0 || (received < 0 && errno != EINTR && errno != EAGAIN) {
                    return true
                }
            }
        }

        func close() {
            lock.lock()
            defer { lock.unlock() }
            guard !isClosed else {
                return
            }
            isClosed = true
            _ = Glibc.close(fd)
        }

        private static func head(status: Int, contentType: String?, headers: [String: String]) -> String {
            var head = "HTTP/1.1 \(status) \(Self.reason(for: status))\r\n"
            if let contentType {
                head += "Content-Type: \(contentType)\r\n"
            }
            for (name, value) in headers {
                head += "\(name): \(value)\r\n"
            }
            return head
        }

        private static func reason(for status: Int) -> String {
            switch status {
            case 200: "OK"
            case 302: "Found"
            case 307: "Temporary Redirect"
            case 401: "Unauthorized"
            case 404: "Not Found"
            case 500: "Internal Server Error"
            default: "Status"
            }
        }
    }

    struct Request: Sendable {
        let method: String
        let target: String
        /// Header names are lowercased.
        let headers: [String: String]
        let body: Data

        func header(_ name: String) -> String? {
            headers[name.lowercased()]
        }
    }

    enum ServerError: Error {
        case setupFailed(String)
    }

    private let listenFD: Int32
    private let port: UInt16
    private let handler: @Sendable (Request, Connection) -> Void
    private let lock = NSLock()
    private var requests: [Request] = []
    private var connections = 0

    /// The base URL of the server, e.g. `http://127.0.0.1:34567`.
    var url: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    /// Every request the server has read so far, in order.
    var receivedRequests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    /// How many connections have been accepted, which tells whether a connection was reused.
    var acceptedConnections: Int {
        lock.lock()
        defer { lock.unlock() }
        return connections
    }

    init(handler: @escaping @Sendable (Request, Connection) -> Void) throws {
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        guard fd >= 0 else {
            throw ServerError.setupFailed("socket: \(String(cString: strerror(errno)))")
        }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0 // Let the kernel pick a free port.
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            let reason = String(cString: strerror(errno))
            _ = Glibc.close(fd)
            throw ServerError.setupFailed("bind/listen: \(reason)")
        }

        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &assigned) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            let reason = String(cString: strerror(errno))
            _ = Glibc.close(fd)
            throw ServerError.setupFailed("getsockname: \(reason)")
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: assigned.sin_port)
        self.handler = handler

        let thread = Thread { [self] in
            acceptConnections()
        }
        thread.name = "loopback-http-server"
        thread.start()
    }

    /// Stops accepting new connections. Connections already being served keep running until
    /// their handlers return.
    func stop() {
        // `shutdown` is what wakes up the thread blocked in `accept`; it closes the listener
        // itself when it returns.
        _ = Glibc.shutdown(listenFD, Int32(SHUT_RDWR))
    }

    private func acceptConnections() {
        defer { _ = Glibc.close(listenFD) }

        while true {
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR {
                    continue
                }
                return
            }

            lock.lock()
            connections += 1
            lock.unlock()

            let connection = Connection(fd: clientFD)
            let thread = Thread { [self] in
                serve(connection)
            }
            thread.name = "loopback-http-connection"
            thread.start()
        }
    }

    /// Serves requests on one connection until the peer closes it or a handler closes it.
    private func serve(_ connection: Connection) {
        defer { connection.close() }

        // Don't wait forever for a peer that connects without sending a request.
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(connection.fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        while let request = Self.readRequest(from: connection.fd) {
            lock.lock()
            requests.append(request)
            lock.unlock()

            handler(request, connection)
        }
    }

    private static func readRequest(from fd: Int32) -> Request? {
        var received = [UInt8]()
        var headerEnd: Range<Int>?
        while headerEnd == nil {
            guard let bytes = readSome(from: fd), !bytes.isEmpty else {
                return nil
            }
            received += bytes
            headerEnd = received.firstRange(of: Array("\r\n\r\n".utf8))
        }

        guard let headerEnd,
              let head = String(bytes: received[..<headerEnd.lowerBound], encoding: .utf8)
        else {
            return nil
        }
        var lines = head.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard !lines.isEmpty else {
            return nil
        }
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else {
            return nil
        }

        var headers: [String: String] = [:]
        for line in lines {
            guard let separator = line.firstIndex(of: ":") else {
                continue
            }
            headers[line[..<separator].trimmingCharacters(in: .whitespaces).lowercased()] =
                String(line[line.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
        }

        let contentLength = headers["content-length"].flatMap { Int($0) } ?? 0
        var body = received[headerEnd.upperBound...]
        while body.count < contentLength {
            guard let bytes = readSome(from: fd), !bytes.isEmpty else {
                return nil
            }
            body += bytes
        }

        return Request(
            method: String(requestLine[0]),
            target: String(requestLine[1]),
            headers: headers,
            body: Data(body.prefix(contentLength))
        )
    }

    private static func readSome(from fd: Int32) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
        if count <= 0 {
            return nil
        }
        return Array(buffer[..<count])
    }
}
#endif
