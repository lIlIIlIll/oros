package oros.json

import oros.bytes.ByteView
import oros.io.{IOException, IOErrorKind, Writer}
import oros.serialization.Value

private const RenderChunk: Int64 = 4096
private const Spaces: String = "                                                                "
private const HexDigits: String = "0123456789abcdef"

interface JsonOutput {
    /* The renderer splits spans only at UTF-8 boundaries. */
    func put(text: String, start: Int64, count: Int64): Unit
}

class StringOutput <: JsonOutput {
    private let builder = StringBuilder()

    public func put(text: String, start: Int64, count: Int64): Unit {
        builder.append(if (count == text.size) { text } else { text[start..start + count] })
    }

    func result(): String { builder.toString() }
}

class StreamOutput <: JsonOutput {
    private let target: Writer
    private let buffer = Array<Byte>(RenderChunk, repeat: 0)
    private var used: Int64 = 0
    private var accepted: Int64 = 0

    init(target: Writer) { this.target = target }

    public func put(text: String, start: Int64, count: Int64): Unit {
        let bytes = ByteView(text).slice(start, count)
        var next: Int64 = 0
        while (next < count) {
            let remaining = count - next
            if (used == 0 && remaining >= buffer.size) {
                /* Large spans can borrow the original String's bytes. */
                writeBlock(bytes.slice(next, buffer.size))
                next += buffer.size
            } else {
                let room = buffer.size - used
                let step = if (remaining < room) { remaining } else { room }
                bytes.slice(next, step).copyTo(buffer, destinationOffset: used)
                next += step
                used += step
                if (used == buffer.size) { finish() }
            }
        }
    }

    func finish(): Unit {
        if (used == 0) { return }
        writeBlock(ByteView(buffer).slice(0, used))
        used = 0
    }

    private func writeBlock(bytes: ByteView): Unit {
        var next: Int64 = 0
        while (next < bytes.size) {
            let pending = bytes.size - next
            /* A child's failure (and its per-call transfer count) is not ours
             * to wrap or retry. Only zero progress needs a new exception. */
            let count = target.write(bytes.slice(next, pending))
            if (count < 0 || count > pending) { throw IllegalStateException("Writer returned an invalid byte count") }
            if (count == 0) {
                throw IOException(IOErrorKind.WriteZero, "Target accepted no bytes", transferred: accepted)
            }
            next += count
            accepted += count
        }
    }
}

class Renderer <: JsonTreeVisitor {
    private let output: JsonOutput
    private let indent: Int64

    init(output: JsonOutput, indent: Int64) {
        this.output = output
        this.indent = indent
    }

    public func enter(node: JsonContainer, _: Int64): Unit {
        match (node) {
            case JsonContainer.Record(_) => put("{")
            case JsonContainer.Sequence(_) => put("[")
        }
    }

    public func member(name: Option<String>, index: Int64, depth: Int64): Unit {
        if (index > 0) { put(",") }
        newline(depth)
        if (let Some(key) <- name) {
            quoted(key)
            put(if (indent > 0) { ": " } else { ":" })
        }
    }

    public func scalar(value: Value): Unit {
        match (value) {
            case Value.Null => put("null")
            case Value.Boolean(flag) => put(if (flag) { "true" } else { "false" })
            case Value.Integer(number) => put(number.toString())
            case Value.Text(text) => quoted(text)
            case _ => throw IllegalStateException("JSON container passed to the scalar renderer")
        }
    }

    public func leave(node: JsonContainer, depth: Int64, count: Int64): Unit {
        if (count > 0) { newline(depth) }
        match (node) {
            case JsonContainer.Record(_) => put("}")
            case JsonContainer.Sequence(_) => put("]")
        }
    }

    private func put(text: String): Unit { output.put(text, 0, text.size) }

    private func newline(depth: Int64): Unit {
        if (indent == 0) { return }
        put("\n")
        /* Count columns without overflowing at indent * depth. */
        for (_ in 0..depth) {
            var remaining = indent
            while (remaining > 0) {
                let count = if (remaining < Spaces.size) { remaining } else { Spaces.size }
                output.put(Spaces, 0, count)
                remaining -= count
            }
        }
    }

    private func quoted(text: String): Unit {
        put("\"")
        var start: Int64 = 0
        for (i in 0..text.size) {
            let byte = text[i]
            if (byte >= 0x20 && byte != 0x22 && byte != 0x5C) {
                /* Send a long literal run before inspecting the whole string;
                 * wait for a rune boundary for the in-memory String sink. */
                if (i - start >= RenderChunk && (byte & 0xC0) != 0x80) {
                    output.put(text, start, i - start)
                    start = i
                }
                continue
            }
            if (i > start) { output.put(text, start, i - start) }
            match (byte) {
                case 0x22 => put("\\\"")
                case 0x5C => put("\\\\")
                case 0x0A => put("\\n")
                case 0x0D => put("\\r")
                case 0x09 => put("\\t")
                case _ =>
                    put("\\u00")
                    output.put(HexDigits, Int64(byte >> 4), 1)
                    output.put(HexDigits, Int64(byte & 0x0F), 1)
            }
            start = i + 1
        }
        if (text.size > start) { output.put(text, start, text.size - start) }
        put("\"")
    }
}
