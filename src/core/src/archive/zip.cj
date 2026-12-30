package oros.archive

import oros.binary.{putU16LE, putU32LE}
import oros.bytes.ByteView
import oros.compress.{CompressionFormat, CompressionLimits, DeflateCodec}
import oros.hash.Crc32
import oros.io.{BytesReader, IOErrorKind, IOException, MemoryStream, Writer}
import std.collection.ArrayList

// All-ones offsets, sizes and counts are reserved for ZIP64.
const ZipMax: Int64 = 0xfffffffe
const ZipCountMax: Int64 = 0xfffe
const LocalHeader: Int64 = 30
const CentralHeader: Int64 = 46
const EndRecord: Int64 = 22
const LocalSignature: UInt32 = 0x04034b50
const CentralSignature: UInt32 = 0x02014b50
const EndSignature: UInt32 = 0x06054b50
const ZipUtf8: UInt16 = 0x0800
const ZipStored: UInt16 = 0
const ZipDeflate: UInt16 = 8

func zipChecksum(data: ByteView): UInt32 {
    var crc = Crc32()
    crc.update(data)
    crc.value
}

private func zipHeader(entry: ArchiveEntry, packedSize: Int64, method: UInt16): ByteView {
    let data = Array<Byte>(LocalHeader, repeat: 0)
    putU32LE(data, 0, LocalSignature)
    putU16LE(data, 4, 20)
    putU16LE(data, 6, ZipUtf8)
    putU16LE(data, 8, method)
    putU16LE(data, 12, 33) // DOS date 1980-01-01
    putU32LE(data, 14, zipChecksum(entry.content))
    putU32LE(data, 18, UInt32(packedSize))
    putU32LE(data, 22, UInt32(entry.content.size))
    putU16LE(data, 26, UInt16(entry.path.toString().size))
    ByteView(data)
}

private func centralRecord(header: ByteView, offset: Int64): ByteView {
    let data = Array<Byte>(CentralHeader, repeat: 0)
    putU32LE(data, 0, CentralSignature)
    putU16LE(data, 4, 20)
    header.slice(4, LocalHeader - 4).copyTo(data, destinationOffset: 6)
    putU32LE(data, 42, UInt32(offset))
    ByteView(data)
}

private func endRecord(count: Int64, start: Int64, length: Int64): ByteView {
    let data = Array<Byte>(EndRecord, repeat: 0)
    putU32LE(data, 0, EndSignature)
    putU16LE(data, 8, UInt16(count))
    putU16LE(data, 10, UInt16(count))
    putU32LE(data, 12, UInt32(length))
    putU32LE(data, 16, UInt32(start))
    ByteView(data)
}

private func pack(content: ByteView, codec: DeflateCodec, budget: Int64, written: Int64): ByteView {
    let result = MemoryStream()
    try {
        codec.compress(CompressionFormat.RawDeflate, BytesReader(content), result,
            CompressionLimits(content.size, budget))
    } catch (error: IOException) {
        throw error.rebasedTransfer(written)
    }
    ByteView(result.takeBytes())
}

/**
 * 按顺序写入 ZIP32，至多缓存一个压缩载荷及目录元数据，不使用数据描述符或 ZIP64。
 *
 * @param entries 名称唯一、无绝对路径和点路径段的普通文件。
 * @param target 由调用方管理的输出流。
 * @param limits 条目、内容及完整归档预算。
 * @param codec 默认 None 直接存储；提供时用方法 8 压缩。
 * @return 输出流接收的归档总字节数。
 * @throws IOException 名称无效、超限、压缩或写入失败；transferred 记录已接收字节数，应丢弃不完整归档。
 */
public func writeZip(entries: Array<ArchiveEntry>, target: Writer, limits: ArchiveLimits,
    codec!: ?DeflateCodec = None): Int64 {
    requireBudget(entries.size <= ZipCountMax)
    checkEntries(entries, limits, 65535, ZipMax)
    let out = ArchiveOutput(target, min(limits.maxArchiveBytes, ZipMax))
    var overhead = EndRecord
    var storedBytes: Int64 = 0
    for (entry in entries) {
        overhead += LocalHeader + CentralHeader + 2 * entry.path.toString().size
        storedBytes += entry.content.size
    }
    requireBudget(overhead <= out.remaining)
    var payloadBudget = out.remaining - overhead
    if (codec.isNone()) { requireBudget(storedBytes <= payloadBudget) }
    let directory = ArrayList<ByteView>()
    for (entry in entries) {
        let name = ByteView(entry.path.toString())
        let (payload, method) = match (codec) {
            case Some(provider) => (pack(entry.content, provider, payloadBudget, out.written), ZipDeflate)
            case None => (entry.content, ZipStored)
        }
        if (payload.size > payloadBudget) { throw IOException(IOErrorKind.LimitExceeded, out.written) }
        payloadBudget -= payload.size
        let header = zipHeader(entry, payload.size, method)
        directory.add(centralRecord(header, out.written))
        out.append(header)
        out.append(name)
        out.append(payload)
    }
    let start = out.written
    for (i in 0..entries.size) {
        out.append(directory[i])
        out.append(ByteView(entries[i].path.toString()))
    }
    out.append(endRecord(entries.size, start, out.written - start))
    out.written
}
