package oros.os

import oros.path.Path
import std.deriving.Derive
import std.core.Resource

/// One point-in-time capacity observation of the filesystem holding a path.
/// Values are bytes, not filesystem blocks. A snapshot never promises a later write succeeds.
public struct FileSystemSpace {
    public let totalBytes: UInt64
    public let freeBytes: UInt64
    public let availableBytes: UInt64

    public init(totalBytes: UInt64, freeBytes: UInt64, availableBytes: UInt64) {
        this.totalBytes = totalBytes
        this.freeBytes = freeBytes
        this.availableBytes = availableBytes
    }
}

/// Advisory lock acquisition mode for an open lock file. A lock coordinates only
/// participants using the same protocol; it is released by closing the handle.
@Derive[Equatable, ToString]
public enum LockMode {
    | Shared
    | Exclusive
}

/// One held advisory lock. `close()` is idempotent and releases the lock exactly
/// once; the backing file itself remains. Never expose or reuse its descriptor.
public interface FileLock <: Resource {
}

/// An error reported by an operating-system backend. `nativeStatus` is the
/// positive errno value from the native call.
public class OsException <: Exception {
    public let nativeStatus: Int32

    public init(nativeStatus: Int32, message!: String = "") {
        super(if (message.isEmpty()) { "Operating system failure; native status ${nativeStatus}" } else { message })
        if (nativeStatus <= 0) {
            throw IllegalArgumentException("OsException nativeStatus must be a positive errno")
        }
        this.nativeStatus = nativeStatus
    }

    protected override func getClassName(): String { "OsException" }
}

/// Explicit filesystem backend for capacity snapshots and advisory file locks.
/// Ordinary directory and file operations remain in `std.fs`.
public interface FileSystem {
    /// Report the current filesystem capacity snapshot for a path on that mount.
    func space(path: Path): FileSystemSpace

    /// Try once to acquire a non-blocking advisory lock on a path's regular lock file.
    /// Returns `None` only when another participant holds a conflicting lock.
    func tryLock(path: Path, mode: LockMode): ?FileLock
}
