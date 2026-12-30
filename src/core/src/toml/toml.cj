package oros.toml

import oros.serialization.{LimitError, Limits, Map, Value, arrayOf}
import oros.text.parse.{ParseError, integer}
import std.collection.{ArrayList, HashSet}

/**
 * 解析 TOML 时发现语法问题或不支持的构造，附带检测位置。
 */
public class TomlError <: Exception {
    /**
     * 定位检测到问题的行。
     *
     * @return 从 1 开始的行号，按 LF 换行。
     */
    public let line: Int64
    /**
     * 定位行内的检测位置。
     *
     * @return 从 1 开始按 UTF-8 字节计数的列号。
     */
    public let column: Int64

    /**
     * 记录 TOML 解析失败的位置和原因。
     *
     * @param message 描述错误的文本。
     * @param line 检测位置的行号。
     * @param column 检测位置的字节列号。
     */
    public init(message: String, line: Int64, column: Int64) {
        super("${message} at ${line}:${column}")
        this.line = line
        this.column = column
    }
}

/**
 * 读取受限的 TOML 配置文档，支持表、点分键、基本字符串、字面字符串、十进制 Int64、布尔、数组和注释，不支持内联表、浮点数或日期时间。
 *
 * @param text 要完整解析的配置文本。
 * @param limits 嵌套深度、条目数和单项文本字节限制，默认 Limits()。
 * @return 以记录为根的值树，空文档对应空记录。
 * @throws TomlError 语法错误、重复定义、整数越界或遇到不支持的构造。
 * @throws LimitError 嵌套深度、条目数或文本长度超过限制。
 */
public func parse(text: String, limits!: Limits = Limits()): Value {
    let parser = Reader(text, limits)
    parser.document()
}

class Reader {
    private let text: String
    private let limits: Limits
    private var offset: Int64 = 0
    private var line: Int64 = 1
    private var column: Int64 = 1
    private var items: Int64 = 0
    private let explicitTables = HashSet<String>()
    private let dottedTables = HashSet<String>()
    private var tableKey = ""
    private var tableDepth: Int64 = 0

    init(text: String, limits: Limits) {
        this.text = text
        this.limits = limits
    }

    prop atEnd: Bool { get() { offset >= text.size } }

    func fail(message: String): Nothing {
        throw TomlError(message, line, column)
    }

    func advance(): Byte {
        if (atEnd) { fail("unexpected end of input") }
        let byte = text[offset]
        offset++
        if (byte == 0x0A) {
            line++
            column = 1
        } else {
            column++
        }
        byte
    }

    func peek(): Option<Byte> { if (atEnd) { None } else { Some(text[offset]) } }

    /* Reads a complete document into one record. */
    func document(): Value {
        let root = Map()
        var table = root
        while (true) {
            skipBlank()
            if (atEnd) { break }
            if (peek().getOrThrow() == 0x5B) {
                table = header(root)
                continue
            }
            statement(table)
        }
        Value.Record(root)
    }

    private func tableIdentity(path: Array<String>): String {
        let key = StringBuilder()
        for (part in path) {
            key.append("${part.size}:")
            key.append(part)
        }
        key.toString()
    }

    /* A `[table]` header selects a record, creating parents as needed. */
    func header(root: Map): Map {
        advance()
        if (atEnd) { fail("unterminated table header") }
        if (text[offset] == 0x5B) { fail("array-of-tables is not supported") }
        let path = dottedName(limits.maxDepth - 1)
        expect(0x5D, "expected ']'")
        let identity = tableIdentity(path)
        if (explicitTables.contains(identity) || dottedTables.contains(identity)) { fail("table already declared") }
        var current = root
        for (i in 0..path.size) {
            let name = path[i]
            let existing = current.get(name)
            current = match (existing) {
                case Some(value) =>
                    match (value) {
                        case Value.Record(fields) => fields
                        case _ => fail("key ${name} already holds a value")
                    }
                case None =>
                    countItem()
                    let created = Map()
                    current.put(name, Value.Record(created))
                    created
            }
        }
        expectLineEnd()
        tableKey = identity
        tableDepth = path.size
        explicitTables.add(identity)
        current
    }

    func statement(table: Map): Unit {
        let path = dottedName(limits.maxDepth - tableDepth)
        expect(0x3D, "expected '='")
        let value = valueOf(tableDepth + (path.size - 1))
        countItem()
        var target = table
        var identity = tableKey
        for (i in 0..path.size - 1) {
            let name = path[i]
            identity += "${name.size}:${name}"
            if (explicitTables.contains(identity)) { fail("table already declared") }
            target = match (target.get(name)) {
                case Some(existing) =>
                    match (existing) {
                        case Value.Record(fields) => fields
                        case _ => fail("key ${name} already holds a value")
                    }
                case None =>
                    countItem()
                    dottedTables.add(identity)
                    let created = Map()
                    target.put(name, Value.Record(created))
                    created
            }
        }
        let leaf = path[path.size - 1]
        if (target.contains(leaf)) { fail("duplicate key ${leaf}") }
        target.put(leaf, value)
        expectLineEnd()
    }

    func countItem(): Unit {
        items++
        if (items > limits.maxItems) { throw LimitError("items", "more than ${limits.maxItems} keys") }
    }

    /* Dotted key: `a.b.c`, each segment bare or quoted. */
    func dottedName(maxDots: Int64): Array<String> {
        let parts = ArrayList<String>()
        parts.add(name())
        while (true) {
            skipSpaces()
            if (atEnd || text[offset] != 0x2E) { break }
            if (parts.size > maxDots) {
                throw LimitError("depth", "key nesting exceeds ${limits.maxDepth}")
            }
            advance()
            skipSpaces()
            parts.add(name())
        }
        parts.toArray()
    }

    func name(): String {
        skipSpaces()
        if (atEnd) { fail("expected a key") }
        let byte = text[offset]
        if (byte == 0x22) { return string() }
        if (byte == 0x27) { return literalString() }
        let out = ArrayList<Byte>()
        while (!atEnd) {
            let current = text[offset]
            let allowed = (current >= 0x30 && current <= 0x39) || (current >= 0x41 && current <= 0x5A) ||
                (current >= 0x61 && current <= 0x7A) || current == 0x5F || current == 0x2D
            if (!allowed) { break }
            out.add(current)
            checkLength(out)
            offset++
            column++
        }
        if (out.size == 0) { fail("expected a key name") }
        String.fromUtf8(out.toArray())
    }

    func valueOf(depth: Int64): Value {
        /* Leading whitespace after `=` and inside arrays is not part of a value. */
        skipSpaces()
        if (atEnd) { fail("expected a value") }
        let byte = text[offset]
        if (byte == 0x22) { return Value.Text(string()) }
        if (byte == 0x27) { return Value.Text(literalString()) }
        if (byte == 0x5B) { return arrayValue(depth) }
        if (byte == 0x7B) { fail("inline tables are not supported") }
        /* Bare token: integer or boolean, terminated by whitespace/comment/end. */
        let start = offset
        while (!atEnd) {
            let current = text[offset]
            if (current == 0x20 || current == 0x09 || current == 0x23 || current == 0x0A || current == 0x0D ||
                current == 0x2C || current == 0x5D) {
                break
            }
            offset++
            column++
        }
        let token = text[start..offset]
        if (token == "true") { return Value.Boolean(true) }
        if (token == "false") { return Value.Boolean(false) }
        if (token.size == 0) { fail("expected a value") }
        if (!decimalInteger(token)) { fail("unsupported value ${token}") }
        try {
            let parsed = integer(token)
            if (parsed.next != token.size) { fail("invalid integer ${token}") }
            Value.Integer(parsed.value)
        } catch (_: ParseError) {
            fail("unsupported value ${token}")
        }
    }

    func decimalInteger(token: String): Bool {
        if (token.size == 0) { return false }
        var index: Int64 = 0
        if (token[index] == 0x2B || token[index] == 0x2D) { index++ }
        if (index >= token.size) { return false }
        if (token[index] == 0x30) { return index + 1 == token.size }
        if (token[index] < 0x31 || token[index] > 0x39) { return false }
        index++
        while (index < token.size) {
            if (token[index] < 0x30 || token[index] > 0x39) { return false }
            index++
        }
        true
    }

    func arrayValue(depth: Int64): Value {
        let frames = ArrayList<ArrayList<Value>>()
        openArray(frames, depth)
        while (!frames.isEmpty()) {
            let current = frames[frames.size - 1]
            skipBlank()
            if (atEnd) { fail("unterminated array") }
            let byte = text[offset]
            if (byte == 0x5D) {
                advance()
                let completed = arrayOf(current.toArray())
                frames.remove(at: frames.size - 1)
                if (frames.isEmpty()) { return completed }
                frames[frames.size - 1].add(completed)
                arraySeparator()
            } else {
                countItem()
                if (byte == 0x5B) {
                    openArray(frames, depth)
                } else {
                    current.add(valueOf(depth))
                    arraySeparator()
                }
            }
        }
        fail("unterminated array")
    }

    private func openArray(frames: ArrayList<ArrayList<Value>>, depth: Int64): Unit {
        if (frames.size >= limits.maxDepth - depth) {
            throw LimitError("depth", "array nesting exceeds ${limits.maxDepth}")
        }
        advance()
        frames.add(ArrayList<Value>())
    }

    private func arraySeparator(): Unit {
        skipBlank()
        if (atEnd) { fail("unterminated array") }
        let byte = text[offset]
        if (byte == 0x2C) {
            advance()
        } else if (byte != 0x5D) {
            fail("expected ',' or ']'")
        }
    }

    private func prohibitedControl(byte: Byte): Bool {
        (byte < 0x20 && byte != 0x09) || byte == 0x7F
    }

    /* Basic string with the TOML escapes that matter for configuration. */
    func string(): String {
        advance()
        let out = ArrayList<Byte>()
        while (true) {
            if (atEnd) { fail("unterminated string") }
            if (prohibitedControl(text[offset])) { fail("unescaped control character in a string") }
            let byte = advance()
            if (byte == 0x22) { return String.fromUtf8(out.toArray()) }
            if (byte != 0x5C) {
                out.add(byte)
                checkLength(out)
                continue
            }
            if (atEnd) { fail("unterminated escape") }
            let escaped = advance()
            if (escaped == 0x6E) {
                out.add(0x0A)
            } else if (escaped == 0x62) {
                out.add(0x08)
            } else if (escaped == 0x66) {
                out.add(0x0C)
            } else if (escaped == 0x74) {
                out.add(0x09)
            } else if (escaped == 0x72) {
                out.add(0x0D)
            } else if (escaped == 0x22) {
                out.add(0x22)
            } else if (escaped == 0x5C) {
                out.add(0x5C)
            } else if (escaped == 0x75 || escaped == 0x55) {
                unicodeEscape(out, if (escaped == 0x75) { 4 } else { 8 })
            } else {
                fail("unsupported escape")
            }
            checkLength(out)
        }
        ""
    }

    private func unicodeEscape(out: ArrayList<Byte>, digits: Int64): Unit {
        var code: UInt32 = 0
        for (_ in 0..digits) {
            if (atEnd) { fail("truncated Unicode escape") }
            let byte = text[offset]
            let hex = if (byte >= 0x30 && byte <= 0x39) { UInt32(byte - 0x30) }
                else if (byte >= 0x41 && byte <= 0x46) { UInt32(byte - 0x41) + 10 }
                else if (byte >= 0x61 && byte <= 0x66) { UInt32(byte - 0x61) + 10 }
                else { fail("invalid digit in Unicode escape") }
            code = (code << 4) | hex
            advance()
        }
        if (code > 0x10FFFF || (code >= 0xD800 && code <= 0xDFFF)) { fail("not a Unicode scalar value") }
        if (code < 0x80) {
            out.add(UInt8(code))
        } else if (code < 0x800) {
            out.add(UInt8(0xC0 | (code >> 6)))
            out.add(UInt8(0x80 | (code & 0x3F)))
        } else if (code < 0x10000) {
            out.add(UInt8(0xE0 | (code >> 12)))
            out.add(UInt8(0x80 | ((code >> 6) & 0x3F)))
            out.add(UInt8(0x80 | (code & 0x3F)))
        } else {
            out.add(UInt8(0xF0 | (code >> 18)))
            out.add(UInt8(0x80 | ((code >> 12) & 0x3F)))
            out.add(UInt8(0x80 | ((code >> 6) & 0x3F)))
            out.add(UInt8(0x80 | (code & 0x3F)))
        }
    }

    /* Literal string: no escapes at all, so a Windows path stays as written. */
    func literalString(): String {
        advance()
        let out = ArrayList<Byte>()
        while (true) {
            if (atEnd) { fail("unterminated literal string") }
            if (prohibitedControl(text[offset])) { fail("unescaped control character in a literal string") }
            let byte = advance()
            if (byte == 0x27) { return String.fromUtf8(out.toArray()) }
            out.add(byte)
            checkLength(out)
        }
        ""
    }

    func checkLength(out: ArrayList<Byte>): Unit {
        if (out.size > limits.maxTextBytes) {
            throw LimitError("text", "string longer than ${limits.maxTextBytes} bytes")
        }
    }

    func skipSpaces(): Unit {
        while (!atEnd && (text[offset] == 0x20 || text[offset] == 0x09)) {
            offset++
            column++
        }
    }

    /* Consumes spaces, comments and newlines; also reports the next byte. */
    func skipBlank(): Unit {
        while (!atEnd) {
            let byte = text[offset]
            if (byte == 0x20 || byte == 0x09) {
                offset++
                column++
            } else if (byte == 0x23) {
                while (!atEnd && text[offset] != 0x0A && text[offset] != 0x0D) {
                    if (prohibitedControl(text[offset])) { fail("control character in a comment") }
                    advance()
                }
            } else if (byte == 0x0D) {
                if (text.size - offset < 2 || text[offset + 1] != 0x0A) { fail("expected LF after CR") }
                advance()
                advance()
            } else if (byte == 0x0A) {
                advance()
            } else {
                return
            }
        }
    }

    /* Returns the next non-space byte without consuming it. */
    func peekNonSpace(): Byte {
        skipSpaces()
        if (atEnd) { fail("unexpected end of line") }
        text[offset]
    }

    /* Consumes exactly `expected`, or reports where it was missing. */
    func expect(byte: Byte, message: String): Unit {
        skipSpaces()
        if (atEnd) { fail(message) }
        if (text[offset] != byte) { fail(message) }
        advance()
    }

    /* After a statement only spaces and a comment may remain. */
    func expectLineEnd(): Unit {
        skipSpaces()
        if (atEnd) { return }
        if (text[offset] == 0x23) { return }
        if (text[offset] == 0x0A || text[offset] == 0x0D) { return }
        fail("unexpected trailing characters")
    }
}
