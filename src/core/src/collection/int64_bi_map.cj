package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class Int64BiMapIterator <: Iterator<(Int64, Int64)> {
    private var token: ?PackedIteratorToken<Int64BiMap>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: PackedIteratorToken<Int64BiMap>) {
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
                    throw ConcurrentModificationException("Int64BiMap was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64BiMap was modified during iteration")
        }
        if (cursor >= owner.count) {
            done = true
            token = None
            return None
        }
        let pair = (owner.keys[cursor], owner.values[cursor])
        cursor++
        Some(pair)
    }
}

/**
 * Bounded strict bijection between unique `Int64` keys and values backed by dual flat
 * open-addressing slot arrays and dense pair storage with O(1) swap-remove (no `@Frozen`; D-063).
 */
public class Int64BiMap <: Iterable<(Int64, Int64)> {
    private let limit: Int64
    internal var keys = Array<Int64>()
    internal var values = Array<Int64>()
    private var fwdSlotOf = Array<Int64>()
    private var revSlotOf = Array<Int64>()
    private var fwdSlots = Array<Int64>()
    private var revSlots = Array<Int64>()
    private var threshold: Int64 = 0
    internal var count: Int64 = 0
    private var activeToken: ?WeakRef<PackedIteratorToken<Int64BiMap>> = None
    private var hasIter: Bool = false

    /// Create an empty bijection bounded to `maxSize` pairs without preallocation.
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("Int64BiMap maxSize must not be negative")
        }
        this.limit = maxSize
    }

    /// Number of stored `(key, value)` pairs in O(1).
    public prop size: Int64 {
        get() { count }
    }

    /// Configured pair upper bound in O(1).
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Whether the bijection holds zero pairs in O(1).
    public prop isEmpty: Bool {
        get() { count == 0 }
    }

    /// Return whether `key` is bound.
    public func containsKey(key: Int64): Bool {
        findFwdSlot(key) >= 0
    }

    /// Return whether `value` is bound.
    public func containsValue(value: Int64): Bool {
        findRevSlot(value) >= 0
    }

    /// Return the value bound to `key`, or `None`.
    public func get(key: Int64): Option<Int64> {
        let slot = findFwdSlot(key)
        if (slot < 0) { None } else { Some(values[fwdSlots[slot] - 1]) }
    }

    /// Return the key bound to `value`, or `None`.
    public func getKey(value: Int64): Option<Int64> {
        let slot = findRevSlot(value)
        if (slot < 0) { None } else { Some(keys[revSlots[slot] - 1]) }
    }

    /// Bind `key` to `value`, rejecting conflicts with another key without eviction.
    public func put(key: Int64, value: Int64): Option<Int64> {
        if (limit == 0) {
            throw IllegalStateException("Int64BiMap has maxSize 0")
        }
        let keyHash = mixInt64(key)
        let valHash = mixInt64(value)
        var fIdx: Int64 = -1
        var rIdx: Int64 = -1
        if (count > 0) {
            let fRes = findSlotOrEmpty(fwdSlots, keys, key, keyHash)
            if (fRes >= 0) {
                return replaceExisting(fwdSlots[fRes] - 1, value, valHash)
            }
            fIdx = -(fRes + 1)
        }
        if (count == limit) {
            throw IllegalStateException("Int64BiMap has reached maxSize (${limit})")
        }
        if (count > 0) {
            let rRes = findSlotOrEmpty(revSlots, values, value, valHash)
            if (rRes >= 0) {
                throw IllegalStateException("Int64BiMap value is already bound to another key")
            }
            rIdx = -(rRes + 1)
        }
        if (ensureCapacityForInsert() || fIdx < 0 || rIdx < 0) {
            fIdx = findEmptyHashed(fwdSlots, keyHash)
            rIdx = findEmptyHashed(revSlots, valHash)
        }
        keys[count] = key
        values[count] = value
        fwdSlotOf[count] = fIdx
        revSlotOf[count] = rIdx
        fwdSlots[fIdx] = count + 1
        revSlots[rIdx] = count + 1
        count++
        if (hasIter) {
            invalidateIterators()
        }
        None
    }

    /// Remove the binding for `key`, returning its value if present.
    public func removeKey(key: Int64): Option<Int64> {
        let fSlot = findFwdSlot(key)
        if (fSlot < 0) {
            return None
        }
        let pos = fwdSlots[fSlot] - 1
        let oldVal = values[pos]
        removeAtPos(pos)
        Some(oldVal)
    }

    /// Remove the binding for `value`, returning its key if present.
    public func removeValue(value: Int64): Option<Int64> {
        let rSlot = findRevSlot(value)
        if (rSlot < 0) {
            return None
        }
        let pos = revSlots[rSlot] - 1
        let oldKey = keys[pos]
        removeAtPos(pos)
        Some(oldKey)
    }

    /// Remove all bindings while retaining backing capacity. Empty clear does not invalidate iterators.
    public func clear(): Unit {
        if (count == 0) {
            return
        }
        for (i in 0..count) {
            fwdSlots[fwdSlotOf[i]] = 0
            revSlots[revSlotOf[i]] = 0
        }
        count = 0
        if (hasIter) {
            invalidateIterators()
        }
    }

    /// Return an independent snapshot of `(key, value)` pairs in unspecified order.
    public func toArray(): Array<(Int64, Int64)> {
        if (count == 0) {
            return Array<(Int64, Int64)>()
        }
        let ks = keys
        let vs = values
        Array<(Int64, Int64)>(count, { i => (ks[i], vs[i]) })
    }

    /// Borrow a fast-fail iterator over `(key, value)` pairs in unspecified order.
    public func iterator(): Iterator<(Int64, Int64)> {
        iteratorFor(None)
    }

    internal func iteratorFor(container: ?Object): Iterator<(Int64, Int64)> {
        let existing: Option<PackedIteratorToken<Int64BiMap>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = PackedIteratorToken<Int64BiMap>(this, container)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
        Int64BiMapIterator(token)
    }

    private func replaceExisting(pos: Int64, value: Int64, valHash: Int64): Option<Int64> {
        let rRes = findSlotOrEmpty(revSlots, values, value, valHash)
        if (rRes >= 0) {
            if (revSlots[rRes] - 1 != pos) {
                throw IllegalStateException("Int64BiMap value is already bound to another key")
            }
            return Some(values[pos])
        }
        let oldVal = values[pos]
        int64BackwardShiftDelete(revSlots, values, revSlotOf, revSlotOf[pos])
        values[pos] = value
        // Backward-shift delete may shift probe chains, so re-find the empty slot with the cached hash.
        let newRSlot = findEmptyHashed(revSlots, valHash)
        revSlotOf[pos] = newRSlot
        revSlots[newRSlot] = pos + 1
        if (hasIter) {
            invalidateIterators()
        }
        Some(oldVal)
    }

    private func findSlotOrEmpty(slots: Array<Int64>, arr: Array<Int64>, target: Int64, hash: Int64): Int64 {
        let mask = slots.size - 1
        var idx = hash & mask
        while (true) {
            let entry = slots[idx]
            if (entry == 0) {
                return -(idx + 1)
            }
            if (arr[entry - 1] == target) {
                return idx
            }
            idx = (idx + 1) & mask
        }
        -1
    }

    private func findEmptyHashed(slots: Array<Int64>, hash: Int64): Int64 {
        let mask = slots.size - 1
        var idx = hash & mask
        while (slots[idx] != 0) {
            idx = (idx + 1) & mask
        }
        idx
    }

    private func removeAtPos(pos: Int64): Unit {
        int64BackwardShiftDelete(fwdSlots, keys, fwdSlotOf, fwdSlotOf[pos])
        int64BackwardShiftDelete(revSlots, values, revSlotOf, revSlotOf[pos])
        let last = count - 1
        if (pos != last) {
            let lastFwdSlot = fwdSlotOf[last]
            let lastRevSlot = revSlotOf[last]
            keys[pos] = keys[last]
            values[pos] = values[last]
            fwdSlotOf[pos] = lastFwdSlot
            revSlotOf[pos] = lastRevSlot
            fwdSlots[lastFwdSlot] = pos + 1
            revSlots[lastRevSlot] = pos + 1
        }
        count = last
        if (hasIter) {
            invalidateIterators()
        }
    }

    private func findFwdSlot(key: Int64): Int64 {
        if (count == 0) {
            return -1
        }
        let mask = fwdSlots.size - 1
        var idx = mixInt64(key) & mask
        while (true) {
            let entry = fwdSlots[idx]
            if (entry == 0) {
                return -1
            }
            if (keys[entry - 1] == key) {
                return idx
            }
            idx = (idx + 1) & mask
        }
        -1
    }

    private func findRevSlot(value: Int64): Int64 {
        if (count == 0) {
            return -1
        }
        let mask = revSlots.size - 1
        var idx = mixInt64(value) & mask
        while (true) {
            let entry = revSlots[idx]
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

    private func ensureCapacityForInsert(): Bool {
        if (count == keys.size) {
            let newCap = int64EntryCapacity(keys.size, limit)
            let nextKeys = Array<Int64>(newCap, repeat: 0)
            let nextValues = Array<Int64>(newCap, repeat: 0)
            let nextFwdOf = Array<Int64>(newCap, repeat: 0)
            let nextRevOf = Array<Int64>(newCap, repeat: 0)
            if (count > 0) {
                keys.copyTo(nextKeys, 0, 0, count)
                values.copyTo(nextValues, 0, 0, count)
                fwdSlotOf.copyTo(nextFwdOf, 0, 0, count)
                revSlotOf.copyTo(nextRevOf, 0, 0, count)
            }
            keys = nextKeys
            values = nextValues
            fwdSlotOf = nextFwdOf
            revSlotOf = nextRevOf
        }
        if (fwdSlots.size == 0) {
            let initCap = int64InitialHashCap(limit)
            let nextFwd = Array<Int64>(initCap, repeat: 0)
            let nextRev = Array<Int64>(initCap, repeat: 0)
            fwdSlots = nextFwd
            revSlots = nextRev
            threshold = int64GrowThreshold(initCap)
            return true
        }
        if (count >= threshold) {
            let newSlotsCap = int64NextSlotsCap(fwdSlots.size)
            let nextFwd = Array<Int64>(newSlotsCap, repeat: 0)
            let nextRev = Array<Int64>(newSlotsCap, repeat: 0)
            int64FillDense(keys, count, nextFwd, fwdSlotOf)
            int64FillDense(values, count, nextRev, revSlotOf)
            fwdSlots = nextFwd
            revSlots = nextRev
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
