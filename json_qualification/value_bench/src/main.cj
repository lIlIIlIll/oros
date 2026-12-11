package oros_json_value_bench

import oros.bytes.ByteView
import oros.io.{BytesReader, MemoryStream}
import oros.json.{parse, parseFrom, render, renderTo}
import oros.serialization.Value
import std.convert.Parsable
import std.env.getCommandLine
import std.fs.{File, OpenMode}
import std.io.readToEnd
import std.runtime.{getAllocatedHeapSize, getGCCount, isGCRunning, setGCThreshold}
import std.time.MonoTime

@OverflowWrapping
private func checksum(value: Value): UInt64 {
    var hash: UInt64 = 14695981039346656037
    for (item in value.asArray()) {
        hash = (hash ^ UInt64(item.asInteger())) * 1099511628211
    }
    hash
}

@OverflowWrapping
private func exactChecksum(value: Value): UInt64 {
    var hash: UInt64 = 14695981039346656037
    for (item in value.asArray()) {
        for (byte in unsafe { item.asNumber().numberText.rawData() }) {
            hash = (hash ^ UInt64(byte)) * 1099511628211
        }
        hash = (hash ^ UInt64(b',')) * 1099511628211
    }
    hash
}

private func run(mode: String, text: String, bytes: ByteView, value: Value): UInt64 {
    match (mode) {
        case "parse-memory" => checksum(parse(text))
        case "parse-stream" => checksum(parseFrom(BytesReader(bytes)))
        case "parse-exact-memory" => exactChecksum(parse(text))
        case "parse-exact-stream" => exactChecksum(parseFrom(BytesReader(bytes)))
        case "render-memory" => UInt64(render(value).size)
        case "render-stream" =>
            let out = MemoryStream()
            renderTo(value, to: out)
            UInt64(out.length)
        case _ => throw IllegalArgumentException("unknown benchmark mode")
    }
}

@OverflowWrapping
main(): Unit {
    let args = getCommandLine()
    if (args.size != 4) { throw IllegalArgumentException("usage: MODE INPUT REPETITIONS") }
    var bytes = Array<Byte>()
    try (file = File(args[2], OpenMode.Read)) { bytes = readToEnd(file) }
    let text = String.fromUtf8(bytes)
    let view = ByteView(bytes)
    let value = parse(text)
    let exact = args[1] == "parse-exact-memory" || args[1] == "parse-exact-stream"
    let initial = if (exact) { exactChecksum(value) } else { checksum(value) }
    let out = MemoryStream()
    renderTo(value, to: out)
    let streamed = parseFrom(BytesReader(view))
    let streamedHash = if (exact) { exactChecksum(streamed) } else { checksum(streamed) }
    if (render(value) != text || String.fromUtf8(out.takeBytes()) != text || streamedHash != initial) {
        throw IllegalStateException("mode or source changed the encoded fixture")
    }
    let repetitions = Int64.parse(args[3])
    if (repetitions <= 0) { throw IllegalArgumentException("repetitions must be positive") }
    let allocating = args[1] == "alloc-memory" || args[1] == "alloc-stream"
    let mode = if (args[1] == "alloc-memory") { "parse-memory" }
        else if (args[1] == "alloc-stream") { "parse-stream" } else { args[1] }
    if (allocating) { setGCThreshold(128 * 1024) }
    for (_ in 0..8) { let _ = run(mode, text, view, value) }
    var accumulated: UInt64 = 0
    if (allocating) {
        let collections = getGCCount()
        if (isGCRunning()) { throw IllegalStateException("collection active at allocation baseline") }
        let before = getAllocatedHeapSize()
        for (_ in 0..repetitions) { accumulated += run(mode, text, view, value) }
        let growth = getAllocatedHeapSize() - before
        if (growth < 0 || isGCRunning() || getGCCount() != collections) {
            throw IllegalStateException("collection overlapped allocation observation")
        }
        println("${args[1]}\t${repetitions}\t${growth}\t${initial}\t${accumulated}")
        return
    }
    let start = MonoTime.now()
    for (_ in 0..repetitions) { accumulated += run(mode, text, view, value) }
    let nanos = (MonoTime.now() - start).toNanoseconds()
    println("${mode}\t${repetitions}\t${nanos}\t${initial}\t${accumulated}")
}
