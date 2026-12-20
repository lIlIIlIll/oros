package oros_linux_zlib

import oros.bytes.ByteView
import oros.compress.{CompressionFormat, CompressionLimits}
import oros.io.{BytesReader, IOErrorKind, IOException, MemoryStream, Reader, Writer}
import std.unittest.*
import std.unittest.testmacro.*

private class ShortInput <: Reader {
    private let input: BytesReader
    private let fail: Bool

    init(data: ByteView, fail!: Bool = false) {
        input = BytesReader(data)
        this.fail = fail
    }

    public func read(buffer: Array<Byte>): Int64 {
        let n = input.read(buffer.slice(0, min(buffer.size, 11)))
        if (n == 0 && fail) { throw IOException(IOErrorKind.Other, 0, nativeStatus: 37) }
        n
    }
}

private class ShortOutput <: Writer {
    let storage = MemoryStream()
    private let bound: Int64

    init(bound!: Int64 = Int64.Max) { this.bound = bound }

    public func write(block: ByteView): Int64 {
        let n = min(17, block.size)
        if (n > bound - storage.length) {
            let accepted = bound - storage.length
            storage.write(block.slice(0, accepted))
            throw IOException(IOErrorKind.BrokenPipe, accepted, nativeStatus: 41)
        }
        storage.write(block.slice(0, n))
    }
}

private func encoded(format: CompressionFormat, data: ByteView): Array<Byte> {
    let output = ShortOutput()
    let n = LinuxZlib().compress(format, ShortInput(data), output, CompressionLimits(data.size, 131072))
    @Expect(n, output.storage.length)
    output.storage.takeBytes()
}

@Test
func allFormatsHandleShortTransfersEmptyAndMultipleWindows(): Unit {
    let large = Array<Byte>(65537, { i => UInt8(i % 239) })
    for (format in [CompressionFormat.Gzip, CompressionFormat.RawDeflate, CompressionFormat.Zlib]) {
        for (plain in [ByteView.empty, ByteView(large)]) {
            let packed = ByteView(encoded(format, plain))
            let result = ShortOutput()
            let limits = CompressionLimits(packed.size, plain.size)
            @Expect(LinuxZlib().decompress(format, ShortInput(packed), result, limits), plain.size)
            @Expect(result.storage.takeBytes(), plain.toArray())
        }
    }
}

@Test
func limitProbeAndWriterFailureKeepTheActualPrefix(): Unit {
    let codec = LinuxZlib()
    let gzip = CompressionFormat.Gzip
    let plain = ByteView(Array<Byte>(40000, repeat: 97))
    let data = ByteView(encoded(gzip, plain))
    let over = BytesReader(plain)
    let limit = @AssertThrows[IOException](codec.compress(gzip, over, MemoryStream(), CompressionLimits(8, 40000)))
    @Expect(limit.kind, IOErrorKind.LimitExceeded)
    @Expect(over.position, 9)
    let capped = MemoryStream()
    let failure = @AssertThrows[IOException](codec.decompress(gzip, BytesReader(data), capped,
        CompressionLimits(data.size, 17001)))
    @Expect(failure.kind, IOErrorKind.LimitExceeded)
    @Expect(failure.transferred, 17001)
    @Expect(capped.takeBytes(), plain.slice(0, 17001).toArray())
    let broken = ShortOutput(bound: 17201)
    let error = @AssertThrows[IOException](codec.decompress(gzip, BytesReader(data), broken,
        CompressionLimits(data.size, plain.size)))
    @Expect(error.kind, IOErrorKind.BrokenPipe)
    @Expect(error.transferred, 17201)
    @Expect(error.nativeStatus, 41)
    @Expect(broken.storage.takeBytes(), plain.slice(0, 17201).toArray())
    let sink = MemoryStream()
    let readError = @AssertThrows[IOException](codec.decompress(gzip, ShortInput(data, fail: true), sink,
        CompressionLimits(data.size, plain.size)))
    @Expect(readError.transferred, plain.size)
    @Expect(readError.nativeStatus, 37)
    @Expect(sink.takeBytes(), plain.toArray())
}

@Test
func rejectsBadTrailerTruncationAndExtraBytes(): Unit {
    let gzip = CompressionFormat.Gzip
    let data = encoded(gzip, ByteView("plain"))
    let codec = LinuxZlib()
    let limits = CompressionLimits(256, 256)
    let truncated = BytesReader(ByteView(data).slice(0, data.size - 1))
    let short = @AssertThrows[IOException](codec.decompress(gzip, truncated, MemoryStream(), limits))
    @Expect(short.kind, IOErrorKind.UnexpectedEof)
    @Expect(short.transferred, 5)
    let extra = MemoryStream()
    extra.write(ByteView(data))
    extra.writeByte(1)
    let trailing = @AssertThrows[IOException](codec.decompress(gzip, BytesReader(ByteView(extra.takeBytes())),
        MemoryStream(), limits))
    @Expect(trailing.kind, IOErrorKind.InvalidData)
    data[data.size - 8] ^= 1
    let crc = @AssertThrows[IOException](codec.decompress(gzip, BytesReader(ByteView(data)), MemoryStream(), limits))
    @Expect(crc.kind, IOErrorKind.InvalidData)
    @Expect(crc.transferred, 5)
    @ExpectThrows[IllegalArgumentException](CompressionLimits(-1, 0))
    @ExpectThrows[IllegalArgumentException](CompressionLimits(0, -1))
}
