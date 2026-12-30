package oros_linux_zlib

import oros.bytes.ByteView
import oros.compress.{CompressionFormat, CompressionLimits, DeflateCodec}
import oros.io.{IOErrorKind, IOException, Reader, Writer, writeAll}

// ol_zlib.h: the handle and counts live in a single caller-owned native slot.
@C
struct StepResult {
    var handle: CPointer<Unit> = CPointer<Unit>()
    var consumed: UInt32 = 0
    var produced: UInt32 = 0
}

foreign {
    func ol_zlib_begin(result: CPointer<StepResult>, bits: Int32, encode: Int32): Int32
    func ol_zlib_step(result: CPointer<StepResult>, input: CPointer<Byte>, size: UInt32,
        output: CPointer<Byte>, capacity: UInt32, finish: Int32): Int32
    func ol_zlib_end(result: CPointer<StepResult>): Int32
}

private const StreamEnd: Int32 = 1
private const NeedDictionary: Int32 = 2
private const DataError: Int32 = -3
private const BufferError: Int32 = -5
private const BlockSize: Int64 = 16384

private func windowBits(format: CompressionFormat): Int32 {
    match (format) {
        case RawDeflate => -15
        case Zlib => 15
        case Gzip => 31
    }
}

/**
 * 无状态的系统 zlib `oros.compress.DeflateCodec` 实现，可跨调用共享。每次调用独占一个原生 zlib 流和两个 16 KiB 工作缓冲区，返回或抛错前释放。
 */
public class LinuxZlib <: DeflateCodec {
    /**
     * 创建无状态的系统 zlib 编解码器实例。
     */
    public init() {}

    /**
     * 阻塞压缩单个有界数据流至完成或失败，输入与输出须分离并在调用期间独占借用，不关闭或刷新任一端。
     *
     * @param format 压缩格式，分别对应单个 RFC 1951 原始流、RFC 1950 zlib 封装或 RFC 1952 gzip 成员。
     * @param source 读取原始数据的输入源，读至 EOF，检测超限最多多读一字节。
     * @param target 接收压缩字节的目标写入器。
     * @param limits 输入与输出的非负字节上限（含端点）。
     * @return 成功写入目标的总字节数。
     * @throws IOException 输入或输出超限（`LimitExceeded`）、底层读写错误或原生 zlib 失败；`transferred` 为目标已接受字节数。
     * @throws IllegalStateException 读取器返回非法字节数。
     */
    public func compress(format: CompressionFormat, source: Reader, target: Writer, limits: CompressionLimits): Int64 {
        Transfer(source, target, limits).run(format, true)
    }

    /**
     * 阻塞解压单个完整压缩流并校验其后紧跟 EOF，拒绝额外成员、尾随数据或字典请求；失败前已写入目标的前缀可能未经验证，不得作为完整结果发布。
     *
     * @param format 解压格式，须与输入流封装一致。
     * @param source 读取压缩字节的输入源，调用期间独占借用且不关闭。
     * @param target 接收解压字节的目标写入器，须与输入分离且不关闭或刷新。
     * @param limits 输入与输出的非负字节上限（含端点）。
     * @return 成功写入目标的解压后总字节数。
     * @throws IOException 输入截断（`UnexpectedEof`）、校验或格式错误/尾随数据（`InvalidData`）、超出限额（`LimitExceeded`）或底层读写失败；`transferred` 为目标已接受字节数。
     * @throws IllegalStateException 读取器返回非法字节数。
     */
    public func decompress(format: CompressionFormat, source: Reader, target: Writer, limits: CompressionLimits): Int64 {
        Transfer(source, target, limits).run(format, false)
    }
}

private class Transfer {
    private let source: Reader
    private let target: Writer
    private let limits: CompressionLimits
    private let input = Array<Byte>(BlockSize, repeat: 0)
    private let output = Array<Byte>(BlockSize, repeat: 0)
    private var fetched: Int64 = 0
    private var written: Int64 = 0
    private var offset: Int64 = 0
    private var available: Int64 = 0
    private var eof = false

    init(source: Reader, target: Writer, limits: CompressionLimits) {
        this.source = source
        this.target = target
        this.limits = limits
    }

    func run(format: CompressionFormat, encode: Bool): Int64 {
        let slot = LibC.malloc<StepResult>()
        if (unsafe { slot.isNull() }) { throw IOException(IOErrorKind.Other, 0) }
        try {
            // A successful begin is the only transfer of ownership; end also frees an aborted stream.
            let status = unsafe { ol_zlib_begin(slot, windowBits(format), if (encode) { 1 } else { 0 }) }
            if (status != 0) { throw IOException(IOErrorKind.Other, 0, nativeStatus: status) }
            var cleanup: Int32 = 0
            try {
                pump(slot)
            } finally {
                // An unfinished deflate may report Z_DATA_ERROR here. Preserve the primary failure.
                cleanup = unsafe { ol_zlib_end(slot) }
            }
            if (cleanup != 0) { throw IOException(IOErrorKind.Other, written, nativeStatus: cleanup) }
            written
        } finally {
            unsafe { LibC.free(slot) }
        }
    }

    private func refill(maximum: Int64): Unit {
        let remaining = limits.maxInputBytes - fetched
        let want = if (remaining < maximum) { remaining + 1 } else { maximum }
        let count = try {
            source.read(input.slice(0, want))
        } catch (error: IOException) {
            throw error.rebasedTransfer(written)
        }
        if (count < 0 || count > want) { throw IllegalStateException("Invalid reader count") }
        if (count > remaining) { throw IOException(IOErrorKind.LimitExceeded, written) }
        fetched += count
        available = count
        offset = 0
        eof = count == 0
    }

    private func pump(slot: CPointer<StepResult>): Unit {
        while (true) {
            if (offset == available && !eof) { refill(BlockSize) }
            let remaining = limits.maxOutputBytes - written
            let capacity = if (remaining < BlockSize) { remaining + 1 } else { BlockSize }
            let status = step(slot, capacity)
            // The slot is initialized by begin and is never shared with another call.
            let result = unsafe { slot.read() }
            offset += Int64(result.consumed)
            emit(Int64(result.produced), remaining)
            if (status == StreamEnd) { break }
            checkStatus(status, result)
        }
        if (offset == available && !eof) { refill(1) }
        if (!eof) { throw IOException(IOErrorKind.InvalidData, written) }
    }

    private func checkStatus(status: Int32, result: StepResult): Unit {
        if (status == DataError || status == NeedDictionary) {
            throw IOException(IOErrorKind.InvalidData, written, nativeStatus: status)
        }
        if (status == BufferError && eof) {
            throw IOException(IOErrorKind.UnexpectedEof, written, nativeStatus: status)
        }
        if (status != 0 || (result.consumed == 0 && result.produced == 0)) {
            throw IOException(IOErrorKind.Other, written, nativeStatus: status)
        }
    }

    private func emit(count: Int64, remaining: Int64): Unit {
        let accepted = if (count > remaining) { remaining } else { count }
        try {
            writeAll(ByteView(output).slice(0, accepted), to: target)
        } catch (error: IOException) {
            throw error.rebasedTransfer(written + error.transferred)
        }
        written += accepted
        if (count > remaining) { throw IOException(IOErrorKind.LimitExceeded, written) }
    }

    private func step(slot: CPointer<StepResult>, capacity: Int64): Int32 {
        // Both buffers are private, disjoint and at most BlockSize. Never pin across user I/O.
        // At EOF use a nonempty backing array with a zero count, not an empty slice's address.
        let bytes = if (eof) { input } else { input.slice(offset, available - offset) }
        unsafe {
            let src = acquireArrayRawData(bytes)
            try {
                let dst = acquireArrayRawData(output)
                try {
                    ol_zlib_step(slot, src.pointer, UInt32(available - offset), dst.pointer, UInt32(capacity),
                        if (eof) { 1 } else { 0 })
                } finally { releaseArrayRawData(dst) }
            } finally { releaseArrayRawData(src) }
        }
    }
}
