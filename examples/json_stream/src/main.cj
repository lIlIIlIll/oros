package oros_json_stream_example

import oros.bytes.ByteView
import oros.io.{Flusher, IOException, IOErrorKind, MemoryStream, Reader, Writer}
import oros.json.{GeneratedSupportV1, JsonCodec, JsonDirectWriter, JsonDuplicateKeyPolicy, JsonError, JsonException, JsonFormat, JsonKind,
    JsonLocation, JsonNode, JsonReadOptions, JsonReader, JsonShapeError, JsonWriter, ValueCodec, Json, parse, parseFrom,
    render, renderTo, toValue}
import oros.serialization.{Field, LimitError, Limits, Map, MissingFieldError, StreamDecoder, StreamEncoder,
    TypeError, Value, ValueMapping, decodeMapped, encodeMapped, arrayOf}

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

class ShortSource <: Reader & Resource {
    private let bytes: ByteView
    private let cap: Int64
    private let failAt: Int64
    private let failure: Option<Exception>
    private var closed = false
    var observed: Int64 = 0
    var ends: Int64 = 0

    init(bytes: ByteView, cap: Int64, failAt!: Int64 = Int64.Max, failure!: Option<Exception> = None) {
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
            if (let io: IOException <- error) {
                bytes.slice(observed, io.transferred).copyTo(destination)
                observed += io.transferred
            }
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
        ("01", 1, 1, 2), ("1.", 2, 1, 3), ("1e+", 3, 1, 4),
        ("9223372036854775808.", 20, 1, 21), ("{\"a\":1,}", 7, 1, 8), ("[1,]", 3, 1, 4),
        (" \n", 2, 2, 1)
    ]) {
        expectPosition({ => parse(text) }, offset, line, column)
        expectPosition({ => parseFrom(ShortSource(ByteView(text), 1)) }, offset, line, column)
    }
    let lines = StringBuilder()
    for (_ in 0..4097) { lines.append('\n') }
    lines.append(" \"line\n\"")
    let pastWindow = lines.toString()
    expectPosition({ => parse(pastWindow) }, 4103, 4098, 7)
    expectPosition({ => parseFrom(ShortSource(ByteView(pastWindow), 1)) }, 4103, 4098, 7)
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
    require(parseFrom(ShortSource(ByteView(longInteger), 197)).asNumber().numberText == longInteger,
        "long integer spans many refills without narrowing")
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

func exactNumbers(): Unit {
    for ((text, integer) in [
        ("42", 42), ("-123", -123), ("9007199254740993", 9007199254740993),
        ("-0", 0), ("-9223372036854775808", Int64.Min), ("9223372036854775807", Int64.Max)
    ]) {
        require(parse(text).asInteger() == integer &&
            parseFrom(ShortSource(ByteView(text), 1)).asInteger() == integer &&
            toValue(JsonNode.parse(text)).asInteger() == integer, "expected unboxed integer semantics: ${text}")
    }
    for (text in ["9223372036854775808", "18446744073709551615", "-9223372036854775809",
        "-92233720368547758080", "-9223372036854775808.0", "3.14159265358979323846", "1.00", "1e1000",
        "0.000000000000000001", "-0.0", "1E+003", "1e-999999999999999999999999"]) {
        let value = parse(text)
        require(value.asNumber().numberText == text && render(value) == text, "number text round trip: ${text}")
        let streamed = parseFrom(ShortSource(ByteView(text), 1))
        require(streamed.asNumber().numberText == text && toValue(JsonNode.parse(text)).asNumber().numberText == text,
            "stream and view preserve number text: ${text}")
        let writer = ShortTarget(1)
        renderTo(streamed, to: writer)
        require(String.fromUtf8(writer.received.takeBytes()) == text, "short writer preserves number text: ${text}")
    }
    var wide = false
    try { parse("9223372036854775808").toInt64Exact() } catch (_: OverflowException) { wide = true }
    require(wide, "wide number refuses explicit Int64 narrowing")
}

func valueArrayWindows(): Unit {
    let mixed = "[1,-2,0,9223372036854775807,-9223372036854775808,1.00,9223372036854775808,[3,4],true,5]"
    let limits = Limits(maxInputBytes: mixed.size, maxItems: 12, maxNumberBytes: 20)
    require(render(parse(mixed, limits: limits)) == mixed, "integer window preserves mixed array order")
    for (cap in [1, 2, 7, 31, mixed.size]) {
        let input = ShortSource(ByteView(mixed), cap)
        require(render(parseFrom(input, limits: limits)) == mixed && input.ends == 1,
            "a split token or separator resumes at the same byte")
    }
    for ((text, offset) in [("[1,2,01]", 6), ("[1,2,]", 5), ("[1,2 3]", 5), ("[1,2,3e]", 7)]) {
        expectPosition({ => parse(text) }, offset, 1, offset + 1)
        expectPosition({ => parseFrom(ShortSource(ByteView(text), 4)) }, offset, 1, offset + 1)
    }
    let limited = Limits(maxItems: 2, maxNumberBytes: 1)
    expectLimit("items", { => parse("[1,2,33]", limits: limited); () })
    expectLimit("number", { => parse("[1,22]", limits: limited); () })
    expectLimit("input", { => parse("[1,22]", limits: Limits(maxInputBytes: 4, maxNumberBytes: 1)); () })
    let failure = IOException(IOErrorKind.Interrupted, 0)
    let source = ShortSource(ByteView("[1,2,3]"), 5, failAt: 5, failure: Some(failure))
    var original = false
    try { parseFrom(source) } catch (error: IOException) { original = refEq(error, failure) }
    require(original && source.observed == 5, "integer window preserves the next refill failure")
}

func numberPrecedence(): Unit {
    let tokenLimit = Limits(maxNumberBytes: 1)
    expectPosition({ => parse("01", limits: tokenLimit) }, 1, 1, 2)
    expectPosition({ => parseFrom(ShortSource(ByteView("01"), 1), limits: tokenLimit) }, 1, 1, 2)
    expectLimit("number", { => let _ = parse("1.", limits: tokenLimit) })
    expectLimit("number", { => let _ = parseFrom(ShortSource(ByteView("1."), 1), limits: tokenLimit) })
    let both = Limits(maxInputBytes: 1, maxNumberBytes: 1)
    let exact = ShortSource(ByteView("1"), 4)
    require(parseFrom(exact, limits: both).asInteger() == 1 && exact.ends == 1, "exact input budget consumes EOF")
    expectLimit("input", { => let _ = parse("12", limits: both) })
    let excess = ShortSource(ByteView("1234"), 4)
    expectLimit("input", { => let _ = parseFrom(excess, limits: both) })
    require(excess.observed == 2, "at most one input probe byte")
    let oneItem = Limits(maxItems: 1)
    expectPosition({ => parse("[0 9]", limits: oneItem) }, 3, 1, 4)
    expectPosition({ => parseFrom(ShortSource(ByteView("[0 9]"), 1), limits: oneItem) }, 3, 1, 4)
    let unreadItem = ShortSource(ByteView("[0,9]"), 1)
    expectLimit("items", { => let _ = parseFrom(unreadItem, limits: oneItem) })
    require(unreadItem.observed == 3, "charge only after validating the comma and before reading the next value")
    let writer = ShortTarget(1)
    expectLimit("number", { => renderTo(Value.Integer(-1), to: writer, limits: tokenLimit) })
    require(writer.received.length == 0, "number limit preflight leaves sink untouched")
    let failure = IOException(IOErrorKind.Interrupted, 0, nativeStatus: 4)
    let source = ShortSource(ByteView("1.25"), 1, failAt: 4, failure: Some(failure))
    var original = false
    try { parseFrom(source) } catch (error: IOException) { original = refEq(error, failure) }
    require(original && source.observed == 4, "complete token cannot hide a source failure while checking EOF")
    let caller = JsonException("caller failure", code: "parse_error", location: Some(JsonLocation(4, 1, 5)))
    let eofFailure = ShortSource(ByteView("true"), 1, failAt: 4, failure: Some(caller))
    var same = false
    try { parseFrom(eofFailure) } catch (error: JsonException) { same = refEq(error, caller) }
    require(same && eofFailure.observed == 4, "a caller's located JSON exception is not a parser diagnostic")

    for (text in ["[21,-43]", "[21,-43,1.25]", "[21,-43,9223372036854775808]", "[21,-43,[0]]"]) {
        require(JsonNode.parse(text).toJson() == text && JsonNode.parse(ByteView(text).toArray()).toJson() == text,
            "integer array preflight also accepts wide, fractional and nested values")
        let envelope = "{\"skip\":${text},\"tail\":9}"
        let codec = TailAfterSkip()
        require(Json.fromJson(envelope, codec: codec) == 9 &&
            Json.fromJson(ByteView(envelope).toArray(), codec: codec) == 9 &&
            Json.fromJson(ShortSource(ByteView(envelope), 1), codec: codec) == 9,
            "skipping an integer prefix leaves the enclosing object at the next field")
    }
    for ((text, offset, code, options) in [
        ("[21,-43,]", 8, "parse_error", JsonReadOptions()),
        ("[21,-43 5]", 8, "parse_error", JsonReadOptions()),
        ("[21,-04]", 6, "parse_error", JsonReadOptions()),
        ("[21,-43,0]", 8, "buffered_value_too_large", JsonReadOptions(maxBufferedValueBytes: 8))
    ]) {
        for (read in [{ => JsonNode.parse(text, config: options) },
            { => JsonNode.parse(ByteView(text).toArray(), config: options) }]) {
            var rejected = false
            try { let _ = read() } catch (error: JsonException) {
                rejected = error.code == code && error.location.getOrThrow().byteOffset == offset
            }
            require(rejected, "integer array preflight retains error code and byte offset: ${text}")
        }
    }
}

func valueCodecDuplicatePolicy(): Unit {
    let document = "{\"x\":1,\"x\":2}"
    let config = JsonReadOptions(duplicateKeyPolicy: JsonDuplicateKeyPolicy.LastWins)
    let value = Json.fromJson(document, codec: ValueCodec(), options: config)
    require(value.asObject().get("x").getOrThrow().asInteger() == 2, "ValueCodec honors its reader's duplicate policy")
    var rejected = false
    try { let _ = Json.fromJson(document, codec: ValueCodec()) }
    catch (error: JsonException) { rejected = error.code == "duplicate_key" }
    require(rejected, "the default duplicate policy still rejects")
}

class CapturedText <: JsonCodec<String> {
    CapturedText(let maxBytes: Int64) {}

    public func read(reader: JsonReader): String {
        let capture = GeneratedSupportV1.captureValue(reader, maxBytes)
        try { capture.materialize().asString() }
        finally { capture.close() }
    }

    public func write(value: String, writer: JsonWriter): Unit { writer.writeString(value) }
}

func codecBoundaries(): Unit {
    let forbidden = IllegalStateException("reader requested data after the limit violation")
    let restricted = ValueCodec(limits: Limits(maxTextBytes: 1))
    for ((text, boundary) in [("\"ab", 3), ("{\"ab", 4)]) {
        let source = ShortSource(ByteView(text), 1, failAt: boundary, failure: Some(forbidden))
        expectLimit("text", { => let _ = Json.fromJson(source, codec: restricted) })
        require(source.observed == boundary, "the text limit is raised at the offending decoded byte")
    }
    require(Json.fromJson(ShortSource(ByteView("\"a\""), 1), codec: restricted).asText() == "a",
        "exact codec text limit accepts")

    let over = ShortSource(ByteView("\"ab"), 1, failAt: 3, failure: Some(forbidden))
    var rejected = false
    try { let _ = Json.fromJson(over, codec: CapturedText(2)) }
    catch (error: JsonException) { rejected = error.code == "buffered_value_too_large" }
    require(rejected && over.observed == 3, "local replay limit precedes later source failure")
    require(Json.fromJson(ShortSource(ByteView("\"a\""), 1), codec: CapturedText(3)) == "a",
        "capture accepts exactly its original byte budget")

    for (literal in ["-0", "0"]) {
        let reader = GeneratedSupportV1.newSemanticReader(
            "{\"tag\":\"t\",\"value\":${literal}}", JsonReadOptions.defaults)
        let captured = GeneratedSupportV1.captureValue(reader, 32)
        try {
            let replay = captured.openObjectReaderExcluding("tag")
            replay.startObject()
            require(replay.readName() == "value", "replay excludes only the tag")
            var unsignedRejected = false
            try {
                require(replay.readUInt64() == 0, "ordinary zero remains unsigned")
                replay.endObject()
                GeneratedSupportV1.finishReader(replay)
            } catch (error: JsonException) {
                unsignedRejected = error.code == "parse_error"
            }
            require(unsignedRejected == (literal == "-0"), "unsigned replay preserves numeric spelling")
        } finally { captured.close() }
    }
    require(parse("-0").asInteger() == 0, "Value keeps its own integer-zero policy")

    let output = JsonDirectWriter()
    output.startObject()
    output.writeName("value")
    var invalid = false
    try { output.writeNumberLiteral("01") }
    catch (error: JsonException) { invalid = error.code == "invalid_number" && error.path == "/value" }
    require(invalid, "rejected number reports its field path")
    output.writeInt64(1)
    output.endObject()
    require(output.finishString() == "{\"value\":1}", "a rejected number has not consumed its field slot")
}

class TailAfterSkip <: JsonCodec<Int64> {
    public func read(reader: JsonReader): Int64 {
        reader.startObject()
        require(reader.hasObjectField() && reader.readName() == "skip", "first field to skip")
        reader.skipValue()
        require(reader.hasObjectField() && reader.readName() == "tail", "next field after skip")
        let value = reader.readInt64()
        reader.endObject()
        value
    }

    public func write(value: Int64, writer: JsonWriter): Unit { writer.writeInt64(value) }
}

class PeekProbe <: JsonCodec<String> {
    public func read(reader: JsonReader): String {
        reader.startArray()
        require(reader.readInt64() == 0, "first array item")
        for (_ in 0..2) {
            require(match (reader.peekKind()) { case JsonKind.Number => true; case _ => false }, "stable peek")
        }
        let token = reader.readNumberLiteral()
        reader.endArray()
        token
    }

    public func write(value: String, writer: JsonWriter): Unit {
        writer.startArray()
        writer.writeInt64(0)
        writer.writeNumberLiteral(value)
        writer.endArray()
    }
}

class LateWriteFailure <: JsonCodec<Unit> {
    private let failure: Exception

    init(failure: Exception) { this.failure = failure }

    public func read(reader: JsonReader): Unit { reader.skipValue() }

    public func write(_: Unit, writer: JsonWriter): Unit {
        writer.startArray()
        for (_ in 0..8192) { writer.writeInt64(0) }
        throw failure
    }
}

func peekKindRetainsValue(): Unit {
    let text = "[0,1.00]"
    let codec = PeekProbe()
    require(Json.fromJson(text, codec: codec) == "1.00", "memory peek must not consume the value")
    require(Json.fromJson(ShortSource(ByteView(text), 1), codec: codec) == "1.00", "stream peek preserves refill bytes")
}

func typedWritesDoNotFlush(): Unit {
    let written = ShortTarget(1)
    Json.writeJson("1.00", written, codec: PeekProbe())
    require(String.fromUtf8(written.received.takeBytes()) == "[0,1.00]" && written.flushes == 0 &&
        !written.isClosed(), "typed writer drains JSON bytes but does not flush or close the caller")
    let direct = ShortTarget(1)
    let writer = JsonDirectWriter(direct)
    writer.writeNumberLiteral("1.00")
    writer.finish()
    require(String.fromUtf8(direct.received.takeBytes()) == "1.00" && direct.flushes == 0 &&
        !direct.isClosed(), "direct writer finishes only its JSON bytes")

    let failure = IllegalStateException("late custom codec failure")
    let partial = ShortTarget(127)
    var original = false
    try { Json.writeJson((), partial, codec: LateWriteFailure(failure)) }
    catch (error: IllegalStateException) { original = refEq(error, failure) }
    let prefix = partial.received.takeBytes()
    require(original && prefix.size > 0 && prefix[0] == b'[' &&
        partial.flushes == 0 && !partial.isClosed(), "typed codec preserves the original error and emitted prefix")
    for (i in 1..prefix.size) {
        let expected = if (i % 2 == 0) { b',' } else { b'0' }
        require(prefix[i] == expected, "typed codec leaves only original prefix bytes")
    }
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
    exactNumbers()
    numberPrecedence()
    valueArrayWindows()
    valueCodecDuplicatePolicy()
    codecBoundaries()
    peekKindRetainsValue()
    typedWritesDoNotFlush()
    mapEditOrder()
    println("PASS json-stream")
}
