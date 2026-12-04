package oros_json_value_oracle

import oros.bytes.{ByteBuffer, ByteView}
import oros.io.{Reader, Writer}
import oros.json.{JsonError, JsonNode, parse, parseFrom, render, renderTo, toValue}
import oros.serialization.{ExactNumber, TypeError, Value}
import std.env.getCommandLine
import std.fs.{File, OpenMode}
import std.io.readToEnd

private class OneByteReader <: Reader {
    private let input: ByteView
    private var offset: Int64 = 0

    init(text: String) { input = ByteView(text) }
    public func read(destination: Array<Byte>): Int64 {
        if (destination.isEmpty() || offset == input.size) { return 0 }
        destination[0] = input[offset]
        offset++
        1
    }
}

private class OneByteWriter <: Writer {
    let bytes = ByteBuffer()
    public func write(source: ByteView): Int64 {
        if (source.size == 0) { return 0 }
        bytes.append(source[0])
        1
    }
}

private func check(condition: Bool, index: Int64, assertion: String): Unit {
    if (!condition) { throw Exception("case ${index}: ${assertion}") }
}

private func repr(value: Value): ExactNumber {
    match (value) {
        case Value.Integer(integer) => ExactNumber(integer.toString())
        case Value.Number(number) => number
        case _ => throw Exception("expected a numeric fixture")
    }
}

private func ordered(a: ExactNumber, b: ExactNumber): String {
    match (a.compare(b)) { case Ordering.LT => "-1"; case Ordering.EQ => "0"; case Ordering.GT => "1" }
}

private func narrow(value: Value): String {
    try { value.toInt64Exact().toString() }
    catch (_: TypeError) { "fraction" }
    catch (_: OverflowException) { "overflow" }
}

private func rounded(number: ExactNumber): String {
    try { number.toFloat64().toBits().toString() }
    catch (_: OverflowException) { "overflow" }
}

private func rejected(decode: () -> Value): Bool {
    try { let _ = decode(); false } catch (_: JsonError) { true }
}

main(): Unit {
    let argv = getCommandLine()
    if (argv.size != 2) { throw IllegalArgumentException("usage: value_oracle VECTORS.tsv") }
    var content = ""
    try (file = File(argv[1], OpenMode.Read)) { content = String.fromUtf8(readToEnd(file)) }
    var count: Int64 = 0
    for (row in content.split("\n")) {
        if (row.isEmpty()) { continue }
        let fields = row.split("\t")
        let input = fields[1]
        if (fields[0] == "compare") {
            let mem = parse(input)
            let streamed = parseFrom(OneByteReader(input))
            let viewed = toValue(JsonNode.parse(input))
            let output = OneByteWriter()
            renderTo(streamed, to: output)
            let canonical = if (input == "-0") { "0" } else { input }
            check(render(mem) == canonical && render(viewed) == canonical &&
                String.fromUtf8(output.bytes.takeArray()) == canonical, count, "numeric spelling or transport")
            check(ordered(repr(mem), ExactNumber(fields[2])) == fields[3], count, "mathematical order")
            check(narrow(mem) == fields[4], count, "exact Int64 conversion")
            check(rounded(ExactNumber(input)) == fields[5], count, "binary64 rounding against Decimal oracle")
        } else if (fields[0] == "reject") {
            check(rejected({ => parse(input) }) && rejected({ => parseFrom(OneByteReader(input)) }),
                count, "expected both sources to reject invalid grammar")
        } else if (fields[0] == "accept") {
            let memory = parse(input)
            let streamed = parseFrom(OneByteReader(input))
            check(render(memory) == render(streamed), count, "fragmented and memory semantics differ")
        } else {
            throw IllegalArgumentException("unexpected vector type")
        }
        count++
    }
    println("PASS json-value-oracle cases=${count}")
}
