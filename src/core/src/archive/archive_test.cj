package oros.archive

import oros.bytes.ByteView
import oros.io.{IOErrorKind, IOException, MemoryStream, Writer}
import oros.path.Path
import std.unittest.*
import std.unittest.testmacro.*

private func entry(name: String): ArchiveEntry { ArchiveEntry(Path(name), ByteView("data")) }

private class FailingWriter <: Writer {
    var remaining: Int64 = 513
    public func write(source: ByteView): Int64 {
        let count = min(13, source.size)
        if (count > remaining) { throw IOException(IOErrorKind.BrokenPipe, remaining, nativeStatus: 24) }
        remaining -= count
        count
    }
}

@Test
func exactUstarAndStoreBudgetsAndBorrowing(): Unit {
    let name = "src/" + String.fromUtf8(Array<Byte>(100, repeat: 97))
    let files = [entry(name), ArchiveEntry(Path("空"), ByteView.empty)]
    let stream = MemoryStream()
    let tarLimits = ArchiveLimits(2, 4, 2560)
    @Expect(writeTar(files, stream, tarLimits), 2560)
    let tar = stream.takeBytes()
    let decoded = readTar(ByteView(tar), tarLimits)
    @Assert(decoded.size, 2)
    @Expect(decoded[0].path.toString(), name)
    @Expect(decoded[0].content.toArray(), "data".toArray())
    @Expect(decoded[1].content.size, 0)
    tar[512] = 98
    @Expect(decoded[0].content[0], 98u8)
    let zipLimits = ArchiveLimits(2, 4, 392)
    @Expect(writeZip(files, stream, zipLimits), 392)
    let zip = stream.takeBytes()
    let unpacked = readZip(ByteView(zip), zipLimits)
    @Assert(unpacked.size, 2)
    @Expect(unpacked[1].path.toString(), "空")
    @Expect(unpacked[0].content.toArray(), "data".toArray())
    zip[134] = 98
    @Expect(unpacked[0].content[0], 98u8)
    @ExpectThrows[IOException](readZip(ByteView(zip), zipLimits))
}

@Test
func rejectNamesAndLimitsBeforePublishingEntries(): Unit {
    let limits = ArchiveLimits(2, 8, 4096)
    let stream = MemoryStream()
    for (name in ["", "../a", "a/./b", "a/..", "/abs", "C:escape", "a\\b", "a//b", "dir/"]) {
        @ExpectThrows[IOException](writeTar([entry(name)], stream, limits))
        @ExpectThrows[IOException](writeZip([entry(name)], stream, limits))
    }
    let same = [entry("a"), entry("a")]
    @ExpectThrows[IOException](writeTar(same, stream, limits))
    @ExpectThrows[IOException](writeZip(same, stream, limits))
    @Expect(stream.length, 0)
    @ExpectThrows[IllegalArgumentException](ArchiveLimits(-1, 0, 0))
    @ExpectThrows[IllegalArgumentException](ArchiveLimits(0, -1, 0))
    @ExpectThrows[IllegalArgumentException](ArchiveLimits(0, 0, -1))
    let files = [entry("a")]
    writeZip(files, stream, limits)
    let zip = ByteView(stream.takeBytes())
    writeTar(files, stream, limits)
    let tar = ByteView(stream.takeBytes())
    for (small in [ArchiveLimits(0, 4, 4096), ArchiveLimits(1, 3, 4096), ArchiveLimits(1, 4, 103)]) {
        let z = @AssertThrows[IOException](readZip(zip, small))
        @Expect(z.kind, IOErrorKind.LimitExceeded)
        let t = @AssertThrows[IOException](readTar(tar, small))
        @Expect(t.kind, IOErrorKind.LimitExceeded)
        @ExpectThrows[IOException](writeTar(files, stream, small))
        @ExpectThrows[IOException](writeZip(files, stream, small))
    }
    // Both headers fit and the first entry fits, but the complete Store payload does not.
    @ExpectThrows[IOException](writeZip([entry("a"), entry("b")], stream, ArchiveLimits(2, 8, 185)))
    @Expect(stream.length, 0)
}

@Test
func detectDamagedHeadersDirectoriesAndEndMarkers(): Unit {
    let limits = ArchiveLimits(1, 4, 2048)
    let stream = MemoryStream()
    writeTar([entry("a")], stream, limits)
    let tar = stream.takeBytes()
    for (i in [0, 148, 156, 257, 516, 2047]) {
        tar[i] ^= 1
        @ExpectThrows[IOException](readTar(ByteView(tar), limits))
        tar[i] ^= 1
    }
    @ExpectThrows[IOException](readTar(ByteView(tar).slice(0, 1536), limits))
    writeZip([entry("a")], stream, limits)
    let zip = stream.takeBytes()
    for (i in [0, 6, 14, 18, 26, 30, 31, 35, 55, 59, 63, 77, 81, 82, 98, 103]) {
        zip[i] ^= 1
        @ExpectThrows[IOException](readZip(ByteView(zip), limits))
        zip[i] ^= 1
    }
    for (n in 0..zip.size) { @ExpectThrows[IOException](readZip(ByteView(zip).slice(0, n), limits)) }
    let failure = @AssertThrows[IOException](writeTar([entry("a")], FailingWriter(), limits))
    @Expect(failure.transferred, 513)
    @Expect(failure.nativeStatus, 24)
}

@Test
func emptyContainersHaveRealEndRecords(): Unit {
    let sink = MemoryStream()
    let limits = ArchiveLimits(0, 0, 1024)
    @Expect(writeTar([], sink, limits), 1024)
    @Expect(readTar(ByteView(sink.takeBytes()), limits).size, 0)
    @Expect(writeZip([], sink, limits), 22)
    @Expect(readZip(ByteView(sink.takeBytes()), limits).size, 0)
    @ExpectThrows[IOException](readTar(ByteView.empty, limits))
    @ExpectThrows[IOException](readZip(ByteView.empty, limits))
}
