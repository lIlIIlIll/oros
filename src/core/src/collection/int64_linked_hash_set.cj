package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class Int64LinkedHashSetIterator <: Iterator<Int64> {
    private var token: ?PackedIteratorToken<Int64LinkedHashSet>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: PackedIteratorToken<Int64LinkedHashSet>) {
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
        if (cursor >= owner.count) {
            done = true
            token = None
            return None
        }
        let value = owner.values[owner.order[cursor]]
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
    internal var values = Array<Int64>()
    // Maps live entryId -> slot index; freed entryIds chain through slotOfPos via freeHead.
    private var slotOfPos = Array<Int64>()
    internal var order = Array<Int64>()
    private var slots = Array<Int64>()
    private var threshold: Int64 = 0
    private var entryHigh: Int64 = 0
    private var freeHead: Int64 = -1
    internal var count: Int64 = 0
    private var activeToken: ?WeakRef<PackedIteratorToken<Int64LinkedHashSet>> = None
    private var hasIter: Bool = false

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

    @When[test]
    internal prop orderCapacityForTest: Int64 {
        get() { order.size }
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
        ensureSlotCapacity()
        let id = allocEntryId()
        let idx = int64FindEmptySlot(slots, value)
        values[id] = value
        slotOfPos[id] = idx
        slots[idx] = id + 1
        order[count] = id
        count++
        if (hasIter) {
            invalidateIterators()
        }
        true
    }

    /// Remove `value` if present in O(n), shifting only the order array.
    public func remove(value: Int64): Bool {
        if (count == 0) {
            return false
        }
        let slot = findSlot(value)
        if (slot < 0) {
            return false
        }
        let id = slots[slot] - 1
        int64BackwardShiftDelete(slots, values, slotOfPos, slot)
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
        true
    }

    /// Remove all elements while retaining backing capacity. Empty clear does not invalidate iterators.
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

    /// Return the element at zero-based insertion `index` in O(1).
    public func elementAt(index: Int64): Int64 {
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        values[order[index]]
    }

    /// Return an independent snapshot in insertion order.
    public func toArray(): Array<Int64> {
        if (count == 0) {
            return Array<Int64>()
        }
        let vs = values
        let ord = order
        Array<Int64>(count, { i => vs[ord[i]] })
    }

    /// Borrow a fast-fail insertion-order iterator sharing a lazy modification token.
    public func iterator(): Iterator<Int64> {
        iteratorFor(None)
    }

    internal func iteratorFor(container: ?Object): Iterator<Int64> {
        let existing: Option<PackedIteratorToken<Int64LinkedHashSet>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = PackedIteratorToken<Int64LinkedHashSet>(this, container)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
        Int64LinkedHashSetIterator(token)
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

    private func allocEntryId(): Int64 {
        if (freeHead >= 0) {
            let reuse = freeHead
            freeHead = slotOfPos[reuse]
            return reuse
        }
        if (entryHigh == values.size) {
            let newCap = int64EntryCapacity(values.size, limit)
            let nextOrder = Array<Int64>(newCap, repeat: 0)
            let nextValues = Array<Int64>(newCap, repeat: 0)
            let nextSlotOfPos = Array<Int64>(newCap, repeat: 0)
            if (entryHigh > 0) {
                order.copyTo(nextOrder, 0, 0, count)
                values.copyTo(nextValues, 0, 0, entryHigh)
                slotOfPos.copyTo(nextSlotOfPos, 0, 0, entryHigh)
            }
            order = nextOrder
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
            slots = int64RehashOrdered(values, order, count, slotOfPos, newSlotsCap)
            threshold = int64GrowThreshold(newSlotsCap)
        }
    }

    private func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.invalidate()
            }
            activeToken = None
        }
        hasIter = false
    }
}
