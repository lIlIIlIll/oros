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
        if (cursor >= owner.count) {
            done = true
            token = None
            return None
        }
        let id = owner.order[cursor]
        cursor++
        Some((owner.keysArr[id], owner.values[id]))
    }
}

/**
 * Bounded insertion-ordered `Int64 -> Int64` map backed by flat open-addressing slots and dense
 * primitive arrays (no `Option` boxing, no per-entry heap object, no `@Frozen`; D-063).
 */
public class Int64LinkedHashMap <: Iterable<(Int64, Int64)> {
    private let limit: Int64
    internal var keysArr = Array<Int64>()
    internal var values = Array<Int64>()
    // Maps live entryId -> slot index; freed entryIds chain through slotOfPos via freeHead.
    private var slotOfPos = Array<Int64>()
    internal var order = Array<Int64>()
    private var slots = Array<Int64>()
    private var threshold: Int64 = 0
    private var entryHigh: Int64 = 0
    private var freeHead: Int64 = -1
    internal var count: Int64 = 0
    private var activeToken: ?WeakRef<Int64LhmModToken> = None
    private var hasIter: Bool = false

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
                let id = slots[slot] - 1
                let previous = values[id]
                values[id] = value
                if (hasIter) {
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

    /// Remove `key` if present and return its value in O(n), shifting only the order array.
    public func remove(key: Int64): Option<Int64> {
        if (count == 0) {
            return None
        }
        let slot = findSlot(key)
        if (slot < 0) {
            return None
        }
        let id = slots[slot] - 1
        let previous = values[id]
        int64BackwardShiftDelete(slots, keysArr, slotOfPos, slot)
        slotOfPos[id] = freeHead
        freeHead = id
        let pos = int64FindInOrder(order, count, id)
        let newCount = count - 1
        if (newCount > pos) {
            order.copyTo(order, pos + 1, pos, newCount - pos)
        }
        count = newCount
        if (hasIter) {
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
            slots[slotOfPos[order[i]]] = 0
        }
        count = 0
        entryHigh = 0
        freeHead = -1
        if (hasIter) {
            invalidateIterators()
        }
    }

    /// Return the key at zero-based insertion `index` in O(1).
    public func keyAt(index: Int64): Int64 {
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        keysArr[order[index]]
    }

    /// Return the value at zero-based insertion `index` in O(1).
    public func valueAt(index: Int64): Int64 {
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        values[order[index]]
    }

    /// Return an independent snapshot of keys in insertion order.
    public func keys(): Array<Int64> {
        if (count == 0) {
            return Array<Int64>()
        }
        let ks = keysArr
        let ord = order
        Array<Int64>(count, { i => ks[ord[i]] })
    }

    /// Return an independent snapshot of `(key, value)` pairs in insertion order.
    public func toArray(): Array<(Int64, Int64)> {
        if (count == 0) {
            return Array<(Int64, Int64)>()
        }
        let ks = keysArr
        let vs = values
        let ord = order
        Array<(Int64, Int64)>(count, { i =>
            let id = ord[i]
            (ks[id], vs[id])
        })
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
                hasIter = true
                created
        }
        Int64LinkedHashMapIterator(token)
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
        ensureSlotCapacity()
        let preparedOrder: ?Array<Int64> = if (count == order.size) {
            let newCap = int64ArrayGrowCap(order.size, limit)
            let nextOrder = Array<Int64>(newCap, repeat: 0)
            if (count > 0) {
                order.copyTo(nextOrder, 0, 0, count)
            }
            Some(nextOrder)
        } else {
            None
        }
        let id = allocEntryId()
        if (let Some(nextOrder) <- preparedOrder) {
            order = nextOrder
        }
        let idx = int64FindEmptySlot(slots, key)
        keysArr[id] = key
        values[id] = value
        slotOfPos[id] = idx
        slots[idx] = id + 1
        order[count] = id
        count++
        if (hasIter) {
            invalidateIterators()
        }
    }

    private func allocEntryId(): Int64 {
        if (freeHead >= 0) {
            let reuse = freeHead
            freeHead = slotOfPos[reuse]
            return reuse
        }
        if (entryHigh == keysArr.size) {
            let newCap = int64ArrayGrowCap(keysArr.size, limit)
            let nextKeys = Array<Int64>(newCap, repeat: 0)
            let nextValues = Array<Int64>(newCap, repeat: 0)
            let nextSlotOfPos = Array<Int64>(newCap, repeat: 0)
            if (entryHigh > 0) {
                keysArr.copyTo(nextKeys, 0, 0, entryHigh)
                values.copyTo(nextValues, 0, 0, entryHigh)
                slotOfPos.copyTo(nextSlotOfPos, 0, 0, entryHigh)
            }
            keysArr = nextKeys
            values = nextValues
            slotOfPos = nextSlotOfPos
        }
        let fresh = entryHigh
        entryHigh++
        fresh
    }

    private func ensureSlotCapacity(): Unit {
        if (slots.size == 0) {
            let initCap = int64InitialHashCap(limit)
            slots = Array<Int64>(initCap, repeat: 0)
            threshold = int64GrowThreshold(initCap)
        } else if (count >= threshold) {
            let newSlotsCap = int64NextSlotsCap(slots.size)
            slots = int64RehashOrdered(keysArr, order, count, slotOfPos, newSlotsCap)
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
        hasIter = false
    }
}
