package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class Int64PriorityQueueIterator <: Iterator<Int64> {
    private var token: ?PackedIteratorToken<Int64PriorityQueue>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: PackedIteratorToken<Int64PriorityQueue>) {
        this.token = Some(token)
    }

    public func next(): Option<Int64> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(pq) => pq
                case None =>
                    token = None
                    throw ConcurrentModificationException("Int64PriorityQueue was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64PriorityQueue was modified during iteration")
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
 * Bounded binary min-heap over primitive `Int64` values in natural ascending order (no `Option`
 * boxing, no comparator closure overhead, no `@Frozen`; D-063). `toArray()` and `iterator()`
 * expose internal heap order, not sorted order.
 */
public class Int64PriorityQueue <: Iterable<Int64> {
    private let limit: Int64
    private var heap = Array<Int64>()
    private var count: Int64 = 0
    private var activeToken: ?WeakRef<PackedIteratorToken<Int64PriorityQueue>> = None

    /// Create an empty min-heap bounded to `maxSize` elements without preallocation.
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("Int64PriorityQueue maxSize must not be negative")
        }
        this.limit = maxSize
    }

    /// Number of queued elements in O(1).
    public prop size: Int64 {
        get() { count }
    }

    /// Configured element limit in O(1).
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Whether the queue is empty in O(1).
    public prop isEmpty: Bool {
        get() { count == 0 }
    }

    /// Return the minimum element without removing it, or `None` if empty.
    public func peek(): Option<Int64> {
        if (count == 0) {
            return None
        }
        Some(heap[0])
    }

    /// Insert `value` in O(log n), throwing `IllegalStateException` when full.
    public func push(value: Int64): Unit {
        if (count == limit) {
            throw IllegalStateException("Int64PriorityQueue has reached maxSize (${limit})")
        }
        if (count == heap.size) {
            let next = Array<Int64>(nextOrderCapacity(heap.size, limit), repeat: 0)
            if (count > 0) {
                heap.copyTo(next, 0, 0, count)
            }
            heap = next
        }
        let slots = heap
        var pos = count
        while (pos > 0) {
            let parent = (pos - 1) >> 1
            let parentVal = slots[parent]
            if (value < parentVal) {
                slots[pos] = parentVal
                pos = parent
            } else {
                break
            }
        }
        slots[pos] = value
        count++
        if (activeToken.isSome()) {
            invalidateIterators()
        }
    }

    /// Remove and return the minimum element in O(log n), or `None` if empty.
    public func pop(): Option<Int64> {
        if (count == 0) {
            return None
        }
        let slots = heap
        let top = slots[0]
        let newCount = count - 1
        if (newCount > 0) {
            let last = slots[newCount]
            let half = newCount >> 1
            var pos: Int64 = 0
            while (pos < half) {
                let left = (pos << 1) + 1
                let right = left + 1
                let leftVal = slots[left]
                let rightVal = if (right < newCount) { slots[right] } else { leftVal }
                let takeRight = rightVal < leftVal
                let best = if (takeRight) { right } else { left }
                let bestVal = if (takeRight) { rightVal } else { leftVal }
                if (bestVal < last) {
                    slots[pos] = bestVal
                    pos = best
                } else {
                    break
                }
            }
            slots[pos] = last
        }
        count = newCount
        if (activeToken.isSome()) {
            invalidateIterators()
        }
        Some(top)
    }

    /// Remove all elements while retaining backing capacity. Empty clear does not invalidate iterators.
    public func clear(): Unit {
        if (count == 0) {
            return
        }
        count = 0
        if (activeToken.isSome()) {
            invalidateIterators()
        }
    }

    /// Return an independent array snapshot in internal heap order (not sorted order).
    public func toArray(): Array<Int64> {
        if (count == 0) {
            return Array<Int64>()
        }
        let out = Array<Int64>(count, repeat: 0)
        heap.copyTo(out, 0, 0, count)
        out
    }

    /// Borrow a fast-fail iterator over internal heap order (not sorted order).
    public func iterator(): Iterator<Int64> {
        iteratorFor(None)
    }

    internal func iteratorFor(container: ?Object): Iterator<Int64> {
        let existing: Option<PackedIteratorToken<Int64PriorityQueue>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = PackedIteratorToken<Int64PriorityQueue>(this, container)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                created
        }
        Int64PriorityQueueIterator(token)
    }

    internal func readUnchecked(index: Int64): Int64 {
        heap[index]
    }

    private func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.invalidate()
            }
            activeToken = None
        }
    }
}
