package oros.archive

import oros.bytes.ByteView
import oros.io.Writer
import oros.path.Path
import std.collection.ArrayList

private const TarBlock: Int64 = 512
private const TarName: Int64 = 100
private const TarPrefix: Int64 = 155
private const TarSizeMax: Int64 = 8589934591 // Eleven octal digits.
private let ustarMagic = ByteView("ustar\u{0}00")

private func tarChecksum(header: ByteView): Int64 {
    var sum: Int64 = 0
    for (i in 0..TarBlock) {
        sum += if (i >= 148 && i < 156) { 32 } else { Int64(header[i]) }
    }
    sum
}

private func padding(size: Int64): Int64 { (TarBlock - size % TarBlock) % TarBlock }

private func nameSplit(name: String): Int64 {
    if (name.size <= TarName) { return 0 }
    // Both parts fit independently; a slash is always a UTF-8 boundary.
    for (i in name.size - TarName - 1..min(name.size, TarPrefix + 1)) {
        if (name[i] == 47) { return i + 1 }
    }
    throw IllegalArgumentException("Name cannot be split into USTAR fields")
}

private func putOctal(block: Array<Byte>, start: Int64, digits: Int64, value: Int64): Unit {
    var rest = value
    for (i in 0..digits) {
        block[start + digits - i - 1] = UInt8(48 + rest % 8)
        rest /= 8
    }
}

private func tarHeader(entry: ArchiveEntry): ByteView {
    let block = Array<Byte>(TarBlock, repeat: 0)
    let name = entry.path.toString()
    let split = nameSplit(name)
    if (split > 0) { ByteView(name).slice(0, split - 1).copyTo(block, destinationOffset: 345) }
    ByteView(name).slice(split, name.size - split).copyTo(block)
    putOctal(block, 100, 7, 420) // 0644
    putOctal(block, 108, 7, 0)
    putOctal(block, 116, 7, 0)
    putOctal(block, 124, 11, entry.content.size)
    putOctal(block, 136, 11, 0)
    block[156] = 48
    ustarMagic.copyTo(block, destinationOffset: 257)
    putOctal(block, 148, 6, tarChecksum(ByteView(block)))
    block[155] = 32
    ByteView(block)
}

/**
 * 按输入顺序写入确定性的 USTAR 普通文件和两个全零结束块，写入前检查文件名。
 *
 * @param entries 名称唯一、无绝对路径和点路径段的普通文件。
 * @param target 由调用方管理的输出流。
 * @param limits 条目、内容及完整归档预算。
 * @return 输出流已接收的归档字节数。
 * @throws IllegalArgumentException 路径无法拆分为 USTAR 名称和前缀字段。
 * @throws IOException 名称无效、超限或写入失败，transferred 记录已接收的归档字节数。
 */
public func writeTar(entries: Array<ArchiveEntry>, target: Writer, limits: ArchiveLimits): Int64 {
    checkEntries(entries, limits, TarName + TarPrefix + 1, TarSizeMax)
    var remaining = limits.maxArchiveBytes
    for (entry in entries) {
        nameSplit(entry.path.toString())
        let needed = TarBlock + entry.content.size + padding(entry.content.size)
        requireBudget(needed <= remaining)
        remaining -= needed
    }
    requireBudget(remaining >= 2 * TarBlock)
    let out = ArchiveOutput(target, limits.maxArchiveBytes)
    let zeros = ByteView(Array<Byte>(2 * TarBlock, repeat: 0))
    for (entry in entries) {
        out.append(tarHeader(entry))
        out.append(entry.content)
        out.append(zeros.slice(0, padding(entry.content.size)))
    }
    out.append(zeros)
    out.written
}

private func octal(field: ByteView): Int64 {
    var start: Int64 = 0
    while (start < field.size && field[start] == 32) { start++ }
    var end = start
    var value: Int64 = 0
    while (end < field.size && field[end] >= 48 && field[end] <= 55) {
        value = value * 8 + Int64(field[end]) - 48
        end++
    }
    requireFormat(end > start && end < field.size)
    for (i in end..field.size) { requireFormat(field[i] == 0 || field[i] == 32) }
    value
}

private func allZero(bytes: ByteView): Bool {
    for (i in 0..bytes.size) {
        if (bytes[i] != 0) { return false }
    }
    true
}

private func tarField(bytes: ByteView): String {
    var n: Int64 = 0
    while (n < bytes.size && bytes[n] != 0) { n++ }
    requireFormat(allZero(bytes.slice(n, bytes.size - n)))
    archiveText(bytes.slice(0, n))
}

private func parseHeader(header: ByteView): (String, Int64) {
    requireFormat(header[156] == 48 || header[156] == 0)
    for (i in 0..ustarMagic.size) { requireFormat(header[257 + i] == ustarMagic[i]) }
    requireFormat(tarChecksum(header) == octal(header.slice(148, 8)))
    requireFormat(allZero(header.slice(157, 100)) && allZero(header.slice(500, 12)))
    // Ignoring ownership and timestamps on output does not make binary or malformed fields valid.
    for (start in [100, 108, 116]) { octal(header.slice(start, 8)) }
    octal(header.slice(136, 12))
    let name = tarField(header.slice(0, TarName))
    let prefix = tarField(header.slice(345, TarPrefix))
    let path = if (prefix.isEmpty()) { name } else { prefix + "/" + name }
    (path, octal(header.slice(124, 12)))
}

/**
 * 校验整个 USTAR 后才返回文件；要求零填充、两个结束块且无非零尾部，不支持扩展记录。
 *
 * @param source 完整归档，使用返回内容时须保持其存储稳定。
 * @param limits 条目、内容及完整归档预算。
 * @return 按归档顺序排列的文件，内容借用输入存储。
 * @throws IOException 格式、校验和或名称无效，或超过预算。
 */
public func readTar(source: ByteView, limits: ArchiveLimits): Array<ArchiveEntry> {
    requireBudget(source.size <= limits.maxArchiveBytes)
    requireFormat(source.size % TarBlock == 0)
    let entries = ArrayList<ArchiveEntry>()
    let budget = EntryBudget(limits)
    var at: Int64 = 0
    while (source.size - at >= TarBlock) {
        let header = source.slice(at, TarBlock)
        if (allZero(header)) { break }
        let (name, size) = parseHeader(header)
        budget.reserve(name, size)
        at += TarBlock
        let span = size + padding(size)
        requireFormat(span <= source.size - at)
        requireFormat(allZero(source.slice(at + size, span - size)))
        entries.add(ArchiveEntry(Path(name), source.slice(at, size)))
        at += span
    }
    requireFormat(source.size - at >= 2 * TarBlock && allZero(source.slice(at, source.size - at)))
    entries.toArray()
}
