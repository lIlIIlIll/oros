import oros.archive.{ArchiveEntry, ArchiveLimits, readTar, readZip, writeTar, writeZip}
import oros.bytes.ByteView
import oros.compress.CompressionLimits
import oros.crypto.SecureRandom
import oros.glob.Glob
import oros.hash.{Crc32, Crc32c, XxHash64}
import oros.io.{IOErrorKind, IOException, MemoryStream, Writer}
import oros.path.Path
import oros.random.Sampler
import oros.semver.SemVer
import oros.uuid.Uuid

private func check(ok: Bool, label: String): Unit {
    if (!ok) { throw IllegalStateException(label) }
}

// Fixed inputs exercise the RFC bit masks only. The bundle executable uses LinuxSecureRandom.
private class Bits <: SecureRandom {
    private let fill: Byte
    init(fill: Byte) { this.fill = fill }
    public func randomBytes(size: Int64): Array<Byte> {
        check(size == 16, "UUID request size")
        Array<Byte>(size, repeat: fill)
    }
}

private func boundaries(): Unit {
    try {
        Glob("a\u{0}b")
        throw IllegalStateException("NUL accepted in glob pattern")
    } catch (_: IllegalArgumentException) {
        println("PASS combined glob NUL rejected at construction")
    }
    let single = [7]
    var first = Sampler(42)
    var second = first
    first.shuffle(single)
    check(second.sample(single, 1) == [7], "singleton selection")
    // The first two SplitMix64 draws modulo 10 are 3 and 1. Both calls must consume one draw.
    check(first.nextInt(10) == 1 && second.nextInt(10) == 1, "singleton final draw")
    println("PASS combined singleton shuffle and sample advance")
}

private func values(): Unit {
    check(Glob("src/**/[!x]?.cj").matches(Path("src/甲乙.cj")), "glob zero segments")
    check(!Glob("**").matches(Path("/abs")), "absolute root")
    let version = SemVer.parse("999999999999999999999.0.0-rc.2+007")
    check(version.inRange(SemVer.parse("999999999999999999999.0.0-rc.2"),
        SemVer.parse("999999999999999999999.0.0-rc.10")), "version range")
    check(Uuid.v4(Bits(0)).toString() == "00000000-0000-4000-8000-000000000000", "zero entropy mask")
    let ones = Uuid.v4(Bits(255))
    check(ones == Uuid.parse("FFFFFFFF-FFFF-4FFF-BFFF-FFFFFFFFFFFF"), "ones entropy mask")
    let snapshot = ones.toBytes()
    let copy = Uuid.fromBytes(ByteView(snapshot))
    snapshot[0] = 0
    check(copy == ones && copy.hashCode() == ones.hashCode(), "UUID value ownership")
    var rng = Sampler(0)
    var replay = rng
    let items = [0, 1, 2, 3, 4, 5, 6, 7]
    check(rng.sample(items, 7) == [7, 2, 3, 0, 1, 5, 4], "partial sampling")
    replay.shuffle(items)
    check(items == [7, 2, 3, 0, 1, 5, 4, 6], "replayed permutation")
    var a = Crc32()
    var b = Crc32c()
    var h = XxHash64(seed: 42)
    for (part in [ByteView("12"), ByteView("3456789")]) {
        a.update(part)
        b.update(part)
        h.update(part)
    }
    check(a.value == 0xcbf43926 && b.value == 0xe3069283 && h.value == 0xa18395713e7331f3, "digests")
    println("PASS combined glob semver uuid random hash")
}

private class ShortSink <: Writer {
    let output = MemoryStream()
    private let stop: Int64
    init(stop: Int64) { this.stop = stop }
    public func write(bytes: ByteView): Int64 {
        let n = min(3, bytes.size)
        let room = stop - output.length
        if (room >= n) { return output.write(bytes.slice(0, n)) }
        output.write(bytes.slice(0, room))
        throw IOException(IOErrorKind.BrokenPipe, room, nativeStatus: 19)
    }
}

private func containers(): Unit {
    let limits = ArchiveLimits(1, 4, 2048)
    let entries = [ArchiveEntry(Path("a"), ByteView("data"))]
    let tar = ShortSink(2048)
    check(writeTar(entries, tar, limits) == 2048, "TAR short writes")
    let files = readTar(ByteView(tar.output.takeBytes()), limits)
    let zip = ShortSink(104)
    check(writeZip(files, zip, limits) == 104, "Store short writes")
    let bytes = ByteView(zip.output.takeBytes())
    let back = readZip(bytes, limits)
    check(back.size == 1 && back[0].path == Path("a") && back[0].content.toArray() == "data".toArray(), "Store")
    for (at in [0, 29, 32, 36, 81, 103]) {
        let failed = ShortSink(at)
        try {
            writeZip(entries, failed, limits)
            throw IllegalStateException("Missing write failure")
        } catch (error: IOException) {
            check(error.kind == IOErrorKind.BrokenPipe && error.nativeStatus == 19, "ZIP cause")
            check(error.transferred == at && failed.output.takeBytes() == bytes.slice(0, at).toArray(), "ZIP prefix")
        }
    }
    try {
        CompressionLimits(1, -1)
        throw IllegalStateException("Negative output limit accepted")
    } catch (_: IllegalArgumentException) {
        println("PASS combined compress limits archive USTAR Store ZIP prefixes=6")
    }
}

main() {
    boundaries()
    values()
    containers()
}
