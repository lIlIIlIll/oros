package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}

private class VectorModToken<T> {
    var owner: ?Vector<T>

    init(owner: Vector<T>) {
        this.owner = Some(owner)
    }
}

private class VectorIterator<T> <: Iterator<T> {
    private var token: ?VectorModToken<T>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: VectorModToken<T>) {
        this.token = Some(token)
    }

    public func next(): Option<T> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(vec) => vec
                case None =>
                    token = None
                    throw ConcurrentModificationException("Vector was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Vector was modified during iteration")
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
 * Bounded contiguous dynamic array backed by `Array<Option<T>>` so capacity never exceeds `maxSize`
 * and nested `Option` elements remain distinguishable. Not thread-safe; does not implement
 * `std.collection.List<T>` or define content equality/hashCode.
 */
public class Vector<T> <: Iterable<T> {
    private let limit: Int64
    private var items = Array<Option<T>>()
    private var count: Int64 = 0
    // 0 = idle, > 0 = active read-only source/predicate depth.
    private var accessState: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<VectorModToken<T>> = None

    /// Create an empty vector bounded to `maxSize` elements without preallocation.
    /// Negative `maxSize` throws `IllegalArgumentException`.
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("Vector maxSize must not be negative")
        }
        this.limit = maxSize
    }

    /// Number of stored elements in O(1); safe to read during callbacks.
    public prop size: Int64 {
        get() { count }
    }

    /// Configured element limit in O(1); safe to read during callbacks.
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Allocated backing-slot count in O(1); always `size <= capacity <= maxSize`.
    public prop capacity: Int64 {
        get() { items.size }
    }

    /// Whether the vector holds zero elements in O(1); safe to read during callbacks.
    public prop isEmpty: Bool {
        get() { count == 0 }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /// Return element at zero-based `index` in O(1).
    public operator func [](index: Int64): T {
        checkReadable("Cannot read Vector during an active modification")
        checkElementIndex(index)
        itemAt(index)
    }

    /// Replace element at zero-based `index` in O(1), invalidating live iterators even if equal.
    public operator func [](index: Int64, value!: T): Unit {
        checkIdle("Cannot mutate Vector during an active operation")
        checkElementIndex(index)
        items[index] = Some(value)
        invalidateIterators()
    }

    /// Ensure capacity for `additional` more elements without changing `size` or invalidating iterators.
    public func reserve(additional: Int64): Unit {
        checkIdle("Cannot reserve Vector during an active operation")
        if (additional < 0) {
            throw IllegalArgumentException("Vector reserve additional must not be negative")
        }
        if (additional > limit - count) {
            throw IllegalStateException("Vector reserve exceeds maxSize (${limit})")
        }
        if (items.size - count >= additional) {
            return
        }
        let target = growTarget(count + additional)
        items = copyToCapacity(target)
    }

    /// Append `value` in amortized O(1), throwing `IllegalStateException` when full.
    public func add(value: T): Unit {
        checkIdle("Cannot mutate Vector during an active operation")
        if (count == limit) {
            throw IllegalStateException("Vector has reached maxSize (${limit})")
        }
        if (count == items.size) {
            items = copyToCapacity(nextOrderCapacity(items.size, limit))
        }
        items[count] = Some(value)
        count++
        invalidateIterators()
    }

    /// Insert all elements yielded by `source` at `at` atomically. Self-insertion reads a snapshot
    /// of the pre-mutation contents because the pull phase runs under read-only reentry protection.
    public func insertAll(at: Int64, source: Iterable<T>): Int64 {
        checkIdle("Cannot mutate Vector during an active operation")
        if (at < 0 || at > count) {
            throw IndexOutOfBoundsException("Index ${at} out of bounds for insert at size ${count}")
        }
        let staged = stageSource(source, limit - count)
        let buf = match (staged) {
            case Some(list) => list
            case None => return 0
        }
        let added = buf.size
        let needed = count + added
        if (needed > items.size) {
            let next = Array<Option<T>>(growTarget(needed), repeat: None)
            if (at > 0) {
                items.copyTo(next, 0, 0, at)
            }
            for (i in 0..added) {
                next[at + i] = Some(buf[i])
            }
            if (count > at) {
                items.copyTo(next, at, at + added, count - at)
            }
            items = next
        } else {
            var i = count - 1
            while (i >= at) {
                items[i + added] = items[i]
                i--
            }
            for (j in 0..added) {
                items[at + j] = Some(buf[j])
            }
        }
        count = needed
        invalidateIterators()
        added
    }

    /// Remove and return the element at `at` in O(n), clearing the vacated tail slot.
    public func remove(at: Int64): T {
        checkIdle("Cannot mutate Vector during an active operation")
        checkElementIndex(at)
        let removed = itemAt(at)
        let newCount = count - 1
        var i = at
        while (i < newCount) {
            items[i] = items[i + 1]
            i++
        }
        items[newCount] = None
        count = newCount
        invalidateIterators()
        removed
    }

    /// Remove elements matching `predicate` atomically. If `predicate` throws, the vector and its
    /// live iterators remain unchanged.
    public func removeIf(predicate: (T) -> Bool): Int64 {
        checkIdle("Cannot mutate Vector during an active operation")
        if (count == 0) {
            return 0
        }
        let (marksOpt, removedCount) = markMatches(predicate)
        let marks = match (marksOpt) {
            case Some(bits) => bits
            case None => return 0
        }
        var write: Int64 = 0
        for (i in 0..count) {
            if ((marks[i >> 6] & (1u64 << UInt64(i & 63))) == 0u64) {
                if (write != i) {
                    items[write] = items[i]
                }
                write++
            }
        }
        for (i in write..count) {
            items[i] = None
        }
        count = write
        invalidateIterators()
        removedCount
    }

    /// Remove all elements while retaining backing capacity. Empty clear does not invalidate iterators.
    public func clear(): Unit {
        checkIdle("Cannot clear Vector during an active operation")
        if (count == 0) {
            return
        }
        for (i in 0..count) {
            items[i] = None
        }
        count = 0
        invalidateIterators()
    }

    /// Return an independent O(n) array snapshot of stored elements.
    public func toArray(): Array<T> {
        checkReadable("Cannot snapshot Vector during an active modification")
        Array<T>(count, { i => itemAt(i) })
    }

    /// Borrow a fast-fail iterator sharing a lazy modification token.
    public func iterator(): Iterator<T> {
        checkReadable("Cannot iterate Vector during an active modification")
        let existing: Option<VectorModToken<T>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = VectorModToken<T>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                created
        }
        VectorIterator<T>(token)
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

    private func checkElementIndex(index: Int64): Unit {
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
    }

    private func itemAt(index: Int64): T {
        match (items[index]) {
            case Some(value) => value
            case None => throw IllegalStateException("Vector backing slot unexpectedly empty")
        }
    }

    private func growTarget(needed: Int64): Int64 {
        let grown = nextOrderCapacity(items.size, limit)
        if (needed > grown) { needed } else { grown }
    }

    private func copyToCapacity(target: Int64): Array<Option<T>> {
        let next = Array<Option<T>>(target, repeat: None)
        if (count > 0) {
            items.copyTo(next, 0, 0, count)
        }
        next
    }

    private func stageSource(source: Iterable<T>, headroom: Int64): Option<ArrayList<T>> {
        var staged: ?ArrayList<T> = None
        accessState++
        try {
            let it = source.iterator()
            while (let Some(value) <- it.next()) {
                if (headroom == 0) {
                    throw IllegalStateException("Vector insertAll exceeds maxSize (${limit})")
                }
                match (staged) {
                    case Some(buf) =>
                        if (buf.size == headroom) {
                            throw IllegalStateException("Vector insertAll exceeds maxSize (${limit})")
                        }
                        buf.add(value)
                    case None =>
                        // Lazy staging avoids preallocating when source is empty or maxSize is huge.
                        let buf = ArrayList<T>()
                        buf.add(value)
                        staged = Some(buf)
                }
            }
        } finally {
            accessState--
        }
        staged
    }

    private func markMatches(predicate: (T) -> Bool): (Option<Array<UInt64>>, Int64) {
        var marks: ?Array<UInt64> = None
        var removedCount: Int64 = 0
        accessState++
        try {
            for (i in 0..count) {
                if (predicate(itemAt(i))) {
                    let bits = match (marks) {
                        case Some(existing) => existing
                        case None =>
                            let created = Array<UInt64>(((count - 1) >> 6) + 1, repeat: 0u64)
                            marks = Some(created)
                            created
                    }
                    bits[i >> 6] |= (1u64 << UInt64(i & 63))
                    removedCount++
                }
            }
        } finally {
            accessState--
        }
        (marks, removedCount)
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
