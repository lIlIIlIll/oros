package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class Int64RingBucket {
    var data: Array<Int64>
    var head: Int64 = 0
    var count: Int64 = 0

    init(first: Int64) {
        this.data = Array<Int64>(8, repeat: 0)
        this.data[0] = first
        this.count = 1
    }

    func add(value: Int64): Unit {
        if (count == data.size) {
            let next = Array<Int64>(data.size << 1, repeat: 0)
            let right = data.size - head
            if (count <= right) {
                data.copyTo(next, head, 0, count)
            } else {
                data.copyTo(next, head, 0, right)
                data.copyTo(next, 0, right, count - right)
            }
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
        let right = data.size - head
        if (count <= right) {
            data.copyTo(out, head, 0, count)
        } else {
            data.copyTo(out, head, 0, right)
            data.copyTo(out, 0, right, count - right)
        }
        out
    }
}

private class Int64MmModToken {
    var owner: ?Int64MultiMap

    init(owner: Int64MultiMap) {
        this.owner = Some(owner)
    }
}

private class Int64MultiMapIterator <: Iterator<(Int64, Int64)> {
    private var token: ?Int64MmModToken
    private var keyIndex: Int64 = 0
    private var valueIndex: Int64 = 0
    private var done: Bool = false

    init(token: Int64MmModToken) {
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
                    throw ConcurrentModificationException("Int64MultiMap was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64MultiMap was modified during iteration")
        }
        if (keyIndex >= owner.keyCount) {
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
 * slots and primitive ring buckets for O(1) `add` / `removeFirst` (no `@Frozen`; D-063).
 */
public class Int64MultiMap <: Iterable<(Int64, Int64)> {
    private let limit: Int64
    private var keysArr = Array<Int64>()
    private var buckets = Array<Option<Int64RingBucket>>()
    // Maps live entryId -> slot index; freed entryIds chain through slotOfPos via freeHead.
    private var slotOfPos = Array<Int64>()
    private var order = Array<Int64>()
    private var slots = Array<Int64>()
    private var threshold: Int64 = 0
    private var entryHigh: Int64 = 0
    private var freeHead: Int64 = -1
    private var keyTotal: Int64 = 0
    private var totalEntries: Int64 = 0
    private var activeToken: ?WeakRef<Int64MmModToken> = None
    private var hasIter: Bool = false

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
        bucketAt(slots[slot] - 1).count
    }

    /// Return an independent snapshot of values mapped to `key` (empty if absent).
    public func get(key: Int64): Array<Int64> {
        let slot = findSlot(key)
        if (slot < 0) {
            return Array<Int64>()
        }
        bucketAt(slots[slot] - 1).toArray()
    }

    /// Append `value` under `key`, throwing `IllegalStateException` when `size == maxEntries`.
    public func add(key: Int64, value: Int64): Unit {
        if (totalEntries == limit) {
            throw IllegalStateException("Int64MultiMap has reached maxEntries (${limit})")
        }
        let hash = mixInt64(key)
        var emptyIdx: Int64 = -1
        if (keyTotal > 0) {
            let mask = slots.size - 1
            var idx = hash & mask
            while (true) {
                let entry = slots[idx]
                if (entry == 0) {
                    emptyIdx = idx
                    break
                }
                if (keysArr[entry - 1] == key) {
                    bucketAt(entry - 1).add(value)
                    totalEntries++
                    if (hasIter) {
                        invalidateIterators()
                    }
                    return
                }
                idx = (idx + 1) & mask
            }
        }
        let rehashed = ensureSlotCapacity()
        let preparedOrder: ?Array<Int64> = if (keyTotal == order.size) {
            let newCap = int64ArrayGrowCap(order.size, limit)
            let nextOrder = Array<Int64>(newCap, repeat: 0)
            if (keyTotal > 0) {
                order.copyTo(nextOrder, 0, 0, keyTotal)
            }
            Some(nextOrder)
        } else {
            None
        }
        let bucket = Int64RingBucket(value)
        let id = allocKeyId()
        if (let Some(nextOrder) <- preparedOrder) {
            order = nextOrder
        }
        let idx = if (rehashed || emptyIdx < 0) {
            let mask = slots.size - 1
            var probe = hash & mask
            while (slots[probe] != 0) { probe = (probe + 1) & mask }
            probe
        } else {
            emptyIdx
        }
        keysArr[id] = key
        buckets[id] = Some(bucket)
        slotOfPos[id] = idx
        slots[idx] = id + 1
        order[keyTotal] = id
        keyTotal++
        totalEntries++
        if (hasIter) {
            invalidateIterators()
        }
    }

    /// Remove and return the first value under `key`, deleting the key group when it empties.
    public func removeFirst(key: Int64): Option<Int64> {
        let slot = findSlot(key)
        if (slot < 0) {
            return None
        }
        let id = slots[slot] - 1
        let bucket = bucketAt(id)
        let first = bucket.removeFirst()
        totalEntries--
        if (bucket.count == 0) {
            removeKeyAtSlot(slot, id)
        }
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
        let bucket = bucketAt(id)
        let snapshot = bucket.toArray()
        totalEntries -= bucket.count
        removeKeyAtSlot(slot, id)
        if (hasIter) {
            invalidateIterators()
        }
        snapshot
    }

    /// Remove all entries while retaining key-table capacity. Empty clear does not invalidate iterators.
    public func clear(): Unit {
        if (totalEntries == 0) {
            return
        }
        for (i in 0..keyTotal) {
            let id = order[i]
            slots[slotOfPos[id]] = 0
            buckets[id] = None
        }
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
        let ks = keysArr
        let ord = order
        Array<Int64>(keyTotal, { i => ks[ord[i]] })
    }

    /// Return an independent snapshot of `(key, value)` pairs in `(key order, value order)`.
    public func toArray(): Array<(Int64, Int64)> {
        if (totalEntries == 0) {
            return Array<(Int64, Int64)>()
        }
        let out = Array<(Int64, Int64)>(totalEntries, repeat: (0, 0))
        var write: Int64 = 0
        for (kIdx in 0..keyTotal) {
            let id = order[kIdx]
            let key = keysArr[id]
            let bucket = bucketAt(id)
            for (vIdx in 0..bucket.count) {
                out[write] = (key, bucket.valueAt(vIdx))
                write++
            }
        }
        out
    }

    /// Borrow a fast-fail iterator over `(key, value)` pairs in `(key order, value order)`.
    public func iterator(): Iterator<(Int64, Int64)> {
        let existing: Option<Int64MmModToken> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = Int64MmModToken(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
        Int64MultiMapIterator(token)
    }

    internal func stepAt(keyIndex: Int64, valueIndex: Int64): (Int64, Int64, Int64, Int64) {
        let id = order[keyIndex]
        let key = keysArr[id]
        let bucket = bucketAt(id)
        let value = bucket.valueAt(valueIndex)
        let nextVal = valueIndex + 1
        if (nextVal < bucket.count) {
            (key, value, keyIndex, nextVal)
        } else {
            (key, value, keyIndex + 1, 0)
        }
    }

    private func bucketAt(pos: Int64): Int64RingBucket {
        match (buckets[pos]) {
            case Some(b) => b
            case None => throw IllegalStateException("Int64MultiMap bucket unexpectedly empty")
        }
    }

    private func findSlot(key: Int64): Int64 {
        if (keyTotal == 0) {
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

    private func removeKeyAtSlot(slot: Int64, id: Int64): Unit {
        int64BackwardShiftDelete(slots, keysArr, slotOfPos, slot)
        buckets[id] = None
        slotOfPos[id] = freeHead
        freeHead = id
        let pos = int64FindInOrder(order, keyTotal, id)
        let newKeyTotal = keyTotal - 1
        if (newKeyTotal > pos) {
            order.copyTo(order, pos + 1, pos, newKeyTotal - pos)
        }
        keyTotal = newKeyTotal
    }

    private func allocKeyId(): Int64 {
        if (freeHead >= 0) {
            let reuse = freeHead
            freeHead = slotOfPos[reuse]
            return reuse
        }
        if (entryHigh == keysArr.size) {
            let newCap = int64ArrayGrowCap(keysArr.size, limit)
            let nextKeys = Array<Int64>(newCap, repeat: 0)
            let nextBuckets = Array<Option<Int64RingBucket>>(newCap, repeat: None)
            let nextSlotOfPos = Array<Int64>(newCap, repeat: 0)
            if (entryHigh > 0) {
                keysArr.copyTo(nextKeys, 0, 0, entryHigh)
                buckets.copyTo(nextBuckets, 0, 0, entryHigh)
                slotOfPos.copyTo(nextSlotOfPos, 0, 0, entryHigh)
            }
            keysArr = nextKeys
            buckets = nextBuckets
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
            let newSlotsCap = int64NextSlotsCap(slots.size)
            slots = int64RehashOrdered(keysArr, order, keyTotal, slotOfPos, newSlotsCap)
            threshold = int64GrowThreshold(newSlotsCap)
            return true
        }
        false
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
