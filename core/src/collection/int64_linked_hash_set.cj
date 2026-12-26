package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class Int64LhsModToken {
    var owner: ?Int64LinkedHashSet

    init(owner: Int64LinkedHashSet) {
        this.owner = Some(owner)
    }
}

private class Int64LinkedHashSetIterator <: Iterator<Int64> {
    private var token: ?Int64LhsModToken
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: Int64LhsModToken) {
        this.token = Some(token)
    }

    public func next(): Option<Int64> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(set) => set
                case None =>
                    token = None
                    throw ConcurrentModificationException("Int64LinkedHashSet was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64LinkedHashSet was modified during iteration")
        }
        if (cursor >= owner.size) {
            done = true
            token = None
            return None
        }
        let value = owner.readUnchecked(cursor)
        cursor++
        Some(value)
    }
}

/**
 * Bounded insertion-ordered `Int64` set backed by flat open-addressing slots and a dense
 * primitive array (no `Option` boxing, no per-entry heap object, no `@Frozen`; D-063).
 */
public class Int64LinkedHashSet <: Iterable<Int64> {
    private let limit: Int64
    private var values = Array<Int64>()
    private var slotOfPos = Array<Int64>()
    private var slots = Array<Int64>()
    private var threshold: Int64 = 0
    private var count: Int64 = 0
    private var activeToken: ?WeakRef<Int64LhsModToken> = None

    /// Create an empty set bounded to at most `maxSize` distinct elements without preallocation.
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("Int64LinkedHashSet maxSize must not be negative")
        }
        this.limit = maxSize
    }

    /// Number of stored elements in O(1).
    public prop size: Int64 {
        get() { count }
    }

    /// Configured distinct-element limit in O(1).
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Whether the set holds zero elements in O(1).
    public prop isEmpty: Bool {
        get() { count == 0 }
    }

    /// Return whether `value` is present in expected O(1).
    public func contains(value: Int64): Bool {
        findSlot(value) >= 0
    }

    /// Insert `value` at the tail if absent; duplicate adds do not throw or invalidate iterators.
    public func add(value: Int64): Bool {
        if (limit == 0) {
            throw IllegalStateException("Int64LinkedHashSet has maxSize 0")
        }
        if (count > 0 && findSlot(value) >= 0) {
            return false
        }
        if (count == limit) {
            throw IllegalStateException("Int64LinkedHashSet has reached maxSize (${limit})")
        }
        ensureCapacityForInsert()
        let idx = int64FindEmptySlot(slots, value)
        values[count] = value
        slotOfPos[count] = idx
        slots[idx] = count + 1
        count++
        if (activeToken.isSome()) {
            invalidateIterators()
        }
        true
    }

    /// Remove `value` if present in O(n), compacting without rehashing suffix elements.
    public func remove(value: Int64): Bool {
        if (count == 0) {
            return false
        }
        let slot = findSlot(value)
        if (slot < 0) {
            return false
        }
        let pos = slots[slot] - 1
        int64BackwardShiftDelete(slots, values, slotOfPos, slot)
        let newCount = count - 1
        var i = pos
        while (i < newCount) {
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
        true
    }

    /// Remove all elements while retaining backing capacity. Empty clear does not invalidate iterators.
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

    /// Return the element at zero-based insertion `index` in O(1).
    public func elementAt(index: Int64): Int64 {
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        values[index]
    }

    /// Return an independent snapshot in insertion order.
    public func toArray(): Array<Int64> {
        if (count == 0) {
            return Array<Int64>()
        }
        let out = Array<Int64>(count, repeat: 0)
        values.copyTo(out, 0, 0, count)
        out
    }

    /// Borrow a fast-fail insertion-order iterator sharing a lazy modification token.
    public func iterator(): Iterator<Int64> {
        let existing: Option<Int64LhsModToken> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = Int64LhsModToken(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                created
        }
        Int64LinkedHashSetIterator(token)
    }

    internal func readUnchecked(index: Int64): Int64 {
        values[index]
    }

    private func findSlot(value: Int64): Int64 {
        if (count == 0) {
            return -1
        }
        let mask = slots.size - 1
        var idx = mixInt64(value) & mask
        while (true) {
            let entry = slots[idx]
            if (entry == 0) {
                return -1
            }
            if (values[entry - 1] == value) {
                return idx
            }
            idx = (idx + 1) & mask
        }
        -1
    }

    private func ensureCapacityForInsert(): Unit {
        if (count == values.size) {
            let newCap = nextOrderCapacity(values.size, limit)
            let nextValues = Array<Int64>(newCap, repeat: 0)
            let nextSlotOfPos = Array<Int64>(newCap, repeat: 0)
            if (count > 0) {
                values.copyTo(nextValues, 0, 0, count)
                slotOfPos.copyTo(nextSlotOfPos, 0, 0, count)
            }
            values = nextValues
            slotOfPos = nextSlotOfPos
        }
        if (slots.size == 0) {
            let initCap = int64InitialHashCap(limit)
            slots = Array<Int64>(initCap, repeat: 0)
            threshold = int64GrowThreshold(initCap)
        } else if (count >= threshold) {
            let newSlotsCap = int64NextSlotsCap(slots.size)
            let (nextSlots, nextSlotOfPos) = int64RehashSlots(values, count, newSlotsCap)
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
