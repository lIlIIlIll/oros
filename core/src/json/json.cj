package oros.json

import oros.io.{Reader, Writer}
import oros.serialization.{Limits, StreamDecoder, StreamEncoder, Value}

/* A container refers back to a container on the same traversal path. */
public class JsonShapeError <: Exception {
    public init(message: String) { super(message) }
}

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
    Parser(StringInput(text), limits).document()
}

/* Reads one complete UTF-8 document through EOF. The caller owns the source.
 * On failure the source may have advanced past the logical JSON byte offset.
 * Reader exceptions propagate unchanged, including their per-call progress. */
public func parseFrom(from: Reader, limits!: Limits = Limits()): Value {
    Parser(StreamInput(from), limits).document()
}

/* Compact or indented rendering, with object insertion order preserved. */
public func render(value: Value, indent!: Int64 = 0): String {
    render(value, limits: Limits(), indent: indent)
}

public func render(value: Value, limits!: Limits, indent!: Int64 = 0): String {
    requireIndent(indent)
    visitTree(value, RenderCheck(limits))
    let output = StringOutput()
    visitTree(value, Renderer(output, indent))
    output.result()
}

/* Writes UTF-8 incrementally without closing or flushing the caller's writer.
 * Keep the value tree unchanged until return. On failure a prefix may already
 * be accepted; exceptions from the writer propagate unchanged. */
public func renderTo(value: Value, to!: Writer, indent!: Int64 = 0): Unit {
    renderTo(value, to: to, limits: Limits(), indent: indent)
}

public func renderTo(value: Value, to!: Writer, limits!: Limits, indent!: Int64 = 0): Unit {
    requireIndent(indent)
    visitTree(value, RenderCheck(limits))
    let output = StreamOutput(to)
    visitTree(value, Renderer(output, indent))
    output.finish()
}

/* JSON's integer profile bound to the format-independent stream protocols. */
public class JsonFormat <: StreamDecoder & StreamEncoder {
    private let limits: Limits
    private let indent: Int64

    public init(limits!: Limits = Limits(), indent!: Int64 = 0) {
        requireIndent(indent)
        this.limits = limits
        this.indent = indent
    }

    public func decode(from: Reader): Value { parseFrom(from, limits: limits) }
    public func encode(value: Value, to!: Writer): Unit { renderTo(value, to: to, limits: limits, indent: indent) }
}

private func requireIndent(indent: Int64): Unit {
    if (indent < 0) { throw IllegalArgumentException("negative indent") }
}
