package oros_json_stream_example

import oros.bytes.ByteView
import oros.io.{Flusher, IOException, IOErrorKind, MemoryStream, Reader, Writer}
import oros.json.{JsonError, JsonFormat, JsonShapeError, parse, parseFrom, render, renderTo}
import oros.serialization.{Field, LimitError, Limits, Map, MissingFieldError, StreamDecoder, StreamEncoder,
    TypeError, Value, ValueMapping, decodeMapped, encodeMapped, arrayOf}

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

class ShortSource <: Reader & Resource {
    private let bytes: ByteView
    private let cap: Int64
    private let failAt: Int64
    private let failure: Option<IOException>
    private var closed = false
    var observed: Int64 = 0
    var ends: Int64 = 0

    init(bytes: ByteView, cap: Int64, failAt!: Int64 = Int64.Max, failure!: Option<IOException> = None) {
        this.bytes = bytes
        this.cap = cap
        this.failAt = failAt
        this.failure = failure
    }

    public func read(destination: Array<Byte>): Int64 {
        require(!closed && destination.size > 0, "reader must be borrowed with a nonempty request")
        require(destination.size <= 8192, "JSON requested an unbounded input block")
        if (observed == failAt) {
            let error = failure.getOrThrow()
            bytes.slice(observed, error.transferred).copyTo(destination)
            observed += error.transferred
            throw error
        }
        let count = minimum(minimum(cap, destination.size), minimum(bytes.size - observed, failAt - observed))
        if (count == 0) { ends++; return 0 }
        bytes.slice(observed, count).copyTo(destination)
        observed += count
        count
    }

    public func isClosed(): Bool { closed }
    public func close(): Unit { closed = true }
}

class ShortTarget <: Writer & Flusher & Resource {
    let received = MemoryStream()
    private let cap: Int64
    private let failAt: Int64
    private let failure: Option<IOException>
    private var closed = false
    var flushes: Int64 = 0
    var failedCalls: Int64 = 0

    init(cap: Int64, failAt!: Int64 = Int64.Max, failure!: Option<IOException> = None) {
        this.cap = cap
        this.failAt = failAt
        this.failure = failure
    }

    public func write(source: ByteView): Int64 {
        require(!closed && source.size > 0, "writer must be borrowed with a nonempty request")
        require(source.size <= 8192, "JSON submitted an unbounded output block")
        if (received.length == failAt) {
            failedCalls++
            if (let Some(error) <- failure) {
                received.write(source.slice(0, error.transferred))
                throw error
            }
            return 0
        }
        let count = minimum(minimum(cap, source.size), failAt - received.length)
        received.write(source.slice(0, count))
        count
    }

    public func flush(): Unit { flushes++ }
    public func isClosed(): Bool { closed }
    public func close(): Unit { closed = true }
}

func minimum(a: Int64, b: Int64): Int64 { if (a < b) { a } else { b } }

/* T001: short transfers split UTF-8, escapes, literals and decimal tokens. */
func transfers(): Unit {
    let text = "{\"z\":\"é\\ud83d\\ude00\\n\\t\\b\\f\\r\\/\\\\\\\"\",\"a\":[true,false,null,[],{},-0,-9223372036854775808,9223372036854775807]}"
    let source = ShortSource(ByteView(text + "\r\n "), 1)
    let value = parseFrom(source)
    let fields = value.asObject()
    require(fields.get("z").getOrThrow().asText() == "é😀\n\t\u{0008}\u{000c}\r/\\\"", "decoded string bytes")
    let items = fields.get("a").getOrThrow().asArray()
    require(items.size == 8 && items[0].asBoolean() && !items[1].asBoolean() && items[2].isNull &&
        items[3].asArray().size == 0 && items[4].asObject().size == 0 && items[5].asInteger() == 0 &&
        items[6].asInteger() == Int64.Min && items[7].asInteger() == Int64.Max, "integer and container values")
    require(source.ends == 1 && !source.isClosed(), "complete document checks EOF without closing")

    let expected = "{\n  \"z\": \"é😀\\n\\t\\u0008\\u000c\\r/\\\\\\\"\",\n  \"a\": [\n    true,\n    false,\n    null,\n    [],\n    {},\n    0,\n    -9223372036854775808,\n    9223372036854775807\n  ]\n}"
    let target = ShortTarget(1)
    renderTo(value, to: target, indent: 2)
    require(String.fromUtf8(target.received.takeBytes()) == expected, "short writes must emit exact UTF-8 in field order")
    require(render(value, indent: 2) == expected, "existing String renderer emits the same wire form")
    require(target.flushes == 0 && !target.isClosed(), "renderer neither flushes nor closes the target")

    let builder = StringBuilder()
    builder.append("x")
    for (_ in 0..1024) { builder.append("😀😀") }
    builder.append("é\n\u{0000}")
    let long = builder.toString()
    let output = ShortTarget(31)
    renderTo(Value.Text(long), to: output)
    let encoded = output.received.takeBytes()
    require(encoded.size == 8205, "long wire value has exact escaped length")
    require(parseFrom(ShortSource(ByteView(encoded), 137)).asText() == long &&
        parse(String.fromUtf8(encoded)).asText() == long, "multi-block raw and escaped text is not dropped or reordered")
}

func expectPosition(run: () -> Value, offset: Int64, line: Int64, column: Int64): Unit {
    try { run() } catch (error: JsonError) {
        require(error.position == offset && error.line == line && error.column == column,
            "expected ${offset}/${line}/${column}, got ${error.position}/${error.line}/${error.column}")
        return
    }
    throw IllegalStateException("malformed JSON was accepted")
}

/* T002/T003: syntax offsets include UTF-8 bytes, not scalar counts. */
func positions(): Unit {
    for ((text, offset, line, column) in [
        ("[\n\"é\\x\"]", 6, 2, 5), ("{}\r\n x", 5, 2, 2), ("{\"é\":1,\"\\u00e9\":2}", 16, 1, 17),
        ("\"\\u12", 3, 1, 4), ("\"\\u1x00\"", 4, 1, 5), ("\"\\ud800\\u0041\"", 9, 1, 10),
        ("\"\\ud800\\udb41\"", 10, 1, 11),
        ("\"\\ud800\"", 7, 1, 8), ("\"\\udc00\"", 7, 1, 8), ("tr", 0, 1, 1),
        ("[\n -9223372036854775809]", 3, 2, 2), ("9223372036854775808", 0, 1, 1),
        ("01", 1, 1, 2), ("1.0", 3, 1, 4), ("1e2", 3, 1, 4), ("1e+", 3, 1, 4),
        ("9223372036854775808.", 20, 1, 21), ("{\"a\":1,}", 7, 1, 8), ("[1,]", 3, 1, 4),
        (" \n", 2, 2, 1)
    ]) {
        expectPosition({ => parse(text) }, offset, line, column)
        expectPosition({ => parseFrom(ShortSource(ByteView(text), 1)) }, offset, line, column)
    }
    for ((bytes, offset) in [
        ([0x22u8, 0x80u8, 0x22u8], 1), ([0x22u8, 0xC0u8, 0x80u8, 0x22u8], 1),
        ([0x22u8, 0xE0u8, 0x80u8, 0x80u8], 2), ([0x22u8, 0xEDu8, 0xA0u8, 0x80u8], 2),
        ([0x22u8, 0xF4u8, 0x90u8, 0x80u8, 0x80u8], 2), ([0x22u8, 0xC2u8, 0x22u8], 2),
        ([0x22u8, 0xF0u8, 0x9Fu8, 0x98u8], 4), ([0x22u8, 0x00u8, 0x22u8], 1)
    ]) {
        expectPosition({ => parseFrom(ShortSource(ByteView(bytes), 1)) }, offset, 1, offset + 1)
    }

    let builder = StringBuilder()
    for (_ in 0..5000) { builder.append("3") }
    let longInteger = builder.toString()
    expectPosition({ => parseFrom(ShortSource(ByteView(longInteger), 197)) }, 0, 1, 1)
    let malformedExponent = longInteger + "e+"
    expectPosition({ => parseFrom(ShortSource(ByteView(malformedExponent), 197)) }, 5002, 1, 5003)
}

/* T004: each budget stops parsing without demanding the unread suffix. */
func budgets(): Unit {
    let exact = "{\"é\":[\"\\ud83d\\ude00\"]}"
    let whole = parseFrom(ShortSource(ByteView(exact), 1), limits: Limits(maxDepth: 2, maxItems: 2, maxTextBytes: 4))
    require(whole.asObject().get("é").getOrThrow().asArray()[0].asText() == "😀", "exact budgets admit a document")
    for ((text, boundary, limits, kind) in [
        ("[[0]]", 2, Limits(maxDepth: 1), "depth"),
        ("[0,9]", 3, Limits(maxItems: 1), "items"),
        ("\"\\ud83d\\ude00\"", 13, Limits(maxTextBytes: 3), "text"),
        ("{\"abc\":0}", 5, Limits(maxTextBytes: 2), "text")
    ]) {
        let forbidden = IOException(IOErrorKind.Interrupted, 0, nativeStatus: 4)
        let source = ShortSource(ByteView(text), 1, failAt: boundary, failure: Some(forbidden))
        var refused = false
        try { parseFrom(source, limits: limits) } catch (error: LimitError) {
            refused = error.limit == kind
        }
        require(refused && source.observed == boundary && !source.isClosed(), "limit '${kind}' must fail before reading on")
    }
}

/* An observed bad HEX digit outranks a failure in a later read. */
func escapePrecedence(): Unit {
    let failure = IOException(IOErrorKind.Interrupted, 0, nativeStatus: 4)
    let bad = ShortSource(ByteView("\"\\ux"), 1, failAt: 4, failure: Some(failure))
    expectPosition({ => parseFrom(bad) }, 3, 1, 4)
    require(bad.observed == 4 && !bad.isClosed(), "bad HEX digit must not demand a fourth digit or EOF")
    let validPrefix = ShortSource(ByteView("\"\\u1"), 1, failAt: 4, failure: Some(failure))
    var originalFailure = false
    try { parseFrom(validPrefix) } catch (error: IOException) { originalFailure = refEq(error, failure) }
    require(originalFailure && !validPrefix.isClosed(), "incomplete valid HEX prefix still needs the next read")

    let high = "\"\\ud800\\u"
    for (suffix in ["C", "dB"]) {
        let text = high + suffix
        let source = ShortSource(ByteView(text), 1, failAt: text.size, failure: Some(failure))
        expectPosition({ => parseFrom(source) }, text.size - 1, 1, text.size)
        require(source.observed == text.size && !source.isClosed(),
            "bad low-surrogate prefix must not attempt one more read")
    }
    for (suffix in ["D", "dC"]) {
        let text = high + suffix
        let source = ShortSource(ByteView(text), 1, failAt: text.size, failure: Some(failure))
        var propagated = false
        try { parseFrom(source) } catch (error: IOException) { propagated = refEq(error, failure) }
        require(propagated && !source.isClosed(), "valid low-surrogate prefix still needs the next read")
    }
}

func expectLimit(kind: String, run: () -> Unit): Unit {
    try { run() } catch (error: LimitError) {
        require(error.limit == kind, "expected '${kind}' limit, got '${error.limit}'")
        return
    }
    throw IllegalStateException("expected '${kind}' limit rejection")
}

/* Bound all shape failures without relying on an actual stack overflow. */
func treeShape(): Unit {
    let record = Map()
    let self = Value.Record(record)
    record.put("self", self)
    let other = Map()
    let viaArray = arrayOf([Value.Record(other)])
    other.put("back", viaArray)
    for (cycle in [self, viaArray]) {
        var refused = false
        try { render(cycle) } catch (_: JsonShapeError) { refused = true }
        require(refused, "cyclic record path must be rejected by render")
        refused = false
        let target = ShortTarget(2, failAt: 0)
        try { renderTo(cycle, to: target, indent: Int64.Max) } catch (_: JsonShapeError) { refused = true }
        require(refused && target.failedCalls == 0 && target.received.length == 0 && !target.isClosed() &&
            target.flushes == 0, "cyclic record path must fail before attempting any destination write")
    }

    let items = Array<Value>(2, repeat: Value.Null)
    let sliced = arrayOf(items.slice(1, 1))
    items[1] = sliced
    let selfArray = Array<Value>(1, repeat: Value.Null)
    let selfValue = arrayOf(selfArray)
    selfArray[0] = selfValue
    let mixedFields = Map()
    let mixedItems = Array<Value>(1, repeat: Value.Record(mixedFields))
    let mixed = arrayOf(mixedItems)
    mixedFields.put("back", mixed)
    let wide = Limits(maxDepth: Int64.Max, maxItems: Int64.Max, maxTextBytes: Int64.Max)
    for (cycle in [selfValue, arrayOf(items), mixed]) {
        let target = ShortTarget(2, failAt: 0)
        var refused = false
        try { renderTo(cycle, to: target, limits: wide, indent: Int64.Max) }
        catch (_: JsonShapeError) { refused = true }
        require(refused && target.failedCalls == 0 && !target.isClosed(),
            "array or mixed cycles must fail before output with maximally permissive budgets")
    }

    let shared = Map()
    shared.put("v", Value.Integer(1))
    let reused = arrayOf([Value.Record(shared)])
    require(render(arrayOf([reused, reused])) == "[[{\"v\":1}],[{\"v\":1}]]",
        "shared acyclic containers must be expanded at each use")
    let tailStorage = Array<Value>(2, repeat: Value.Null)
    tailStorage[0] = arrayOf(tailStorage.slice(1, 1))
    require(render(arrayOf(tailStorage)) == "[[null],null]",
        "overlapping array slices do not by themselves form a cycle")
}

func depthAndRenderLimits(): Unit {
    let depth: Int64 = 2049
    let wide = Limits(maxDepth: Int64.Max, maxItems: Int64.Max, maxTextBytes: Int64.Max)
    let exactLimits = Limits(maxDepth: depth, maxItems: depth)
    let text = StringBuilder()
    for (i in 0..depth) { text.append(if (i % 2 == 0) { "[" } else { "{\"n\":" }) }
    let opening = text.toString()
    text.append("null")
    for (i in 0..depth) { text.append(if (i % 2 == 0) { "]" } else { "}" }) }
    let exact = text.toString()
    let decoded = parseFrom(ShortSource(ByteView(exact), 11), limits: exactLimits)
    require(render(decoded, limits: wide) == exact && render(parse(exact, limits: wide), limits: exactLimits) == exact,
        "2,049 mixed array/object levels are accepted at or below the configured limit")
    let direct = ShortTarget(29)
    renderTo(decoded, to: direct, limits: exactLimits)
    require(String.fromUtf8(direct.received.takeBytes()) == exact, "stream renderer finishes all nested containers")
    expectLimit("depth", { => parse(exact, limits: Limits(maxDepth: depth - 1)); () })
    expectLimit("items", { => parse(exact, limits: Limits(maxDepth: depth, maxItems: depth - 1)); () })

    let tooDeep = "[" + exact + "]"
    expectLimit("depth", { => parse(tooDeep, limits: Limits(maxDepth: depth)); () })
    let source = ShortSource(ByteView(tooDeep), 1, failAt: opening.size + 1,
        failure: Some(IOException(IOErrorKind.Interrupted, 0)))
    expectLimit("depth", { => parseFrom(source, limits: Limits(maxDepth: depth)); () })
    require(source.observed == opening.size + 1, "depth rejection does not read a child past the violating opener")

    let target = ShortTarget(2, failAt: 0)
    let overDepth = arrayOf([decoded])
    expectLimit("depth", { => renderTo(overDepth, to: target, limits: Limits(maxDepth: depth)) })
    expectLimit("items", { => renderTo(decoded, to: target, limits: Limits(maxDepth: depth, maxItems: depth - 1)) })
    expectLimit("depth", { => renderTo(arrayOf([arrayOf([])]), to: target, limits: Limits(maxDepth: 1)) })
    expectLimit("items", { => JsonFormat(limits: Limits(maxItems: 1)).encode(
        arrayOf([Value.Null, Value.Null]), to: target) })
    let fields = Map()
    fields.put("é", Value.Text("x"))
    expectLimit("text", { => renderTo(Value.Record(fields), to: target, limits: Limits(maxTextBytes: 1)) })
    expectLimit("text", { => renderTo(Value.Text("é"), to: target, limits: Limits(maxTextBytes: 1)) })
    require(target.failedCalls == 0 && target.flushes == 0 && !target.isClosed(),
        "encode limits are enforced before writing or releasing the destination")
    let exactOutput = ShortTarget(2)
    JsonFormat(limits: Limits(maxDepth: 1, maxItems: 1, maxTextBytes: 2)).encode(Value.Record(fields), to: exactOutput)
    require(String.fromUtf8(exactOutput.received.takeBytes()) == "{\"é\":\"x\"}", "exact output budgets admit an object")
}

/* T005: do not wrap a physical failure or retry its accepted prefix. */
func failures(): Unit {
    let readFailure = IOException(IOErrorKind.Interrupted, 1, nativeStatus: 4, causes: [Exception("read")])
    let source = ShortSource(ByteView("[0]X"), 1, failAt: 3, failure: Some(readFailure))
    var readFailed = false
    try { parseFrom(source) } catch (error: IOException) {
        readFailed = refEq(error, readFailure) && error.transferred == 1 && error.nativeStatus == 4
    }
    require(readFailed && source.observed == 4 && !source.isClosed(), "trailing EOF probe preserves physical read failure")

    let value = arrayOf([Value.Integer(12345), Value.Null])
    let writeFailure = IOException(IOErrorKind.BrokenPipe, 1, nativeStatus: 32, causes: [Exception("write")])
    let target = ShortTarget(2, failAt: 4, failure: Some(writeFailure))
    var writeFailed = false
    try { renderTo(value, to: target) } catch (error: IOException) {
        writeFailed = refEq(error, writeFailure) && error.transferred == 1 && error.nativeStatus == 32
    }
    require(writeFailed && target.failedCalls == 1 && String.fromUtf8(target.received.takeBytes()) == "[1234" &&
        !target.isClosed() && target.flushes == 0, "physical short write failure is neither retried, flushed nor closed")

    let stalled = ShortTarget(2, failAt: 3)
    var stalledAsExpected = false
    try { renderTo(value, to: stalled) } catch (error: IOException) {
        stalledAsExpected = error.kind == IOErrorKind.WriteZero && error.transferred == 3
    }
    require(stalledAsExpected && stalled.failedCalls == 1 && String.fromUtf8(stalled.received.takeBytes()) == "[12",
        "a zero-progress writer fails once with precisely the accepted prefix")

    /* A complete pretty-print would need more bytes than a String can hold.
     * The actual writer only has to accept one small prefix before failing. */
    let early = ShortTarget(2, failAt: 3, failure: Some(writeFailure))
    var stoppedEarly = false
    try { renderTo(value, to: early, indent: Int64.Max) } catch (error: IOException) {
        stoppedEarly = refEq(error, writeFailure)
    }
    require(stoppedEarly && early.failedCalls == 1 && String.fromUtf8(early.received.takeBytes()) == "[\n  ",
        "an early sink failure stops generation without materializing the rest of the document")

    let untouched = ShortTarget(1)
    var invalidIndent = false
    try { renderTo(value, to: untouched, indent: -1) } catch (_: IllegalArgumentException) { invalidIndent = true }
    require(invalidIndent && untouched.received.length == 0, "reject negative indent before emitting bytes")
}

struct Settings {
    let label: String
    let retries: Int64

    init(label: String, retries: Int64) {
        this.label = label
        this.retries = retries
    }
}

class SettingsMapping <: ValueMapping<Settings> {
    private let label = Field<String>("display-name", { value => value.asText() }, { text => Value.Text(text) })
    private let retries = Field<Int64>("retry-count", { value => value.asInteger() }, { n => Value.Integer(n) },
        defaultValue: Some({ => 3 }))

    public func fromValue(value: Value): Settings {
        let fields = value.asObject()
        Settings(label.read(fields), retries.read(fields))
    }

    public func toValue(settings: Settings): Value {
        let fields = Map()
        label.write(fields, settings.label)
        retries.write(fields, settings.retries)
        Value.Record(fields)
    }
}

private func mapEditOrder(): Unit {
    let members = Map()
    members.put("a", Value.Integer(1))
    members.put("b", Value.Integer(2))
    members.put("a", Value.Integer(3))
    require(render(Value.Record(members)) == "{\"a\":3,\"b\":2}", "replacing a key keeps its position")
    members.remove("a")
    members.put("a", Value.Integer(4))
    require(render(Value.Record(members)) == "{\"b\":2,\"a\":4}", "re-insertion appends the key")
}

/* T006: map explicit names without a format dependency or deriving macro. */
func typedMapping(): Unit {
    let decoder: StreamDecoder = JsonFormat(limits: Limits(maxItems: 2))
    let encoder: StreamEncoder = JsonFormat()
    let mapping = SettingsMapping()
    let settings = decodeMapped(ShortSource(ByteView("{\"display-name\":\"ready\"}"), 2), decoder, mapping)
    require(settings.label == "ready" && settings.retries == 3, "only an absent field uses its declared default")
    let output = ShortTarget(2)
    encodeMapped(settings, to: output, encoder: encoder, mapping: mapping)
    require(String.fromUtf8(output.received.takeBytes()) == "{\"display-name\":\"ready\",\"retry-count\":3}",
        "encoding emits only the explicit wire names and does not omit a supplied default")

    let model = Map()
    model.put("display-name", Value.Text("local"))
    model.put("retry-count", Value.Integer(0))
    require(mapping.fromValue(Value.Record(model)).retries == 0, "an explicit zero does not use the default")
    model.put("retry-count", Value.Null)
    var mismatch = false
    try { mapping.fromValue(Value.Record(model)) } catch (_: TypeError) { mismatch = true }
    require(mismatch, "present null must be decoded, not replaced by the default")
    model.remove("display-name")
    model.put("label", Value.Text("not the wire name"))
    var missing = false
    try { mapping.fromValue(Value.Record(model)) } catch (error: MissingFieldError) { missing = error.name == "display-name" }
    require(missing, "required mapping rejects a missing wire name even when a similarly named field is present")
}

main(): Unit {
    transfers()
    positions()
    budgets()
    escapePrecedence()
    treeShape()
    depthAndRenderLimits()
    failures()
    typedMapping()
    mapEditOrder()
    println("PASS json-stream")
}
