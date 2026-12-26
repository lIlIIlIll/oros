package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class Int64LhmModToken {
    var owner: ?Int64LinkedHashMap

    init(owner: Int64LinkedHashMap) {
        this.owner = Some(owner)
    }
}

private class Int64LinkedHashMapIterator <: Iterator<(Int64, Int64)> {
    private var token: ?Int64LhmModToken
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: Int64LhmModToken) {
        this.token = Some(token)
    }

    public func next(): Option<(Int64, Int64)> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(map) => map
                case None =>
                    token = None
                    throw ConcurrentModificationException("Int64LinkedHashMap was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64LinkedHashMap was modified during iteration")
        }
        if (cursor >= owner.size) {
            done = true
            token = None
            return None
        }
        let pair = owner.entryPairAt(cursor)
        cursor++
        Some(pair)
    }
}

/**
 * Bounded insertion-ordered `Int64 -> Int64` map backed by flat open-addressing slots and dense
 * primitive arrays (no `Option` boxing, no per-entry heap object, no `@Frozen`; D-063).
 */
public class Int64LinkedHashMap <: Iterable<(Int64, Int64)> {
    private let limit: Int64
    private var keysArr = Array<Int64>()
    private var values = Array<Int64>()
    private var slotOfPos = Array<Int64>()
    private var slots = Array<Int64>()
    private var threshold: Int64 = 0
    private var count: Int64 = 0
    private var activeToken: ?WeakRef<Int64LhmModToken> = None

    /// Create an empty map bounded to at most `maxSize` distinct keys without preallocation.
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("Int64LinkedHashMap maxSize must not be negative")
        }
        this.limit = maxSize
    }

    /// Number of stored entries in O(1).
    public prop size: Int64 {
        get() { count }
    }

    /// Configured distinct-key limit in O(1).
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Whether the map holds zero entries in O(1).
    public prop isEmpty: Bool {
        get() { count == 0 }
    }

    /// Return whether `key` is present in expected O(1).
    public func contains(key: Int64): Bool {
        findSlot(key) >= 0
    }

    /// Return the value for `key`, or `None` if absent, in expected O(1).
    public func get(key: Int64): Option<Int64> {
        let slot = findSlot(key)
        if (slot < 0) {
            return None
        }
        Some(values[slots[slot] - 1])
    }

    /// Insert or overwrite `key` preserving first-insertion order on overwrite.
    public func put(key: Int64, value: Int64): Option<Int64> {
        if (limit == 0) {
            throw IllegalStateException("Int64LinkedHashMap has maxSize 0")
        }
        if (count > 0) {
            let slot = findSlot(key)
            if (slot >= 0) {
                let pos = slots[slot] - 1
                let previous = values[pos]
                values[pos] = value
                if (activeToken.isSome()) {
                    invalidateIterators()
                }
                return Some(previous)
            }
        }
        if (count == limit) {
            throw IllegalStateException("Int64LinkedHashMap has reached maxSize (${limit})")
        }
        insertNew(key, value)
        None
    }

    /// Remove `key` if present and return its value in O(n), compacting without rehashing suffix keys.
    public func remove(key: Int64): Option<Int64> {
        if (count == 0) {
            return None
        }
        let slot = findSlot(key)
        if (slot < 0) {
            return None
        }
        let pos = slots[slot] - 1
        let previous = values[pos]
        int64BackwardShiftDelete(slots, keysArr, slotOfPos, slot)
        let newCount = count - 1
        var i = pos
        while (i < newCount) {
            keysArr[i] = keysArr[i + 1]
            values[i] = values[i + 1]
            let movedSlot = slotOfPos[i + 1]
            slotOfPos[i] = movedSlot
            slots[movedSlot] = i + 1
            i++
        }
        count = newCount
        if (activeToken.isSome()) {
            invalidateIterators()
        }
        Some(previous)
    }

    /// Remove all entries while retaining backing capacity. Empty clear does not invalidate iterators.
    public func clear(): Unit {
        if (count == 0) {
            return
        }
        for (i in 0..count) {
            slots[slotOfPos[i]] = 0
        }
        count = 0
        if (activeToken.isSome()) {
            invalidateIterators()
        }
    }

    /// Return the key at zero-based insertion `index` in O(1).
    public func keyAt(index: Int64): Int64 {
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        keysArr[index]
    }

    /// Return the value at zero-based insertion `index` in O(1).
    public func valueAt(index: Int64): Int64 {
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        values[index]
    }

    /// Return an independent snapshot of keys in insertion order.
    public func keys(): Array<Int64> {
        if (count == 0) {
            return Array<Int64>()
        }
        let out = Array<Int64>(count, repeat: 0)
        keysArr.copyTo(out, 0, 0, count)
        out
    }

    /// Return an independent snapshot of `(key, value)` pairs in insertion order.
    public func toArray(): Array<(Int64, Int64)> {
        if (count == 0) {
            return Array<(Int64, Int64)>()
        }
        let ks = keysArr
        let vs = values
        Array<(Int64, Int64)>(count, { i => (ks[i], vs[i]) })
    }

    /// Borrow a fast-fail insertion-order iterator sharing a lazy modification token.
    public func iterator(): Iterator<(Int64, Int64)> {
        let existing: Option<Int64LhmModToken> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = Int64LhmModToken(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                created
        }
        Int64LinkedHashMapIterator(token)
    }

    internal func entryPairAt(index: Int64): (Int64, Int64) {
        (keysArr[index], values[index])
    }

    private func findSlot(key: Int64): Int64 {
        if (count == 0) {
            return -1
        }
        let mask = slots.size - 1
        var idx = mixInt64(key) & mask
        while (true) {
            let entry = slots[idx]
            if (entry == 0) {
                return -1
            }
            if (keysArr[entry - 1] == key) {
                return idx
            }
            idx = (idx + 1) & mask
        }
        -1
    }

    private func insertNew(key: Int64, value: Int64): Unit {
        ensureCapacityForInsert()
        let idx = int64FindEmptySlot(slots, key)
        keysArr[count] = key
        values[count] = value
        slotOfPos[count] = idx
        slots[idx] = count + 1
        count++
        if (activeToken.isSome()) {
            invalidateIterators()
        }
    }

    private func ensureCapacityForInsert(): Unit {
        if (count == keysArr.size) {
            let newCap = nextOrderCapacity(keysArr.size, limit)
            let nextKeys = Array<Int64>(newCap, repeat: 0)
            let nextValues = Array<Int64>(newCap, repeat: 0)
            let nextSlotOfPos = Array<Int64>(newCap, repeat: 0)
            if (count > 0) {
                keysArr.copyTo(nextKeys, 0, 0, count)
                values.copyTo(nextValues, 0, 0, count)
                slotOfPos.copyTo(nextSlotOfPos, 0, 0, count)
            }
            keysArr = nextKeys
            values = nextValues
            slotOfPos = nextSlotOfPos
        }
        if (slots.size == 0) {
            let initCap = int64InitialHashCap(limit)
            slots = Array<Int64>(initCap, repeat: 0)
            threshold = int64GrowThreshold(initCap)
        } else if (count >= threshold) {
            let newSlotsCap = int64NextSlotsCap(slots.size)
            let (nextSlots, nextSlotOfPos) = int64RehashSlots(keysArr, count, newSlotsCap)
            slots = nextSlots
            slotOfPos = nextSlotOfPos
            threshold = int64GrowThreshold(newSlotsCap)
        }
    }

    private func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.owner = None
            }
            activeToken = None
        }
    }
}
