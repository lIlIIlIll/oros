package oros.os

import oros.path.Path
import std.deriving.Derive
import std.core.Resource

/**
 * 路径所在文件系统的瞬时容量快照，单位为字节，不承诺后续写入成功。
 */
public struct FileSystemSpace {
    /**
     * 记录文件系统总容量。
     *
     * @return 总字节数。
     */
    public let totalBytes: UInt64
    /**
     * 记录文件系统全部空闲容量。
     *
     * @return 包括保留空间在内的空闲字节数。
     */
    public let freeBytes: UInt64
    /**
     * 记录普通调用者可用的容量。
     *
     * @return 可用字节数，可能小于全部空闲字节数。
     */
    public let availableBytes: UInt64

    /**
     * 用同一次观测的字节数构造快照，不校验三者关系。
     *
     * @param totalBytes 文件系统总容量，单位为字节。
     * @param freeBytes 全部空闲字节数。
     * @param availableBytes 普通调用者可用字节数。
     */
    public init(totalBytes: UInt64, freeBytes: UInt64, availableBytes: UInt64) {
        this.totalBytes = totalBytes
        this.freeBytes = freeBytes
        this.availableBytes = availableBytes
    }
}

/**
 * 普通锁文件的协作式加锁方式，只协调遵循同一协议的参与者。
 */
@Derive[Equatable, ToString]
public enum LockMode {
    /**
     * 允许多个共享锁并存，与独占锁冲突。
     */
    | Shared
    /**
     * 与其他共享锁或独占锁均冲突。
     */
    | Exclusive
}

/**
 * 已持有的协作锁。调用 close 释放一次，重复关闭无效，锁文件保留。不得暴露或复用底层描述符。
 */
public interface FileLock <: Resource {
}

/**
 * 操作系统后端报告的原生调用失败。
 */
public class OsException <: Exception {
    /**
     * 保留原生调用的错误号。
     *
     * @return 正的 errno 值。
     */
    public let nativeStatus: Int32

    /**
     * 将正错误号包装为操作系统异常。
     *
     * @param nativeStatus 原生调用返回的正 errno 值。
     * @param message 错误说明，默认空串，此时自动生成含错误号的说明。
     * @throws IllegalArgumentException 错误号不为正数。
     */
    public init(nativeStatus: Int32, message!: String = "") {
        super(if (message.isEmpty()) { "Operating system failure; native status ${nativeStatus}" } else { message })
        if (nativeStatus <= 0) {
            throw IllegalArgumentException("OsException nativeStatus must be a positive errno")
        }
        this.nativeStatus = nativeStatus
    }

    /**
     * 标识操作系统后端异常。
     *
     * @return 异常类名 OsException。
     */
    protected override func getClassName(): String { "OsException" }
}

/**
 * 显式提供容量查询和协作式文件锁的后端，普通文件操作使用 std.fs。
 */
public interface FileSystem {
    /**
     * 查询路径所在挂载点的文件系统容量。
     *
     * @param path 用于定位文件系统的路径。
     * @return 本次查询的字节容量快照。
     * @throws OsException 后端的原生容量查询失败。
     */
    func space(path: Path): FileSystemSpace

    /**
     * 在普通锁文件上非阻塞地尝试加锁一次。只保证不排队等锁，路径解析仍可能等待。应使用受信目录，持锁期间不得替换锁文件。
     *
     * @param path 锁文件路径。
     * @param mode 共享或独占模式。
     * @return 成功时为调用方负责关闭的锁，仅在锁冲突时为 None。
     * @throws OsException 后端打开文件或加锁发生非竞争性系统错误。
     */
    func tryLock(path: Path, mode: LockMode): ?FileLock
}
