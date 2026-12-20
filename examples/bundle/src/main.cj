package oros_bundle

import oros.archive.{ArchiveEntry, ArchiveLimits, readTar, readZip, writeTar, writeZip}
import oros.bytes.ByteView
import oros.compress.{CompressionFormat, CompressionLimits}
import oros.encoding.hexEncode
import oros.glob.Glob
import oros.hash.{Crc32c, XxHash64}
import oros.io.{BytesReader, IOException, MemoryStream, readStreamToEnd}
import oros.path.Path
import oros.random.Sampler
import oros.semver.SemVer
import oros.text.parse.unsignedExact
import oros.uuid.Uuid
import oros_linux.net.LinuxSecureRandom
import oros_linux_zlib.LinuxZlib
import std.collection.ArrayList
import std.fs.{File, OpenMode}

private let limits = ArchiveLimits(1024, 16 * 1024 * 1024, 20 * 1024 * 1024)

private func load(path: String, maximum: Int64): ByteView {
    let file = File(path, OpenMode.Read)
    try { ByteView(readStreamToEnd(file, maxBytes: maximum)) } finally { file.close() }
}

private func files(format: String, input: String): Array<ArchiveEntry> {
    let data = load(input, limits.maxArchiveBytes)
    match (format) {
        case "tar" => readTar(data, limits)
        case "store" => readZip(data, limits)
        case "zip" => readZip(data, limits, codec: Some(LinuxZlib()))
        case _ => throw IllegalArgumentException("Expected tar, store or zip")
    }
}

private func save(format: String, entries: Array<ArchiveEntry>, path: String): Unit {
    let result = MemoryStream()
    match (format) {
        case "tar" => writeTar(entries, result, limits)
        case "store" => writeZip(entries, result, limits)
        case "zip" => writeZip(entries, result, limits, codec: Some(LinuxZlib()))
        case _ => throw IllegalArgumentException("Expected tar, store or zip")
    }
    File.writeTo(path, result.takeBytes())
}

// Only explicitly supplied trusted local inputs are opened; archive names never become I/O paths.
private func pack(args: Array<String>): Unit {
    let version = SemVer.parse(args[3])
    if (!version.inRange(SemVer.parse(args[4]), SemVer.parse(args[5]))) {
        throw IllegalArgumentException("Version outside the requested interval")
    }
    let filter = Glob(args[6])
    let selected = ArrayList<ArchiveEntry>()
    var remaining = limits.maxContentBytes
    for (i in 7..args.size) {
        let path = Path(args[i])
        if (!filter.matches(path)) { continue }
        if (selected.size == limits.maxEntries) { throw IllegalArgumentException("Too many inputs") }
        let content = load(args[i], remaining)
        selected.add(ArchiveEntry(path, content))
        remaining -= content.size
    }
    let batch = Uuid.v4(LinuxSecureRandom())
    save(args[1], selected.toArray(), args[2])
    println("${batch.toString()} ${version.toString()} ${selected.size}")
}

private func inspect(entries: Array<ArchiveEntry>, seed: UInt64): Unit {
    var sampler = Sampler(seed)
    for (entry in sampler.sample(entries, min(3, entries.size))) {
        var crc = Crc32c()
        var fingerprint = XxHash64()
        crc.update(entry.content)
        fingerprint.update(entry.content)
        let name = hexEncode(ByteView(entry.path.toString()))
        println("${name} ${entry.content.size} ${crc.value} ${fingerprint.value}")
    }
}

private func transform(args: Array<String>): Unit {
    let format = match (args[1]) {
        case "gzip" => CompressionFormat.Gzip
        case "zlib" => CompressionFormat.Zlib
        case "raw" => CompressionFormat.RawDeflate
        case _ => throw IllegalArgumentException("Expected gzip, zlib or raw")
    }
    let bound = CompressionLimits(limits.maxArchiveBytes, limits.maxArchiveBytes)
    let source = BytesReader(load(args[2], bound.maxInputBytes))
    let output = MemoryStream()
    let codec = LinuxZlib()
    if (args[0] == "encode") {
        codec.compress(format, source, output, bound)
    } else {
        codec.decompress(format, source, output, bound)
    }
    File.writeTo(args[3], output.takeBytes())
}

private func run(args: Array<String>): Int64 {
    if (args.size >= 7 && args[0] == "pack") {
        pack(args)
    } else if (args.size == 4 && args[0] == "inspect") {
        inspect(files(args[1], args[2]), unsignedExact(args[3], 0, args[3].size))
    } else if (args.size == 5 && args[0] == "convert") {
        save(args[2], files(args[1], args[3]), args[4])
    } else if (args.size == 4 && (args[0] == "encode" || args[0] == "decode")) {
        transform(args)
    } else {
        println("pack FORMAT OUT VERSION LOWER UPPER GLOB [FILES...] | inspect FORMAT IN SEED")
        println("convert FROM TO IN OUT | encode/decode gzip|zlib|raw IN OUT")
        return 2
    }
    0
}

main(args: Array<String>): Int64 {
    try {
        run(args)
    } catch (error: IOException) {
        println("I/O ${error.kind} after ${error.transferred} bytes")
        3
    } catch (error: IllegalArgumentException) {
        println(error.message)
        4
    } catch (error: IllegalStateException) {
        println(error.message)
        5
    }
}
