package oros_json_typed_dom_bench

import oros.json.{JsonCodecs, JsonNode, YJson}
import std.convert.Parsable
import std.env.getCommandLine
import std.fs.{File, OpenMode}
import std.io.readToEnd
import std.time.MonoTime

@OverflowWrapping
private func wrap(hash: UInt64, number: Int64): UInt64 {
    (hash ^ UInt64(number)) * 1099511628211
}

private func typed(text: String): UInt64 {
    var hash: UInt64 = 14695981039346656037
    for (item in YJson.fromJson(text, codec: JsonCodecs.array(JsonCodecs.int64))) { hash = wrap(hash, item) }
    hash
}

private func dom(text: String): UInt64 {
    var hash: UInt64 = 14695981039346656037
    let array = JsonNode.parse(text).asArray()
    for (i in 0..array.size()) { hash = wrap(hash, array[i].asInt64()) }
    hash
}

@OverflowWrapping
main(): Unit {
    let args = getCommandLine()
    if (args.size != 4) { throw IllegalArgumentException("usage: MODE INPUT REPETITIONS") }
    var bytes = Array<Byte>()
    try (file = File(args[2], OpenMode.Read)) { bytes = readToEnd(file) }
    let text = String.fromUtf8(bytes)
    let codec = JsonCodecs.array(JsonCodecs.int64)
    let value = YJson.fromJson(text, codec: codec)
    let tree = JsonNode.parse(text)
    let input = typed(text)
    if (YJson.toJson(value, codec: codec) != text || tree.toJson() != text || dom(text) != input) {
        throw IllegalStateException("baseline and candidate must perform equivalent verified work")
    }
    let operation: () -> UInt64 = match (args[1]) {
        case "typed-parse" => { => typed(text) }
        case "typed-render" => { => UInt64(YJson.toJson(value, codec: codec).size) }
        case "dom-parse" => { => dom(text) }
        case "dom-render" => { => UInt64(tree.toJson().size) }
        case _ => throw IllegalArgumentException("unknown typed/DOM benchmark mode")
    }
    let repetitions = Int64.parse(args[3])
    if (repetitions <= 0) { throw IllegalArgumentException("repetitions must be positive") }
    for (_ in 0..8) { let _ = operation() }
    var accumulated: UInt64 = 0
    let start = MonoTime.now()
    for (_ in 0..repetitions) { accumulated += operation() }
    let nanos = (MonoTime.now() - start).toNanoseconds()
    println("${args[1]}\t${repetitions}\t${nanos}\t${input}\t${accumulated}")
}
