package oros.archive

import oros.bytes.ByteView
import oros.io.{IOErrorKind, IOException, Writer, writeAll}
import oros.path.Path
import std.collection.HashSet

/**
 * 表示归档中的普通文件；不访问文件系统，使用期间须保持内容存储稳定。
 */
public struct ArchiveEntry {
    /**
     * 标识归档内的文件。
     *
     * @return 归档内的相对路径。
     */
    public let path: Path
    /**
     * 借用文件内容，不复制底层存储。
     *
     * @return 未压缩的字节视图。
     */
    public let content: ByteView

    /**
     * 组合路径和内容，文件名留待归档操作检查。
     *
     * @param path 归档内的相对路径。
     * @param content 在使用期间保持不变的文件视图。
     */
    public init(path: Path, content: ByteView) {
        this.path = path
        this.content = content
    }
}

/**
 * 分别限制条目数、未压缩总量和完整归档长度，各上限均包含边界。
 */
public struct ArchiveLimits {
    /**
     * 限制可容纳的普通文件数量。
     *
     * @return 允许的最大条目数。
     */
    public let maxEntries: Int64
    /**
     * 限制所有文件的未压缩内容总量。
     *
     * @return 允许的内容总字节数。
     */
    public let maxContentBytes: Int64
    /**
     * 限制含目录、头部和填充在内的完整归档。
     *
     * @return 允许的归档总字节数。
     */
    public let maxArchiveBytes: Int64

    /**
     * 为一次归档操作指定三项独立预算。
     *
     * @param maxEntries 普通文件数量上限。
     * @param maxContentBytes 未压缩内容总字节上限。
     * @param maxArchiveBytes 完整容器的字节上限。
     * @throws IllegalArgumentException 任一上限为负。
     */
    public init(maxEntries: Int64, maxContentBytes: Int64, maxArchiveBytes: Int64) {
        if (maxEntries < 0 || maxContentBytes < 0 || maxArchiveBytes < 0) {
            throw IllegalArgumentException("Negative archive limit")
        }
        this.maxEntries = maxEntries
        this.maxContentBytes = maxContentBytes
        this.maxArchiveBytes = maxArchiveBytes
    }
}

func requireFormat(valid: Bool): Unit {
    if (!valid) { throw IOException(IOErrorKind.InvalidData, 0) }
}

func requireBudget(valid: Bool): Unit {
    if (!valid) { throw IOException(IOErrorKind.LimitExceeded, 0) }
}

func archiveText(bytes: ByteView): String {
    let data = bytes.toArray()
    requireFormat(String.checkUtf8Encoding(data))
    String.fromUtf8(data)
}

// Do not normalize: accepting aliases would invalidate duplicate detection.
class EntryBudget {
    private let names = HashSet<String>()
    private let limits: ArchiveLimits
    private var remaining: Int64

    init(limits: ArchiveLimits) {
        this.limits = limits
        remaining = limits.maxContentBytes
    }

    func reserve(name: String, size: Int64): Unit {
        requireBudget(names.size < limits.maxEntries && size <= remaining)
        requireFormat(!name.isEmpty() && !name.contains("\u{0}") && !name.contains("\\") && !name.contains(":"))
        requireFormat(!name.startsWith("/") && !name.endsWith("/") && !name.contains("//"))
        for (part in name.split("/")) {
            requireFormat(part != "." && part != "..")
        }
        requireFormat(names.add(name))
        remaining -= size
    }
}

// Validate caller-supplied metadata before the first write. Encoded sizes may only become
// known during compression; those limits are enforced at the output boundary as well.
func checkEntries(entries: Array<ArchiveEntry>, limits: ArchiveLimits, maxName: Int64, maxFile: Int64): Unit {
    requireBudget(entries.size <= limits.maxEntries)
    let budget = EntryBudget(limits)
    for (entry in entries) {
        let name = entry.path.toString()
        requireBudget(name.size <= maxName && name.size <= limits.maxArchiveBytes && entry.content.size <= maxFile)
        budget.reserve(name, entry.content.size)
    }
}

class ArchiveOutput {
    private let target: Writer
    private let maximum: Int64
    private var position: Int64 = 0

    init(target: Writer, maximum: Int64) {
        this.target = target
        this.maximum = maximum
    }

    prop written: Int64 { get() { position } }
    prop remaining: Int64 { get() { maximum - position } }

    func append(bytes: ByteView): Unit {
        if (bytes.size > remaining) { throw IOException(IOErrorKind.LimitExceeded, position) }
        try {
            writeAll(bytes, to: target)
        } catch (error: IOException) {
            throw error.rebasedTransfer(position + error.transferred)
        }
        position += bytes.size
    }
}
