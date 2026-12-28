package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

// Row: key, length, inline values, previous and next IDs. A live zero length denotes a promoted ring.
internal const InlineValues: Int64 = 8
// cjc 1.3.0-alpha.15 --test-only cannot load a frozen constant derived from a private one.
internal const GroupStride: Int64 = InlineValues + 4
private const PreviousKey: Int64 = GroupStride - 2
private const NextKey: Int64 = GroupStride - 1

private class Int64RingBucket {
    var data: Array<Int64>
    var head: Int64 = 0
    var count: Int64 = InlineValues + 1

    init(rows: Array<Int64>, offset: Int64, value: Int64) {
        data = Array<Int64>(2 * InlineValues, repeat: 0)
        rows.copyTo(data, offset + 1, 0, InlineValues)
        data[InlineValues] = value
    }

    func add(value: Int64): Unit {
        if (count == data.size) {
            let next = Array<Int64>(data.size * 2, repeat: 0)
            copyRing(next)
            data = next
            head = 0
        }
        let right = data.size - head
        let slot = if (count < right) { head + count } else { count - right }
        data[slot] = value
        count++
    }

    func removeFirst(): Int64 {
        let value = data[head]
        count--
        head = if (count == 0 || head + 1 == data.size) { 0 } else { head + 1 }
        value
    }

    func valueAt(offset: Int64): Int64 {
        let right = data.size - head
        let slot = if (offset < right) { head + offset } else { offset - right }
        data[slot]
    }

    func toArray(): Array<Int64> {
        let out = Array<Int64>(count, repeat: 0)
        copyRing(out)
        out
    }

    private func copyRing(out: Array<Int64>): Unit {
        let right = data.size - head
        if (count <= right) {
            data.copyTo(out, head, 0, count)
        } else {
            data.copyTo(out, head, 0, right)
            data.copyTo(out, 0, right, count - right)
        }
    }
}

// Keep the common append to an existing, non-full bucket inline. All growth,
// collisions and iterator invalidation stay in the checked path.
@Frozen
@OverflowWrapping
internal func appendBucket<T>(map: Int64MultiMap, key: Int64, value: Int64, _: T): Unit {
    let slots = map.slots
    if (slots.size != 0 && map.totalEntries < map.limit && !map.hasIter) {
        let id = slots[mixInt64(key) & (slots.size - 1)] - 1
        let rows = map.rows
        let offset = id * GroupStride
        if (id >= 0 && rows[offset] == key) {
            let n = rows[offset + 1]
            if (n > 0 && n < InlineValues) {
                rows[offset + 2 + n] = value
                rows[offset + 1] = n + 1
                map.totalEntries++
                return
            }
        }
    }
    map.appendChecked(key, value)
}

private class Int64MultiMapIterator <: Iterator<(Int64, Int64)> {
    private var token: ?PackedIteratorToken<Int64MultiMap>
    private var keyIndex: Int64
    private var valueIndex: Int64 = 0
    private var done: Bool = false

    init(token: PackedIteratorToken<Int64MultiMap>, first: Int64) {
        this.token = Some(token)
        keyIndex = first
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
                    throw ConcurrentModificationException("Int64MultiMap was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64MultiMap was modified during iteration")
        }
        if (keyIndex < 0) {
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
 * Bounded insertion-ordered `Int64 -> Int64` multi-value map using flat open-addressing key
 * slots and primitive ring buckets. Appending to an existing bucket is frozen (D-065).
 */
public class Int64MultiMap <: Iterable<(Int64, Int64)> {
    internal let limit: Int64
    internal var rows = Array<Int64>()
    private var buckets = Array<Option<Int64RingBucket>>()
    // Maps live entryId -> slot index; freed entryIds chain through slotOfPos via freeHead.
    private var slotOfPos = Array<Int64>()
    private var firstKey: Int64 = -1
    private var lastKey: Int64 = -1
    internal var slots = Array<Int64>()
    private var threshold: Int64 = 0
    private var entryHigh: Int64 = 0
    private var freeHead: Int64 = -1
    private var keyTotal: Int64 = 0
    internal var totalEntries: Int64 = 0
    private var activeToken: ?WeakRef<PackedIteratorToken<Int64MultiMap>> = None
    internal var hasIter: Bool = false

    /// Create an empty multi-map bounded to `maxEntries` total `(key, value)` pairs.
    public init(maxEntries: Int64) {
        if (maxEntries < 0) {
            throw IllegalArgumentException("Int64MultiMap maxEntries must not be negative")
        }
        this.limit = maxEntries
    }

    /// Total number of stored `(key, value)` entries in O(1).
    public prop size: Int64 {
        get() { totalEntries }
    }

    /// Number of distinct keys with at least one value in O(1).
    public prop keyCount: Int64 {
        get() { keyTotal }
    }

    /// Configured total-entry upper bound in O(1).
    public prop maxEntries: Int64 {
        get() { limit }
    }

    /// Whether the map holds zero entries in O(1).
    public prop isEmpty: Bool {
        get() { totalEntries == 0 }
    }

    /// Return whether `key` currently has at least one value.
    public func containsKey(key: Int64): Bool {
        findSlot(key) >= 0
    }

    /// Return the number of values currently mapped to `key` (0 if absent).
    public func valueCount(key: Int64): Int64 {
        let slot = findSlot(key)
        if (slot < 0) {
            return 0
        }
        groupSize(slots[slot] - 1)
    }

    /// Return an independent snapshot of values mapped to `key` (empty if absent).
    public func get(key: Int64): Array<Int64> {
        let slot = findSlot(key)
        if (slot < 0) { return Array<Int64>() }
        snapshot(slots[slot] - 1)
    }

    private func snapshot(id: Int64): Array<Int64> {
        let start = id * GroupStride + 2
        let n = rows[start - 1]
        if (n == 0) { return bucketAt(id).toArray() }
        let values = rows
        // A fixed extent lets cjc unroll the copy without borrowing the row.
        if (n == InlineValues) {
            return Array<Int64>(InlineValues, { i => values[start + i] })
        }
        Array<Int64>(n, { i => values[start + i] })
    }

    private func appendValue(id: Int64, value: Int64): Unit {
        let base = id * GroupStride + 1
        let n = rows[base]
        if (n == 0) {
            bucketAt(id).add(value)
        } else if (n == InlineValues) {
            let ring = Int64RingBucket(rows, base, value)
            if (id >= buckets.size) {
                let next = Array<Option<Int64RingBucket>>(slotOfPos.size, repeat: None)
                if (buckets.size > 0) { buckets.copyTo(next, 0, 0, buckets.size) }
                buckets = next
            }
            buckets[id] = Some(ring)
            rows[base] = 0
        } else {
            rows[base + n + 1] = value
            rows[base] = n + 1
        }
    }

    /// Append `value` under `key`, throwing `IllegalStateException` when `size == maxEntries`.
    @Frozen
    public func add(key: Int64, value: Int64): Unit {
        appendBucket<Unit>(this, key, value, ())
    }

    internal func appendChecked(key: Int64, value: Int64): Unit {
        if (totalEntries == limit) {
            throw IllegalStateException("Int64MultiMap has reached maxEntries (${limit})")
        }
        let slot = probe(key)
        if (slot >= 0 && slots[slot] != 0) {
            appendValue(slots[slot] - 1, value)
        } else {
            let rehashed = ensureSlotCapacity()
            let idx = if (rehashed) { int64FindEmptySlot(slots, key) } else { slot }
            insertGroup(key, value, idx)
        }
        totalEntries++
        if (hasIter) { invalidateIterators() }
    }

    private func insertGroup(key: Int64, value: Int64, idx: Int64): Unit {
        let id = allocKeyId()
        let offset = id * GroupStride
        let rows = this.rows
        rows[offset] = key
        rows[offset + 1] = 1
        rows[offset + 2] = value
        slotOfPos[id] = idx
        slots[idx] = id + 1
        rows[offset + PreviousKey] = lastKey
        rows[offset + NextKey] = -1
        if (lastKey >= 0) {
            rows[lastKey * GroupStride + NextKey] = id
        } else {
            firstKey = id
        }
        lastKey = id
        keyTotal++
    }

    /// Remove and return the first value under `key`, deleting the key group when it empties.
    public func removeFirst(key: Int64): Option<Int64> {
        let slot = findSlot(key)
        if (slot < 0) {
            return None
        }
        let id = slots[slot] - 1
        let base = id * GroupStride + 1
        let n = rows[base]
        let first = if (n == 0) {
            let bucket = bucketAt(id)
            let value = bucket.removeFirst()
            if (bucket.count == 0) { removeKeyAtSlot(slot, id) }
            value
        } else {
            let value = rows[base + 1]
            if (n == 1) {
                removeKeyAtSlot(slot, id)
            } else {
                let values = rows
                for (i in 1..n) { values[base + i] = values[base + i + 1] }
                rows[base] = n - 1
            }
            value
        }
        totalEntries--
        if (hasIter) {
            invalidateIterators()
        }
        Some(first)
    }

    /// Remove all values under `key` and return them as an independent array snapshot.
    public func removeAll(key: Int64): Array<Int64> {
        let slot = findSlot(key)
        if (slot < 0) {
            return Array<Int64>()
        }
        let id = slots[slot] - 1
        let removed = snapshot(id)
        totalEntries -= removed.size
        removeKeyAtSlot(slot, id)
        if (hasIter) {
            invalidateIterators()
        }
        removed
    }

    /// Remove all entries while retaining key-table capacity. Empty clear does not invalidate iterators.
    public func clear(): Unit {
        if (totalEntries == 0) {
            return
        }
        let rows = this.rows
        let slots = this.slots
        let positions = slotOfPos
        var id = firstKey
        while (id >= 0) {
            slots[positions[id]] = 0
            if (rows[id * GroupStride + 1] == 0) { buckets[id] = None }
            id = rows[id * GroupStride + NextKey]
        }
        firstKey = -1
        lastKey = -1
        keyTotal = 0
        totalEntries = 0
        entryHigh = 0
        freeHead = -1
        if (hasIter) {
            invalidateIterators()
        }
    }

    /// Return an independent snapshot of keys in first-insertion order.
    public func keys(): Array<Int64> {
        if (keyTotal == 0) {
            return Array<Int64>()
        }
        let out = Array<Int64>(keyTotal, repeat: 0)
        var id = firstKey
        for (i in 0..keyTotal) {
            out[i] = rows[id * GroupStride]
            id = rows[id * GroupStride + NextKey]
        }
        out
    }

    /// Return an independent snapshot of `(key, value)` pairs in `(key order, value order)`.
    public func toArray(): Array<(Int64, Int64)> {
        if (totalEntries == 0) {
            return Array<(Int64, Int64)>()
        }
        let out = Array<(Int64, Int64)>(totalEntries, repeat: (0, 0))
        var write: Int64 = 0
        var id = firstKey
        while (id >= 0) {
            let key = rows[id * GroupStride]
            for (vIdx in 0..groupSize(id)) {
                out[write] = (key, groupValue(id, vIdx))
                write++
            }
            id = rows[id * GroupStride + NextKey]
        }
        out
    }

    /// Borrow a fast-fail iterator over `(key, value)` pairs in `(key order, value order)`.
    public func iterator(): Iterator<(Int64, Int64)> {
        iteratorFor(None)
    }

    internal func iteratorFor(container: ?Object): Iterator<(Int64, Int64)> {
        let existing: Option<PackedIteratorToken<Int64MultiMap>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = PackedIteratorToken<Int64MultiMap>(this, container)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
        Int64MultiMapIterator(token, firstKey)
    }

    internal func stepAt(id: Int64, valueIndex: Int64): (Int64, Int64, Int64, Int64) {
        let key = rows[id * GroupStride]
        let value = groupValue(id, valueIndex)
        let nextVal = valueIndex + 1
        if (nextVal < groupSize(id)) {
            (key, value, id, nextVal)
        } else {
            (key, value, rows[id * GroupStride + NextKey], 0)
        }
    }

    private func groupSize(id: Int64): Int64 {
        let n = rows[id * GroupStride + 1]
        if (n > 0) { n } else { bucketAt(id).count }
    }

    private func groupValue(id: Int64, index: Int64): Int64 {
        let base = id * GroupStride + 1
        if (rows[base] > 0) { rows[base + 1 + index] } else { bucketAt(id).valueAt(index) }
    }

    private func bucketAt(pos: Int64): Int64RingBucket {
        match (buckets[pos]) {
            case Some(b) => b
            case None => throw IllegalStateException("Int64MultiMap bucket unexpectedly empty")
        }
    }

    private func findSlot(key: Int64): Int64 {
        let slot = probe(key)
        if (slot >= 0 && slots[slot] != 0) { slot } else { -1 }
    }

    // First matching or empty slot; -1 only before the initial table allocation.
    private func probe(key: Int64): Int64 {
        let table = slots
        if (table.size == 0) { return -1 }
        let mask = table.size - 1
        let groups = rows
        var idx = mixInt64(key) & mask
        while (table[idx] != 0 && groups[(table[idx] - 1) * GroupStride] != key) {
            idx = (idx + 1) & mask
        }
        idx
    }

    private func removeKeyAtSlot(slot: Int64, id: Int64): Unit {
        int64BackwardShiftDelete(slots, rows, slotOfPos, slot, keyStride: GroupStride)
        if (rows[id * GroupStride + 1] == 0) { buckets[id] = None }
        slotOfPos[id] = freeHead
        freeHead = id
        let prev = rows[id * GroupStride + PreviousKey]
        let next = rows[id * GroupStride + NextKey]
        if (prev < 0) { firstKey = next } else { rows[prev * GroupStride + NextKey] = next }
        if (next < 0) { lastKey = prev } else { rows[next * GroupStride + PreviousKey] = prev }
        keyTotal--
    }

    private func allocKeyId(): Int64 {
        if (freeHead >= 0) {
            let reuse = freeHead
            freeHead = slotOfPos[reuse]
            return reuse
        }
        if (entryHigh == slotOfPos.size) {
            let newCap = int64EntryCapacity(slotOfPos.size, limit)
            if (newCap > Int64.Max / GroupStride) {
                throw IllegalStateException("Int64MultiMap storage size overflow")
            }
            let nextRows = Array<Int64>(newCap * GroupStride, repeat: 0)
            let nextSlotOfPos = Array<Int64>(newCap, repeat: 0)
            if (entryHigh > 0) {
                rows.copyTo(nextRows, 0, 0, rows.size)
                slotOfPos.copyTo(nextSlotOfPos, 0, 0, entryHigh)
            }
            rows = nextRows
            slotOfPos = nextSlotOfPos
        }
        let fresh = entryHigh
        entryHigh++
        fresh
    }

    private func ensureSlotCapacity(): Bool {
        if (slots.size == 0) {
            let initCap = int64InitialHashCap(limit)
            slots = Array<Int64>(initCap, repeat: 0)
            threshold = int64GrowThreshold(initCap)
            return true
        }
        if (keyTotal >= threshold) {
            // Size the replacement for the rows already allocated, not just the next key.
            var newSlotsCap = int64NextSlotsCap(slots.size)
            while (int64GrowThreshold(newSlotsCap) < slotOfPos.size) {
                newSlotsCap = int64NextSlotsCap(newSlotsCap)
            }
            let next = Array<Int64>(newSlotsCap, repeat: 0)
            let rows = this.rows
            let positions = slotOfPos
            var id = firstKey
            while (id >= 0) {
                let slot = int64FindEmptySlot(next, rows[id * GroupStride])
                next[slot] = id + 1
                positions[id] = slot
                id = rows[id * GroupStride + NextKey]
            }
            slots = next
            threshold = int64GrowThreshold(newSlotsCap)
            return true
        }
        false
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
