package oros.json

import oros.io.Reader
import oros.serialization.{Limits, Map, Value, arrayOf}
import std.collection.ArrayList

interface JsonInput {
    /* -1 is EOF. */
    func peek(): Int64
    func advance(): Unit
}

class StringInput <: JsonInput {
    private let text: String
    private var next: Int64 = 0

    init(text: String) { this.text = text }

    public func peek(): Int64 { if (next == text.size) { -1 } else { Int64(text[next]) } }
    public func advance(): Unit { next++ }
}

class StreamInput <: JsonInput {
    private let source: Reader
    private let bytes = Array<Byte>(4096, repeat: 0)
    private var next: Int64 = 0
    private var end: Int64 = 0
    private var eof = false

    init(source: Reader) { this.source = source }

    public func peek(): Int64 {
        if (next == end && !eof) {
            let count = source.read(bytes)
            if (count < 0 || count > bytes.size) {
                throw IllegalStateException("Reader returned an invalid byte count")
            }
            next = 0
            end = count
            eof = count == 0
        }
        if (eof) { -1 } else { Int64(bytes[next]) }
    }

    public func advance(): Unit { next++ }
}

private struct Position {
    Position(let offset: Int64, let line: Int64, let column: Int64) {}

    func fail(message: String): Nothing { throw JsonError(message, offset, line, column) }
}

private enum ParseTarget {
    | Record(Map)
    | List(ArrayList<Value>)
}

private class ParseFrame {
    let target: ParseTarget
    let close: Int64
    var name = ""

    init(target: ParseTarget, close: Int64) {
        this.target = target
        this.close = close
    }

    func add(value: Value): Unit {
        match (target) {
            case ParseTarget.Record(fields) => fields.put(name, value)
            case ParseTarget.List(items) => items.add(value)
        }
    }

    func finish(): Value {
        match (target) {
            case ParseTarget.Record(fields) => Value.Record(fields)
            case ParseTarget.List(items) => arrayOf(items.toArray())
        }
    }
}

class Parser {
    private let input: JsonInput
    private let budget: JsonBudget
    private var offset: Int64 = 0
    private var line: Int64 = 1
    private var column: Int64 = 1

    init(input: JsonInput, limits: Limits) {
        this.input = input
        this.budget = JsonBudget(limits)
    }

    func document(): Value {
        skipWhitespace()
        let byte = peek()
        if (byte < 0) { fail("empty document") }
        let result = if (byte == 0x7B || byte == 0x5B) { tree() } else { scalar(byte) }
        skipWhitespace()
        if (peek() >= 0) { fail("trailing characters") }
        result
    }

    private func peek(): Int64 { input.peek() }
    private func position(): Position { Position(offset, line, column) }
    private func fail(message: String): Nothing { position().fail(message) }

    /* Call only for a previously observed byte. A CR is not a line break. */
    private func advance(byte: Int64): Unit {
        input.advance()
        offset++
        if (byte == 0x0A) {
            line++
            column = 1
        } else {
            column++
        }
    }

    private func accept(byte: Int64): Bool {
        if (peek() != byte) { return false }
        advance(byte)
        true
    }

    private func skipWhitespace(): Unit {
        while (true) {
            let byte = peek()
            if (byte != 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D) { return }
            advance(byte)
        }
    }

    /* Descend by pushing unfinished containers; close them by reducing a
     * completed child into its parent. No JSON nesting uses the call stack. */
    private func tree(): Value {
        let frames = ArrayList<ParseFrame>()
        while (true) {
            skipWhitespace()
            let byte = peek()
            var completed: Value
            if (byte == 0x7B || byte == 0x5B) {
                budget.requireDepth(frames.size)
                advance(byte)
                let record = byte == 0x7B
                let close: Int64 = if (record) { 0x7D } else { 0x5D }
                skipWhitespace()
                if (accept(close)) {
                    completed = if (record) { Value.Record(Map()) } else { arrayOf([]) }
                } else {
                    let target = if (record) { ParseTarget.Record(Map()) }
                        else { ParseTarget.List(ArrayList<Value>()) }
                    let frame = ParseFrame(target, close)
                    prepareMember(frame)
                    frames.add(frame)
                    continue
                }
            } else {
                completed = scalar(byte)
            }

            while (!frames.isEmpty()) {
                let top = frames.size - 1
                let parent = frames[top]
                parent.add(completed)
                skipWhitespace()
                let separator = peek()
                if (separator == parent.close) {
                    advance(separator)
                    completed = parent.finish()
                    frames.remove(at: top)
                } else {
                    requireComma(separator, parent.close)
                    prepareMember(parent)
                    break
                }
            }
            if (frames.isEmpty()) { return completed }
        }
        Value.Null
    }

    private func prepareMember(frame: ParseFrame): Unit {
        if (let ParseTarget.Record(fields) <- frame.target) {
            skipWhitespace()
            if (peek() != 0x22) { fail("expected an object name") }
            let name = string()
            if (fields.contains(name)) { fail("duplicate object name ${name}") }
            skipWhitespace()
            if (!accept(0x3A)) { fail("expected ':'") }
            frame.name = name
        }
        budget.countItem()
    }

    private func requireComma(byte: Int64, close: Int64): Unit {
        if (byte == 0x2C) { advance(byte); return }
        if (close == 0x7D) {
            if (byte < 0) { fail("unterminated object") }
            fail("expected ',' or '}'")
        }
        if (byte < 0) { fail("unterminated array") }
        fail("expected ',' or ']'")
    }

    private func scalar(byte: Int64): Value {
        if (byte < 0) { fail("unexpected end of input") }
        if (byte == 0x22) { return Value.Text(string()) }
        if (byte == 0x2D || isDigit(byte)) { return number() }
        if (byte == 0x74) { literal("true"); return Value.Boolean(true) }
        if (byte == 0x66) { literal("false"); return Value.Boolean(false) }
        if (byte == 0x6E) { literal("null"); return Value.Null }
        fail("unexpected character")
    }

    private func literal(token: String): Unit {
        let start = position()
        for (i in 0..token.size) {
            if (!accept(Int64(token[i]))) { start.fail("unexpected character") }
        }
    }

    private func string(): String {
        advance(0x22)
        let out = ArrayList<Byte>()
        while (true) {
            let byte = peek()
            if (byte < 0) { fail("unterminated string") }
            if (byte == 0x22) { advance(byte); return String.fromUtf8(out.toArray()) }
            if (byte < 0x20) { fail("raw control character in string") }
            if (byte == 0x5C) {
                advance(byte)
                escape(out)
            } else if (byte < 0x80) {
                budget.requireTextRoom(out.size, 1)
                out.add(Byte(byte))
                advance(byte)
            } else {
                rawRune(out, byte)
            }
        }
        ""
    }

    private func rawRune(out: ArrayList<Byte>, lead: Int64): Unit {
        let (width, firstMin, firstMax) = match (lead) {
            case 0xE0 => (3, 0xA0, 0xBF)
            case 0xED => (3, 0x80, 0x9F)
            case 0xF0 => (4, 0x90, 0xBF)
            case 0xF4 => (4, 0x80, 0x8F)
            case _ =>
                if (lead >= 0xC2 && lead <= 0xDF) { (2, 0x80, 0xBF) }
                else if (lead >= 0xE1 && lead <= 0xEF) { (3, 0x80, 0xBF) }
                else if (lead >= 0xF1 && lead <= 0xF3) { (4, 0x80, 0xBF) }
                else { fail("invalid UTF-8 lead byte") }
        }
        budget.requireTextRoom(out.size, width)
        out.add(Byte(lead))
        advance(lead)
        for (i in 1..width) {
            let byte = peek()
            if (byte < 0) { fail("truncated UTF-8 sequence") }
            let low = if (i == 1) { firstMin } else { 0x80 }
            let high = if (i == 1) { firstMax } else { 0xBF }
            if (byte < low || byte > high) { fail("invalid UTF-8 continuation byte") }
            out.add(Byte(byte))
            advance(byte)
        }
    }

    private func escape(out: ArrayList<Byte>): Unit {
        let byte = peek()
        if (byte < 0) { fail("unterminated escape") }
        if (byte == 0x75) {
            advance(byte)
            appendRune(out, unicodeEscape())
            return
        }
        let decoded: Byte = match (byte) {
            case 0x22 => 0x22
            case 0x5C => 0x5C
            case 0x2F => 0x2F
            case 0x62 => 0x08
            case 0x66 => 0x0C
            case 0x6E => 0x0A
            case 0x72 => 0x0D
            case 0x74 => 0x09
            case _ => fail("invalid escape")
        }
        advance(byte)
        budget.requireTextRoom(out.size, 1)
        out.add(decoded)
    }

    private func unicodeEscape(): UInt32 {
        let first = hexQuad()
        if (first >= 0xD800 && first <= 0xDBFF) {
            let start = position()
            if (!accept(0x5C) || !accept(0x75)) { start.fail("unpaired high surrogate") }
            let second = hexQuad(lowSurrogate: true)
            return 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
        }
        if (first >= 0xDC00 && first <= 0xDFFF) { fail("unpaired low surrogate") }
        first
    }

    private func hexQuad(lowSurrogate!: Bool = false): UInt32 {
        let start = position()
        var code: UInt32 = 0
        for (index in 0..4) {
            let byte = peek()
            if (byte < 0) { start.fail("truncated unicode escape") }
            let digit = if (isDigit(byte)) { byte - 0x30 }
            else if (byte >= 0x61 && byte <= 0x66) { byte - 0x61 + 10 }
            else if (byte >= 0x41 && byte <= 0x46) { byte - 0x41 + 10 }
            else { fail("invalid unicode escape") }
            /* DC00..DFFF: reject an impossible prefix before another read. */
            if (lowSurrogate && ((index == 0 && digit != 0xD) || (index == 1 && digit < 0xC))) {
                fail("invalid low surrogate")
            }
            code = (code << 4) | UInt32(digit)
            advance(byte)
        }
        code
    }

    private func appendRune(out: ArrayList<Byte>, value: UInt32): Unit {
        if (value < 0x80) {
            budget.requireTextRoom(out.size, 1)
            out.add(Byte(value))
        } else if (value < 0x800) {
            budget.requireTextRoom(out.size, 2)
            out.add(Byte(0xC0 | (value >> 6)))
            out.add(Byte(0x80 | (value & 0x3F)))
        } else if (value < 0x10000) {
            budget.requireTextRoom(out.size, 3)
            out.add(Byte(0xE0 | (value >> 12)))
            out.add(Byte(0x80 | ((value >> 6) & 0x3F)))
            out.add(Byte(0x80 | (value & 0x3F)))
        } else {
            budget.requireTextRoom(out.size, 4)
            out.add(Byte(0xF0 | (value >> 18)))
            out.add(Byte(0x80 | ((value >> 12) & 0x3F)))
            out.add(Byte(0x80 | ((value >> 6) & 0x3F)))
            out.add(Byte(0x80 | (value & 0x3F)))
        }
    }

    private func number(): Value {
        let start = position()
        let negative = accept(0x2D)
        var byte = peek()
        if (byte < 0) { fail("truncated number") }
        if (!isDigit(byte)) { fail("expected a digit") }

        /* Negative accumulation represents Int64.Min without a wider type. */
        var result: Int64 = 0
        var overflow = false
        if (byte == 0x30) {
            advance(byte)
            if (isDigit(peek())) { fail("leading zero in number") }
        } else {
            let bound = if (negative) { Int64.Min } else { -Int64.Max }
            let tens = bound / 10
            let units = -(bound % 10)
            while (isDigit(byte)) {
                let digit = byte - 0x30
                if (!overflow) {
                    overflow = result < tens || (result == tens && digit > units)
                    if (!overflow) { result = result * 10 - digit }
                }
                advance(byte)
                byte = peek()
            }
        }

        /* Keep scanning the grammar after overflow so syntax errors retain
         * precedence and position; neither digits nor the token are buffered. */
        var nonInteger = false
        if (accept(0x2E)) {
            nonInteger = true
            digits("expected fraction digits")
        }
        byte = peek()
        if (byte == 0x65 || byte == 0x45) {
            nonInteger = true
            advance(byte)
            if (!accept(0x2B)) { accept(0x2D) }
            digits("expected exponent digits")
        }
        if (nonInteger) { fail("non-integer number is not representable") }
        if (overflow) { start.fail("integer out of range") }
        Value.Integer(if (negative) { result } else { -result })
    }

    private func digits(missing: String): Unit {
        var byte = peek()
        if (!isDigit(byte)) { fail(missing) }
        while (isDigit(byte)) {
            advance(byte)
            byte = peek()
        }
    }
}

private func isDigit(byte: Int64): Bool { byte >= 0x30 && byte <= 0x39 }
