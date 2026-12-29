package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class BmModToken<K, V> where K <: Hashable & Equatable<K>, V <: Hashable & Equatable<V> {
    var owner: ?BiMap<K, V>

    init(owner: BiMap<K, V>) {
        this.owner = Some(owner)
    }
}

private class BiMapIterator<K, V> <: Iterator<(K, V)> where K <: Hashable & Equatable<K>, V <: Hashable & Equatable<V> {
    private var token: ?BmModToken<K, V>
    private let specialized: ?Iterator<(K, V)>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(source: (Option<BmModToken<K, V>>, Option<Iterator<(K, V)>>)) {
        token = source[0]
        specialized = source[1]
    }

    @Frozen
    public func next(): Option<(K, V)> {
        if (let Some(it) <- specialized) { return it.next() }
        if (done) { return None }
        if (let Some(active) <- token && let Some(owner) <- active.owner) {
            if (owner.accessState < 0) {
                throw IllegalStateException("Cannot advance iterator during an active modification")
            }
            if (let GenericKeys(rows) <- owner.storage && cursor < rows[0].size) {
                let i = cursor
                if (let Some(key) <- rows[0].keys[i] && let Some(value) <- rows[1].keys[i]) {
                    cursor++
                    return Some((key, value))
                }
                throw IllegalStateException("Missing BiMap row")
            }
            finish(exhausted: true)
        } else {
            finish(exhausted: false)
        }
        None
    }

    private func finish(exhausted!: Bool): Unit {
        token = None
        done = exhausted
        if (!done) { throw ConcurrentModificationException("BiMap was modified during iteration") }
    }
}

private class BindingRows<K, V> <: Iterator<(String, String)>
    where K <: Hashable & Equatable<K>, V <: Hashable & Equatable<V> {
    private var token: ?BmModToken<K, V>
    private var row: Int64 = 0

    init(token: BmModToken<K, V>) { this.token = Some(token) }

    public func next(): Option<(String, String)> {
        if (let Some(active) <- token) {
            if (let Some(owner) <- active.owner) {
                let table = owner.stringTable()
                if (row == table.forward.size) {
                    token = None
                    return None
                }
                let pair = (table.forward.keys[row], table.reverse.keys[row])
                row++
                return Some(pair)
            }
            throw ConcurrentModificationException("BiMap was modified during iteration")
        }
        None
    }
}

/**
 * Bounded strict bijection between unique keys `K` and unique values `V`.
 * Rejects value conflicts instead of evicting existing bindings. Iteration order is unspecified.
 */
public class BiMap<K, V> <: Iterable<(K, V)>
    where K <: Hashable & Equatable<K>, V <: Hashable & Equatable<V> {
    private let limit: Int64
    internal var storage: KeyStorage<Int64BiMap, StringBindings, (KeyRows<K>, KeyRows<V>)>

    @Frozen
    private prop forward: KeyRows<K> {
        get() { storage.general[0] }
    }

    @Frozen
    private prop reverse: KeyRows<V> {
        get() { storage.general[1] }
    }

    // 0 = idle, > 0 = active read-only lookup depth, -1 = active mutation callback window.
    internal var accessState: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<BmModToken<K, V>> = None

    /// Create an empty bijection bounded to `maxSize` pairs without preallocation.
    /// Negative `maxSize` throws `IllegalArgumentException`.
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("BiMap maxSize must not be negative")
        }
        this.limit = maxSize
        storage = if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            IntegerKeys(Int64BiMap(maxSize))
        } else if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            StringKeys(StringBindings(maxSize))
        } else {
            GenericKeys((KeyRows<K>(limit), KeyRows<V>(limit)))
        }
    }

    /// Number of stored `(key, value)` pairs in O(1).
    @Frozen
    public prop size: Int64 {
        get() {
            match (storage) {
                case IntegerKeys(table) => table.size
                case StringKeys(table) => table.forward.size
                case GenericKeys(pair) => pair[0].size
            }
        }
    }

    /// Configured pair upper bound in O(1).
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Whether the bijection holds zero pairs in O(1).
    public prop isEmpty: Bool {
        get() { size == 0 }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /// Return whether `key` is bound.
    public func containsKey(key: K): Bool {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.containsKey(storageValue<K, Int64>(key))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return table.forward.find(storageValue<K, String>(key)) >= 0
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read BiMap during an active modification") }
        if (forward.size == 0) {
            return false
        }
        accessState++
        try {
            return forward.find(key, key.hashCode()) >= 0
        } finally {
            accessState--
        }
    }

    /// Return whether `value` is bound.
    public func containsValue(value: V): Bool {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.containsValue(storageValue<V, Int64>(value))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return table.reverse.find(storageValue<V, String>(value)) >= 0
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read BiMap during an active modification") }
        if (forward.size == 0) {
            return false
        }
        accessState++
        try {
            return reverse.find(value, value.hashCode()) >= 0
        } finally {
            accessState--
        }
    }

    /// Return the value bound to `key`, or `None`.
    @Frozen
    public func get(key: K): Option<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<V>>(table.get(storageValue<K, Int64>(key)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return storageValue<Option<String>, Option<V>>(table.get(storageValue<K, String>(key)))
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read BiMap during an active modification") }
        if (forward.size == 0) {
            return None
        }
        accessState++
        try {
            let row = forward.find(key, key.hashCode())
            return if (row < 0) { None } else { reverse.keys[row] }
        } finally {
            accessState--
        }
    }

    /// Return the key bound to `value`, or `None`.
    @Frozen
    public func getKey(value: V): Option<K> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<K>>(table.getKey(storageValue<V, Int64>(value)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return storageValue<Option<String>, Option<K>>(table.getKey(storageValue<V, String>(value)))
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read BiMap during an active modification") }
        if (forward.size == 0) {
            return None
        }
        accessState++
        try {
            let row = reverse.find(value, value.hashCode())
            return if (row < 0) { None } else { forward.keys[row] }
        } finally {
            accessState--
        }
    }

    /// Bind `key` to `value`, returning the previous value when `key` was already present.
    /// Throws `IllegalStateException` if `value` is bound to another key or if inserting at `maxSize`.
    @Frozen
    public func put(key: K, value: V): Option<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            let old = table.put(storageValue<K, Int64>(key), storageValue<V, Int64>(value))
            return storageValue<Option<Int64>, Option<V>>(old)
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let text = storageValue<V, String>(value)
            let old = table.put(storageValue<K, String>(key), text)
            if (activeToken.isSome() && old != Some(text)) { invalidateIterators() }
            return storageValue<Option<String>, Option<V>>(old)
        }
        if (accessState != 0) { throw IllegalStateException("Cannot mutate BiMap during an active operation") }
        if (limit == 0) {
            throw IllegalStateException("BiMap has maxSize 0")
        }
        accessState = -1
        try {
            let keys = forward
            let values = reverse
            let kh = key.hashCode()
            let row = keys.find(key, kh)
            if (row < 0 && keys.size == limit) { throw IllegalStateException("BiMap has reached maxSize") }
            let vh = value.hashCode()
            let bound = values.find(value, vh)
            if (bound >= 0) {
                if (bound != row) { throw IllegalStateException("BiMap value is already bound to another key") }
                return values.keys[bound]
            }
            if (row >= 0) {
                let old = values.keys[row]
                values.replace(row, value, vh)
                invalidateIterators()
                return old
            }
            // Hash and compare both sides before reserving. Neither installation
            // allocates or calls user code, even if a prior attempt grew only one side.
            let forwardSlot = keys.insertionSlot(kh, row)
            let reverseSlot = values.insertionSlot(vh, bound)
            keys.append(key, kh, forwardSlot)
            values.append(value, vh, reverseSlot)
            invalidateIterators()
            return None
        } finally {
            accessState = 0
        }
    }

    /// Remove the binding for `key`, returning its value if present.
    @Frozen
    public func removeKey(key: K): Option<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<V>>(table.removeKey(storageValue<K, Int64>(key)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let row = table.forward.find(storageValue<K, String>(key))
            if (row < 0) { return None }
            let old = storageValue<String, V>(table.reverse.keys[row])
            table.remove(row)
            invalidateIterators()
            return Some(old)
        }
        if (accessState != 0) { throw IllegalStateException("Cannot mutate BiMap during an active operation") }
        if (forward.size == 0) {
            return None
        }
        accessState = -1
        try {
            let row = forward.find(key, key.hashCode())
            if (row < 0) { return None }
            let old = reverse.keys[row]
            removeRow(row)
            return old
        } finally {
            accessState = 0
        }
    }

    /// Remove the binding for `value`, returning its key if present.
    @Frozen
    public func removeValue(value: V): Option<K> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<K>>(table.removeValue(storageValue<V, Int64>(value)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let row = table.reverse.find(storageValue<V, String>(value))
            if (row < 0) { return None }
            let old = storageValue<String, K>(table.forward.keys[row])
            table.remove(row)
            invalidateIterators()
            return Some(old)
        }
        if (accessState != 0) { throw IllegalStateException("Cannot mutate BiMap during an active operation") }
        if (forward.size == 0) {
            return None
        }
        accessState = -1
        try {
            let row = reverse.find(value, value.hashCode())
            if (row < 0) { return None }
            let old = forward.keys[row]
            removeRow(row)
            return old
        } finally {
            accessState = 0
        }
    }

    /// Remove all bindings after preparing both replacement indexes.
    @Frozen
    public func clear(): Unit {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.clear()
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            if (table.forward.size != 0) {
                storage = StringKeys(StringBindings(limit))
                invalidateIterators()
            }
            return
        }
        if (accessState != 0) { throw IllegalStateException("Cannot clear BiMap during an active operation") }
        if (forward.size == 0) {
            return
        }
        let freshForward = KeyRows<K>(limit)
        let freshReverse = KeyRows<V>(limit)
        storage = GenericKeys((freshForward, freshReverse))
        invalidateIterators()
    }

    /// Return an independent snapshot of `(key, value)` pairs in unspecified order.
    public func toArray(): Array<(K, V)> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<(Int64, Int64)>, Array<(K, V)>>(table.toArray())
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let pairs = Array<(String, String)>(table.forward.size, { i => (table.forward.keys[i], table.reverse.keys[i]) })
            return storageValue<Array<(String, String)>, Array<(K, V)>>(pairs)
        }
        if (accessState < 0) { throw IllegalStateException("Cannot snapshot BiMap during an active modification") }
        if (forward.size == 0) {
            return Array<(K, V)>()
        }
        let keys = forward
        let values = reverse
        Array<(K, V)>(keys.size, { i => (keys.at(i), values.at(i)) })
    }

    /// Borrow a fast-fail iterator over `(key, value)` pairs in unspecified order.
    @Frozen
    public func iterator(): Iterator<(K, V)> {
        BiMapIterator<K, V>(iterationSource())
    }

    private func iterationSource(): (Option<BmModToken<K, V>>, Option<Iterator<(K, V)>>) {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return (None, Some(storageValue<Iterator<(Int64, Int64)>, Iterator<(K, V)>>(table.iteratorFor(Some(this)))))
        }
        if (accessState < 0) { throw IllegalStateException("Cannot iterate BiMap during an active modification") }
        let existing: Option<BmModToken<K, V>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = BmModToken<K, V>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                created
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let rows = BindingRows<K, V>(token)
            return (None, Some(storageValue<Iterator<(String, String)>, Iterator<(K, V)>>(rows)))
        }
        (Some(token), None)
    }

    internal func stringTable(): StringBindings {
        match (storage) {
            case StringKeys(table) => table
            case _ => throw IllegalStateException("Expected string bindings")
        }
    }

    @Frozen
    private func removeRow(row: Int64): Unit {
        forward.remove(row)
        reverse.remove(row)
        invalidateIterators()
    }

    @Frozen
    private func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.owner = None
            }
            activeToken = None
        }
    }
}
