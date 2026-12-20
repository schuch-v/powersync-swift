import Foundation
#if canImport(Darwin)
import notify
#elseif canImport(Glibc)
import Dispatch
import Glibc
#endif

/// Cross-process change transport for a database file, built on Darwin notifications, the
/// same mechanism Core Data uses for its remote-change notifications.
///
/// PowerSync's update hooks only observe writes made through the local connection pool. When
/// several processes share a database file (an app and its widgets or App Intents
/// extensions), each process records the tables it changed in the `ps_swift_updates` table
/// and posts this signal; the others read the new rows and re-emit those tables on their
/// `tableUpdates` so `watch` queries re-run and the upload client checks `ps_crud`.
///
/// Darwin notifications carry no payload and are coalesced under pressure, which is fine:
/// the payload lives in `ps_swift_updates`, and each receiver tracks the highest row id it
/// has consumed. Deliveries to the posting process itself are not suppressed here either; that
/// is handled where the rows are read, by ignoring this process's own `author`, so a process
/// never wakes itself.
///
/// Linux has no notification service. There the signal is a marker file in the per-user
/// runtime directory (`$XDG_RUNTIME_DIR/powersync`, or `/tmp/powersync-<uid>` when that is not
/// set): posting opens the marker for writing and closes it again, and listeners watch the
/// directory with inotify for that one name. The marker stays empty, is never truncated or
/// removed, and nothing is written next to the database. Its name is derived from the
/// standardized absolute database path, so every process sharing the database has to open it
/// with the same path: two paths that reach the same file through a symlink name two markers.
/// The runtime directory has to be owned by the user and accessible by them only (mode 0700).
///
/// The Linux transport needs the processes to run as the same user, with the same runtime
/// directory, on a filesystem inotify can watch. It does not work across users, or on
/// filesystems that do not deliver inotify events, such as Windows mounts under WSL. When
/// the runtime directory cannot be used, `start` says so through the logger and nothing is
/// reported.
///
/// The watch follows the directory it was armed on. If the runtime directory is moved, deleted
/// or replaced, posts go to whatever the path names now while the listener still watches the old
/// directory, and the database has to be reopened for it to follow.
final class CrossProcessChangeSignal: @unchecked Sendable {
    private let logger: any LoggerProtocol

#if canImport(Darwin)
    private let name: String
    private var token: Int32 = NOTIFY_TOKEN_INVALID
    private let queue = DispatchQueue(label: "powersync.cross-process-signal")
#else
    /// The directory holding the marker, or `nil` when no usable one was found.
    private let directory: String?
    private let unavailableReason: String?
    private let markerName: String
    private let queue = DispatchQueue(label: "powersync.cross-process-signal")
    /// Held while events are read and reported, so that ``stop()`` waits for a report in
    /// progress and no report can follow it.
    private let lock = NSLock()
    private var inotify: Int32 = -1
    private var source: DispatchSourceRead?
    private var onChange: (@Sendable () -> Void)?
    private var isStopped = false
    private var didReportPostFailure = false

    private var markerPath: String? {
        directory.map { "\($0)/\(markerName)" }
    }
#endif

    /// - Parameter runtimeDirectory: The directory holding the marker. Only used on Linux,
    ///   where `nil` resolves the directory of the current user. Tests pass their own.
    init(databasePath: String, logger: any LoggerProtocol, runtimeDirectory: String? = nil) {
        self.logger = logger
        // Stable across processes: both sides derive the name from the same absolute path.
#if canImport(Darwin)
        let canonical = URL(fileURLWithPath: databasePath).standardizedFileURL.path
        self.name = "com.powersync.changes.\(Self.fnv1a(canonical))"
#else
        let canonical = URL(fileURLWithPath: databasePath).standardizedFileURL.path
        self.markerName = "\(Self.fnv1a(canonical)).powersync-signal"
        do {
            if let runtimeDirectory {
                try CrossProcessRuntimeDirectory.validate(runtimeDirectory)
                self.directory = runtimeDirectory
            } else {
                self.directory = try CrossProcessRuntimeDirectory.resolve()
            }
            self.unavailableReason = nil
        } catch {
            self.directory = nil
            self.unavailableReason = String(describing: error)
        }
#endif
    }

    /// Starts listening; `onChange` runs on a private queue for every notification, including
    /// the ones caused by this process's own posts. Callers are expected to throttle it: the
    /// notification carries no information, so handling several of them at once is the same as
    /// handling one.
    ///
    /// On Linux the watch is armed before `onChange` is called once, so changes recorded
    /// before the watch existed are not missed.
    func start(onChange: @escaping @Sendable () -> Void) {
#if canImport(Darwin)
        guard token == NOTIFY_TOKEN_INVALID else {
            return
        }
        let status = notify_register_dispatch(name, &token, queue) { _ in
            onChange()
        }
        if status != NOTIFY_STATUS_OK {
            logger.warning(
                "could not register cross-process change signal (status \(status)); "
                    + "changes from other processes will not wake watch queries",
                tag: "CrossProcessChangeSignal"
            )
            token = NOTIFY_TOKEN_INVALID
        }
#else
        lock.lock()
        defer { lock.unlock() }
        guard source == nil, !isStopped else {
            return
        }
        guard let directory, let markerPath else {
            reportUnavailable(unavailableReason ?? "no runtime directory")
            return
        }

        do {
            try Self.ensureMarker(path: markerPath)
        } catch {
            reportUnavailable(String(describing: error))
            return
        }

        let inotify = inotify_init1(Int32(IN_CLOEXEC | IN_NONBLOCK))
        guard inotify >= 0 else {
            reportUnavailable("inotify_init1: \(String(cString: strerror(errno)))")
            return
        }
        let watch = directory.withCString { inotify_add_watch(inotify, $0, Self.watchMask) }
        guard watch >= 0 else {
            let reason = "inotify_add_watch: \(String(cString: strerror(errno)))"
            close(inotify)
            reportUnavailable(reason)
            return
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: inotify, queue: queue)
        // Weak, so that the watch does not keep the signal alive: dropping the last reference
        // releases it, even without `stop()`. The call holds a strong reference for its
        // duration, so `deinit` can only run once `readEvents()` has returned and released
        // the lock `stop()` needs.
        source.setEventHandler { [weak self] in
            self?.readEvents()
        }
        source.setCancelHandler {
            close(inotify)
        }
        self.inotify = inotify
        self.source = source
        self.onChange = onChange
        source.resume()

        onChange()
#endif
    }

    /// Posts the signal; called after a write recorded the tables it changed.
    func post() {
#if canImport(Darwin)
        notify_post(name)
#else
        guard let markerPath else {
            return
        }
        let fd = open(markerPath, Self.markerOpenFlags, 0o600)
        guard fd >= 0 else {
            reportPostFailure(String(cString: strerror(errno)))
            return
        }
        // Closing a descriptor that was opened for writing is what watchers see. Nothing is
        // written and the file is not truncated.
        close(fd)
#endif
    }

    /// The queue the watch runs on, so a test can wait for work on it to finish.
    var watchQueue: DispatchQueue { queue }

    func stop() {
#if canImport(Darwin)
        if token != NOTIFY_TOKEN_INVALID {
            notify_cancel(token)
            token = NOTIFY_TOKEN_INVALID
        }
#else
        lock.lock()
        isStopped = true
        let source = self.source
        self.source = nil
        lock.unlock()
        // The cancel handler closes the inotify descriptor.
        source?.cancel()
#endif
    }

    deinit {
        stop()
    }

    /// FNV-1a 64-bit, hex-encoded: deterministic and dependency-free.
    private static func fnv1a(_ input: String) -> String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return String(hash, radix: 16)
    }

#if !canImport(Darwin)
    /// Opens for writing without following a symlink, blocking on a FIFO, or truncating.
    private static let markerOpenFlags = Int32(O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    private static let watchMask = UInt32(IN_CLOSE_WRITE | IN_CREATE | IN_MOVED_TO)

    /// Creates the marker if it is missing, and otherwise makes sure it is a regular file this
    /// user owns. An existing marker is only read, so checking it does not report a write.
    private static func ensureMarker(path: String) throws {
        let created = open(path, markerOpenFlags | O_EXCL, 0o600)
        if created >= 0 {
            close(created)
            return
        }
        guard errno == EEXIST else {
            throw CrossProcessSignalUnavailable(reason: "could not create \(path): \(String(cString: strerror(errno)))")
        }

        let existing = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard existing >= 0 else {
            throw CrossProcessSignalUnavailable(reason: "could not open \(path): \(String(cString: strerror(errno)))")
        }
        defer { close(existing) }
        var info = stat()
        guard fstat(existing, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
            throw CrossProcessSignalUnavailable(reason: "\(path) is not a regular file owned by this user")
        }
    }

    private func readEvents() {
        lock.lock()
        defer { lock.unlock() }
        guard !isStopped, let onChange else {
            return
        }

        // Only the fixed-size headers and the entry names are read; no content is involved.
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var shouldReport = false
        while true {
            let count = buffer.withUnsafeMutableBytes { read(inotify, $0.baseAddress, $0.count) }
            guard count > 0 else {
                break
            }

            let events = Self.scanEvents(buffer, count: count, markerName: markerName)
            if events.overflowed {
                // Which events were dropped is unknown, so ask for a full catch-up read.
                logger.debug("cross-process change events overflowed; reading the update log", tag: "CrossProcessChangeSignal")
            }
            shouldReport = shouldReport || events.mentionMarker || events.overflowed
        }

        if shouldReport {
            onChange()
        }
    }

    /// Whether the inotify events in the first `count` bytes of `buffer` mention `markerName`,
    /// and whether events were lost to a queue overflow.
    static func scanEvents(_ buffer: [UInt8], count: Int, markerName: String) -> (mentionMarker: Bool, overflowed: Bool) {
        var mentionMarker = false
        var overflowed = false
        let headerSize = MemoryLayout<inotify_event>.size
        var offset = 0
        while offset + headerSize <= count {
            let event = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: inotify_event.self) }
            let nameStart = offset + headerSize
            let nameLength = Int(event.len)
            if event.mask & UInt32(IN_Q_OVERFLOW) != 0 {
                overflowed = true
            } else if nameLength > 0, nameStart + nameLength <= count {
                let name = buffer[nameStart ..< nameStart + nameLength].prefix { $0 != 0 }
                if String(decoding: name, as: UTF8.self) == markerName {
                    mentionMarker = true
                }
            }
            offset = nameStart + nameLength
        }
        return (mentionMarker, overflowed)
    }

    private func reportUnavailable(_ reason: String) {
        logger.warning(
            "cross-process change notifications are unavailable (\(reason)); "
                + "changes from other processes will not wake watch queries",
            tag: "CrossProcessChangeSignal"
        )
    }

    /// Reports the first failed post only: a marker that cannot be opened would otherwise warn
    /// on every write.
    private func reportPostFailure(_ reason: String) {
        lock.lock()
        defer { lock.unlock() }
        guard !didReportPostFailure else {
            return
        }
        didReportPostFailure = true
        logger.warning(
            "could not post the cross-process change signal (\(reason)); "
                + "changes from other processes will not wake watch queries",
            tag: "CrossProcessChangeSignal"
        )
    }
#endif
}

#if !canImport(Darwin)
struct CrossProcessSignalUnavailable: Error, CustomStringConvertible {
    let reason: String

    var description: String {
        reason
    }
}

/// The per-user directory that holds the cross-process notification markers.
enum CrossProcessRuntimeDirectory {
    /// `$XDG_RUNTIME_DIR/powersync` when that variable names a usable directory, otherwise
    /// `/tmp/powersync-<uid>`. The directory is created if needed and validated either way.
    static func resolve() throws -> String {
        var candidates: [String] = []
        if let xdg = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"], xdg.hasPrefix("/") {
            candidates.append("\(xdg)/powersync")
        }
        candidates.append("/tmp/powersync-\(geteuid())")

        var reasons: [String] = []
        for path in candidates {
            do {
                if mkdir(path, 0o700) != 0, errno != EEXIST {
                    throw CrossProcessSignalUnavailable(reason: "could not create \(path): \(String(cString: strerror(errno)))")
                }
                try validate(path)
                return path
            } catch {
                reasons.append(String(describing: error))
            }
        }
        throw CrossProcessSignalUnavailable(reason: reasons.joined(separator: "; "))
    }

    /// The directory has to be a directory this user owns, not a symlink, and accessible by
    /// this user only (mode 0700). Opened without following a symlink, so the check applies to
    /// the directory itself.
    static func validate(_ path: String) throws {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw CrossProcessSignalUnavailable(reason: "could not open \(path): \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw CrossProcessSignalUnavailable(reason: "could not inspect \(path): \(String(cString: strerror(errno)))")
        }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw CrossProcessSignalUnavailable(reason: "\(path) is not a directory")
        }
        guard info.st_uid == geteuid() else {
            throw CrossProcessSignalUnavailable(reason: "\(path) is owned by another user")
        }
        guard info.st_mode & 0o777 == 0o700 else {
            let mode = String(info.st_mode & 0o777, radix: 8)
            throw CrossProcessSignalUnavailable(reason: "\(path) is not private to this user (mode \(mode))")
        }
    }
}
#endif
