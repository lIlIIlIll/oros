package oros.json

import oros.serialization.{LimitError, Limits, Map, Value}
import oros.text.parse.{ParseError, integer as parseInteger}
import std.collection.ArrayList

/*
 * A strict JSON reader and writer over the shared value tree. Strictness is the
 * point: trailing garbage, duplicate object names, lone surrogates and depth
 * beyond the declared limit are all reported, so a caller never has to guess
 * which of two readings a document allowed.
 */
public class JsonError <: Exception {
    public let position: Int64
    public let line: Int64
    public let column: Int64

    public init(message: String, position: Int64, line: Int64, column: Int64) {
        super("${message} at ${line}:${column}")
        this.position = position
        this.line = line
        this.column = column
    }
}

/* Parses a complete document; trailing non-whitespace is an error. */
public func parse(text: String, limits!: Limits = Limits()): Value {
    let parser = Parser(text, limits)
    let value = parser.document()
    parser.skipWhitespace()
    if (!parser.atEnd) { parser.fail("trailing characters") }
    value
}

class Parser {
    private let text: String
    private let limits: Limits
    private var offset: Int64 = 0
    private var items: Int64 = 0
    private var depth: Int64 = 0

    init(text: String, limits: Limits) {
        this.text = text
        this.limits = limits
    }

    prop atEnd: Bool { get() { offset >= text.size } }

    /* Line and column are derived from the offset, so they cannot drift. */
    func fail(message: String): Nothing {
        let (line, column) = lineColumn(offset)
        throw JsonError(message, offset, line, column)
    }

    func lineColumn(at: Int64): (Int64, Int64) {
        var line: Int64 = 1
        var column: Int64 = 1
        for (i in 0..at) {
            if (text[i] == 0x0A) {
                line++
                column = 1
            } else {
                column++
            }
        }
        (line, column)
    }

    func skipWhitespace(): Unit {
        while (!atEnd) {
            let byte = text[offset]
            if (byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D) {
                offset++
            } else {
                return
            }
        }
    }

    func document(): Value {
        skipWhitespace()
        if (atEnd) { fail("empty document") }
        value()
    }

    func value(): Value {
        skipWhitespace()
        if (atEnd) { fail("unexpected end of input") }
        let byte = text[offset]
        if (byte == 0x7B) { return record() }
        if (byte == 0x5B) { return list() }
        if (byte == 0x22) { return Value.Text(string()) }
        if (byte == 0x2D || (byte >= 0x30 && byte <= 0x39)) { return number() }
        if (literal("true")) { return Value.Boolean(true) }
        if (literal("false")) { return Value.Boolean(false) }
        if (literal("null")) { return Value.Null }
        fail("unexpected character")
    }

    func literal(token: String): Bool {
        if (offset + token.size > text.size) { return false }
        for (i in 0..token.size) {
            if (text[offset + i] != token[i]) { return false }
        }
        offset += token.size
        true
    }

    func enter(): Unit {
        depth++
        if (depth > limits.maxDepth) { throw LimitError("depth", "document nests deeper than ${limits.maxDepth}") }
    }

    func leave(): Unit { depth-- }

    func countItem(): Unit {
        items++
        if (items > limits.maxItems) { throw LimitError("items", "document has more than ${limits.maxItems} values") }
    }

    func record(): Value {
        enter()
        offset++
        let map = Map()
        skipWhitespace()
        if (!atEnd && text[offset] == 0x7D) {
            offset++
            leave()
            return Value.Record(map)
        }
        while (true) {
            skipWhitespace()
            if (atEnd || text[offset] != 0x22) { fail("expected an object name") }
            let name = string()
            /* Duplicate names are ambiguous, so they are refused outright. */
            if (map.contains(name)) { fail("duplicate object name ${name}") }
            skipWhitespace()
            if (atEnd || text[offset] != 0x3A) { fail("expected ':'") }
            offset++
            countItem()
            map.put(name, value())
            skipWhitespace()
            if (atEnd) { fail("unterminated object") }
            let byte = text[offset]
            if (byte == 0x2C) {
                offset++
                continue
            }
            if (byte == 0x7D) {
                offset++
                leave()
                return Value.Record(map)
            }
            fail("expected ',' or '}'")
        }
        Value.Null
    }

    func list(): Value {
        enter()
        offset++
        let itemsOut = ArrayList<Value>()
        skipWhitespace()
        if (!atEnd && text[offset] == 0x5D) {
            offset++
            leave()
            return Value.ArrayValue(itemsOut.toArray())
        }
        while (true) {
            countItem()
            itemsOut.add(value())
            skipWhitespace()
            if (atEnd) { fail("unterminated array") }
            let byte = text[offset]
            if (byte == 0x2C) {
                offset++
                continue
            }
            if (byte == 0x5D) {
                offset++
                leave()
                return Value.ArrayValue(itemsOut.toArray())
            }
            fail("expected ',' or ']'")
        }
        Value.Null
    }

    /* Strings reject raw control bytes and lone surrogate escapes. */
    func string(): String {
        offset++
        let out = ArrayList<Byte>()
        while (true) {
            if (atEnd) { fail("unterminated string") }
            let byte = text[offset]
            if (byte == 0x22) {
                offset++
                return String.fromUtf8(out.toArray())
            }
            if (byte < 0x20) { fail("raw control character in string") }
            if (byte != 0x5C) {
                out.add(byte)
                checkText(out)
                offset++
                continue
            }
            offset++
            escape(out)
            checkText(out)
        }
        ""
    }

    /*
     * The limit applies to decoded bytes, so a string built entirely from
     * escapes cannot bypass it.
     */
    func checkText(out: ArrayList<Byte>): Unit {
        if (out.size > limits.maxTextBytes) {
            throw LimitError("text", "string longer than ${limits.maxTextBytes} bytes")
        }
    }

    func escape(out: ArrayList<Byte>): Unit {
        if (atEnd) { fail("unterminated escape") }
        let byte = text[offset]
        if (byte != 0x22 && byte != 0x5C && byte != 0x2F && byte != 0x62 && byte != 0x66 &&
            byte != 0x6E && byte != 0x72 && byte != 0x74 && byte != 0x75) {
            /* The invalid character is at this offset; do not advance first. */
            fail("invalid escape")
        }
        offset++
        if (byte == 0x22) {
            out.add(0x22)
        } else if (byte == 0x5C) {
            out.add(0x5C)
        } else if (byte == 0x2F) {
            out.add(0x2F)
        } else if (byte == 0x62) {
            out.add(0x08)
        } else if (byte == 0x66) {
            out.add(0x0C)
        } else if (byte == 0x6E) {
            out.add(0x0A)
        } else if (byte == 0x72) {
            out.add(0x0D)
        } else if (byte == 0x74) {
            out.add(0x09)
        } else if (byte == 0x75) {
            let codePoint = unicodeEscape()
            appendRune(out, codePoint)
        } else {
            fail("invalid escape")
        }
    }

    /* Reads `\uXXXX`, pairing a high surrogate with the following low one. */
    func unicodeEscape(): UInt32 {
        let first = hexQuad()
        if (first >= 0xD800 && first <= 0xDBFF) {
            if (offset + 1 >= text.size || text[offset] != 0x5C || text[offset + 1] != 0x75) {
                fail("unpaired high surrogate")
            }
            offset += 2
            let second = hexQuad()
            if (second < 0xDC00 || second > 0xDFFF) { fail("invalid low surrogate") }
            return 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
        }
        if (first >= 0xDC00 && first <= 0xDFFF) { fail("unpaired low surrogate") }
        first
    }

    func hexQuad(): UInt32 {
        if (offset + 4 > text.size) { fail("truncated unicode escape") }
        var value: UInt32 = 0
        for (_ in 0..4) {
            let digit = hexValue(text[offset])
            if (digit < 0) { fail("invalid unicode escape") }
            value = (value << 4) | UInt32(digit)
            offset++
        }
        value
    }

    func number(): Value {
        let start = offset
        if (!atEnd && text[offset] == 0x2D) { offset++ }
        /* A leading zero may not be followed by more digits. */
        if (atEnd) { fail("truncated number") }
        if (text[offset] == 0x30) {
            offset++
            if (!atEnd && text[offset] >= 0x30 && text[offset] <= 0x39) { fail("leading zero in number") }
        } else if (text[offset] >= 0x31 && text[offset] <= 0x39) {
            while (!atEnd && text[offset] >= 0x30 && text[offset] <= 0x39) { offset++ }
        } else {
            fail("expected a digit")
        }
        var fraction = false
        if (!atEnd && text[offset] == 0x2E) {
            fraction = true
            offset++
            let digitsStart = offset
            while (!atEnd && text[offset] >= 0x30 && text[offset] <= 0x39) { offset++ }
            if (offset == digitsStart) { fail("expected fraction digits") }
        }
        if (!atEnd && (text[offset] == 0x65 || text[offset] == 0x45)) {
            fraction = true
            offset++
            if (!atEnd && (text[offset] == 0x2B || text[offset] == 0x2D)) { offset++ }
            let digitsStart = offset
            while (!atEnd && text[offset] >= 0x30 && text[offset] <= 0x39) { offset++ }
            if (offset == digitsStart) { fail("expected exponent digits") }
        }
        let literal = text[start..offset]
        if (fraction) {
            /* Only integers are representable here; a fraction is refused
             * rather than rounded into a wrong value. */
            fail("non-integer number is not representable")
        }
        /*
         * Reuse the shared numeric parser: it reports overflow as a structured
         * problem instead of throwing a conversion error out of the JSON layer.
         */
        try {
            let parsed = parseInteger(literal)
            if (parsed.next != literal.size) { fail("invalid number") }
            Value.Integer(parsed.value)
        } catch (_: ParseError) {
            /* Report at the document's own offset, not inside the literal. */
            offset = start
            fail("integer out of range")
        }
    }
}

func hexValue(byte: Byte): Int64 {
    if (byte >= 0x30 && byte <= 0x39) { return Int64(byte - 0x30) }
    if (byte >= 0x61 && byte <= 0x66) { return Int64(byte - 0x61) + 10 }
    if (byte >= 0x41 && byte <= 0x46) { return Int64(byte - 0x41) + 10 }
    -1
}

/* UTF-8 encodes one code point; invalid scalar values are rejected earlier. */
func appendRune(out: ArrayList<Byte>, codePoint: UInt32): Unit {
    let value = UInt64(codePoint)
    if (value < 0x80) {
        out.add(UInt8(value))
    } else if (value < 0x800) {
        out.add(UInt8(0xC0 | (value >> 6)))
        out.add(UInt8(0x80 | (value & 0x3F)))
    } else if (value < 0x10000) {
        out.add(UInt8(0xE0 | (value >> 12)))
        out.add(UInt8(0x80 | ((value >> 6) & 0x3F)))
        out.add(UInt8(0x80 | (value & 0x3F)))
    } else {
        out.add(UInt8(0xF0 | (value >> 18)))
        out.add(UInt8(0x80 | ((value >> 12) & 0x3F)))
        out.add(UInt8(0x80 | ((value >> 6) & 0x3F)))
        out.add(UInt8(0x80 | (value & 0x3F)))
    }
}

/* ---- writer ---- */

/*
 * Compact or indented rendering, with object order preserved. `indent` of zero
 * produces a single line; any positive value nests by that many spaces.
 */
public func render(value: Value, indent!: Int64 = 0): String {
    if (indent < 0) { throw IllegalArgumentException("negative indent") }
    let builder = StringBuilder()
    write(builder, value, indent, 0)
    builder.toString()
}

func newline(builder: StringBuilder, indent: Int64, depth: Int64): Unit {
    if (indent == 0) { return }
    builder.append("\n")
    for (_ in 0..(indent * depth)) { builder.append(" ") }
}

func write(builder: StringBuilder, value: Value, indent: Int64, depth: Int64): Unit {
    match (value) {
        case Value.Null => builder.append("null")
        case Value.Boolean(flag) => builder.append(if (flag) { "true" } else { "false" })
        case Value.Integer(number) => builder.append(number.toString())
        case Value.Text(text) =>
            builder.append("\"")
            escape(builder, text)
            builder.append("\"")
        case Value.ArrayValue(items) =>
            if (items.size == 0) {
                builder.append("[]")
            } else {
                builder.append("[")
                for (i in 0..items.size) {
                    if (i > 0) { builder.append(",") }
                    newline(builder, indent, depth + 1)
                    write(builder, items[i], indent, depth + 1)
                }
                newline(builder, indent, depth)
                builder.append("]")
            }
        case Value.Record(fields) =>
            let names = fields.keys
            if (names.size == 0) {
                builder.append("{}")
            } else {
                builder.append("{")
                for (i in 0..names.size) {
                    if (i > 0) { builder.append(",") }
                    newline(builder, indent, depth + 1)
                    builder.append("\"")
                    escape(builder, names[i])
                    builder.append("\":")
                    if (indent > 0) { builder.append(" ") }
                    write(builder, fields.get(names[i]).getOrThrow(), indent, depth + 1)
                }
                newline(builder, indent, depth)
                builder.append("}")
            }
    }
}

func escape(builder: StringBuilder, text: String) {
    /*
     * Literal runs are copied as whole spans: slicing one byte at a time would
     * cut a multi-byte character in half and make valid Unicode unrenderable.
     */
    var runStart: Int64 = 0
    var index: Int64 = 0
    while (index < text.size) {
        let byte = text[index]
        if (byte >= 0x20 && byte != 0x22 && byte != 0x5C) {
            index++
            continue
        }
        if (index > runStart) { builder.append(text[runStart..index]) }
        if (byte == 0x22) {
            builder.append("\\\"")
        } else if (byte == 0x5C) {
            builder.append("\\\\")
        } else if (byte == 0x0A) {
            builder.append("\\n")
        } else if (byte == 0x0D) {
            builder.append("\\r")
        } else if (byte == 0x09) {
            builder.append("\\t")
        } else {
            builder.append("\\u00")
            builder.append(hexPair(byte))
        }
        index++
        runStart = index
    }
    if (index > runStart) { builder.append(text[runStart..index]) }
}

func hexPair(byte: Byte): String {
    let digits = "0123456789abcdef"
    let high = Int64(byte >> 4)
    let low = Int64(byte & 0x0F)
    digits[high..high + 1] + digits[low..low + 1]
}
