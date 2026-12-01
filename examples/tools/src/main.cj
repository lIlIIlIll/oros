package oros_tools_example

import oros.algorithm.{all, any, chunk, count, findIndex, groupRuns, sortBy, sortDescending}
import oros.binary.{ByteCursor, BinaryRangeError, ByteWriter, encodeVarUInt, encodeVarInt, signedValue, getU32BE, getU32LE, getU64BE, getU64LE, packBits, putU16BE, putU16LE, putU32BE, putU32LE, putU64BE, putU64LE, readVarUInt, readVarInt, unpackBits}
import oros.bytes.{ByteBuffer, ByteView}
import oros.config.{ConfigError, resolve, source as configSource}
import oros.csv.{CsvError, Options as CsvOptions, parse as parseCsv, render as renderCsv}
import oros.log.{FixedClock, KeyValueFormatter, Level, Logger, MemorySink, field}
import oros.toml.{TomlError, parse as parseToml}
import oros.cli.{Command, UsageError, parse as parseArgs, usage}
import oros.json.{render, parse as parseJson, JsonError}
import oros.serialization.{LimitError, Limits, Map, TypeError, Value}
import oros.encoding.{EncodingError, base64Decode, base64Encode, formDecode, formEncode, hexDecode, hexEncode, hexEncodeTo, percentDecode, percentEncode}
import oros.env.{Args, Environment, searchPath}
import oros.iter.{FromStd, chain, cursor, filter, indexed, map, skip, take, toArray}
import oros.text.fmt.{Align, FormatWidthError, fixed, pad, signed, template, unsigned as formatUnsigned}
import oros.text.parse.{ParseError, ParseProblem, TextCursor, decimal, integer, unsigned}
import std.collection.{ArrayList, HashMap}


/* The comparator contract here is Int64, not std's Ordering. */
func ascending(left: Int64, right: Int64): Int64 {
    if (left < right) { return -1 }
    if (left > right) { return 1 }
    0
}

class StableItem {
    let key: Int64
    let tag: String

    init(key: Int64, tag: String) {
        this.key = key
        this.tag = tag
    }
}

/* One explicit name map, built per call so no test shares mutable state. */
func contextValues(): HashMap<String, String> {
    let values = HashMap<String, String>()
    values["name"] = "oros"
    values
}

func require(ok: Bool, message: String): Unit {
    if (!ok) { throw IllegalStateException(message) }
}

/* Fixed-width values must round-trip in both byte orders at every boundary. */
func binaryWidths(): Unit {
    let scratch = Array<Byte>(8, repeat: 0)
    putU16BE(scratch, 0, 0x0102)
    require(scratch[0] == 0x01 && scratch[1] == 0x02, "u16 big-endian layout")
    putU16LE(scratch, 0, 0x0102)
    require(scratch[0] == 0x02 && scratch[1] == 0x01, "u16 little-endian layout")

    putU32BE(scratch, 0, 0xDEADBEEF)
    require(scratch[0] == 0xDE && scratch[3] == 0xEF, "u32 big-endian layout")
    require(getU32BE(ByteView(scratch), 0) == 0xDEADBEEF, "u32 big-endian round trip")
    putU32LE(scratch, 0, 0xDEADBEEF)
    require(getU32LE(ByteView(scratch), 0) == 0xDEADBEEF, "u32 little-endian round trip")

    putU64BE(scratch, 0, 0x0102030405060708)
    require(getU64BE(ByteView(scratch), 0) == 0x0102030405060708, "u64 big-endian round trip")
    putU64LE(scratch, 0, 0x0102030405060708)
    require(getU64LE(ByteView(scratch), 0) == 0x0102030405060708, "u64 little-endian round trip")
    require(getU64BE(ByteView(scratch), 0) != 0x0102030405060708, "byte order is observable")

    /* Out-of-range access is an error, never a wrapped read. */
    var refused = false
    try {
        getU32BE(ByteView(scratch).slice(0, 3), 0)
    } catch (_: BinaryRangeError) {
        refused = true
    }
    require(refused, "short view must not yield a u32")
    /* An extreme offset is a range error, not an arithmetic overflow. */
    var extreme = false
    try {
        getU32BE(ByteView(Array<Byte>()), Int64.Max)
    } catch (_: BinaryRangeError) {
        extreme = true
    }
    require(extreme, "offset near Int64.Max must report a range error")
}

/* Varints must be canonical: one value has exactly one encoding. */
func varints(): Unit {
    for (value in [0u64, 1u64, 127u64, 128u64, 16383u64, 16384u64, UInt64.Max]) {
        let encoded = encodeVarUInt(value)
        let read = readVarUInt(ByteView(encoded))
        require(read.value == value, "varuint round trip ${value}")
        require(read.next == encoded.size, "varuint consumed its whole encoding")
    }
    for (value in [0, 1, -1, 63, -64, 64, -65, Int64.Max, Int64.Min]) {
        let encoded = encodeVarInt(value)
        let read = readVarInt(ByteView(encoded))
        require(signedValue(read.value) == value, "varint round trip ${value}")
    }
    /* A trailing zero group is rejected, not accepted as an equal value. */
    var refused = false
    try {
        readVarUInt(ByteView([0x80u8, 0x00u8]))
    } catch (_: BinaryRangeError) {
        refused = true
    }
    require(refused, "non-minimal varint must be rejected")
    /* A tenth group carrying more than one bit would shift bits out silently. */
    var tooWide = false
    try {
        readVarUInt(ByteView([0x80u8, 0x80u8, 0x80u8, 0x80u8, 0x80u8,
                              0x80u8, 0x80u8, 0x80u8, 0x80u8, 0x02u8]))
    } catch (_: BinaryRangeError) {
        tooWide = true
    }
    require(tooWide, "a varint wider than 64 bits must be rejected")
}

/* Bit packing is big-endian and pads only to the byte boundary. */
func bitFields(): Unit {
    let packed = packBits([true, false, false, false, true, true, true, true, true])
    require(packed.size == 2 && packed[0] == 0x8F && packed[1] == 0x80, "bit packing layout")
    let back = unpackBits(ByteView(packed), 9)
    require(back[0] && !back[1] && back[4] && back[8], "bit unpacking")
}

/* The cursor advances by exactly what it consumed and fails at the end. */
func cursorProgress(): Unit {
    let writer = ByteWriter()
    writer.u8(0x41)
    writer.u16(0x1234)
    writer.varUInt(300)
    let encoded = writer.toArray()
    let reader = ByteCursor(ByteView(encoded))
    require(reader.u8() == 0x41, "cursor u8")
    require(reader.position == 1, "cursor advanced one byte")
    require(reader.u16() == 0x1234, "cursor u16")
    require(reader.varUInt() == 300, "cursor varuint")
    require(reader.remaining == 0, "cursor consumed the buffer")
    var refused = false
    try {
        reader.u8()
    } catch (_: BinaryRangeError) {
        refused = true
    }
    require(refused, "reading past the end must fail")
}

/* Formatting is a pure function; width is counted in runes. */
func formatting(): Unit {
    require(pad("ab", 4) == "ab  ", "left pad")
    require(pad("ab", 4, align: Align.Right) == "  ab", "right pad")
    require(pad("ab", 4, fill: 0x2E) == "ab..", "custom fill")
    /* Padding a negative keeps the sign first: `00-42` would not parse. */
    require(signed(-42, width: 5) == "-0042", "sign precedes zero padding")
    /* Non-ASCII literals must not be split mid-character. */
    require(template("é{name}", contextValues()) == "éoros", "multi-byte literal")
    /* Two runes, not five bytes: a multi-byte character counts once. */
    /* One 2-byte rune plus two pad bytes: width counts runes, not bytes. */
    require(pad("é", 3).size == 4, "rune width in bytes")
    var refused = false
    try {
        pad("abc", 2)
    } catch (_: FormatWidthError) {
        refused = true
    }
    require(refused, "overflowing a width must fail")

    require(formatUnsigned(255) == "255", "decimal")
    require(formatUnsigned(255, radix: 16) == "ff", "lowercase hex")
    require(formatUnsigned(5, width: 3) == "005", "zero padding")
    require(signed(-42) == "-42", "negative")
    require(signed(Int64.Min) == "-9223372036854775808", "min magnitude")
    require(fixed(1234, 100) == "12.34", "fixed point")
    /* The largest legal scale must not overflow the long division. */
    require(fixed(Int64.Max - 1, 1000000000000000000) == "9.22", "large scale fixed point")
    require(fixed(Int64.Min, 100) == "-92233720368547758.08", "min fixed point")
    require(fixed(-5, 100) == "-0.05", "negative fixed point")

    let values = contextValues()
    require(template("hi {name}!", values) == "hi oros!", "template")
    var unknown = false
    try {
        template("{missing}", values)
    } catch (_: FormatWidthError) {
        unknown = true
    }
    require(unknown, "unknown placeholder must fail")
}

/* Parsing reports an exact byte offset and never silently truncates. */
func parsing(): Unit {
    let number = integer("-4096")
    require(number.value == -4096 && number.next == 5, "integer parse")
    require(integer("0x1f", from: 2, radix: 16).value == 31, "radix with offset")

    let price = decimal("19.99")
    require(price.value == 1999 && price.next == 5, "decimal parse")
    require(decimal("-0.05").value == -5, "negative decimal")

    for (text in ["", "+"]) {
        var failed = false
        try {
            unsigned(text)
        } catch (_: ParseError) {
            failed = true
        }
        require(failed, "empty or sign-only input must fail")
    }

    var invalidDigit = false
    try {
        unsigned("x")
    } catch (e: ParseError) {
        invalidDigit = match (e.problem) {
            case ParseProblem.InvalidDigit => e.position == 0
            case _ => false
        }
    }
    require(invalidDigit, "a present non-digit must report InvalidDigit at its byte")
    var outsideRadix = false
    try {
        unsigned("2", radix: 2)
    } catch (e: ParseError) {
        outsideRadix = match (e.problem) {
            case ParseProblem.InvalidDigit => e.position == 0
            case _ => false
        }
    }
    require(outsideRadix, "a digit outside the radix must report InvalidDigit")
    /* A prefix is valid; the caller checks `next` instead of guessing. */
    let prefixed = unsigned("12abc")
    require(prefixed.value == 12 && prefixed.next == 2, "parser stops at the first non-digit")
    /* A second sign must not be consumed by the magnitude parser. */
    for (text in ["++1", "-+1"]) {
        var refusedSign = false
        try {
            integer(text)
        } catch (_: ParseError) {
            refusedSign = true
        }
        require(refusedSign, "duplicate sign must be rejected: ${text}")
    }
    /* Both entry points share the same radix guard. */
    for (radix in [1, 37]) {
        var refusedRadix = false
        try {
            integer("111", radix: radix)
        } catch (_: ParseError) {
            refusedRadix = true
        }
        require(refusedRadix, "radix ${radix} must be refused by integer")
    }
    /* An invalid start is structured, not an index exception. */
    var badStart = false
    try {
        integer("1", from: -1)
    } catch (_: ParseError) {
        badStart = true
    }
    require(badStart, "negative start must report a parse error")
    /* A non-power-of-ten scale has no exact fraction, so it is refused. */
    var badScale = false
    try {
        decimal("0.5", scale: 12)
    } catch (_: ParseError) {
        badScale = true
    }
    require(badScale, "non-power-of-ten scale must be refused")
    require(decimal("-92233720368547758.08").value == Int64.Min, "minimum decimal")
    /* Digits beyond the limit report overflow instead of trapping. */
    var longOverflow = false
    try {
        decimal("18446744073709551615")
    } catch (_: ParseError) {
        longOverflow = true
    }
    require(longOverflow, "scaling overflow must be reported")
    /* Overflow is reported, not wrapped. */
    var overflow = false
    try {
        unsigned("18446744073709551616")
    } catch (e: ParseError) {
        overflow = match (e.problem) {
            case ParseProblem.Overflow => true
            case _ => false
        }
    }
    require(overflow, "overflow must be reported")
    /* A fraction finer than the scale is refused instead of truncated. */
    var tooFine = false
    try {
        decimal("1.234", scale: 100)
    } catch (e: ParseError) {
        tooFine = match (e.problem) {
            case ParseProblem.OutOfRange => true
            case _ => false
        }
    }
    require(tooFine, "over-precise decimal must fail")

    let cursor = TextCursor("ab\ncd")
    cursor.advance(count: 2)
    let (line, column) = cursor.lineColumn(cursor.position)
    require(line == 1 && column == 3, "line/column before newline")
    require(cursor.takeWhile({ b: Byte => b != 0x0A }) == "", "takeWhile at newline")
    let mismatch = TextCursor("abx")
    var mismatchAt: Int64 = -1
    try {
        mismatch.expect("abc")
    } catch (e: ParseError) {
        mismatchAt = e.position
    }
    require(mismatchAt == 2 && mismatch.position == 0, "expect reports the first mismatch without consuming")
    let truncated = TextCursor("ab")
    var truncatedAt: Int64 = -1
    try {
        truncated.expect("abc")
    } catch (e: ParseError) {
        truncatedAt = e.position
    }
    require(truncatedAt == 2 && truncated.position == 0, "expect reports EOF when the token is truncated")
    let mixedMismatch = TextCursor("ax")
    var mixedMismatchAt: Int64 = -1
    try {
        mixedMismatch.expect("abc")
    } catch (e: ParseError) {
        mixedMismatchAt = e.position
    }
    require(mixedMismatchAt == 1 && mixedMismatch.position == 0,
        "expect prefers a mismatch in the available prefix over the later EOF")
}


/* Iteration is lazy and composable. */
func iteration(): Unit {
    let doubled = toArray(map(cursor<Int64>([1, 2, 3, 4]), { v: Int64 => v * 2 }))
    require(doubled == [2, 4, 6, 8], "map")
    let evens = toArray(filter(cursor<Int64>([1, 2, 3, 4]), { v: Int64 => v % 2 == 0 }))
    require(evens == [2, 4], "filter")
    let window = toArray(take(skip(cursor<Int64>([1, 2, 3, 4, 5]), 1), 2))
    require(window == [2, 3], "skip and take")
    let both = toArray(chain([cursor<Int64>([1, 2]), cursor<Int64>([3])]))
    require(both == [1, 2, 3], "chain")
    let pairs = toArray(indexed(cursor<String>(["a", "b"])))
    require(pairs.size == 2 && pairs[1].index == 1, "indexed")

    let pulled = Array<Int64>(1, repeat: 0)
    let counted = map(FromStd<Int64>([1, 2, 3].iterator()), { v: Int64 =>
        pulled[0]++
        v
    })
    let firstOnly = toArray(take(counted, 1))
    require(firstOnly == [1] && pulled[0] == 1, "take must not drain the source")
}

/* Algorithms expose their ordering decisions. */
func algorithms(): Unit {
    let unsorted = [5, 3, 9, 1]
    let sorted = sortBy(unsorted, { a: Int64, b: Int64 => ascending(a, b) })
    require(sorted == [1, 3, 5, 9], "sort ascending")
    require(unsorted == [5, 3, 9, 1], "sort must not mutate the input")
    require(sortDescending(unsorted, { a: Int64, b: Int64 => ascending(a, b) }) == [9, 5, 3, 1], "sort descending")

    /* Equal keys keep distinguishable records in their input order. */
    let items = [StableItem(1, "a"), StableItem(0, "b"), StableItem(1, "c"), StableItem(0, "d")]
    let stable = sortBy(items, { a: StableItem, b: StableItem => ascending(a.key, b.key) })
    require(stable[0].tag == "b" && stable[1].tag == "d" &&
        stable[2].tag == "a" && stable[3].tag == "c", "sort preserves original order for equal keys")
    require(chunk([1, 2, 3, 4, 5], 2).size == 3, "chunk remainder")
    require(any([1, 2, 3], { v: Int64 => v == 2 }), "any")
    require(!all([1, 2, 3], { v: Int64 => v == 2 }), "all")
    require(findIndex([1, 2, 3], { v: Int64 => v == 3 }) == Some(2), "findIndex")
    require(count([1, 2, 3, 4], { v: Int64 => v % 2 == 0 }) == 2, "count")
}

/* The environment is a value: nothing here reads the process implicitly. */
func environment(): Unit {
    let base = Environment.empty().extended("HOME", "/srv/app").extended("PATH", "/bin:/usr/bin")
    require(base.get("HOME") == Some("/srv/app"), "explicit environment")
    require(base.get("MISSING").isNone(), "absent key")
    require(base.getOr("MISSING", "fallback") == "fallback", "default")
    require(base.names() == ["HOME", "PATH"], "sorted names")
    /* A snapshot ignores later mutation of the map it was built from. */
    let source = HashMap<String, String>()
    source["A"] = "1"
    let snapshot = Environment(source)
    source["A"] = "2"
    require(snapshot.get("A") == Some("1"), "environment must copy its input")
    require(searchPath(base.getOr("PATH", "")) == ["/bin", "/usr/bin"], "search path")
    require(searchPath(":/bin::").size == 1, "empty search-path entries are dropped")

    /* A derived view does not mutate its source. */
    require(base.extended("HOME", "/other").get("HOME") == Some("/other"), "extended view")
    require(base.get("HOME") == Some("/srv/app"), "original view unchanged")

    let args = Args.from(["tool", "run", "--fast"])
    require(args.program == "tool" && args.size == 2 && args[1] == "--fast", "argument view")
}

/* Encodings round-trip exactly and reject non-canonical input. */
func encodings(): Unit {
    let bytes = ByteView([0x00u8, 0x0Fu8, 0xA5u8, 0xFFu8])
    require(hexEncode(bytes) == "000fa5ff", "lowercase hex")
    require(hexDecode("000FA5FF") == [0x00u8, 0x0Fu8, 0xA5u8, 0xFFu8], "hex decode accepts either case")

    let compacting = ByteBuffer(initialCapacity: 8)
    compacting.append(ByteView("abcdef"))
    compacting.consume(4)
    hexEncodeTo(compacting.view(), compacting)
    require(String.fromUtf8(compacting.toArray()) == "ef6566", "hex append preserves an aliased view during compaction")
    var odd = false
    try {
        hexDecode("abc")
    } catch (_: EncodingError) {
        odd = true
    }
    require(odd, "odd hex length must be refused")

    /* RFC 4648 test vectors, including both padding lengths. */
    require(base64Encode(ByteView("")) == "", "empty base64")
    require(base64Encode(ByteView("f")) == "Zg==", "one-byte base64")
    require(base64Encode(ByteView("fo")) == "Zm8=", "two-byte base64")
    require(base64Encode(ByteView("foo")) == "Zm9v", "three-byte base64")
    require(base64Decode("Zm9vYmFy") == ByteView("foobar").toArray(), "base64 round trip")
    require(base64Decode("Zg==") == ByteView("f").toArray(), "padded decode")
    for (bad in ["Zg=", "Zg===", "Zg==Zg==", "Z!=="]) {
        var refused = false
        try {
            base64Decode(bad)
        } catch (_: EncodingError) {
            refused = true
        }
        require(refused, "non-canonical base64 must be refused: ${bad}")
    }
    /* Trailing bits outside the data would let two strings decode alike. */
    var slack = false
    try {
        base64Decode("Zh==")
    } catch (_: EncodingError) {
        slack = true
    }
    require(slack, "non-canonical trailing bits must be refused")

    require(percentEncode(ByteView("a b/c")) == "a%20b%2Fc", "percent encoding")
    require(percentDecode("a%20b%2fc") == ByteView("a b/c").toArray(), "percent decoding")
    var truncated = false
    try {
        percentDecode("%2")
    } catch (_: EncodingError) {
        truncated = true
    }
    require(truncated, "truncated escape must be refused")
    /* Form encoding differs from percent encoding only for space. */
    require(formEncode(ByteView("a b")) == "a+b", "form space")
    require(formDecode("a+b") == ByteView("a b").toArray(), "form decode")
}

/* JSON is strict about ambiguity and preserves object order. */
func jsonDocuments(): Unit {
    let doc = parseJson("{\"a\":1,\"b\":[true,null,\"x\"]}")
    let fields = doc.asObject()
    require(fields.size == 2, "two object names")
    require(fields.get("a").getOrThrow().asInteger() == 1, "integer member")
    let list = fields.get("b").getOrThrow().asArray()
    require(list.size == 3 && list[0].asBoolean() && list[1].isNull && list[2].asText() == "x", "array members")

    /* Escapes decode to the exact code points, including surrogate pairs. */
    let escaped = parseJson("\"a\\u00e9\\ud83d\\ude00\\n\"")
    require(escaped.asText() == "aé😀\n", "unicode escapes")

    let rendered = render(doc)
    require(rendered == "{\"a\":1,\"b\":[true,null,\"x\"]}", "compact render preserves order")
    require(render(doc, indent: 2).contains("\n  \"a\": 1"), "indented render")
    /* Round trip through text must be stable. */
    require(render(parseJson(rendered)) == rendered, "render/parse round trip")

    for (bad in ["{\"a\":1,}", "[1,]", "{\"a\":1}{", "01", "\"\\ud800\"", "{\"a\":1,\"a\":2}"]) {
        var refused = false
        try {
            parseJson(bad)
        } catch (_: JsonError) {
            refused = true
        }
        require(refused, "invalid JSON must be refused: ${bad}")
    }
    /* Depth and item limits are enforced while parsing, not after. */
    var deep = false
    try {
        parseJson("[[[[[[[[[[]]]]]]]]]]", limits: Limits(maxDepth: 3))
    } catch (_: LimitError) {
        deep = true
    }
    require(deep, "depth limit must be enforced")
    var many = false
    try {
        parseJson("[1,2,3,4]", limits: Limits(maxItems: 2))
    } catch (_: LimitError) {
        many = true
    }
    require(many, "item limit must be enforced")
    /* A fractional number is refused rather than rounded. */
    var fraction = false
    try {
        parseJson("1.5")
    } catch (_: JsonError) {
        fraction = true
    }
    require(fraction, "non-integral numbers are not representable")

    /* A non-ASCII document must render, and rendering is byte-exact. */
    let unicode = parseJson("{\"k\":\"é😀\"}")
    let back = render(unicode)
    require(back == "{\"k\":\"é😀\"}", "multi-byte text renders unchanged")
    require(parseJson(back).asObject().get("k").getOrThrow().asText() == "é😀", "unicode round trip")

    /* The text limit applies to decoded bytes, so escapes cannot bypass it. */
    var escapedTooLong = false
    try {
        parseJson("\"\\u0061\\u0062\"", limits: Limits(maxTextBytes: 1))
    } catch (_: LimitError) {
        escapedTooLong = true
    }
    require(escapedTooLong, "escaped text counts against the limit")

    /* A numeric overflow is a JSON error with document position. */
    var located = false
    try {
        parseJson("{\"n\":9223372036854775808}")
    } catch (e: JsonError) {
        located = e.line == 1 && e.column > 0
    }
    require(located, "integer overflow reports a document position")

    /* An invalid escape points at the offending character, not past it. */
    var escapeAt = -1
    try {
        parseJson("\"\\x\"")
    } catch (e: JsonError) {
        escapeAt = e.column
    }
    require(escapeAt == 3, "invalid escape column, got ${escapeAt}")

    /* Accessors refuse a mismatched type instead of guessing. */
    var mismatch = false
    try {
        Value.Text("x").asInteger()
    } catch (_: TypeError) {
        mismatch = true
    }
    require(mismatch, "typed accessor must reject a mismatch")
}

/* The command line is a value: same args in, same match out, no process read. */
func commandLine(): Unit {
    let command = Command("serve", help: "run the sample server")
        .option("port", short: Some(0x70u8), help: "listening port")
        .option("verbose", short: Some(0x76u8), takesValue: false)
        .option("config", required: true)
        .positional("target")

    var equalsInLongName = false
    try {
        Command("bad").option("a=b")
    } catch (_: IllegalArgumentException) {
        equalsInLongName = true
    }
    require(equalsInLongName, "long option names cannot contain the inline-value delimiter")

    let parsed = parseArgs(command, ["--config=c.json", "-p8080", "-v", "app"])
    require(parsed.commandName == "serve", "command name")
    require(parsed.text("config") == Some("c.json"), "inline long value")
    require(parsed.integer("port") == Some(8080), "short value attached")
    require(parsed.boolean("verbose"), "flag")
    require(parsed.positional(0) == Some("app"), "positional")

    /* A separate value form and the `--` terminator are both supported. */
    let separated = parseArgs(command, ["--config", "c.json", "--", "-dashed"])
    require(separated.text("config") == Some("c.json"), "separate long value")
    require(separated.positional(0) == Some("-dashed"), "terminator keeps a dashed positional")

    /* Every usage fault is reported, naming the offending token. */
    let faults = [
        ["--port=1"],                      /* missing required option */
        ["--config", "c", "--nope"],       /* unknown option */
        ["--config", "c", "--port=abc"],   /* wrong type on access */
        ["--config", "c", "--verbose=1"],  /* flag with a value */
        ["--config", "c", "a", "b"]        /* too many positionals */
    ]
    for (args in faults) {
        if (args.size == 3 && args[2] == "--port=abc") { continue }  /* typed at access, below */
        var refused = false
        try {
            parseArgs(command, args)
        } catch (_: UsageError) {
            refused = true
        }
        require(refused, "usage fault must be reported: ${args}")
    }
    /* Type errors surface at access, so parsing stays a pure syntax step. */
    let typed = parseArgs(command, ["--config", "c", "--port=abc"])
    var typeFault = false
    try {
        typed.integer("port")
    } catch (_: UsageError) {
        typeFault = true
    }
    require(typeFault, "a typed accessor must reject a bad value")

    /* Missing positional is reported separately from a missing option. */
    let withPositional = Command("show").positional("name", required: true)
    var missing = false
    try {
        parseArgs(withPositional, [])
    } catch (_: UsageError) {
        missing = true
    }
    require(missing, "required positional must be enforced")

    /* A multi-byte unknown short option must report, not throw from decoding. */
    var multibyte = false
    try {
        parseArgs(command, ["--config", "c", "-é"])
    } catch (_: UsageError) {
        multibyte = true
    }
    require(multibyte, "unknown multi-byte short option reports usage")

    /* Help is derived from the declarations. */
    let text = usage("tool", command)
    require(text.contains("Usage: tool serve") && text.contains("--config <value> (required)"),
        "usage text reflects declarations")
}

/* CSV is text-only and round-trips quoting exactly. */
func csvDocuments(): Unit {
    let doc = parseCsv("name,age\nalice,30\nbob,41\n")
    let rows = doc.asArray()
    require(rows.size == 2, "header is not a row")
    require(rows[0].asObject().get("name").getOrThrow().asText() == "alice", "first record")
    require(rows[1].asObject().get("age").getOrThrow().asText() == "41", "numeric text stays text")

    /*
     * Quotes, separators, newlines and doubled quotes survive a round trip.
     * A header row is consumed by parsing and produced from record keys when
     * rendering, so a byte-exact round trip uses the headerless form.
     */
    let tricky = "a,b\n\"x,y\",\"line\nbreak\"\n\"q\"\"q\",\"\"\n"
    let raw = CsvOptions(header: false, crlf: false)
    /*
     * Rendering normalises: an empty field needs no quotes, so the bytes may
     * differ from the input. The invariant is semantic — values survive, and a
     * second round trip changes nothing.
     */
    let once = renderCsv(parseCsv(tricky, options: raw), options: raw)
    let twice = renderCsv(parseCsv(once, options: raw), options: raw)
    require(once == twice, "render is a fixed point after one round trip")
    let reparsed = parseCsv(once, options: raw).asArray()
    require(reparsed.size == 3, "three rows survive")
    require(reparsed[0].asArray().size == 2, "two fields per row")
    require(reparsed[0].asArray()[0].asText() == "a" && reparsed[0].asArray()[1].asText() == "b", "plain row")
    require(reparsed[1].asArray()[0].asText() == "x,y", "quoted separator survives")
    require(reparsed[1].asArray()[1].asText() == "line\nbreak", "quoted newline survives")
    require(reparsed[2].asArray()[0].asText() == "q\"q", "doubled quote survives")
    require(reparsed[2].asArray()[1].asText() == "", "trailing empty field survives")
    /* The default form still quotes correctly and uses the canonical terminator. */
    /* An empty field needs no quotes, so the canonical form drops them. */
    let canonical = "a,b\r\n\"x,y\",\"line\nbreak\"\r\n\"q\"\"q\",\r\n"
    let crlf = CsvOptions(header: false)
    let renderedCrlf = renderCsv(parseCsv(tricky, options: crlf), options: crlf)
    require(renderedCrlf == canonical, "canonical CRLF rendering, got [${renderedCrlf}]")
    let lf = renderCsv(parseCsv(tricky, options: raw), options: raw)
    require(lf.endsWith("\n") && !lf.contains("\r"), "explicit LF terminator")

    /* Records render in header order, so a reordered record is not swapped. */
    let first = Map()
    first.put("a", Value.Text("1"))
    first.put("b", Value.Text("2"))
    let reordered = Map()
    reordered.put("b", Value.Text("3"))
    reordered.put("a", Value.Text("4"))
    let rendered = renderCsv(Value.ArrayValue([Value.Record(first), Value.Record(reordered)]))
    require(rendered == "a,b\r\n1,2\r\n4,3\r\n", "records follow header order")
    var mismatched = false
    try {
        let missing = Map()
        missing.put("a", Value.Text("5"))
        renderCsv(Value.ArrayValue([Value.Record(first), Value.Record(missing)]))
    } catch (_: CsvError) {
        mismatched = true
    }
    require(mismatched, "a record missing a header column must be refused")

    /* Duplicate column names cannot be represented, so they are refused. */
    var duplicateOffset: Int64 = -1
    var duplicateLine: Int64 = -1
    var duplicateColumn: Int64 = -1
    try {
        parseCsv("\"x\ny\",b,\"x\ny\"\n")
    } catch (e: CsvError) {
        duplicateOffset = e.offset
        duplicateLine = e.line
        duplicateColumn = e.column
    }
    require(duplicateOffset == 8 && duplicateLine == 2 && duplicateColumn == 6,
        "duplicate header reports the duplicate field's physical position")

    /* A field-count error cites the row's own line, not its ordinal. */
    var reportedLine = -1
    try {
        parseCsv("a,b\r\n\"x\r\ny\",z\r\nonly\r\n")
    } catch (e: CsvError) {
        reportedLine = e.line
    }
    require(reportedLine == 4, "field-count error reports the physical line, got ${reportedLine}")

    /* Text and row limits apply to unquoted fields and the final row alike. */
    for (bad in ["ab", "\"ab\"", "\"\"\"\"\"\""]) {
        var overText = false
        try {
            parseCsv(bad, options: CsvOptions(header: false, limits: Limits(maxTextBytes: 1)))
        } catch (_: CsvError) {
            overText = true
        }
        require(overText, "field limit covers every growth path: ${bad}")
    }
    for (bad in ["a\nb", "a\nb\n"]) {
        var overRows = false
        try {
            parseCsv(bad, options: CsvOptions(header: false, limits: Limits(maxItems: 1)))
        } catch (_: CsvError) {
            overRows = true
        }
        require(overRows, "row limit is independent of a trailing newline: ${bad}")
    }

    /* A leading-zero field must not be reinterpreted as a number. */
    require(parseCsv("v\n007\n").asArray()[0].asObject().get("v").getOrThrow().asText() == "007",
        "leading zeros preserved")

    for (bad in ["a\n\"open\n", "a\n\"q\"x\n", "a\n1,2\n"]) {
        var refused = false
        try {
            parseCsv(bad)
        } catch (_: CsvError) {
            refused = true
        }
        require(refused, "invalid CSV must be refused: ${bad}")
    }
}

/* TOML covers tables, dotted keys, arrays and both string forms. */
func tomlDocuments(): Unit {
    let doc = parseToml("# comment\n" +
        "name = \"oros\"\n" +
        "path = 'C:\\raw'\n" +
        "retries = 3\n" +
        "debug = false\n" +
        "ports = [80, 443]\n" +
        "[server]\n" +
        "host = \"localhost\"\n" +
        "[server.tls]\n" +
        "enabled = true\n")
    let fields = doc.asObject()
    require(fields.get("name").getOrThrow().asText() == "oros", "basic string")
    require(fields.get("path").getOrThrow().asText() == "C:\\raw", "literal string keeps backslashes")
    require(fields.get("retries").getOrThrow().asInteger() == 3, "integer")
    require(!fields.get("debug").getOrThrow().asBoolean(), "boolean")
    require(fields.get("ports").getOrThrow().asArray().size == 2, "array")
    let server = fields.get("server").getOrThrow().asObject()
    require(server.get("host").getOrThrow().asText() == "localhost", "table")
    require(server.get("tls").getOrThrow().asObject().get("enabled").getOrThrow().asBoolean(), "nested table")

    /* Arrays, dotted keys with spaces, and a truncated header are covered too. */
    let more = parseToml("a = [1, 2]\nb = [true]\nc . d = 5\n[e . f]\ng = 1\n")
    require(more.asObject().get("a").getOrThrow().asArray().size == 2, "array of integers")
    require(more.asObject().get("b").getOrThrow().asArray()[0].asBoolean(), "array of booleans")
    require(more.asObject().get("c").getOrThrow().asObject().get("d").getOrThrow().asInteger() == 5,
        "dotted key with spaces")
    let inner = more.asObject().get("e").getOrThrow().asObject().get("f").getOrThrow().asObject()
    require(inner.get("g").getOrThrow().asInteger() == 1, "table with spaced dots")

    var nestedArrayTooDeep = false
    try {
        parseToml("x = [[1]]", limits: Limits(maxDepth: 1))
    } catch (_: LimitError) {
        nestedArrayTooDeep = true
    }
    require(nestedArrayTooDeep, "TOML array nesting obeys maxDepth")
    var tablesOverBudget = false
    try {
        parseToml("[a]\n[b]\n", limits: Limits(maxItems: 1))
    } catch (_: LimitError) {
        tablesOverBudget = true
    }
    require(tablesOverBudget, "TOML table entries consume the item budget")

    var dottedTableOverBudget = false
    try {
        parseToml("a.b = 1", limits: Limits(maxItems: 1))
    } catch (_: LimitError) {
        dottedTableOverBudget = true
    }
    require(dottedTableOverBudget, "TOML implicit dotted-key tables consume the item budget")
    var bareKeyOverBudget = false
    try {
        parseToml("ab = 1", limits: Limits(maxTextBytes: 1))
    } catch (_: LimitError) {
        bareKeyOverBudget = true
    }
    require(bareKeyOverBudget, "TOML bare keys obey the text budget")
    var duplicateTable = false
    try {
        parseToml("[server]\na = 1\n[server]\nb = 2\n")
    } catch (_: TomlError) {
        duplicateTable = true
    }
    require(duplicateTable, "an explicitly declared TOML table cannot be declared twice")

    let disjointDottedKeys = parseToml("[\"a.b\"]\nx = 1\n[a.b]\ny = 2\n").asObject()
    require(disjointDottedKeys.get("a.b").getOrThrow().asObject().get("x").getOrThrow().asInteger() == 1 &&
        disjointDottedKeys.get("a").getOrThrow().asObject().get("b").getOrThrow().asObject()
            .get("y").getOrThrow().asInteger() == 2,
        "quoted single key and two-segment table path remain distinct")
    var leadingZero = false
    try {
        parseToml("number = 007")
    } catch (_: TomlError) {
        leadingZero = true
    }
    require(leadingZero, "TOML decimal integers reject leading zeroes")

    for (bad in ["a = \n", "a = \"open\n", "a = 1\na = 2\n", "a = 1 b\n", "a = [1,\n", "["]) {
        var refused = false
        try {
            parseToml(bad)
        } catch (_: TomlError) {
            refused = true
        }
        require(refused, "invalid TOML must be refused: ${bad}")
    }
}

/* Config resolves by explicit source order and remembers every origin. */
func configValues(): Unit {
    let defaults = configSource("defaults", [("port", Value.Integer(80)), ("host", Value.Text("localhost"))])
    let file = configSource("file", [("port", Value.Integer(8080))])
    let env = configSource("env", [("port", Value.Integer(9000)), ("host", Value.Text("prod"))])
    let resolved = resolve([defaults, file, env])
    /* First source in the supplied order wins, and here that is "defaults". */
    require(resolved.integer("port") == Some(80), "earlier source wins")
    require(resolved.text("host") == Some("localhost"), "defaults win over env")
    require(resolved.origin("port").getOrThrow().name == "defaults", "origin recorded")
    let origins = resolved.origins("port")
    require(origins.size == 3 && origins[2].name == "env", "shadowed origins kept in order")

    let reversed = resolve([env, file, defaults])
    require(reversed.integer("port") == Some(9000) && reversed.text("host") == Some("prod"),
        "reversing source order reverses the winning values")
    let reversedPortOrigins = reversed.origins("port")
    require(reversed.origin("port").getOrThrow().name == "env" &&
        reversedPortOrigins.size == 3 && reversedPortOrigins[1].name == "file" &&
        reversedPortOrigins[2].name == "defaults", "reversed source order is retained in origins")
    let reversedHostOrigins = reversed.origins("host")
    require(reversed.origin("host").getOrThrow().name == "env" &&
        reversedHostOrigins.size == 2 && reversedHostOrigins[1].name == "defaults",
        "reversed host origin and shadow are retained")
    require(resolved.integerOr("missing", 7) == 7, "explicit fallback")
    var missing = false
    try {
        resolved.require("missing")
    } catch (e: ConfigError) {
        missing = e.key == "missing"
    }
    require(missing, "required key reports its name")

    let wrongTypes = resolve([configSource("typed", [
        ("port", Value.Text("8080")), ("name", Value.Integer(1)), ("enabled", Value.Text("yes"))
    ])])
    var integerMismatch = false
    try {
        wrongTypes.integer("port")
    } catch (e: ConfigError) {
        integerMismatch = e.key == "port"
    }
    require(integerMismatch, "typed integer mismatch reports ConfigError with its key")
    var textMismatch = false
    try {
        wrongTypes.text("name")
    } catch (e: ConfigError) {
        textMismatch = e.key == "name"
    }
    require(textMismatch, "typed text mismatch reports ConfigError with its key")
    var booleanMismatch = false
    try {
        wrongTypes.boolean("enabled")
    } catch (e: ConfigError) {
        booleanMismatch = e.key == "enabled"
    }
    require(booleanMismatch, "typed boolean mismatch reports ConfigError with its key")

    /* Nested records flatten to dotted keys. */
    let inner = Map()
    inner.put("pool", Value.Integer(8))
    let nested = configSource("nested", [("db", Value.Record(inner))])
    require(resolve([nested]).integer("db.pool") == Some(8), "dotted path")
    /* A literal dotted name keeps its own value rather than being re-walked. */
    let literal = configSource("literal", [("db.pool", Value.Integer(3))])
    require(resolve([literal]).integer("db.pool") == Some(3), "literal dotted key value")
}

/* Logging is reproducible: explicit clock, explicit sink, explicit filter. */
func logRecords(): Unit {
    let sink = MemorySink(formatter: KeyValueFormatter())
    let clock = FixedClock(1_700_000_000_000)
    let logger = Logger(sink, clock, minimum: Level.Info).scope("app", "demo")
    logger.debug("skipped", fields: [field("n", 1)])
    require(sink.count() == 0, "filtered level must not reach the sink")
    logger.info("started", fields: [field("port", 8080), field("label", "two words")])
    logger.error("failed", fields: [field("ok", false)])
    let lines = sink.lines()
    require(lines.size == 2, "two records, severity filter keeps warn and error")
    require(lines[0] == "1700000000000 INFO  started app=demo port=8080 label=\"two words\"",
        "record layout and quoting")
    require(lines[1].contains("ERROR failed app=demo ok=false"), "error layout")
    /* A message with a newline must not become two physical records. */
    sink.clear()
    logger.error("first\nsecond")
    require(sink.count() == 1 && !sink.lines()[0].contains("\n"), "one record is one line")

    /* Scoping returns a new logger; the original keeps its fields. */
    let base = Logger(sink, clock)
    let child = base.scope("request", "r1")
    sink.clear()
    base.info("plain")
    child.info("child")
    require(!sink.lines()[0].contains("request=") && sink.lines()[1].contains("request=r1"),
        "scope must not mutate the receiver")
}

main() {
    encodings()
    commandLine()
    jsonDocuments()
    binaryWidths()
    varints()
    bitFields()
    cursorProgress()
    formatting()
    parsing()
    iteration()
    algorithms()
    environment()
    csvDocuments()
    tomlDocuments()
    configValues()
    logRecords()
    println("PASS tools")
}
