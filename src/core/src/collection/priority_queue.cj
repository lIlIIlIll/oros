package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class PqModToken<T> {
    var owner: ?PriorityQueue<T>

    init(owner: PriorityQueue<T>) {
        this.owner = Some(owner)
    }
}

private class PriorityQueueIterator<T> <: Iterator<T> {
    private var token: ?PqModToken<T>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: PqModToken<T>) {
        this.token = Some(token)
    }

    public func next(): Option<T> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(pq) => pq
                case None =>
                    token = None
                    throw ConcurrentModificationException("PriorityQueue was modified during iteration")
            }
            case None => throw ConcurrentModificationException("PriorityQueue was modified during iteration")
        }
        owner.checkReadable("Cannot advance iterator during an active modification")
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
 * Bounded binary min-heap where `compare(a, b) < 0` gives `a` higher priority.
 * Equal-priority order is unspecified. `push` and `pop` locate the target path with read-only
 * comparator calls before mutating the heap, so comparator exceptions leave state unchanged.
 * `toArray()` and `iterator()` expose internal heap order, not sorted order.
 */
public class PriorityQueue<T> <: Iterable<T> {
    private let limit: Int64
    private let comparator: (T, T) -> Int64
    private var heap = Array<Option<T>>()
    private var count: Int64 = 0
    // 0 = idle, -1 = active comparator callback window.
    private var accessState: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<PqModToken<T>> = None

    /// Create an empty min-heap bounded to `maxSize` elements without preallocation.
    /// Negative `maxSize` throws `IllegalArgumentException`.
    public init(maxSize: Int64, compare: (T, T) -> Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("PriorityQueue maxSize must not be negative")
        }
        this.limit = maxSize
        this.comparator = compare
    }

    /// Number of queued elements in O(1); safe to read during comparator callbacks.
    public prop size: Int64 {
        get() { count }
    }

    /// Configured element limit in O(1); safe to read during comparator callbacks.
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Whether the queue is empty in O(1); safe to read during comparator callbacks.
    public prop isEmpty: Bool {
        get() { count == 0 }
    }

    @When[test]
    internal prop heapCapacityForTest: Int64 {
        get() { heap.size }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /// Return the minimum element without removing it, or `None` if empty.
    public func peek(): Option<T> {
        checkReadable("Cannot read PriorityQueue during an active modification")
        if (count == 0) {
            return None
        }
        Some(itemAt(0))
    }

    /// Insert `value` in O(log n). Allocates before calling `compare` and mutates only after
    /// locating the insertion hole, keeping the heap intact on OOM or comparator failure.
    public func push(value: T): Unit {
        checkIdle("Cannot mutate PriorityQueue during an active operation")
        if (count == limit) {
            throw IllegalStateException("PriorityQueue has reached maxSize (${limit})")
        }
        let preparedHeap = if (count == heap.size) {
            let next = Array<Option<T>>(nextOrderCapacity(heap.size, limit), repeat: None)
            if (count > 0) {
                heap.copyTo(next, 0, 0, count)
            }
            next
        } else {
            heap
        }
        let hole = findSiftUpHole(value)
        heap = preparedHeap
        var pos = count
        while (pos > hole) {
            let parent = (pos - 1) >> 1
            heap[pos] = heap[parent]
            pos = parent
        }
        heap[hole] = Some(value)
        count++
        invalidateIterators()
    }

    /// Remove and return the minimum element in O(log n), or `None` if empty.
    /// Locates the sift-down path without mutating storage so comparator failures stay atomic.
    public func pop(): Option<T> {
        checkIdle("Cannot mutate PriorityQueue during an active operation")
        if (count == 0) {
            return None
        }
        let top = itemAt(0)
        if (count == 1) {
            heap[0] = None
            count = 0
            invalidateIterators()
            return Some(top)
        }
        let newCount = count - 1
        let last = itemAt(newCount)
        let (path, depth) = findSiftDownPath(last, newCount)
        var pos: Int64 = 0
        var step: Int64 = 0
        while (step < depth) {
            let goRight = ((path >> UInt64(step)) & 1u64) != 0u64
            let child = (pos << 1) + (if (goRight) { 2 } else { 1 })
            heap[pos] = heap[child]
            pos = child
            step++
        }
        heap[pos] = Some(last)
        heap[newCount] = None
        count = newCount
        invalidateIterators()
        Some(top)
    }

    /// Remove all elements while retaining backing capacity. Empty clear does not invalidate iterators.
    public func clear(): Unit {
        checkIdle("Cannot clear PriorityQueue during an active operation")
        if (count == 0) {
            return
        }
        for (i in 0..count) {
            heap[i] = None
        }
        count = 0
        invalidateIterators()
    }

    /// Return an independent array snapshot in internal heap order (not sorted order).
    public func toArray(): Array<T> {
        checkReadable("Cannot snapshot PriorityQueue during an active modification")
        Array<T>(count, { i => itemAt(i) })
    }

    /// Borrow a fast-fail iterator over internal heap order (not sorted order).
    public func iterator(): Iterator<T> {
        checkReadable("Cannot iterate PriorityQueue during an active modification")
        let existing: Option<PqModToken<T>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = PqModToken<T>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                created
        }
        PriorityQueueIterator<T>(token)
    }

    internal func checkReadable(message: String): Unit {
        if (accessState < 0) {
            throw IllegalStateException(message)
        }
    }

    internal func readUnchecked(index: Int64): T {
        itemAt(index)
    }

    private func checkIdle(message: String): Unit {
        if (accessState != 0) {
            throw IllegalStateException(message)
        }
    }

    private func findSiftUpHole(value: T): Int64 {
        var hole = count
        accessState = -1
        try {
            while (hole > 0) {
                let parent = (hole - 1) >> 1
                if (comparator(value, itemAt(parent)) < 0) {
                    hole = parent
                } else {
                    break
                }
            }
        } finally {
            accessState = 0
        }
        hole
    }

    private func findSiftDownPath(last: T, newCount: Int64): (UInt64, Int64) {
        var i: Int64 = 0
        // LSB-first bit per level: 0 = left child, 1 = right child. Tree depth is <= 62.
        var path: UInt64 = 0u64
        var depth: Int64 = 0
        let half = newCount >> 1
        accessState = -1
        try {
            while (i < half) {
                let left = (i << 1) + 1
                let right = left + 1
                var best = left
                var bestVal = itemAt(left)
                if (right < newCount) {
                    let rightVal = itemAt(right)
                    if (comparator(rightVal, bestVal) < 0) {
                        best = right
                        bestVal = rightVal
                    }
                }
                if (comparator(bestVal, last) < 0) {
                    if (best == right) {
                        path |= (1u64 << UInt64(depth))
                    }
                    depth++
                    i = best
                } else {
                    break
                }
            }
        } finally {
            accessState = 0
        }
        (path, depth)
    }

    private func itemAt(index: Int64): T {
        match (heap[index]) {
            case Some(value) => value
            case None => throw IllegalStateException("PriorityQueue heap slot unexpectedly empty")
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
