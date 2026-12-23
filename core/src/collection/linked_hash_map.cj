package oros.collection

import std.collection.{ConcurrentModificationException, HashMap}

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

private class LinkedMapEntry<K, V> {
    let key: K
    var value: V
    var index: Int64

    init(key: K, value: V, index: Int64) {
        this.key = key
        this.value = value
        this.index = index
    }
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

    init(token: ModToken<K, V>) {
        this.token = Some(token)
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
                    throw ConcurrentModificationException("LinkedHashMap was modified during iteration")
            }
            case None => throw ConcurrentModificationException("LinkedHashMap was modified during iteration")
        }
        if (let Some(pair) <- owner.stepIterator(cursor)) {
            cursor++
            return Some(pair)
        }
        done = true
        token = None
        None
    }
}

/**
 * Insertion-ordered bounded hash map with expected O(1) lookup, amortized O(1) insert,
 * O(1) positional access, and O(n) removal.
 *
 * Key `hashCode()` and `==` must stay consistent, nonthrowing, and non-reentrant while
 * present in the map. Reentering during mutation or mutating during lookup throws
 * `IllegalStateException`. Not thread-safe; external synchronization is required. Values are
 * shared without cloning or closing.
 */
public class LinkedHashMap<K, V> <: Iterable<(K, V)> where K <: Hashable & Equatable<K> {
    private let limit: Int64
    private var index = HashMap<K, LinkedMapEntry<K, V>>(0)
    private var order = Array<Option<LinkedMapEntry<K, V>>>()
    private var count: Int64 = 0
    // 0 = idle, > 0 = active read-only lookup depth, -1 = active mutation callback window.
    private var accessState: Int64 = 0
    private var activeToken: ?ModToken<K, V> = None

    /// Create an empty map bounded to at most `maxSize` distinct keys without preallocation.
    /// Negative `maxSize` throws `IllegalArgumentException`.
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("LinkedHashMap maxSize must not be negative")
        }
        this.limit = maxSize
    }

    /// Number of stored entries in O(1); safe to read during key callbacks.
    public prop size: Int64 {
        get() { count }
    }

    /// Configured distinct-key limit in O(1); safe to read during key callbacks.
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Whether the map holds zero entries in O(1); safe to read during key callbacks.
    public prop isEmpty: Bool {
        get() { count == 0 }
    }

    @When[test]
    internal prop orderCapacityForTest: Int64 {
        get() { order.size }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /// Return whether `key` is present in expected O(1) without reordering or invalidating iterators.
    public func contains(key: K): Bool {
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        if (count == 0) {
            return false
        }
        accessState++
        try {
            return index.contains(key)
        } finally {
            accessState--
        }
    }

    /// Return the value for `key`, or `None` if absent, in expected O(1).
    public func get(key: K): Option<V> {
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        if (count == 0) {
            return None
        }
        accessState++
        try {
            return match (index.get(key)) {
                case Some(entry) => Some(entry.value)
                case None => None
            }
        } finally {
            accessState--
        }
    }

    /// Insert `key` at the tail or overwrite its value in place while preserving original key identity.
    /// Throws `IllegalStateException` on reentry or when inserting a new key at `maxSize`.
    public func put(key: K, value: V): Option<V> {
        if (accessState != 0) {
            throw IllegalStateException("Cannot mutate LinkedHashMap during an active operation")
        }
        if (limit == 0) {
            throw IllegalStateException("LinkedHashMap has maxSize 0")
        }
        accessState = -1
        try {
            if (count == 0) {
                insertNew(key, value)
                return None
            }
            if (let Some(existing) <- index.get(key)) {
                let previous = existing.value
                existing.value = value
                invalidateIterators()
                return Some(previous)
            }
            insertNew(key, value)
            return None
        } finally {
            accessState = 0
        }
    }

    /// Remove `key` if present and return its value in O(n), compacting order without rehashing suffix keys.
    /// Does not invalidate iterators when `key` is absent.
    public func remove(key: K): Option<V> {
        if (accessState != 0) {
            throw IllegalStateException("Cannot mutate LinkedHashMap during an active operation")
        }
        if (count == 0) {
            return None
        }
        accessState = -1
        let removed = try {
            index.remove(key)
        } finally {
            accessState = 0
        }
        if (let Some(entry) <- removed) {
            let previous = entry.value
            let newCount = count - 1
            var i = entry.index
            while (i < newCount) {
                let moved = entryAt(i + 1)
                moved.index = i
                order[i] = order[i + 1]
                i++
            }
            order[newCount] = None
            count = newCount
            invalidateIterators()
            return Some(previous)
        }
        None
    }

    /// Remove all entries in O(n) while retaining order array capacity.
    /// Non-empty clear replaces the index atomically before clearing order slots.
    public func clear(): Unit {
        if (accessState != 0) {
            throw IllegalStateException("Cannot clear LinkedHashMap during an active operation")
        }
        if (count == 0) {
            return
        }
        // Construct an empty HashMap(0) before mutating any state so OOM leaves the map intact.
        let freshIndex = HashMap<K, LinkedMapEntry<K, V>>(0)
        index = freshIndex
        var i: Int64 = 0
        while (i < count) {
            order[i] = None
            i++
        }
        count = 0
        invalidateIterators()
    }

    /// Return the key at zero-based insertion `index` in O(1); throws `IndexOutOfBoundsException` if invalid.
    public func keyAt(index: Int64): K {
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        entryAt(index).key
    }

    /// Return the value at zero-based insertion `index` in O(1); throws `IndexOutOfBoundsException` if invalid.
    public func valueAt(index: Int64): V {
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        entryAt(index).value
    }

    /// Return an independent O(n) array snapshot of keys in insertion order.
    public func keys(): Array<K> {
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        Array<K>(count, { i => entryAt(i).key })
    }

    /// Return an independent O(n) array snapshot of `(key, value)` pairs in insertion order.
    public func toArray(): Array<(K, V)> {
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashMap during an active modification")
        }
        Array<(K, V)>(count, { i =>
            let entry = entryAt(i)
            (entry.key, entry.value)
        })
    }

    /// Borrow a fast-fail insertion-order iterator sharing a lazy modification token.
    public func iterator(): Iterator<(K, V)> {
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
        LinkedHashMapIterator<K, V>(token)
    }

    internal func stepIterator(cursor: Int64): Option<(K, V)> {
        if (accessState < 0) {
            throw IllegalStateException("Cannot advance iterator during an active modification")
        }
        if (cursor >= count) {
            return None
        }
        let entry = entryAt(cursor)
        Some((entry.key, entry.value))
    }

    private func entryAt(position: Int64): LinkedMapEntry<K, V> {
        match (order[position]) {
            case Some(entry) => entry
            case None => throw IllegalStateException("LinkedHashMap order slot unexpectedly empty")
        }
    }

    private func insertNew(key: K, value: V): Unit {
        if (count == limit) {
            throw IllegalStateException("LinkedHashMap has reached maxSize (${limit})")
        }
        let targetCapacity = if (count < order.size) {
            order.size
        } else {
            nextOrderCapacity(order.size, limit)
        }
        let preparedOrder = if (targetCapacity > order.size) {
            let next = Array<Option<LinkedMapEntry<K, V>>>(targetCapacity, repeat: None)
            if (count > 0) {
                order.copyTo(next, 0, 0, count)
            }
            next
        } else {
            order
        }
        let entry = LinkedMapEntry<K, V>(key, value, count)
        if (let Some(_) <- index.addIfAbsent(key, entry)) {
            throw IllegalStateException("LinkedHashMap index already contains key")
        }
        order = preparedOrder
        order[count] = Some(entry)
        count++
        invalidateIterators()
    }

    private func invalidateIterators(): Unit {
        if (let Some(token) <- activeToken) {
            token.owner = None
            activeToken = None
        }
    }
}
