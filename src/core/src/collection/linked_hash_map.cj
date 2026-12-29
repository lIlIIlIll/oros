package oros.collection

import std.collection.ConcurrentModificationException

internal func nextOrderCapacity(current: Int64, maxSize: Int64): Int64 {
    if (maxSize <= 0 || current >= maxSize) {
        return maxSize
    }
    if (current <= 0) {
        return if (maxSize < 4) { maxSize } else { 4 }
    }
    let half = current >> 1
    let growth = if (half > 0) { half } else { 1 }
    let headroom = maxSize - current
    if (growth > headroom) { maxSize } else { current + growth }
}

private class ModToken<K, V> where K <: Hashable & Equatable<K> {
    var owner: ?LinkedHashMap<K, V>

    init(owner: LinkedHashMap<K, V>) {
        this.owner = Some(owner)
    }
}

private class LinkedHashMapIterator<K, V> <: Iterator<(K, V)> where K <: Hashable & Equatable<K> {
    private var token: ?ModToken<K, V>
    private var cursor: Int64 = 0
    private var done: Bool = false
    private let specialized: ?Iterator<(K, V)>

    init(source: (Option<ModToken<K, V>>, Option<Iterator<(K, V)>>)) {
        token = source[0]
        specialized = source[1]
    }

    @Frozen
    public func next(): Option<(K, V)> {
        if (let Some(it) <- specialized) { return it.next() }
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(map) => map
                case None =>
                    token = None
                    throw ConcurrentModificationException("LinkedHashMap was modified during iteration")
            }
            case None => throw ConcurrentModificationException("LinkedHashMap was modified during iteration")
        }
        if (owner.accessState < 0) {
            throw IllegalStateException("Cannot advance iterator during an active modification")
        }
        if (let GenericKeys(table) <- owner.storage && cursor < table.size) {
            let row = owner.order[cursor]
            let key = match (table.keys[row]) {
                case Some(found) => found
                case None => throw IllegalStateException("Missing ordered key")
            }
            let value = match (owner.rowValues[row]) {
                case Some(found) => found
                case None => throw IllegalStateException("Missing ordered value")
            }
            cursor++
            return Some((key, value))
        }
        done = true
        token = None
        None
    }
}

private class OrderedStringRows<K, V> <: Iterator<(String, String)> where K <: Hashable & Equatable<K> {
    private var token: ?ModToken<K, V>
    private var cursor: Int64 = 0

    init(token: ModToken<K, V>) { this.token = Some(token) }

    public func next(): Option<(String, String)> {
        if (let Some(active) <- token) {
            if (let Some(owner) <- active.owner) {
                let table = owner.stringTable()
                if (cursor == table.index.size) {
                    token = None
                    return None
                }
                let pair = table.pairAt(cursor)
                cursor++
                return Some(pair)
            }
            throw ConcurrentModificationException("LinkedHashMap was modified during iteration")
        }
        None
    }
}

/**
 * Insertion-ordered bounded hash map with expected O(1) lookup, amortized O(1) insert,
 * O(1) positional access, and O(n) removal.
 *
 * Key hashes and equality must remain stable and consistent. Callback counts are unspecified;
 * a callback failure propagates before commit and leaves live iterators valid.
 * Reentering during mutation or mutating during lookup throws
 * `IllegalStateException`. Not thread-safe; external synchronization is required. Values are
 * shared without cloning or closing.
 */
public class LinkedHashMap<K, V> <: Iterable<(K, V)> where K <: Hashable & Equatable<K> {
    private let limit: Int64
    internal var storage: KeyStorage<Int64LinkedHashMap, StringOrder, KeyRows<K>>

    @Frozen
    private prop index: KeyRows<K> {
        get() { storage.general }
    }

    internal var order = Array<Int64>()
    internal var rowValues = Array<Option<V>>()
    @Frozen
    private prop count: Int64 { get() { index.size } }
    // 0 = idle, > 0 = active read-only lookup depth, -1 = active mutation callback window.
    internal var accessState: Int64 = 0
    private var activeToken: ?ModToken<K, V> = None

    /// Create an empty map bounded to at most `maxSize` distinct keys without preallocation.
    /// Negative `maxSize` throws `IllegalArgumentException`.
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("LinkedHashMap maxSize must not be negative")
        }
        this.limit = maxSize
        storage = if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            IntegerKeys(Int64LinkedHashMap(maxSize))
        } else if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            StringKeys(StringOrder(maxSize))
        } else {
            GenericKeys(KeyRows<K>(limit))
        }
    }

    /// Number of stored entries in O(1); safe to read during key callbacks.
    @Frozen
    public prop size: Int64 {
        get() {
            match (storage) {
                case IntegerKeys(table) => table.size
                case StringKeys(table) => table.index.size
                case GenericKeys(_) => count
            }
        }
    }

    /// Configured distinct-key limit in O(1); safe to read during key callbacks.
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Whether the map holds zero entries in O(1); safe to read during key callbacks.
    public prop isEmpty: Bool {
        get() { size == 0 }
    }

    @When[test]
    internal prop orderCapacityForTest: Int64 {
        get() {
            match (storage) {
                case IntegerKeys(table) => table.orderCapacityForTest
                case StringKeys(table) => table.capacity
                case GenericKeys(_) => order.size
            }
        }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /// Return whether `key` is present in expected O(1) without reordering or invalidating iterators.
    @Frozen
    public func contains(key: K): Bool {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.contains(storageValue<K, Int64>(key))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return table.index.find(storageValue<K, String>(key)) >= 0
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        if (count == 0) {
            return false
        }
        accessState++
        try {
            return index.find(key, key.hashCode()) >= 0
        } finally {
            accessState--
        }
    }

    /// Return the value for `key`, or `None` if absent, in expected O(1).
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
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        if (count == 0) {
            return None
        }
        accessState++
        try {
            let row = index.find(key, key.hashCode())
            return if (row < 0) { None } else { rowValues[row] }
        } finally {
            accessState--
        }
    }

    /// Insert `key` at the tail or overwrite its value in place while preserving original key identity.
    /// Throws `IllegalStateException` on reentry or when inserting a new key at `maxSize`.
    @Frozen
    public func put(key: K, value: V): Option<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            let old = table.put(storageValue<K, Int64>(key), storageValue<V, Int64>(value))
            return storageValue<Option<Int64>, Option<V>>(old)
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let old = table.put(storageValue<K, String>(key), storageValue<V, String>(value))
            invalidateIterators()
            return storageValue<Option<String>, Option<V>>(old)
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot mutate LinkedHashMap during an active operation")
        }
        if (limit == 0) {
            throw IllegalStateException("LinkedHashMap has maxSize 0")
        }
        accessState = -1
        try {
            let table = index
            let hash = key.hashCode()
            let row = table.find(key, hash)
            if (row >= 0) {
                let old = rowValues[row]
                rowValues[row] = Some(value)
                invalidateIterators()
                return old
            }
            if (count == limit) { throw IllegalStateException("LinkedHashMap has reached maxSize") }
            if (count != 0 && hash != key.hashCode()) {
                throw IllegalStateException("Unstable key hash")
            }
            let slot = table.insertionSlot(hash, row)
            let used = table.size
            if (rowValues.size == used) { growValues(table.keys.size) }
            if (order.size == used) { order = growRowOrder(order, limit) }
            let id = table.appendOrdered(order, key, hash, slot)
            rowValues[id] = Some(value)
            invalidateIterators()
            return None
        } finally {
            accessState = 0
        }
    }

    /// Remove `key` if present and return its value in O(n), compacting order without rehashing suffix keys.
    /// Does not invalidate iterators when `key` is absent.
    @Frozen
    public func remove(key: K): Option<V> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<V>>(table.remove(storageValue<K, Int64>(key)))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let old = table.remove(storageValue<K, String>(key))
            if (old.isSome()) { invalidateIterators() }
            return storageValue<Option<String>, Option<V>>(old)
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot mutate LinkedHashMap during an active operation")
        }
        if (count == 0) {
            return None
        }
        accessState = -1
        let row = try {
            index.find(key, key.hashCode())
        } finally {
            accessState = 0
        }
        if (row < 0) { return None }
        index.removeOrdered(order, row)
        let old = rowValues[row]
        rowValues[row] = None
        invalidateIterators()
        old
    }

    /// Remove all entries in O(n) while retaining order array capacity.
    /// The retained order array contains only row IDs, not key or value references.
    @Frozen
    public func clear(): Unit {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return table.clear()
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            if (table.index.size != 0) {
                table.clear()
                invalidateIterators()
            }
            return
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot clear LinkedHashMap during an active operation")
        }
        if (count == 0) {
            return
        }
        // Replace the index before discarding rows.
        let freshIndex = KeyRows<K>(limit)
        commitClear(GenericKeys(freshIndex))
        invalidateIterators()
    }

    private func commitClear(
        fresh: KeyStorage<Int64LinkedHashMap, StringOrder, KeyRows<K>>
    ): Unit {
        rowValues = Array<Option<V>>()
        storage = fresh
    }

    /// Return the key at zero-based insertion `index` in O(1); throws `IndexOutOfBoundsException` if invalid.
    public func keyAt(index: Int64): K {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Int64, K>(table.keyAt(index))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return storageValue<String, K>(table.pairAt(index)[0])
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        indexKeyAt(index)
    }

    /// Return the value at zero-based insertion `index` in O(1); throws `IndexOutOfBoundsException` if invalid.
    public func valueAt(index: Int64): V {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Int64, V>(table.valueAt(index))
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return storageValue<String, V>(table.pairAt(index)[1])
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        orderedValue(index)
    }

    /// Return an independent O(n) array snapshot of keys in insertion order.
    public func keys(): Array<K> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<Int64>, Array<K>>(table.keys())
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            return Array<K>(table.index.size, { i => storageValue<String, K>(table.pairAt(i)[0]) })
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        Array<K>(count, { i => indexKeyAt(i) })
    }

    /// Return an independent O(n) array snapshot of `(key, value)` pairs in insertion order.
    @Frozen
    public func toArray(): Array<(K, V)> {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<(Int64, Int64)>, Array<(K, V)>>(table.toArray())
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let table = storage.strings
            let pairs = Array<(String, String)>(table.index.size, { i => table.pairAt(i) })
            return storageValue<Array<(String, String)>, Array<(K, V)>>(pairs)
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        Array<(K, V)>(count, { i =>
            (indexKeyAt(i), orderedValue(i))
        })
    }

    /// Borrow a fast-fail insertion-order iterator sharing a lazy modification token.
    @Frozen
    public func iterator(): Iterator<(K, V)> {
        LinkedHashMapIterator<K, V>(iterationSource())
    }

    private func iterationSource(): (Option<ModToken<K, V>>, Option<Iterator<(K, V)>>) {
        if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            let table = storage.integers
            return (None, Some(storageValue<Iterator<(Int64, Int64)>, Iterator<(K, V)>>(table.iteratorFor(Some(this)))))
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot iterate LinkedHashMap during an active modification")
        }
        let token = match (activeToken) {
            case Some(existing) => existing
            case None =>
                let created = ModToken<K, V>(this)
                activeToken = Some(created)
                created
        }
        if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            let rows = OrderedStringRows<K, V>(token)
            return (None, Some(storageValue<Iterator<(String, String)>, Iterator<(K, V)>>(rows)))
        }
        (Some(token), None)
    }

    internal func stringTable(): StringOrder {
        storage.strings
    }

    @Frozen
    private func indexKeyAt(i: Int64): K { index.at(order[i]) }

    @Frozen
    private func orderedValue(i: Int64): V {
        match (rowValues[order[i]]) {
            case Some(value) => value
            case None => throw IllegalStateException("Missing ordered value")
        }
    }

    private func growValues(capacity: Int64): Unit {
        let next = Array<Option<V>>(capacity, repeat: None)
        if (count > 0) { rowValues.copyTo(next, 0, 0, count) }
        rowValues = next
    }

    @Frozen
    private func invalidateIterators(): Unit {
        if (let Some(token) <- activeToken) {
            token.owner = None
            activeToken = None
        }
    }
}
