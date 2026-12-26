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
        if (cursor >= owner.size) {
            done = true
            token = None
            return None
        }
        let value = owner.readLogical(cursor)
        cursor++
        Some(value)
    }
}

/**
 * Bounded circular double-ended queue backed by `Array<Option<T>>` with strict `capacity <= maxSize`
 * and overflow-free ring indexing. Not thread-safe; does not define content equality/hashCode.
 */
public class BoundedDeque<T> <: Iterable<T> {
    private let limit: Int64
    private var ring = Array<Option<T>>()
    private var head: Int64 = 0
    private var count: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<DequeModToken<T>> = None

    /// Create an empty deque bounded to `maxSize` elements without preallocation.
    /// Negative `maxSize` throws `IllegalArgumentException`.
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("BoundedDeque maxSize must not be negative")
        }
        this.limit = maxSize
    }

    /// Number of stored elements in O(1).
    public prop size: Int64 {
        get() { count }
    }

    /// Configured element limit in O(1).
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Allocated ring-slot count in O(1); always `size <= capacity <= maxSize`.
    public prop capacity: Int64 {
        get() { ring.size }
    }

    /// Whether the deque is empty in O(1).
    public prop isEmpty: Bool {
        get() { count == 0 }
    }

    /// Whether `size == maxSize` in O(1).
    public prop isFull: Bool {
        get() { count == limit }
    }

    /// Push `value` to the front in amortized O(1), throwing `IllegalStateException` when full.
    public func pushFront(value: T): Unit {
        if (count == limit) {
            throw IllegalStateException("BoundedDeque has reached maxSize (${limit})")
        }
        if (count == ring.size) {
            let next = Array<Option<T>>(nextOrderCapacity(ring.size, limit), repeat: None)
            for (i in 0..count) {
                next[i + 1] = ring[slotAt(i)]
            }
            next[0] = Some(value)
            ring = next
            head = 0
        } else {
            head = if (head == 0) { ring.size - 1 } else { head - 1 }
            ring[head] = Some(value)
        }
        count++
        invalidateIterators()
    }

    /// Push `value` to the back in amortized O(1), throwing `IllegalStateException` when full.
    public func pushBack(value: T): Unit {
        if (count == limit) {
            throw IllegalStateException("BoundedDeque has reached maxSize (${limit})")
        }
        if (count == ring.size) {
            let next = Array<Option<T>>(nextOrderCapacity(ring.size, limit), repeat: None)
            for (i in 0..count) {
                next[i] = ring[slotAt(i)]
            }
            next[count] = Some(value)
            ring = next
            head = 0
        } else {
            ring[slotAt(count)] = Some(value)
        }
        count++
        invalidateIterators()
    }

    /// Remove and return the front element, or `None` if empty.
    public func popFront(): Option<T> {
        if (count == 0) {
            return None
        }
        let value = itemAt(head)
        ring[head] = None
        count--
        head = if (count == 0 || head + 1 == ring.size) { 0 } else { head + 1 }
        invalidateIterators()
        Some(value)
    }

    /// Remove and return the back element, or `None` if empty.
    public func popBack(): Option<T> {
        if (count == 0) {
            return None
        }
        let tail = slotAt(count - 1)
        let value = itemAt(tail)
        ring[tail] = None
        count--
        if (count == 0) {
            head = 0
        }
        invalidateIterators()
        Some(value)
    }

    /// Return the front element without removing or invalidating iterators, or `None` if empty.
    public func peekFront(): Option<T> {
        if (count == 0) {
            return None
        }
        Some(itemAt(head))
    }

    /// Return the back element without removing or invalidating iterators, or `None` if empty.
    public func peekBack(): Option<T> {
        if (count == 0) {
            return None
        }
        Some(itemAt(slotAt(count - 1)))
    }

    /// Remove all elements while retaining ring capacity. Empty clear does not invalidate iterators.
    public func clear(): Unit {
        if (count == 0) {
            return
        }
        for (i in 0..count) {
            ring[slotAt(i)] = None
        }
        head = 0
        count = 0
        invalidateIterators()
    }

    /// Return an independent front-to-back array snapshot.
    public func toArray(): Array<T> {
        Array<T>(count, { i => readLogical(i) })
    }

    /// Borrow a fast-fail front-to-back iterator sharing a lazy modification token.
    public func iterator(): Iterator<T> {
        let existing: Option<DequeModToken<T>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = DequeModToken<T>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                created
        }
        BoundedDequeIterator<T>(token)
    }

    internal func readLogical(offset: Int64): T {
        itemAt(slotAt(offset))
    }

    private func slotAt(offset: Int64): Int64 {
        let right = ring.size - head
        if (offset < right) { head + offset } else { offset - right }
    }

    private func itemAt(slot: Int64): T {
        match (ring[slot]) {
            case Some(value) => value
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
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
