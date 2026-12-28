package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class Int64MultiSetIterator <: Iterator<(Int64, Int64)> {
    private var token: ?PackedIteratorToken<Int64MultiSet>
    private var slot: Int64 = 0
    private var done: Bool = false

    init(token: PackedIteratorToken<Int64MultiSet>) {
        this.token = Some(token)
    }

    public func next(): Option<(Int64, Int64)> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(ms) => ms
                case None =>
                    token = None
                    throw ConcurrentModificationException("Int64MultiSet was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64MultiSet was modified during iteration")
        }
        let counts = owner.counts
        let size = counts.size
        var i = slot
        while (i < size) {
            let freq = counts[i]
            if (freq != 0) {
                slot = i + 1
                return Some((owner.keys[i], freq))
            }
            i++
        }
        done = true
        token = None
        None
    }
}

/**
 * Bounded `Int64` multiset backed by flat open-addressing `keys`/`counts` arrays (`counts[slot] == 0`
 * denotes empty, so key `0` works without a sentinel flag; no `@Frozen`, D-063).
 */
public class Int64MultiSet <: Iterable<(Int64, Int64)> {
    private let limit: Int64
    internal var keys = Array<Int64>()
    internal var counts = Array<Int64>()
    private var threshold: Int64 = 0
    private var distinct: Int64 = 0
    private var total: Int64 = 0
    private var activeToken: ?WeakRef<PackedIteratorToken<Int64MultiSet>> = None
    private var hasIter: Bool = false

    /// Create an empty multiset bounded to `maxDistinct` unique `Int64` items without preallocation.
    public init(maxDistinct: Int64) {
        if (maxDistinct < 0) {
            throw IllegalArgumentException("Int64MultiSet maxDistinct must not be negative")
        }
        this.limit = maxDistinct
    }

    /// Number of unique items currently stored in O(1).
    public prop distinctSize: Int64 {
        get() { distinct }
    }

    /// Sum of counts across all stored items in O(1).
    public prop totalCount: Int64 {
        get() { total }
    }

    /// Configured distinct-item upper bound in O(1).
    public prop maxDistinct: Int64 {
        get() { limit }
    }

    /// Whether the multiset holds zero items in O(1).
    public prop isEmpty: Bool {
        get() { total == 0 }
    }

    /// Return whether `item` has a positive count.
    public func contains(item: Int64): Bool {
        findSlot(item) >= 0
    }

    /// Return the current count for `item` (0 if absent).
    public func count(item: Int64): Int64 {
        let slot = findSlot(item)
        if (slot < 0) { 0 } else { counts[slot] }
    }

    /// Increment `item` by `delta` and return its new count.
    /// Throws `OverflowException` before capacity checks if `totalCount` would exceed `Int64.Max`.
    public func add(item: Int64, delta!: Int64 = 1): Int64 {
        if (delta < 0) {
            throw IllegalArgumentException("Int64MultiSet add delta must not be negative")
        }
        if (delta == 0) {
            return count(item)
        }
        if (delta > 0x7fff_ffff_ffff_ffff - total) {
            throw OverflowException("Int64MultiSet totalCount overflow")
        }
        let hash = mixInt64(item)
        if (distinct < threshold) {
            let counts = this.counts
            let keys = this.keys
            let mask = counts.size - 1
            var idx = hash & mask
            while (true) {
                let freq = counts[idx]
                if (freq == 0) {
                    if (distinct == limit) {
                        throw IllegalStateException("Int64MultiSet has reached maxDistinct (${limit})")
                    }
                    keys[idx] = item
                    counts[idx] = delta
                    distinct++
                    total += delta
                    if (hasIter) {
                        invalidateIterators()
                    }
                    return delta
                }
                if (keys[idx] == item) {
                    let updated = freq + delta
                    counts[idx] = updated
                    total += delta
                    if (hasIter) {
                        invalidateIterators()
                    }
                    return updated
                }
                idx = (idx + 1) & mask
            }
        }
        if (distinct > 0) {
            let slot = findSlotHashed(item, hash)
            if (slot >= 0) {
                let updated = counts[slot] + delta
                counts[slot] = updated
                total += delta
                if (hasIter) {
                    invalidateIterators()
                }
                return updated
            }
        }
        if (distinct == limit) {
            throw IllegalStateException("Int64MultiSet has reached maxDistinct (${limit})")
        }
        ensureCapacityForInsert()
        let mask = counts.size - 1
        var idx = hash & mask
        while (counts[idx] != 0) {
            idx = (idx + 1) & mask
        }
        keys[idx] = item
        counts[idx] = delta
        distinct++
        total += delta
        if (hasIter) {
            invalidateIterators()
        }
        delta
    }

    /// Decrement `item` by up to `delta`, pruning when it reaches zero, and return the amount removed.
    public func remove(item: Int64, delta!: Int64 = 1): Int64 {
        if (delta < 0) {
            throw IllegalArgumentException("Int64MultiSet remove delta must not be negative")
        }
        if (delta == 0 || distinct == 0) {
            return 0
        }
        let slot = findSlot(item)
        if (slot < 0) {
            return 0
        }
        let prev = counts[slot]
        if (prev <= delta) {
            deleteSlot(slot)
            distinct--
            total -= prev
            if (hasIter) {
                invalidateIterators()
            }
            return prev
        }
        counts[slot] = prev - delta
        total -= delta
        if (hasIter) {
            invalidateIterators()
        }
        delta
    }

    /// Remove all occurrences of `item` and return the removed count (0 if absent).
    public func removeAll(item: Int64): Int64 {
        let slot = findSlot(item)
        if (slot < 0) {
            return 0
        }
        let removed = counts[slot]
        deleteSlot(slot)
        distinct--
        total -= removed
        if (hasIter) {
            invalidateIterators()
        }
        removed
    }

    /// Remove all items while retaining backing capacity. Empty clear does not invalidate iterators.
    public func clear(): Unit {
        if (distinct == 0) {
            return
        }
        for (i in 0..counts.size) {
            counts[i] = 0
        }
        distinct = 0
        total = 0
        if (hasIter) {
            invalidateIterators()
        }
    }

    /// Return an independent snapshot of `(item, count)` pairs in unspecified order.
    public func toArray(): Array<(Int64, Int64)> {
        if (distinct == 0) {
            return Array<(Int64, Int64)>()
        }
        let out = Array<(Int64, Int64)>(distinct, repeat: (0, 0))
        var write: Int64 = 0
        for (i in 0..counts.size) {
            if (counts[i] != 0) {
                out[write] = (keys[i], counts[i])
                write++
            }
        }
        out
    }

    /// Borrow a fast-fail iterator over `(item, count)` pairs in unspecified order.
    public func iterator(): Iterator<(Int64, Int64)> {
        iteratorFor(None)
    }

    internal func iteratorFor(container: ?Object): Iterator<(Int64, Int64)> {
        let existing: Option<PackedIteratorToken<Int64MultiSet>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = PackedIteratorToken<Int64MultiSet>(this, container)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
        Int64MultiSetIterator(token)
    }


    private func findSlot(item: Int64): Int64 {
        if (distinct == 0) {
            return -1
        }
        findSlotHashed(item, mixInt64(item))
    }

    private func findSlotHashed(item: Int64, hash: Int64): Int64 {
        let mask = counts.size - 1
        var idx = hash & mask
        while (true) {
            let freq = counts[idx]
            if (freq == 0) {
                return -1
            }
            if (keys[idx] == item) {
                return idx
            }
            idx = (idx + 1) & mask
        }
        -1
    }

    private func deleteSlot(startHole: Int64): Unit {
        let mask = counts.size - 1
        var hole = startHole
        counts[hole] = 0
        var scan = (hole + 1) & mask
        while (counts[scan] != 0) {
            let ideal = mixInt64(keys[scan]) & mask
            if (((scan - ideal) & mask) >= ((scan - hole) & mask)) {
                keys[hole] = keys[scan]
                counts[hole] = counts[scan]
                counts[scan] = 0
                hole = scan
            }
            scan = (scan + 1) & mask
        }
    }

    private func ensureCapacityForInsert(): Unit {
        if (counts.size == 0) {
            let initCap = int64InitialHashCap(limit)
            keys = Array<Int64>(initCap, repeat: 0)
            counts = Array<Int64>(initCap, repeat: 0)
            threshold = int64GrowThreshold(initCap)
            return
        }
        if (distinct < threshold) {
            return
        }
        let newCap = int64NextSlotsCap(counts.size)
        let newMask = newCap - 1
        let nextKeys = Array<Int64>(newCap, repeat: 0)
        let nextCounts = Array<Int64>(newCap, repeat: 0)
        for (i in 0..counts.size) {
            let freq = counts[i]
            if (freq != 0) {
                let k = keys[i]
                var idx = mixInt64(k) & newMask
                while (nextCounts[idx] != 0) {
                    idx = (idx + 1) & newMask
                }
                nextKeys[idx] = k
                nextCounts[idx] = freq
            }
        }
        keys = nextKeys
        counts = nextCounts
        threshold = int64GrowThreshold(newCap)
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
