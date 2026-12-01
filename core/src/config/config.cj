package oros.config

import oros.serialization.{Map, TypeError, Value}
import std.collection.{ArrayList, HashMap}

/*
 * Configuration is a value with provenance. Every resolved entry remembers the
 * source that supplied it, because "why is this setting 8080" is the question
 * an operator actually asks. There is no implicit environment or file read: a
 * caller supplies sources in the order it wants them consulted.
 */

/* Where a value came from; `index` is the position in the supplied order. */
public struct Origin {
    public let name: String
    public let index: Int64

    public init(name: String, index: Int64) {
        this.name = name
        this.index = index
    }
}

/* One named document. Lower index wins; later sources never override. */
public struct Source {
    public let name: String
    public let value: Value

    public init(name: String, value: Value) {
        this.name = name
        this.value = value
    }
}

/* A resolved entry, its winning origin, and every origin that lost. */
public class Entry {
    public let value: Value
    public let origin: Origin
    public let shadowed: Array<Origin>

    init(value: Value, origin: Origin, shadowed: Array<Origin>) {
        this.value = value
        this.origin = origin
        this.shadowed = shadowed
    }
}

/* Raised for a missing required key or a value that fails a typed read. */
public class ConfigError <: Exception {
    public let key: String

    public init(key: String, message: String) {
        super(message)
        this.key = key
    }
}

/*
 * Flattens every source into dotted keys and resolves first-wins. A record
 * nests with `.`; an array is a leaf, because an array of records would make
 * the dotted path ambiguous.
 */
public class Resolved {
    private let entries = HashMap<String, Entry>()

    public init(sources: Array<Source>) {
        let seen = HashMap<String, ArrayList<(Origin, Value)>>()
        for (i in 0..sources.size) {
            let origin = Origin(sources[i].name, i)
            collect(sources[i].value, "", origin, seen)
        }
        for ((key, found) in seen) {
            /* The first source that mentioned the key wins, with its own value. */
            let shadowed = ArrayList<Origin>()
            for (j in 1..found.size) { shadowed.add(found[j][0]) }
            entries[key] = Entry(found[0][1], found[0][0], shadowed.toArray())
        }
    }

    /*
     * Flattening records the leaf value it actually visited. Re-deriving the
     * value from the key later would lose anything whose path segment itself
     * contains a dot.
     */
    private func collect(value: Value, prefix: String, origin: Origin,
        seen: HashMap<String, ArrayList<(Origin, Value)>>): Unit {
        match (value) {
            case Value.Record(fields) =>
                for (name in fields.keys) {
                    let next = if (prefix.size == 0) { name } else { "${prefix}.${name}" }
                    collect(fields.get(name).getOrThrow(), next, origin, seen)
                }
            case _ =>
                if (prefix.size > 0) { record(prefix, origin, value, seen) }
        }
    }

    private func record(key: String, origin: Origin, value: Value,
        seen: HashMap<String, ArrayList<(Origin, Value)>>): Unit {
        let found = (origin, value)
        match (seen.get(key)) {
            case Some(list) => list.add(found)
            case None =>
                let list = ArrayList<(Origin, Value)>()
                list.add(found)
                seen[key] = list
        }
    }

    public func has(key: String): Bool { entries.contains(key) }

    public func origin(key: String): Option<Origin> {
        match (entries.get(key)) {
            case Some(entry) => Some(entry.origin)
            case None => None
        }
    }

    /* Every origin for a key in resolution order, including losers. */
    public func origins(key: String): Array<Origin> {
        match (entries.get(key)) {
            case Some(entry) =>
                let all = ArrayList<Origin>()
                all.add(entry.origin)
                for (shadow in entry.shadowed) { all.add(shadow) }
                all.toArray()
            case None => Array<Origin>()
        }
    }

    public func keys(): Array<String> {
        let out = ArrayList<String>()
        for ((key, _) in entries) { out.add(key) }
        let items = out.toArray()
        /* Insertion sort: this package has no algorithm dependency by design. */
        for (i in 1..items.size) {
            var j = i
            while (j > 0 && compare(items[j - 1], items[j]) > 0) {
                let held = items[j]
                items[j] = items[j - 1]
                items[j - 1] = held
                j--
            }
        }
        items
    }

    public func require(key: String): Value {
        match (entries.get(key)) {
            case Some(entry) => entry.value
            case None => throw ConfigError(key, "missing configuration key ${key}")
        }
    }

    public func text(key: String): Option<String> {
        match (entries.get(key)) {
            case Some(entry) =>
                try { Some(entry.value.asText()) } catch (_: TypeError) {
                    throw ConfigError(key, "configuration key ${key} is not text")
                }
            case None => None
        }
    }

    public func integer(key: String): Option<Int64> {
        match (entries.get(key)) {
            case Some(entry) =>
                try { Some(entry.value.asInteger()) } catch (_: TypeError) {
                    throw ConfigError(key, "configuration key ${key} is not an integer")
                }
            case None => None
        }
    }

    public func boolean(key: String): Option<Bool> {
        match (entries.get(key)) {
            case Some(entry) =>
                try { Some(entry.value.asBoolean()) } catch (_: TypeError) {
                    throw ConfigError(key, "configuration key ${key} is not a boolean")
                }
            case None => None
        }
    }

    public func textOr(key: String, fallback: String): String {
        match (text(key)) {
            case Some(value) => value
            case None => fallback
        }
    }

    public func integerOr(key: String, fallback: Int64): Int64 {
        match (integer(key)) {
            case Some(value) => value
            case None => fallback
        }
    }
}

func compare(left: String, right: String): Int64 {
    match (left.compare(right)) {
        case Ordering.LT => -1
        case Ordering.GT => 1
        case Ordering.EQ => 0
    }
}

/* Convenience: resolve an explicit order of named sources. */
public func resolve(sources: Array<Source>): Resolved { Resolved(sources) }

/* Builds one source from an ordered record, for tests and embedded defaults. */
public func source(name: String, pairs: Array<(String, Value)>): Source {
    let map = Map()
    for ((key, value) in pairs) { map.put(key, value) }
    Source(name, Value.Record(map))
}
