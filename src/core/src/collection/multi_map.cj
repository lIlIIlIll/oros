package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}

private class MmModToken<K, V> where K <: Hashable & Equatable<K> {
    var owner: ?MultiMap<K, V>

    init(owner: MultiMap<K, V>) {
        this.owner = Some(owner)
    }
}

private class MultiMapIterator<K, V> <: Iterator<(K, V)> where K <: Hashable & Equatable<K> {
    private var token: ?MmModToken<K, V>
    private var keyIndex: Int64
    private var valueIndex: Int64 = 0
    private var done: Bool = false

    init(token: MmModToken<K, V>, start: Int64) {
        this.token = Some(token)
        keyIndex = start
    }

    public func next(): Option<(K, V)> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(map) => map
                case None =>
                    token = None
                    throw ConcurrentModificationException("MultiMap was modified during iteration")
            }
            case None => throw ConcurrentModificationException("MultiMap was modified during iteration")
        }
        owner.checkReadable("Cannot advance iterator during an active modification")
        if (keyIndex < 0 || keyIndex >= owner.keyCount) {
            done = true
            token = None
            return None
        }
        let (key, value, nextKey, nextValue) = owner.stepAt(keyIndex, valueIndex)
        keyIndex = nextKey
        valueIndex = nextValue
        Some((key, value))
    }
}

/**
 * Bounded insertion-ordered multi-value map with independent per-key value snapshots.
 * Keys follow first-insertion order; values within each key preserve insertion order and allow
 * duplicates. Empty key groups are removed immediately and reinsert at the tail.
 */
public class MultiMap<K, V> <: Iterable<(K, V)> where K <: Hashable & Equatable<K> {
    private let limit: Int64
    private var storage: KeyStorage<Int64MultiMap, StringGroups, ValueGroups<K, V>>

    @Frozen
    private prop groups: ValueGroups<K, V> {
        get() { storage.general }
    }

    private var totalEntries: Int64 = 0
    // 0 = idle, > 0 = active read-only lookup depth, -1 = active mutation callback window.
    private var accessState: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<MmModToken<K, V>> = None
    private var hasIter: Bool = false

    /// Create an empty multi-map bounded to `maxEntries` total `(key, value)` pairs.
    /// Negative `maxEntries` throws `IllegalArgumentException`.
    public init(maxEntries: Int64) {
        if (maxEntries < 0) {
            throw IllegalArgumentException("MultiMap maxEntries must not be negative")
        }
        this.limit = maxEntries
        storage = if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            IntegerKeys(Int64MultiMap(maxEntries))
        } else if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            StringKeys(StringGroups(maxEntries))
        } else {
            GenericKeys(ValueGroups<K, V>(maxEntries))
        }
    }

    /// Total number of stored `(key, value)` entries in O(1).
    @Frozen
    public prop size: Int64 {
        get() { if (let IntegerKeys(table) <- storage) { table.size } else { totalEntries } }
    }

    /// Number of distinct keys with at least one value in O(1).
    @Frozen
    public prop keyCount: Int64 {
        get() {
            match (storage) {
                case IntegerKeys(table) => table.keyCount
                case StringKeys(table) => table.index.size
                case GenericKeys(table) => table.size
            }
        }
    }

    /// Configured total-entry upper bound in O(1).
    public prop maxEntries: Int64 {
        get() { limit }
    }

    /// Whether the map holds zero entries in O(1).
    public prop isEmpty: Bool {
        get() { size == 0 }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /// Return whether `key` currently has at least one value.
    public func containsKey(key: K): Bool {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.containsKey(storageValue<K, Int64>(key))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return table.index.find(storageValue<K, String>(key)) >= 0
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read MultiMap during an active modification") }
        if (totalEntries == 0) {
            return false
        }
        accessState++
        try {
            return groups.rows.find(key, key.hashCode()) >= 0
        } finally {
            accessState--
        }
    }

    /// Return the number of values currently mapped to `key` (0 if absent).
    public func valueCount(key: K): Int64 {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.valueCount(storageValue<K, Int64>(key))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return table.count(storageValue<K, String>(key))
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read MultiMap during an active modification") }
        if (totalEntries == 0) {
            return 0
        }
        accessState++
        try {
            let table = groups
            let row = table.lookup(key)
            return if (row < 0) { 0 } else { table.lengths[row] }
        } finally {
            accessState--
        }
    }

    /// Return an independent snapshot of values mapped to `key` (empty if absent).
    @Frozen
    public func get(key: K): Array<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<Int64>, Array<V>>(table.get(storageValue<K, Int64>(key)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return storageValue<Array<String>, Array<V>>(table.get(storageValue<K, String>(key)))
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read MultiMap during an active modification") }
        if (totalEntries == 0) {
            return Array<V>()
        }
        accessState++
        try {
            let table = groups
            let row = table.lookup(key)
            if (row < 0) { return Array<V>() }
            return table.snapshot(row)
        } finally {
            accessState--
        }
    }

    /// Append `value` under `key`, throwing `IllegalStateException` when `size == maxEntries`.
    @Frozen
    public func add(key: K, value: V): Unit {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.add(storageValue<K, Int64>(key), storageValue<V, Int64>(value))
        }
        if (accessState != 0 || totalEntries == limit) { rejectAdd() }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let text = storageValue<K, String>(key)
            let item = storageValue<V, String>(value)
            if (!table.appendNext<Unit>(text, item, ())) { table.appendByKey(text, item) }
            totalEntries++
            if (hasIter) { invalidateIterators() }
            return
        }
        accessState = -1
        try {
            groups.append(key, value)
            totalEntries++
            if (hasIter) { invalidateIterators() }
        } finally {
            accessState = 0
        }
    }

    private func rejectAdd(): Nothing {
        checkIdle("Cannot mutate MultiMap during an active operation")
        throw IllegalStateException("MultiMap has reached maxEntries (${limit})")
    }

    /// Remove and return the first value under `key`, deleting the key group when it empties.
    @Frozen
    public func removeFirst(key: K): Option<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<V>>(table.removeFirst(storageValue<K, Int64>(key)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let first = table.removeFirst(storageValue<K, String>(key))
            if (first.isSome()) {
                totalEntries--
                invalidateIterators()
            }
            return storageValue<Option<String>, Option<V>>(first)
        }
        if (accessState != 0) { throw IllegalStateException("Cannot mutate MultiMap during an active operation") }
        if (totalEntries == 0) {
            return None
        }
        accessState = -1
        try {
            let table = groups
            let row = table.rows.find(key, key.hashCode())
            if (row < 0) { return None }
            let value = table.removeFirst(row)
            totalEntries--
            if (hasIter) { invalidateIterators() }
            return Some(value)
        } finally {
            accessState = 0
        }
    }

    /// Remove all values under `key` and return them as an independent array snapshot.
    @Frozen
    public func removeAll(key: K): Array<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<Int64>, Array<V>>(table.removeAll(storageValue<K, Int64>(key)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let removed = table.removeAll(storageValue<K, String>(key))
            if (removed.size != 0) {
                totalEntries -= removed.size
                invalidateIterators()
            }
            return storageValue<Array<String>, Array<V>>(removed)
        }
        if (accessState != 0) { throw IllegalStateException("Cannot mutate MultiMap during an active operation") }
        if (totalEntries == 0) {
            return Array<V>()
        }
        accessState = -1
        try {
            let table = groups
            let row = table.rows.find(key, key.hashCode())
            if (row < 0) { return Array<V>() }
            let result = table.detach(row)
            totalEntries -= result.size
            if (hasIter) { invalidateIterators() }
            return result
        } finally {
            accessState = 0
        }
    }

    /// Remove all entries. Empty clear does not invalidate iterators.
    @Frozen
    public func clear(): Unit {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.clear()
        }
        if (accessState != 0) { throw IllegalStateException("Cannot clear MultiMap during an active operation") }
        if (totalEntries == 0) {
            return
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            storage = StringKeys(StringGroups(limit))
        } else {
            storage = GenericKeys(ValueGroups<K, V>(limit))
        }
        totalEntries = 0
        invalidateIterators()
    }

    /// Return an independent snapshot of keys in first-insertion order.
    public func keys(): Array<K> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<Int64>, Array<K>>(table.keys())
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let keys = Array<String>(table.index.size, repeat: "")
            var row = table.head
            for (i in 0..keys.size) {
                keys[i] = table.keyOfRow(row)
                row = table.nextRow(row)
            }
            return storageValue<Array<String>, Array<K>>(keys)
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read MultiMap during an active modification") }
        groups.keys()
    }

    /// Return an independent snapshot of `(key, value)` pairs in `(key order, value order)`.
    public func toArray(): Array<(K, V)> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<(Int64, Int64)>, Array<(K, V)>>(table.toArray())
        }
        if (accessState < 0) { throw IllegalStateException("Cannot snapshot MultiMap during an active modification") }
        if (totalEntries == 0) {
            return Array<(K, V)>()
        }
        let out = ArrayList<(K, V)>(totalEntries)
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            var row = table.head
            while (row >= 0) {
                let key = storageValue<String, K>(table.keyOfRow(row))
                for (v in table.bucketOfRow(row)) { out.add((key, storageValue<String, V>(v))) }
                row = table.nextRow(row)
            }
        } else {
            for (kIdx in 0..keyCount) {
                let key = groups.keyAt(kIdx)
                for (v in groups.valueAt(kIdx)) { out.add((key, v)) }
            }
        }
        out.toArray()
    }

    /// Borrow a fast-fail iterator over `(key, value)` pairs in `(key order, value order)`.
    public func iterator(): Iterator<(K, V)> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Iterator<(Int64, Int64)>, Iterator<(K, V)>>(table.iteratorFor(Some(this)))
        }
        if (accessState < 0) { throw IllegalStateException("Cannot iterate MultiMap during an active modification") }
        let existing: Option<MmModToken<K, V>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = MmModToken<K, V>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
        let start = if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            table.head
        } else { 0 }
        MultiMapIterator<K, V>(token, start)
    }

    internal func checkReadable(message: String): Unit {
        if (accessState < 0) {
            throw IllegalStateException(message)
        }
    }

    internal func stepAt(keyIndex: Int64, valueIndex: Int64): (K, V, Int64, Int64) {
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let key = storageValue<String, K>(table.keyOfRow(keyIndex))
            let bucket = table.bucketOfRow(keyIndex)
            let value = storageValue<String, V>(bucket[valueIndex])
            if (valueIndex + 1 < bucket.size) { return (key, value, keyIndex, valueIndex + 1) }
            return (key, value, table.nextRow(keyIndex), 0)
        }
        let key = groups.keyAt(keyIndex)
        let bucket = groups.valueAt(keyIndex)
        let value = bucket[valueIndex]
        let nextVal = valueIndex + 1
        if (nextVal < bucket.size) {
            (key, value, keyIndex, nextVal)
        } else {
            (key, value, keyIndex + 1, 0)
        }
    }

    private func checkIdle(message: String): Unit {
        if (accessState != 0) {
            throw IllegalStateException(message)
        }
    }

    private func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.owner = None
            }
            activeToken = None
        }
        hasIter = false
    }
}
