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

/**
 * 基于 Linux `statvfs` 与 `flock` 的 `oros.os.FileSystem` 实现，提供文件系统容量查询和非阻塞建议性文件锁。
 */
public class LinuxFileSystem <: FileSystem {
    /**
     * 创建无状态的 Linux 文件系统能力提供方实例。
     */
    public init() {}

    /**
     * 通过 `statvfs` 读取路径所在文件系统的空间快照，使用防溢出的 `f_frsize` 乘法校验，快照不预留容量。
     *
     * @param path 目标文件系统上的路径。
     * @return 包含总字节数、空闲字节数及非特权用户可用字节数的只读快照。
     * @throws OsException 内存分配失败、系统调用失败或容量计算溢出。
     */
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

    /**
     * 对独立打开的普通文件尝试一次建议锁。锁竞争返回 `None`，路径解析和打开文件仍可能等待。
     * 只拒绝末级符号链接，父目录中的符号链接仍会解析。关闭返回的锁只释放一次并保留锁文件。
     *
     * @param path 受信目录中的锁文件路径；不存在时以 0600 模式创建，实际权限受 umask 限制。
     * @param mode 锁模式，可选共享锁或独占锁。
     * @return 成功获取时返回由调用方关闭的锁句柄，发生锁竞争时返回 `None`。
     * @throws OsException 内存分配失败、路径非普通文件或系统调用失败。
     */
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
