package oros_tools_example

import oros.algorithm.{all, any, chunk, count, findIndex, groupRuns, sortBy, sortDescending}
import oros.binary.{ByteCursor, BinaryRangeError, ByteWriter, encodeVarUInt, encodeVarInt, signedValue, getU16LE, getU32BE, getU32LE, getU64BE, getU64LE, packBits, putU16BE, putU16LE, putU32BE, putU32LE, putU64BE, putU64LE, readVarUInt, readVarInt, unpackBits}
import oros.bytes.{ByteBuffer, ByteView}
import oros.binary.{Endian as ByteOrder, appendU16BE, appendU24, getU24, putU24}
import oros.text.{asciiCaseEquals, asciiCasePrefix, asciiHexValue, asciiLower, asciiUpper, isAsciiDigit}
import oros.text.parse.unsignedExact
import oros.encoding.isCanonicalBase64
import oros.hash.Crc32
import oros.config.{ConfigError, Source, resolve, source as configSource}
import oros.csv.{CsvError, Options as CsvOptions, Problem as CsvProblem, parse as parseCsv, render as renderCsv}
import oros.log.{FixedClock, KeyValueFormatter, Level, Logger, MemorySink, Record as LogRecord, Sink as LogSink, field}
import oros.toml.{TomlError, parse as parseToml}
import oros.cli.{Command, UsageError, parse as parseArgs, usage}
import oros.json.{render, parse as parseJson, JsonError}
import oros.serialization.{LimitError, Limits, Map, TypeError, Value, arrayOf}
import oros.encoding.{EncodingError, base64Decode, base64Encode, formDecode, formEncode, hexDecode, hexEncode, hexEncodeTo, percentDecode, percentEncode}
import oros.env.{Args, EnvError, Environment, directory, expandUserHome, nonEmptyVariable, searchPath}
import oros.iter.{FromStd, chain, cursor, filter, indexed, map, skip, take, toArray}
import oros.text.fmt.{Align, FormatWidthError, fixed, pad, signed, template, unsigned as formatUnsigned}
import oros.text.parse.{ParseError, ParseProblem, TextCursor, decimal, integer, integerLiteral, unsigned}
import std.collection.{ArrayList, HashMap}
import std.env.{getHomeDirectory, getVariable, removeVariable, setVariable}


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

func wireFields(): Unit {
    var crc = Crc32()
    crc.update(ByteView("12345678"))
    crc.update(b'9')
    require(crc.value == 0xcbf43926u32, "IEEE CRC-32")
    crc.reset()
    require(crc.value == 0u32, "empty CRC-32")
    require(asciiLower(b'Z') == b'z' && asciiUpper(b'a') == b'A' && asciiLower(255u8) == 255u8, "ASCII")
    require(asciiCasePrefix("Host:", "HOST") && asciiCaseEquals("xFoo!", 1, 4, "fOO") &&
        !asciiCaseEquals("É", "é"), "ASCII comparison")
    require(isAsciiDigit(b'9') && asciiHexValue(b'f') == Some(15) && asciiHexValue(b'g').isNone(), "digits")
    require(unsignedExact("x065535!", 1, 7, maximum: 65535u64) == 65535u64, "bounded decimal")
    for ((text, at) in [("x", 1), ("x+1", 1), ("x 1", 1), ("x1 ", 2), ("x65536", 5)]) {
        try {
            unsignedExact(text, 1, text.size, maximum: 65535u64)
            throw IllegalStateException("invalid decimal accepted")
        } catch (e: ParseError) { require(e.position == at, "decimal error position") }
    }
    for (text in ["", "Zg==", "Zm8=", "Zm9v", "+///"]) {
        require(isCanonicalBase64(text), "canonical base64")
    }
    for (text in ["Zh==", "Zm9=", "Zg", "Z===", "Zm=9", "Zg==AAAA", "____", "AA A"]) {
        require(!isCanonicalBase64(text), "invalid base64")
    }
    checkU24Fields()
}

private func checkU24Fields(): Unit {
    let buffer = ByteBuffer()
    appendU16BE(buffer, 0x1234)
    appendU24(buffer, 0xabcdef, ByteOrder.Little)
    require(hexEncode(buffer.view()) == "1234efcdab" && getU24(buffer.view(), 2, ByteOrder.Little) == 0xabcdef, "u24")
    let writer = ByteWriter()
    writer.u24(0xffffff)
    writer.u24(0, order: ByteOrder.Little)
    let cursor = ByteCursor(writer.view())
    require(cursor.u24() == 0xffffff && cursor.u24(order: ByteOrder.Little) == 0, "u24 limits")
    let bytes = buffer.toArray()
    putU24(bytes, 1, 0xabcdef, ByteOrder.Big)
    require(hexEncode(ByteView(bytes)) == "12abcdefab", "u24 offset")
    let truncated = ByteCursor(ByteView(bytes))
    require(truncated.u24() == 0x12abcd, "u24 prefix")
    try {
        truncated.u24()
        throw IllegalStateException("truncated u24 accepted")
    } catch (_: BinaryRangeError) {
        require(truncated.position == 3 && truncated.u16() == 0xefab, "failed u24 consumed input")
    }
    try {
        putU24(bytes, 3, 0x123456, ByteOrder.Little)
        throw IllegalStateException("short u24 destination accepted")
    } catch (_: BinaryRangeError) {
        require(hexEncode(ByteView(bytes)) == "12abcdefab", "failed u24 changed destination")
    }
    try {
        putU24(bytes, 1, 0x1000000, ByteOrder.Big)
        throw IllegalStateException("oversized u24 store accepted")
    } catch (_: BinaryRangeError) {
        require(hexEncode(ByteView(bytes)) == "12abcdefab", "oversized u24 changed destination")
    }
    try {
        appendU24(buffer, 0x1000000, ByteOrder.Big)
        throw IllegalStateException("oversized u24 accepted")
    } catch (_: BinaryRangeError) { require(buffer.length == 5, "failed append") }
}

/* Fixed-width values must round-trip in both byte orders at every boundary. */
func binaryWidths(): Unit {
    let scratch = Array<Byte>(8, repeat: 0)
    putU16BE(scratch, 0, 0x0102)
    require(scratch[0] == 0x01 && scratch[1] == 0x02, "u16 big-endian layout")
    putU16LE(scratch, 0, 0x0102)
    require(scratch[0] == 0x02 && scratch[1] == 0x01, "u16 little-endian layout")
    require(getU16LE(ByteView([0x02u8, 0x01u8]), 0) == 0x0102, "independent little-endian u16 input")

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
    let bits = ByteCursor(ByteView([0x01u8, 0x02u8]))
    require(bits.varIntBits() == UInt64.Max && bits.position == 1,
        "signed -1 yields decoded two's-complement bits, not wire zig-zag 1")
    require(bits.varInt() == 1 && bits.remaining == 0, "the adjacent signed value remains readable")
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
    for (width in [-1, Int64.Min]) {
        var refusedNegativeWidth = false
        try { signed(-42, width: width) }
        catch (_: FormatWidthError) { refusedNegativeWidth = true }
        require(refusedNegativeWidth, "negative width must be a FormatWidthError for signed negatives")
    }
    var refusedFill = false
    try { pad("", 1, fill: 0xC3) }
    catch (_: FormatWidthError) { refusedFill = true }
    require(refusedFill, "a single non-ASCII fill byte cannot produce a rune")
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
func problemName(problem: ParseProblem): String {
    match (problem) {
        case ParseProblem.Empty => "Empty"
        case ParseProblem.InvalidDigit => "InvalidDigit"
        case ParseProblem.Overflow => "Overflow"
        case ParseProblem.TrailingGarbage => "TrailingGarbage"
        case ParseProblem.OutOfRange => "OutOfRange"
    }
}

func parsing(): Unit {
    let number = integer("-4096")
    require(number.value == -4096 && number.next == 5, "integer parse")
    require(integer("0x1f", from: 2, radix: 16).value == 31, "radix with offset")

    let price = decimal("19.99")
    require(price.value == 1999 && price.next == 5, "decimal parse")
    require(decimal("-0.05").value == -5, "negative decimal")

    require(integerLiteral("-0x8000000000000000", 0, 19) == Int64.Min, "minimum hexadecimal literal")
    require(integerLiteral("0B10_01", 0, 7) == 9 && integerLiteral("0o17", 0, 4) == 15 &&
        integerLiteral("00_1", 0, 4) == 1 && integerLiteral("entry-42", 6, 8) == 42,
        "prefixed and separated integer literals")
    let literalFailures: Array<(String, Int64, Int64, String, Int64)> = [
        ("+1", 0, 2, "InvalidDigit", 0),
        ("0_1", 0, 3, "InvalidDigit", 1),
        ("0x", 0, 2, "Empty", 2),
        ("1__2", 0, 4, "InvalidDigit", 1),
        ("1_", 0, 2, "InvalidDigit", 1),
        ("12x", 0, 3, "TrailingGarbage", 2),
        ("9223372036854775808", 0, 19, "Overflow", 18),
        ("-9223372036854775809", 0, 20, "Overflow", 19),
        ("1", -1, 1, "OutOfRange", -1),
        ("1", 0, 2, "OutOfRange", 2)
    ]
    for ((text, start, end, problem, position) in literalFailures) {
        var matched = false
        try { integerLiteral(text, start, end) }
        catch (error: ParseError) {
            matched = error.position == position && problemName(error.problem) == problem
        }
        require(matched, "integer literal failure location: ${text}")
    }
    let prefix = integer("+12x")
    require(prefix.value == 12 && prefix.next == 3, "legacy prefix integer parser unchanged")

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
    for (text in ["ab9223372036854775808", "ab-9223372036854775809"]) {
        var exactSignedOverflow = false
        try { integer(text, from: 2) }
        catch (error: ParseError) {
            exactSignedOverflow = match (error.problem) {
                case ParseProblem.Overflow => error.position == text.size - 1
                case _ => false
            }
        }
        require(exactSignedOverflow, "signed overflow points at the first unrepresentable digit")
    }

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
    let splitRune = TextCursor("é!")
    var runeError: Int64 = -1
    try { splitRune.takeWhile({ b: Byte => b == 0xC3 }) }
    catch (error: ParseError) {
        runeError = match (error.problem) {
            case ParseProblem.OutOfRange => error.position
            case _ => -1
        }
    }
    require(runeError == 1 && splitRune.position == 0, "failed rune slice lost cursor progress or its byte position")
    require(splitRune.takeWhile({ b: Byte => b != 0x21 }) == "é" && splitRune.position == 2,
        "a retry can consume the whole code point and leave the punctuation")
    let partialStart = TextCursor("é!")
    partialStart.advance()
    var startError: Int64 = -1
    try { partialStart.takeWhile({ b: Byte => b != 0x21 }) }
    catch (error: ParseError) { startError = error.position }
    require(startError == 1 && partialStart.position == 1, "starting mid-code-point also fails without advancing")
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
    let recovering = take(map(cursor<Int64>([1, 2, 3]), { v: Int64 =>
        if (v == 1) { throw IllegalStateException("transform refused the first input") }
        v
    }), 1)
    var sawFailure = false
    try { recovering.next() }
    catch (_: IllegalStateException) { sawFailure = true }
    require(sawFailure && recovering.next() == Some(2) && recovering.next().isNone(),
        "a recoverable pull failure must not consume one successful yield")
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
    let batches = chunk([1, 2, 3, 4, 5], 2)
    require(batches.size == 3 && batches[0] == [1, 2] && batches[1] == [3, 4] && batches[2] == [5],
        "chunk preserves order and the short final batch")
    require(chunk(Array<Int64>(0, repeat: 0), 2).size == 0, "empty input produces no batches")
    let runs = groupRuns([1, 3, 2, 4, 5], { v: Int64 => v % 2 })
    require(runs.size == 3 && runs[0] == [1, 3] && runs[1] == [2, 4] && runs[2] == [5],
        "equal keys in disjoint runs must not be merged")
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
    require(directory(base, "HOME") == "/srv/app", "directory uses the explicit view")
    for (view in [Environment.empty(), base.extended("HOME", "")]) {
        var failed = false
        try { directory(view, "HOME") } catch (_: EnvError) { failed = true }
        require(failed, "an unset or empty directory does not fall back to the machine environment")
    }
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

    let home = getHomeDirectory().toString()
    require(expandUserHome("~") == home, "bare home expansion")
    require(expandUserHome("~/a/../b") == home + "/a/../b", "home expansion preserves the suffix")
    for ((input, expected) in [("~user", "~user"), ("~\\a", "~\\a"), ("", ""), ("relative/a", "relative/a")]) {
        require(expandUserHome(input) == expected, "non-home text is unchanged: ${input}")
    }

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
    var nonFinalPadAt: Int64 = -1
    try { base64Decode("Zm8=AAAA") }
    catch (error: EncodingError) { nonFinalPadAt = error.position }
    require(nonFinalPadAt == 3, "non-final base64 padding points at the equals sign, not the preceding valid digit")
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
    let fraction = parseJson("1.5")
    require(fraction.asNumber().numberText == "1.5" && render(fraction) == "1.5", "fractional spelling round trips")
    var fractionalNarrowing = false
    try { fraction.toInt64Exact() } catch (_: TypeError) { fractionalNarrowing = true }
    require(fractionalNarrowing, "non-integral numbers cannot narrow to Int64")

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

    let wide = parseJson("{\n  \"n\": 9223372036854775808}").asObject().get("n").getOrThrow()
    require(wide.asNumber().numberText == "9223372036854775808", "wide integer spelling is preserved")
    var narrow = false
    try { wide.toInt64Exact() } catch (_: OverflowException) { narrow = true }
    require(narrow, "an explicit Int64 conversion rejects overflow")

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
    for (letter in [0x2Du8, 0xC3u8]) {
        var refusedShort = false
        try { Command("bad").option("short", short: Some(letter)) }
        catch (_: IllegalArgumentException) { refusedShort = true }
        require(refusedShort, "unusable short options must be rejected at declaration")
    }
    for (alias in [0x70u8, 0x71u8]) {
        let ambiguous = Command("bad").option("port", short: Some(0x70u8))
        let name = if (alias == 0x70) { "other" } else { "port" }
        var refusedDuplicate = false
        try { ambiguous.option(name, short: Some(alias)) }
        catch (_: IllegalArgumentException) { refusedDuplicate = true }
        require(refusedDuplicate, "duplicate long names and duplicate short aliases must each be rejected")
        require(parseArgs(ambiguous, ["-p80"]).integer("port") == Some(80),
            "a refused option declaration changed the original option")
    }
    let positionalUsage = Command("read").positional("file", required: true).positional("mode")
    require(usage("tool", positionalUsage).startsWith("Usage: tool read <file> [<mode>]\n"),
        "usage needs to distinguish a required prefix from optional arguments")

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

    /* Syntax errors carry the offending token; a missing item has no token. */
    let faults: Array<(Array<String>, Option<String>)> = [
        (["--port=1"], None),
        (["--config", "c", "--nope"], Some("--nope")),
        (["--config", "c", "--verbose=1"], Some("--verbose=1")),
        (["--config", "c", "a", "b"], Some("b"))
    ]
    for ((args, expected) in faults) {
        var refused = false
        try {
            parseArgs(command, args)
        } catch (error: UsageError) {
            refused = error.token == expected
        }
        require(refused, "usage fault must report the correct token: ${args}")
    }
    /* Type errors surface at access, so parsing stays a pure syntax step. */
    let typed = parseArgs(command, ["--config", "c", "--port=abc"])
    var typeFault = false
    try {
        typed.integer("port")
    } catch (error: UsageError) {
        typeFault = error.token == Some("abc")
    }
    require(typeFault, "a typed accessor must identify the bad value")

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
    let emptyField = arrayOf([arrayOf([Value.Text("")])])
    let emptyFieldBack = parseCsv(renderCsv(emptyField, options: raw), options: raw).asArray()[0].asArray()
    require(emptyFieldBack.size == 1 && emptyFieldBack[0].asText() == "", "one empty CSV field must survive")
    var zeroWidthRefused = false
    try { renderCsv(arrayOf([arrayOf(Array<Value>())]), options: raw) }
    catch (error: CsvError) {
        zeroWidthRefused = match (error.problem) {
            case CsvProblem.TooFewFields => true
            case _ => false
        }
    }
    require(zeroWidthRefused, "a row without a field cannot be rendered as a row with one empty field")
    let recordWithInteger = Map()
    recordWithInteger.put("id", Value.Integer(1))
    let recordWithNumber = Map()
    recordWithNumber.put("id", parseJson("1.00"))
    let textRecord = Map()
    textRecord.put("id", Value.Text("1"))
    let badShapes: Array<(Value, CsvOptions)> = [
        (Value.Integer(1), CsvOptions()),
        (arrayOf([arrayOf([Value.Text("header")])]), CsvOptions()),
        (arrayOf([Value.Record(recordWithInteger)]), CsvOptions()),
        (arrayOf([Value.Record(recordWithNumber)]), CsvOptions()),
        (arrayOf([Value.Record(textRecord), Value.Boolean(false)]), CsvOptions()),
        (arrayOf([arrayOf([parseJson("1.00")])]), raw),
        (arrayOf([arrayOf([Value.Integer(1)])]), raw)
    ]
    for ((invalid, options) in badShapes) {
        var shapeError = false
        try { renderCsv(invalid, options: options) }
        catch (error: CsvError) {
            shapeError = match (error.problem) {
                case CsvProblem.InvalidShape => true
                case _ => false
            }
        }
        require(shapeError, "invalid CSV value shape is not invalid UTF-8 or a serialization cast error")
    }
    let numeric = parseJson("1.00e+02").asNumber()
    let mapped = arrayOf([arrayOf([Value.Text(numeric.numberText)])])
    let roundTrip = parseCsv(renderCsv(mapped, options: raw), options: raw)
    require(roundTrip.asArray()[0].asArray()[0].asText() == "1.00e+02",
        "explicit CSV mapping keeps the JSON number lexeme, not its normalized value")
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
    let rendered = renderCsv(arrayOf([Value.Record(first), Value.Record(reordered)]))
    require(rendered == "a,b\r\n1,2\r\n4,3\r\n", "records follow header order")
    var mismatched = false
    try {
        let missing = Map()
        missing.put("a", Value.Text("5"))
        renderCsv(arrayOf([Value.Record(first), Value.Record(missing)]))
    } catch (_: CsvError) {
        mismatched = true
    }
    require(mismatched, "a record missing a header column must be refused")
    for (fields in [[Value.Text("x")], [Value.Text("x"), Value.Text("y"), Value.Text("z")]]) {
        var refusedWidth = false
        try { renderCsv(arrayOf([Value.Record(first), arrayOf(fields)])) }
        catch (error: CsvError) {
            refusedWidth = match (error.problem) {
                case CsvProblem.TooFewFields => fields.size < 2
                case CsvProblem.TooManyFields => fields.size > 2
                case _ => false
            }
        }
        require(refusedWidth, "an array row written under a header must have the header's width")
    }
    var badSeparator = false
    try { CsvOptions(separator: 0xC3) }
    catch (_: IllegalArgumentException) { badSeparator = true }
    require(badSeparator, "a separator cannot split or produce a UTF-8 sequence")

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
    duplicateOffset = -1
    try { parseCsv("a,b,b,a\n") }
    catch (error: CsvError) { duplicateOffset = error.offset }
    require(duplicateOffset == 4, "duplicate header reports the first repeated field in input order")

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

private func requireCsvLimit(action: () -> Unit): Unit {
    try {
        action()
    } catch (error: CsvError) {
        match (error.problem) {
            case CsvProblem.LimitExceeded => return
            case _ => throw error
        }
    }
    throw IllegalStateException("expected a CSV limit error")
}

private func csvRenderBudgets(): Unit {
    let exact = CsvOptions(header: false, crlf: false, limits: Limits(maxItems: 1, maxTextBytes: 3))
    // Decoded é plus a double quote is three bytes even though CSV framing is longer.
    let text = "\"é\"\"\"\n"
    let row = parseCsv(text, options: exact)
    require(renderCsv(row, options: exact) == text && row.asArray()[0].asArray()[0].asText() == "é\"",
        "the same limits accept exact field bytes and row count in both directions")

    let tooMany = text + "x\n"
    let tooLong = "éxy\n"
    for (document in [tooMany, tooLong]) {
        let unbounded = parseCsv(document, options: CsvOptions(header: false))
        requireCsvLimit({ => parseCsv(document, options: exact); () })
        requireCsvLimit({ => renderCsv(unbounded, options: exact); () })
    }

    let headerText = "é\nx\n"
    let withHeader = CsvOptions(crlf: false, limits: Limits(maxItems: 2, maxTextBytes: 2))
    let record = parseCsv(headerText, options: withHeader)
    require(renderCsv(record, options: withHeader) == headerText &&
        record.asArray()[0].asObject().get("é").getOrThrow().asText() == "x",
        "a header consumes one row and its field bytes count independently")
    for (tooSmall in [CsvOptions(limits: Limits(maxItems: 1)), CsvOptions(limits: Limits(maxTextBytes: 1))]) {
        requireCsvLimit({ => parseCsv(headerText, options: tooSmall); () })
        requireCsvLimit({ => renderCsv(record, options: tooSmall); () })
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
    for (document in ["[a]\nx = [1]", "[a]\nb.c = 1", "a.b = [1]"]) {
        var wholeDepth = false
        try { parseToml(document, limits: Limits(maxDepth: 1)) }
        catch (error: LimitError) { wholeDepth = error.limit == "depth" }
        require(wholeDepth, "TOML's depth budget includes table parents and arrays together")
    }
    require(parseToml("[a]\nb = 1", limits: Limits(maxDepth: 1)).asObject()
        .get("a").getOrThrow().asObject().get("b").getOrThrow().asInteger() == 1,
        "a scalar inside exactly one table fits the depth budget")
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
    for (document in ["a.b = 1\n[a]\nc = 2", "[a.b]\nx = 1\n[a]\nb.y = 2"]) {
        var redefined = false
        try { parseToml(document) }
        catch (_: TomlError) { redefined = true }
        require(redefined, "explicit headers and dotted keys cannot redefine each other's tables")
    }
    let validKinds = parseToml("a.b = 1\n[a.child]\nx = 2\n[c.child]\nx = 3\n[c]\ny = 4").asObject()
    require(validKinds.get("a").getOrThrow().asObject().get("child").getOrThrow().asObject()
        .get("x").getOrThrow().asInteger() == 2 && validKinds.get("c").getOrThrow().asObject()
        .get("y").getOrThrow().asInteger() == 4, "a subtable of a dotted table and an implicit parent remain declarable")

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
    for (document in ["x = \"a\u{0001}b\"", "x = 'a\u{007f}b'", "x = 1\ry = 2", "# \u{0001}\nx = 1"]) {
        var control = false
        try { parseToml(document) }
        catch (_: TomlError) { control = true }
        require(control, "raw controls and bare CR are not TOML syntax")
    }
    require(parseToml("#\tcomment\r\nx = \"\t\"\r\n").asObject().get("x").getOrThrow().asText() == "\t",
        "CRLF and raw tab remain legal")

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

    let numeric = resolve([Source("measurements", parseJson(
        "{\"ratio\":1.250,\"huge\":18446744073709551616,\"scientific\":1e6," +
        "\"tiny\":1e-2147483648,\"quoted\":\"1.25\"}"))])
    require(numeric.decimal("ratio").getOrThrow().toString() == "1.25", "configuration keeps exact decimals")
    require(numeric.bigInteger("huge").getOrThrow().toString() == "18446744073709551616",
        "configuration keeps integers beyond machine width")
    require(numeric.bigInteger("scientific").getOrThrow().toString() == "1000000" &&
        numeric.bigInteger("absent").isNone() && numeric.decimal("absent").isNone(), "explicit conversions and absence")
    var strict = false
    try { numeric.integer("scientific") } catch (error: ConfigError) {
        strict = error.key == "scientific" && error.origin.getOrThrow().name == "measurements" &&
            error.conversionError.getOrThrow() is TypeError
    }
    require(strict, "strict accessor does not coerce Number even when mathematically integral")
    var noFallback = false
    try { numeric.integerOr("scientific", 7) } catch (error: ConfigError) {
        noFallback = error.key == "scientific" && error.origin.getOrThrow().name == "measurements" &&
            error.conversionError.getOrThrow() is TypeError
    }
    require(noFallback, "integerOr falls back only for an absent key, not a present Number")
    var outOfRange = false
    try { numeric.decimal("tiny") } catch (error: ConfigError) {
        outOfRange = error.key == "tiny" && error.origin.getOrThrow().name == "measurements" &&
            error.conversionError.getOrThrow() is OverflowException
    }
    require(outOfRange, "decimal scale overflow retains key, origin, and range error")
    var limited = false
    try { numeric.bigInteger("scientific", limits: Limits(maxNumericConversionDigits: 6)) } catch (error: ConfigError) {
        limited = error.key == "scientific" && error.origin.getOrThrow().index == 0 &&
            error.conversionError.getOrThrow() is LimitError
    }
    require(limited, "conversion limit retains key, origin, and error")
    var quoted = false
    try { numeric.decimal("quoted") } catch (error: ConfigError) {
        quoted = error.key == "quoted" && error.conversionError.getOrThrow() is TypeError
    }
    require(quoted, "numeric accessor does not coerce text")

    /* Nested records flatten to dotted keys. */
    let inner = Map()
    inner.put("pool", Value.Integer(8))
    let nested = configSource("nested", [("db", Value.Record(inner))])
    require(resolve([nested]).integer("db.pool") == Some(8), "dotted path")
    /* A literal dotted name keeps its own value rather than being re-walked. */
    let literal = configSource("literal", [("db.pool", Value.Integer(3))])
    require(resolve([literal]).integer("db.pool") == Some(3), "literal dotted key value")
    let crossed = resolve([nested, literal])
    require(crossed.integer("db.pool") == Some(8) && crossed.origins("db.pool").size == 2,
        "an equivalent external key in distinct sources still follows source precedence")
    for (document in ["\"db.pool\" = 3\ndb.pool = 8", "db.pool = 8\n\"db.pool\" = 3"]) {
        var ambiguous = false
        try { resolve([configSource("defaults", [("db.pool", Value.Integer(1))]),
            Source("file", parseToml(document))]) }
        catch (error: ConfigError) { ambiguous = error.key == "db.pool" }
        require(ambiguous, "two distinct paths in the same source must not become one resolved key")
    }
    let emptyKeys = resolve([Source("quoted", parseToml("\"\" = 2\n[container]\n\"\" = 3"))])
    require(emptyKeys.integer("") == Some(2) && emptyKeys.integer("container.") == Some(3),
        "quoted empty keys must be retained at both levels")
}

class RecordIsolationSink <: LogSink {
    var line = ""

    public func write(record: LogRecord): Unit {
        let fields = record.fields
        fields[0] = field("status", "other")
        line = KeyValueFormatter().format(record)
    }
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
    let isolated = RecordIsolationSink()
    Logger(isolated, clock).info("same record", fields: [field("status", "original")])
    require(isolated.line.endsWith("status=original"), "a sink must not be able to mutate the published record")
}

main(argv: Array<String>) {
    if (argv == ["qualify-environment"]) {
        let key = "OROS_QUALIFY_TOOLS_ENV"
        let snapshot = Environment.current()
        require(snapshot.get(key) == Some("explicit-external-value"), "current reads the launcher-supplied environment")
        setVariable(key, "changed-in-isolated-consumer")
        require(Environment.current().get(key) == Some("changed-in-isolated-consumer") &&
            snapshot.get(key) == Some("explicit-external-value"), "current snapshots do not track later process changes")
        require(Environment.empty().get(key).isNone(), "empty is independent of the launcher-supplied environment")
        require(nonEmptyVariable(key) == Some("changed-in-isolated-consumer"), "live setting")
        setVariable(key, "")
        require(nonEmptyVariable(key).isNone(), "empty setting")
        for (setting in ["NO_COLOR", "CJ_TUI_FRAME_COALESCE_MS"]) {
            removeVariable(setting)
            let absent = Environment.current()
            require(getVariable(setting).isNone() && nonEmptyVariable(setting).isNone(), "setting initially absent")
            setVariable(setting, "")
            let empty = Environment.current()
            require(getVariable(setting) == Some("") && nonEmptyVariable(setting).isNone(), "explicit empty")
            setVariable(setting, "17")
            require(nonEmptyVariable(setting) == Some("17"), "changed setting")
            removeVariable(setting)
            require(getVariable(setting).isNone() && nonEmptyVariable(setting).isNone(), "deleted live setting")
            require(absent.get(setting).isNone() && empty.get(setting) == Some(""), "stable snapshots")
        }
        try {
            nonEmptyVariable(key + "\u{0}suffix")
            throw IllegalStateException("NUL in a setting name was accepted")
        } catch (_: IllegalArgumentException) {}
        println("PASS tools-explicit-current")
    }
    encodings()
    commandLine()
    cliDispatchAndCompletion()
    jsonDocuments()
    binaryWidths()
    wireFields()
    varints()
    bitFields()
    cursorProgress()
    formatting()
    parsing()
    iteration()
    algorithms()
    environment()
    csvDocuments()
    csvRenderBudgets()
    tomlDocuments()
    tomlRenderAndRead()
    configValues()
    configGraphs()
    logRecords()
    println("PASS tools")
}
