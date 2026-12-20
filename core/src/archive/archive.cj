package oros.archive

import oros.bytes.ByteView
import oros.io.{IOErrorKind, IOException, Writer, writeAll}
import oros.path.Path
import std.collection.HashSet

/// A regular file. Content borrows its backing storage; keep it stable through use.
/// Names are checked by the archive operation and never resolved against the filesystem.
public struct ArchiveEntry {
    public let path: Path
    public let content: ByteView

    public init(path: Path, content: ByteView) {
        this.path = path
        this.content = content
    }
}

/// Inclusive limits for entry count, total uncompressed content, and complete container bytes.
public struct ArchiveLimits {
    public let maxEntries: Int64
    public let maxContentBytes: Int64
    public let maxArchiveBytes: Int64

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
