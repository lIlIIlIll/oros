package oros.toml

import oros.serialization.{LimitError, Limits, Map, TypeError, Value}
import std.collection.ArrayList

/**
 * 输入值无法用受支持的 TOML 子集表示时报告的异常。
 */
public class TomlRenderError <: Exception {
    /**
     * 记录无法渲染的原因。
     *
     * @param message 描述不受支持的值或结构的文本。
     */
    public init(message: String) { super(message) }
}

/**
 * 将记录树渲染成一份 TOML 文档，先写本表赋值再写子表。支持文本、布尔、可精确表示为 Int64 的数、嵌套数组和子表。
 *
 * @param value 以记录为根的值，不允许空值、环或数组中的表。
 * @param limits 深度、条目数和单个解码后键或字符串的 UTF-8 字节限制，默认 Limits()，根深度为零。
 * @param maxOutputBytes 含表头、引号和分隔符的输出字节上限，默认 16 MiB。
 * @return 完整的 TOML 文本，失败不返回部分文档。
 * @throws IllegalArgumentException 输出上限为负或超过 UInt32.Max。
 * @throws TomlRenderError 根不是记录、存在循环表引用或含无法表示的值。
 * @throws LimitError 嵌套深度、条目数、单项文本或完整输出超限。
 */
public func render(value: Value, limits!: Limits = Limits(), maxOutputBytes!: Int64 = 16 << 20): String {
    if (maxOutputBytes < 0 || maxOutputBytes > Int64(UInt32.Max)) {
        throw IllegalArgumentException("TOML output limit must fit in a String")
    }
    match (value) {
        case Value.Record(fields) => Writer(limits, maxOutputBytes).document(fields)
        case _ => throw TomlRenderError("a TOML document must be a record")
    }
}

private class TableFrame {
    let fields: Map
    let names: Array<String>
    var next: Int64 = 0

    init(fields: Map, names: Array<String>) {
        this.fields = fields
        this.names = names
    }
}

private class ArrayFrame {
    let items: Array<Value>
    var next: Int64 = 0

    init(items: Array<Value>) { this.items = items }
}

private class Writer {
    private let limits: Limits
    private let maxOutputBytes: Int64
    private let builder = StringBuilder()
    private var bytes: Int64 = 0
    private var items: Int64 = 0

    init(limits: Limits, maxOutputBytes: Int64) {
        this.limits = limits
        this.maxOutputBytes = maxOutputBytes
    }

    func document(root: Map): String {
        let path = ArrayList<String>()
        let frames = ArrayList<TableFrame>()
        frames.add(beginTable(root, 0))
        while (!frames.isEmpty()) {
            let frame = frames[frames.size - 1]
            if (frame.next == frame.names.size) {
                frames.remove(at: frames.size - 1)
                if (!path.isEmpty()) { path.remove(at: path.size - 1) }
                continue
            }
            let key = frame.names[frame.next]
            frame.next++
            if (let Value.Record(fields) <- frame.fields.get(key).getOrThrow()) {
                requireDepth(path.size)
                for (ancestor in frames) {
                    if (refEq(ancestor.fields, fields)) { throw TomlRenderError("cyclic TOML table") }
                }
                path.add(key)
                append("[")
                for (index in 0..path.size) {
                    if (index > 0) { append(".") }
                    quoted(path[index])
                }
                append("]\n")
                frames.add(beginTable(fields, path.size))
            }
        }
        builder.toString()
    }

    /* A header changes the active table, so write every direct assignment first. */
    private func beginTable(fields: Map, depth: Int64): TableFrame {
        count(fields.size)
        let names = fields.keys
        for (key in names) {
            let value = fields.get(key).getOrThrow()
            match (value) {
                case Value.Record(_) => ()
                case _ =>
                    quoted(key)
                    append(" = ")
                    if (let Value.ArrayValue(elements) <- value) { array(elements.items, depth) }
                    else { atom(value) }
                    append("\n")
            }
        }
        TableFrame(fields, names)
    }

    private func array(values: Array<Value>, enclosingDepth: Int64): Unit {
        let frames = ArrayList<ArrayFrame>()
        beginArray(frames, values, enclosingDepth)
        while (!frames.isEmpty()) {
            let frame = frames[frames.size - 1]
            if (frame.next == frame.items.size) {
                append("]")
                frames.remove(at: frames.size - 1)
                continue
            }
            if (frame.next > 0) { append(", ") }
            let value = frame.items[frame.next]
            frame.next++
            if (let Value.ArrayValue(nested) <- value) { beginArray(frames, nested.items, enclosingDepth) }
            else { atom(value) }
        }
    }

    private func beginArray(frames: ArrayList<ArrayFrame>, values: Array<Value>, enclosingDepth: Int64): Unit {
        /* A leaf starts at an already verified table depth; avoid adding depths before the check. */
        if (frames.size >= limits.maxDepth - enclosingDepth) {
            throw LimitError("depth", "TOML array nesting exceeds ${limits.maxDepth}")
        }
        count(values.size)
        append("[")
        frames.add(ArrayFrame(values))
    }

    private func atom(value: Value): Unit {
        match (value) {
            case Value.Text(text) => quoted(text)
            case Value.Integer(number) => append(number.toString())
            case Value.Number(number) =>
                let integer = try { number.toInt64Exact() }
                    catch (_: TypeError) { throw TomlRenderError("TOML profile does not represent fractional values") }
                    catch (_: OverflowException) { throw TomlRenderError("TOML integer exceeds Int64") }
                append(integer.toString())
            case Value.Boolean(flag) => append(if (flag) { "true" } else { "false" })
            case Value.Record(_) => throw TomlRenderError("tables are not supported inside TOML arrays")
            case _ => throw TomlRenderError("TOML does not represent null")
        }
    }

    private func quoted(text: String): Unit {
        if (text.size > limits.maxTextBytes) { throw LimitError("text", "TOML text exceeds ${limits.maxTextBytes} bytes") }
        append("\"")
        var start: Int64 = 0
        for (index in 0..text.size) {
            let byte = text[index]
            if (byte >= 0x20 && byte != 0x22 && byte != 0x5C && byte != 0x7F) { continue }
            if (index > start) { append(text[start..index]) }
            match (byte) {
                case 0x22 => append("\\\"")
                case 0x5C => append("\\\\")
                case 0x09 => append("\\t")
                case 0x0A => append("\\n")
                case 0x0D => append("\\r")
                case 0x08 => append("\\b")
                case 0x0C => append("\\f")
                case _ =>
                    let hex = "0123456789ABCDEF"
                    let upper = Int64(byte >> 4)
                    let lower = Int64(byte & 0x0F)
                    append("\\u00")
                    append(hex[upper..upper + 1])
                    append(hex[lower..lower + 1])
            }
            start = index + 1
        }
        if (start < text.size) { append(text[start..text.size]) }
        append("\"")
    }

    private func requireDepth(depth: Int64): Unit {
        if (depth >= limits.maxDepth) { throw LimitError("depth", "TOML table nesting exceeds ${limits.maxDepth}") }
    }

    private func count(amount: Int64): Unit {
        if (amount > limits.maxItems - items) { throw LimitError("items", "TOML document exceeds ${limits.maxItems} items") }
        items += amount
    }

    private func append(text: String): Unit {
        if (text.size > maxOutputBytes - bytes) {
            throw LimitError("output", "TOML output exceeds ${maxOutputBytes} bytes")
        }
        builder.append(text)
        bytes += text.size
    }
}
