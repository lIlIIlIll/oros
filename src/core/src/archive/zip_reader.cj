package oros.archive

import oros.binary.{getU16LE, getU32LE}
import oros.bytes.ByteView
import oros.compress.{CompressionFormat, CompressionLimits, DeflateCodec}
import oros.io.{BytesReader, IOErrorKind, IOException, MemoryStream}
import oros.path.Path
import std.collection.ArrayList

private func zipDirectory(source: ByteView, limits: ArchiveLimits): (Int64, Int64) {
    requireBudget(source.size <= min(limits.maxArchiveBytes, ZipMax))
    requireFormat(source.size >= EndRecord)
    let end = source.slice(source.size - EndRecord, EndRecord)
    requireFormat(getU32LE(end, 0) == EndSignature && getU32LE(end, 4) == 0 && getU16LE(end, 20) == 0)
    let count = getU16LE(end, 10)
    requireFormat(count == getU16LE(end, 8) && Int64(count) <= ZipCountMax)
    requireBudget(Int64(count) <= limits.maxEntries)
    let start = Int64(getU32LE(end, 16))
    let length = Int64(getU32LE(end, 12))
    requireFormat(start + length == source.size - EndRecord)
    (start, Int64(count))
}

private func checkAttributes(record: ByteView): Unit {
    requireFormat(getU16LE(record, 6) <= 20)
    // No extra fields, comments, split volumes, directories, devices or links.
    requireFormat(getU32LE(record, 30) == 0 && getU16LE(record, 34) == 0)
    let attrs = getU32LE(record, 38)
    let fileType = (attrs >> 16) & 0xf000u32
    requireFormat(fileType == 0 || fileType == 0x8000u32)
    requireFormat((attrs & 0x18u32) == 0)
    let method = getU16LE(record, 10)
    requireFormat(method == ZipStored || method == ZipDeflate)
    // Only method 8 defines bits 1 and 2 as encoder compression-level hints.
    let allowed = if (method == ZipDeflate) { ZipUtf8 | 0x0006u16 } else { ZipUtf8 }
    let flags = getU16LE(record, 8)
    requireFormat((flags & allowed) == flags)
}

private func fileName(record: ByteView, bytes: ByteView): String {
    if ((getU16LE(record, 8) & ZipUtf8) == 0) {
        for (i in 0..bytes.size) { requireFormat(bytes[i] < 128) }
    }
    archiveText(bytes)
}

private func inflate(payload: ByteView, size: Int64, codec: ?DeflateCodec): ByteView {
    let provider = match (codec) {
        case Some(value) => value
        case None => throw IllegalStateException("Deflated ZIP entry requires a codec")
    }
    let result = MemoryStream()
    try {
        provider.decompress(CompressionFormat.RawDeflate, BytesReader(payload), result,
            CompressionLimits(payload.size, size))
    } catch (error: IOException) {
        // The caller received no entries. Exceeding the declared size is a corrupt directory.
        if (error.kind == IOErrorKind.LimitExceeded || error.kind == IOErrorKind.UnexpectedEof) {
            throw IOException(IOErrorKind.InvalidData, 0, causes: [error])
        }
        throw error.rebasedTransfer(0)
    }
    requireFormat(result.length == size)
    ByteView(result.takeBytes())
}

private class ZipCursor {
    private let files: ByteView
    private let directory: ByteView
    private let budget: EntryBudget
    private var fileOffset: Int64 = 0
    private var recordOffset: Int64 = 0

    init(source: ByteView, start: Int64, limits: ArchiveLimits) {
        files = source.slice(0, start)
        directory = source.slice(start, source.size - start - EndRecord)
        budget = EntryBudget(limits)
    }

    func next(codec: ?DeflateCodec): ArchiveEntry {
        requireFormat(directory.size - recordOffset >= CentralHeader)
        let record = directory.slice(recordOffset, CentralHeader)
        recordOffset += CentralHeader
        requireFormat(getU32LE(record, 0) == CentralSignature && Int64(getU32LE(record, 42)) == fileOffset)
        checkAttributes(record)
        let length = Int64(getU16LE(record, 28))
        requireFormat(directory.size - recordOffset >= length)
        let spelling = directory.slice(recordOffset, length)
        recordOffset += length
        let name = fileName(record, spelling)
        let size = Int64(getU32LE(record, 24))
        requireFormat(size <= ZipMax)
        budget.reserve(name, size)
        let payload = localFile(record, spelling)
        let content = if (getU16LE(record, 10) == ZipStored) {
            requireFormat(payload.size == size)
            payload
        } else {
            inflate(payload, size, codec)
        }
        requireFormat(zipChecksum(content) == getU32LE(record, 16))
        ArchiveEntry(Path(name), content)
    }

    // Require exact local/central agreement, in order, with no gaps or overlapping records.
    private func localFile(record: ByteView, name: ByteView): ByteView {
        requireFormat(files.size - fileOffset >= LocalHeader + name.size)
        requireFormat(getU32LE(files, fileOffset) == LocalSignature)
        for (i in 4..LocalHeader) { requireFormat(files[fileOffset + i] == record[i + 2]) }
        fileOffset += LocalHeader
        for (i in 0..name.size) { requireFormat(files[fileOffset + i] == name[i]) }
        fileOffset += name.size
        let size = Int64(getU32LE(record, 20))
        requireFormat(size <= files.size - fileOffset)
        let data = files.slice(fileOffset, size)
        fileOffset += size
        data
    }

    func finish(): Unit {
        requireFormat(fileOffset == files.size && recordOffset == directory.size)
    }
}

/**
 * 核对整个 ZIP32 的目录、本地记录及 CRC 后才返回文件。
 *
 * @param source 完整归档，使用直接存储的内容期间须保持其稳定。
 * @param limits 条目、内容及完整归档预算。
 * @param codec 解压方法 8 所用的编解码器，默认为 None。
 * @return 直接存储的内容借用输入，解压的内容持有新存储。
 * @throws IllegalStateException 遇到方法 8 但未提供编解码器。
 * @throws IOException 归档无效、超过预算或解压失败。
 */
public func readZip(source: ByteView, limits: ArchiveLimits, codec!: ?DeflateCodec = None): Array<ArchiveEntry> {
    let (start, count) = zipDirectory(source, limits)
    let cursor = ZipCursor(source, start, limits)
    let files = ArrayList<ArchiveEntry>()
    for (_ in 0..count) { files.add(cursor.next(codec)) }
    cursor.finish()
    files.toArray()
}
