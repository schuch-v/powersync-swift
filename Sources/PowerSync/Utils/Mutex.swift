#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A backport of `Mutex` from the `Synchronization` module.
struct Mutex<T: ~Copyable>: @unchecked Sendable, ~Copyable {
#if canImport(Darwin)
    // We have to use pointer indirection to ensure the os_unfair_lock_t has a stable address.
    private let osLock = os_unfair_lock_t.allocate(capacity: 1)
#else
    // Linux uses a pthread mutex for the same reason: it needs a stable address, and
    // `Synchronization.Mutex` cannot be wrapped without changing this type's `sending` semantics.
    private let pthreadLock = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
#endif
    // This is behind a pointer to silence a compiler error about mutating its contents in a non-mutating func.
    private let value: UnsafeMutablePointer<T> = .allocate(capacity: 1)
    
    init(_ value: consuming T) {
#if canImport(Darwin)
        self.osLock.initialize(to: os_unfair_lock())
#else
        let status = pthread_mutex_init(self.pthreadLock, nil)
        precondition(status == 0, "Could not create a mutex: \(status)")
#endif
        self.value.initialize(to: value)
    }
    
    deinit {
#if canImport(Darwin)
        self.osLock.deinitialize(count: 1)
        self.osLock.deallocate()
#else
        pthread_mutex_destroy(self.pthreadLock)
        self.pthreadLock.deallocate()
#endif
        self.value.deinitialize(count: 1)
        self.value.deallocate()
    }
    
    func withLock<R: ~Copyable>(_ action: (_ value: inout T) throws -> R) rethrows -> R {
#if canImport(Darwin)
        os_unfair_lock_lock(self.osLock)
        defer { os_unfair_lock_unlock(self.osLock) }
#else
        pthread_mutex_lock(self.pthreadLock)
        defer { pthread_mutex_unlock(self.pthreadLock) }
#endif
        
        return try action(&value.pointee)
    }
}
