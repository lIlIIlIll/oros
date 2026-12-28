package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class DequeModToken<T> {
    var owner: ?BoundedDeque<T>

    init(owner: BoundedDeque<T>) {
        this.owner = Some(owner)
    }
}

private class BoundedDequeIterator<T> <: Iterator<T> {
    private var token: ?DequeModToken<T>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: DequeModToken<T>) {
        this.token = Some(token)
    }

    @Frozen
    public func next(): Option<T> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(dq) => dq
                case None =>
                    token = None
                    throw ConcurrentModificationException("BoundedDeque was modified during iteration")
            }
            case None => throw ConcurrentModificationException("BoundedDeque was modified during iteration")
        }
        let idx = cursor
        if (idx >= owner.count) {
            done = true
            token = None
            return None
        }
        let ring = owner.ring
        let head = owner.head
        let right = ring.size - head
        let slot = if (idx < right) { head + idx } else { idx - right }
        let value = match (ring[slot]) {
            case Some(v) => v
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
        cursor = idx + 1
        Some(value)
    }
}

/**
 * Bounded circular double-ended queue backed by `Array<Option<T>>` with strict `capacity <= maxSize`
 * and overflow-free ring indexing. Not thread-safe; does not define content equality/hashCode.
 */
public class BoundedDeque<T> <: Iterable<T> {
    private let limit: Int64
    internal var ring = Array<Option<T>>()
    internal var head: Int64 = 0
    internal var count: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<DequeModToken<T>> = None
    // Tracks live weak token without exposing DequeModToken/WeakRef inside @Frozen mutator bodies (D-063).
    private var hasIter: Bool = false

    /// Create an empty deque bounded to `maxSize` elements without preallocation.
    /// Negative `maxSize` throws `IllegalArgumentException`.
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("BoundedDeque maxSize must not be negative")
        }
        this.limit = maxSize
    }

    /// Number of stored elements in O(1).
    @Frozen
    public prop size: Int64 {
        get() { count }
    }

    /// Configured element limit in O(1).
    @Frozen
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Allocated ring-slot count in O(1); always `size <= capacity <= maxSize`.
    @Frozen
    public prop capacity: Int64 {
        get() { ring.size }
    }

    /// Whether the deque is empty in O(1).
    @Frozen
    public prop isEmpty: Bool {
        get() { count == 0 }
    }

    /// Whether `size == maxSize` in O(1).
    @Frozen
    public prop isFull: Bool {
        get() { count == limit }
    }

    /// Push `value` to the front in amortized O(1), throwing `IllegalStateException` when full.
    @Frozen
    public func pushFront(value: T): Unit {
        if (count == limit) {
            throw IllegalStateException("BoundedDeque has reached maxSize (${limit})")
        }
        if (count == ring.size) {
            growPushFront(value)
            return
        }
        head = if (head == 0) { ring.size - 1 } else { head - 1 }
        ring[head] = Some(value)
        count++
        if (hasIter) {
            invalidateIterators()
        }
    }

    /// Push `value` to the back in amortized O(1), throwing `IllegalStateException` when full.
    @Frozen
    public func pushBack(value: T): Unit {
        if (count == limit) {
            throw IllegalStateException("BoundedDeque has reached maxSize (${limit})")
        }
        if (count == ring.size) {
            growPushBack(value)
            return
        }
        let right = ring.size - head
        let slot = if (count < right) { head + count } else { count - right }
        ring[slot] = Some(value)
        count++
        if (hasIter) {
            invalidateIterators()
        }
    }

    /// Remove and return the front element, or `None` if empty.
    @Frozen
    public func popFront(): Option<T> {
        if (count == 0) {
            return None
        }
        let value = match (ring[head]) {
            case Some(v) => v
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
        ring[head] = None
        count--
        head = if (count == 0 || head + 1 == ring.size) { 0 } else { head + 1 }
        if (hasIter) {
            invalidateIterators()
        }
        Some(value)
    }

    /// Remove and return the back element, or `None` if empty.
    @Frozen
    public func popBack(): Option<T> {
        if (count == 0) {
            return None
        }
        let offset = count - 1
        let right = ring.size - head
        let tail = if (offset < right) { head + offset } else { offset - right }
        let value = match (ring[tail]) {
            case Some(v) => v
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
        ring[tail] = None
        count--
        if (count == 0) {
            head = 0
        }
        if (hasIter) {
            invalidateIterators()
        }
        Some(value)
    }

    /// Return the front element without removing or invalidating iterators, or `None` if empty.
    @Frozen
    public func peekFront(): Option<T> {
        if (count == 0) {
            return None
        }
        ring[head]
    }

    /// Return the back element without removing or invalidating iterators, or `None` if empty.
    @Frozen
    public func peekBack(): Option<T> {
        if (count == 0) {
            return None
        }
        let offset = count - 1
        let right = ring.size - head
        let tail = if (offset < right) { head + offset } else { offset - right }
        ring[tail]
    }

    /// Remove all elements while retaining ring capacity. Empty clear does not invalidate iterators.
    @Frozen
    public func clear(): Unit {
        if (count == 0) {
            return
        }
        let right = ring.size - head
        for (i in 0..count) {
            let slot = if (i < right) { head + i } else { i - right }
            ring[slot] = None
        }
        head = 0
        count = 0
        if (hasIter) {
            invalidateIterators()
        }
    }

    /// Return an independent front-to-back array snapshot.
    public func toArray(): Array<T> {
        if (count < 4) { return Array<T>(count, { i => readLogical(i) }) }
        // Match the declared slot type, never the dynamic type of an element.
        let result = match (ring) {
            case slots: Array<Option<Int64>> => snapshotInt64(slots, head, count) as Array<T>
            case slots: Array<Option<UInt64>> => snapshotUInt64(slots, head, count) as Array<T>
            case slots: Array<Option<Int32>> => snapshotInt32(slots, head, count) as Array<T>
            case slots: Array<Option<Float64>> => snapshotFloat64(slots, head, count) as Array<T>
            case slots: Array<Option<String>> => snapshotString(slots, head, count) as Array<T>
            case _ => return Array<T>(count, { i => readLogical(i) })
        }
        match (result) {
            case Some(items) => items
            case None => throw IllegalStateException("Inconsistent snapshot type")
        }
    }

    /// Borrow a fast-fail front-to-back iterator sharing a lazy modification token.
    @Frozen
    public func iterator(): Iterator<T> {
        BoundedDequeIterator<T>(borrowToken())
    }

    private func borrowToken(): DequeModToken<T> {
        let existing: Option<DequeModToken<T>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        match (existing) {
            case Some(live) => live
            case None =>
                let created = DequeModToken<T>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
    }

    internal func growPushFront(value: T): Unit {
        grow(value, 1)
    }

    internal func growPushBack(value: T): Unit {
        grow(value, 0)
    }

    // Called only on a full ring. offset is the number of new slots before the old sequence.
    private func grow(value: T, offset: Int64): Unit {
        if (count > 0 && count <= 8 && let Some(q) <- (this as BoundedDeque<String>) &&
            let Some(item) <- (value as String)) {
            growStrings(q, item, offset)
            return
        }
        let target = nextOrderCapacity(count, limit)
        if (count == 0) {
            let next = Array<Option<T>>(target, repeat: None)
            next[0] = Some(value)
            ring = next
        } else {
            // Growth adds at most count slots. Overlap the slices so only [head, head + gap)
            // needs replacing, leaving the old ring untouched until the new one is complete.
            let gap = target - count
            let split = min(head, count - gap)
            let next = ring.slice(0, split + gap).concat(ring.slice(split, count - split))
            clearGap(next, head + 1 - offset, gap - 1)
            next[if (offset == 1) { head + gap - 1 } else { head }] = Some(value)
            ring = next
            head = head + gap - offset
        }
        count++
        invalidateIterators()
    }

    // Discard all duplicated references before publication, doubling the cleared prefix.
    private func clearGap(next: Array<Option<T>>, start: Int64, length: Int64): Unit {
        if (length == 0) { return }
        next[start] = None
        var cleared = 1
        while (cleared < length) {
            let chunk = min(cleared, length - cleared)
            next.copyTo(next, start, start + cleared, chunk)
            cleared += chunk
        }
    }

    private func growStrings(q: BoundedDeque<String>, value: String, offset: Int64): Unit {
        let next = Array<Option<String>>(nextOrderCapacity(q.count, q.limit), repeat: None)
        let right = q.count - q.head
        q.ring.copyTo(next, q.head, offset, right)
        if (q.head > 0) { q.ring.copyTo(next, 0, offset + right, q.head) }
        next[if (offset == 1) { 0 } else { q.count }] = Some(value)
        q.ring = next
        q.head = 0
        q.count++
        q.invalidateIterators()
    }

    internal func readLogical(offset: Int64): T {
        match (ring[slotAt(offset)]) {
            case Some(value) => value
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
    }

    private func slotAt(offset: Int64): Int64 {
        let right = ring.size - head
        if (offset < right) { head + offset } else { offset - right }
    }

    internal func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.owner = None
            }
            activeToken = None
        }
        hasIter = false
    }
}

// Concrete loops keep slot access and Option unwrapping out of the shared generic loop.
private func snapshotInt64(slots: Array<Option<Int64>>, head: Int64, count: Int64): Array<Int64> {
    let right = slots.size - head
    Array<Int64>(count, { i =>
        let index = if (i < right) { head + i } else { i - right }
        match (slots[index]) {
            case Some(item) => item
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
    })
}

private func snapshotUInt64(slots: Array<Option<UInt64>>, head: Int64, count: Int64): Array<UInt64> {
    let right = slots.size - head
    Array<UInt64>(count, { i =>
        let index = if (i < right) { head + i } else { i - right }
        match (slots[index]) {
            case Some(item) => item
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
    })
}

private func snapshotInt32(slots: Array<Option<Int32>>, head: Int64, count: Int64): Array<Int32> {
    let right = slots.size - head
    Array<Int32>(count, { i =>
        let index = if (i < right) { head + i } else { i - right }
        match (slots[index]) {
            case Some(item) => item
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
    })
}

private func snapshotFloat64(slots: Array<Option<Float64>>, head: Int64, count: Int64): Array<Float64> {
    let right = slots.size - head
    Array<Float64>(count, { i =>
        let index = if (i < right) { head + i } else { i - right }
        match (slots[index]) {
            case Some(item) => item
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
    })
}

private func snapshotString(slots: Array<Option<String>>, head: Int64, count: Int64): Array<String> {
    let right = slots.size - head
    Array<String>(count, { i =>
        let index = if (i < right) { head + i } else { i - right }
        match (slots[index]) {
            case Some(item) => item
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
    })
}
