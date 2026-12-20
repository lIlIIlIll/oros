package oros_linux_os

import oros.os.{FileLock, FileSystem, FileSystemSpace, LockMode, OsException}
import oros.path.Path
import std.sync.Mutex

// Mirrors ol_os_space_result.
@C
struct SpaceResult {
    var total: UInt64 = 0
    var free: UInt64 = 0
    var available: UInt64 = 0
}

// Synchronous libc metadata calls, not FastNative. Buffers are native
// allocations; no managed address survives a possibly blocking call.
foreign {
    func ol_os_space(path: CString, result: CPointer<SpaceResult>): Int32
    func ol_os_try_lock(path: CString, mode: Int32, fd: CPointer<Int32>): Int32
    func ol_os_lock_close(fd: Int32): Int32
}

private const NativeMemoryFailure: Int32 = 12

/// Linux x86_64 filesystem capacity and advisory lock provider.
/// Capacity is read through `statvfs` with checked `f_frsize` products.
/// Locks use an independently opened, regular-only, non-followed lock file;
/// contention is `None`, not an error. Closing a lock releases it once and
/// preserves the lock file.
public class LinuxFileSystem <: FileSystem {
    public init() {}

    public func space(path: Path): FileSystemSpace {
        let slot = LibC.malloc<SpaceResult>()
        if (unsafe { slot.isNull() }) { throw OsException(NativeMemoryFailure) }
        try {
            let text = unsafe { LibC.mallocCString(path.toString()) }
            if (unsafe { text.isNull() }) { throw OsException(NativeMemoryFailure) }
            try {
                let status = unsafe { ol_os_space(text, slot) }
                if (status != 0) { throw OsException(status) }
                let result = unsafe { slot.read() }
                FileSystemSpace(result.total, result.free, result.available)
            } finally { unsafe { LibC.free(text.getChars()) } }
        } finally { unsafe { LibC.free(slot) } }
    }

    public func tryLock(path: Path, mode: LockMode): ?FileLock {
        // Allocate the owner and its mutex before the syscall can transfer an fd.
        let owner = HeldLock()
        let slot = LibC.malloc<Int32>()
        if (unsafe { slot.isNull() }) { throw OsException(NativeMemoryFailure) }
        try {
            let text = unsafe { LibC.mallocCString(path.toString()) }
            if (unsafe { text.isNull() }) { throw OsException(NativeMemoryFailure) }
            try {
                let code: Int32 = match (mode) {
                    case Shared => 1
                    case Exclusive => 2
                }
                let status = unsafe { ol_os_try_lock(text, code, slot) }
                if (status != 0) { throw OsException(status) }
                let fd = unsafe { slot.read() }
                if (fd < 0) { return None<FileLock> }
                owner.accept(fd)
                Some<FileLock>(owner)
            } finally { unsafe { LibC.free(text.getChars()) } }
        } finally { unsafe { LibC.free(slot) } }
    }
}

private class HeldLock <: FileLock {
    private let gate = Mutex()
    private var descriptor: Int32 = -1

    func accept(fd: Int32): Unit { descriptor = fd }

    public func isClosed(): Bool { synchronized(gate) { descriptor < 0 } }

    // Exactly one caller takes the descriptor and attempts close once. A close
    // error cannot authorize a retry: the descriptor is not known to be open.
    public func close(): Unit {
        let owned = synchronized(gate) {
            let saved = descriptor
            descriptor = -1
            saved
        }
        if (owned >= 0) {
            let status = unsafe { ol_os_lock_close(owned) }
            if (status != 0) { throw OsException(status) }
        }
    }
}
