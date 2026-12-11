package oros.config

import oros.serialization.{LimitError, Limits, Map, TypeError, Value, ValueContainer}
import std.collection.{ArrayList, HashMap, HashSet}
import std.math.numeric.{BigInt, Decimal}
import std.sort.sort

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

/* Raised for a cyclic record, an ambiguous or missing key, or a bad typed read. */
public class ConfigError <: Exception {
    public let key: String
    public let origin: Option<Origin>
    public let conversionError: Option<Exception>

    public init(key: String, message: String) {
        super(message)
        this.key = key
        this.origin = None
        this.conversionError = None
    }

    init(key: String, origin: Origin, error: Exception) {
        super("configuration key ${key} from ${origin.name}: ${error.message}", error)
        this.key = key
        this.origin = Some(origin)
        this.conversionError = Some(error)
    }
}

private struct ConfigFrame {
    ConfigFrame(let fields: Map, let segment: String, var next: Int64) {}
}

/* Keep only the winning value. A later source contributes provenance. */
private class Resolution {
    private let value: Value
    private let origin: Origin
    private var shadowed: Option<ArrayList<Origin>> = None

    init(value: Value, origin: Origin) {
        this.value = value
        this.origin = origin
    }

    func addOrigin(key: String, next: Origin): Unit {
        let previous = shadowed
        let latest = if (let Some(list) <- previous) { list[list.size - 1] } else { origin }
        if (latest.index == next.index) {
            throw ConfigError(key, "ambiguous configuration key ${key} in source ${next.name}")
        }
        if (let Some(list) <- previous) {
            list.add(next)
        } else {
            let list = ArrayList<Origin>()
            list.add(next)
            shadowed = Some(list)
        }
    }

    func finish(): Entry {
        let losers = if (let Some(list) <- shadowed) { list.toArray() } else { Array<Origin>() }
        Entry(value, origin, losers)
    }
}

/*
 * Flattens every source into dotted keys and resolves first-wins. A record
 * nests with `.`; arrays are leaves. Distinct leaf paths in the same source
 * must not flatten to the same key. Across sources, the key identifies the
 * setting whose precedence follows the supplied order. Records on an active
 * path cannot refer back to themselves.
 */
public class Resolved {
    private let entries = HashMap<String, Entry>()

    public init(sources: Array<Source>) {
        let seen = HashMap<String, Resolution>()
        for (i in 0..sources.size) {
            let origin = Origin(sources[i].name, i)
            if (let Value.Record(root) <- sources[i].value) { collect(root, origin, seen) }
        }
        for ((key, found) in seen) { entries[key] = found.finish() }
    }

    /* Preserve each segment and the exact leaf value, including quoted dots
     * and empty names. Reaching a shared record via a new path is valid. */
    private func collect(root: Map, origin: Origin, seen: HashMap<String, Resolution>): Unit {
        if (root.size == 0) { return }
        let path = ArrayList<ConfigFrame>()
        let active = HashSet<ValueContainer>()
        path.add(ConfigFrame(root, "", 0))
        active.add(root)
        while (!path.isEmpty()) {
            let top = path.size - 1
            var frame = path[top]
            if (frame.next == frame.fields.size) {
                path.remove(at: top)
                active.remove(frame.fields)
                continue
            }
            let name = frame.fields.keyAt(frame.next)
            frame.next++
            path[top] = frame
            let value = frame.fields.get(name).getOrThrow()
            if (let Value.Record(nested) <- value) {
                if (nested.size == 0) { continue }
                if (!active.add(nested)) {
                    let key = flattenKey(path, name)
                    throw ConfigError(key, "cyclic configuration record at ${key} in source ${origin.name}")
                }
                path.add(ConfigFrame(nested, name, 0))
            } else {
                let key = flattenKey(path, name)
                if (let Some(found) <- seen.get(key)) {
                    found.addOrigin(key, origin)
                } else {
                    seen[key] = Resolution(value, origin)
                }
            }
        }
    }

    private func flattenKey(path: ArrayList<ConfigFrame>, name: String): String {
        if (path.size == 1) { return name }
        let key = StringBuilder()
        for (i in 1..path.size) {
            key.append(path[i].segment)
            key.append(".")
        }
        key.append(name)
        key.toString()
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
        let items = entries.keys().toArray()
        sort(items)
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
                try { Some(entry.value.asInteger()) } catch (error: TypeError) {
                    throw ConfigError(key, entry.origin, error)
                }
            case None => None
        }
    }

    public func bigInteger(key: String, limits!: Limits = Limits()): Option<BigInt> {
        numberField(key, { value => value.toBigIntExact(limits: limits) })
    }

    public func decimal(key: String, limits!: Limits = Limits()): Option<Decimal> {
        numberField(key, { value => value.toDecimalExact(limits: limits) })
    }

    private func numberField<T>(key: String, convert: (Value) -> T): Option<T> {
        match (entries.get(key)) {
            case None => None
            case Some(entry) =>
                try { Some(convert(entry.value)) }
                catch (error: TypeError) { throw ConfigError(key, entry.origin, error) }
                catch (error: OverflowException) { throw ConfigError(key, entry.origin, error) }
                catch (error: LimitError) { throw ConfigError(key, entry.origin, error) }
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

/* Convenience: resolve an explicit order of named sources. */
public func resolve(sources: Array<Source>): Resolved { Resolved(sources) }

/* Builds one source from an ordered record, for tests and embedded defaults. */
public func source(name: String, pairs: Array<(String, Value)>): Source {
    let map = Map()
    for ((key, value) in pairs) { map.put(key, value) }
    Source(name, Value.Record(map))
}
