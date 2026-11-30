package oros.serialization

import std.collection.{ArrayList, HashMap}

/*
 * A format-independent value tree. `json`, `toml` and `csv` all decode into it,
 * so a config layer has one shape to walk and never re-implements a parser's
 * node types. Numbers keep their original text: a float round trip must not
 * silently change `1.10` into `1.1`.
 */
public enum Value {
    | Null
    | Boolean(Bool)
    | Integer(Int64)
    | Text(String)
    | ArrayValue(Array<Value>)
    | Record(Map)

    public prop isNull: Bool {
        get() {
            match (this) {
                case Null => true
                case _ => false
            }
        }
    }

    /* Strict accessors: a type mismatch is a caller bug, not a default. */
    public func asBoolean(): Bool {
        match (this) {
            case Boolean(value) => value
            case _ => throw TypeError("expected a boolean")
        }
    }

    public func asInteger(): Int64 {
        match (this) {
            case Integer(value) => value
            case _ => throw TypeError("expected an integer")
        }
    }

    public func asText(): String {
        match (this) {
            case Text(value) => value
            case _ => throw TypeError("expected text")
        }
    }

    public func asArray(): Array<Value> {
        match (this) {
            case ArrayValue(items) => items
            case _ => throw TypeError("expected an array")
        }
    }

    public func asObject(): Map {
        match (this) {
            case Record(fields) => fields
            case _ => throw TypeError("expected an object")
        }
    }
}

/*
 * An insertion-ordered object. Order is preserved because a renderer that sorts
 * arbitrarily makes two equal documents compare unequal.
 */
public class Map {
    private let names = ArrayList<String>()
    private let values = HashMap<String, Value>()

    public init() {}

    public prop size: Int64 { get() { names.size } }

    public prop keys: Array<String> { get() { names.toArray() } }

    public func get(name: String): Option<Value> { values.get(name) }

    public func contains(name: String): Bool { values.contains(name) }

    /* Replacing keeps the original position, so edits do not reorder output. */
    public func put(name: String, value: Value): Unit {
        if (!values.contains(name)) { names.add(name) }
        values[name] = value
    }

    public func remove(name: String): Unit {
        if (!values.contains(name)) { return }
        values.remove(name)
        var index: Int64 = 0
        while (index < names.size) {
            if (names[index] == name) {
                names.remove(at: index)
                break
            }
            index++
        }
    }
}

/* A value of the wrong type for the requested accessor. */
public class TypeError <: Exception {
    public init(message: String) { super(message) }
}

/*
 * Resource limits for decoding. A parser that grows without bound on hostile
 * input is not a parser, it is an outage.
 */
public struct Limits {
    public let maxDepth: Int64
    public let maxItems: Int64
    public let maxTextBytes: Int64

    public init(maxDepth!: Int64 = 64, maxItems!: Int64 = 100000, maxTextBytes!: Int64 = 1 << 20) {
        if (maxDepth <= 0 || maxItems <= 0 || maxTextBytes <= 0) {
            throw IllegalArgumentException("limits must be positive")
        }
        this.maxDepth = maxDepth
        this.maxItems = maxItems
        this.maxTextBytes = maxTextBytes
    }
}

/* Raised when a document exceeds a declared limit. */
public class LimitError <: Exception {
    public let limit: String

    public init(limit: String, message: String) {
        super(message)
        this.limit = limit
    }
}

/*
 * A decoder produces a `Value` or a structured error carrying the byte offset.
 * Implementations keep their own syntax; this only fixes the output shape.
 */
public interface Decoder {
    func decode(): Value
}

/* A renderer turns a `Value` into text; indentation and ordering are its own. */
public interface Encoder {
    func encode(value: Value): String
}

/* Convenience walkers shared by every format layer. */
public func recordOf(pairs: Array<(String, Value)>): Value {
    let map = Map()
    for ((name, value) in pairs) { map.put(name, value) }
    Record(map)
}

public func textOf(value: String): Value { Text(value) }

public func integerOf(value: Int64): Value { Integer(value) }

public func arrayOf(items: Array<Value>): Value { ArrayValue(items) }
