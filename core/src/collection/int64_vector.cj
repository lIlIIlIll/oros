package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}

private class Int64VectorModToken {
    var owner: ?Int64Vector

    init(owner: Int64Vector) {
        this.owner = Some(owner)
    }
}

private class Int64VectorIterator <: Iterator<Int64> {
    private var token: ?Int64VectorModToken
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: Int64VectorModToken) {
        this.token = Some(token)
    }

    public func next(): Option<Int64> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(vec) => vec
                case None =>
                    token = None
                    throw ConcurrentModificationException("Int64Vector was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64Vector was modified during iteration")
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
 * Bounded contiguous `Int64` dynamic array backed directly by `Array<Int64>` with no
 * `Option<Int64>` boxing (D-063). Not thread-safe; no `@Frozen` annotations.
 */
public class Int64Vector <: Iterable<Int64> {
    private let limit: Int64
    private var items = Array<Int64>()
    private var count: Int64 = 0
    private var accessState: Int64 = 0
    private var activeToken: ?WeakRef<Int64VectorModToken> = None

    /// Create an empty vector bounded to `maxSize` elements without preallocation.
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("Int64Vector maxSize must not be negative")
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

    /// Return element at zero-based `index` in O(1).
    public operator func [](index: Int64): Int64 {
        if (accessState < 0) {
            throw IllegalStateException("Cannot read Int64Vector during an active modification")
        }
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        items[index]
    }

    /// Replace element at zero-based `index` in O(1), invalidating live iterators even if equal.
    public operator func [](index: Int64, value!: Int64): Unit {
        if (accessState != 0) {
            throw IllegalStateException("Cannot mutate Int64Vector during an active operation")
        }
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        items[index] = value
        if (activeToken.isSome()) {
            invalidateIterators()
        }
    }

    /// Ensure capacity for `additional` more elements without changing `size` or invalidating iterators.
    public func reserve(additional: Int64): Unit {
        checkIdle("Cannot reserve Int64Vector during an active operation")
        if (additional < 0) {
            throw IllegalArgumentException("Int64Vector reserve additional must not be negative")
        }
        if (additional > limit - count) {
            throw IllegalStateException("Int64Vector reserve exceeds maxSize (${limit})")
        }
        if (items.size - count >= additional) {
            return
        }
        items = copyToCapacity(growTarget(count + additional))
    }

    /// Append `value` in amortized O(1), throwing `IllegalStateException` when full.
    public func add(value: Int64): Unit {
        if (accessState != 0) {
            throw IllegalStateException("Cannot mutate Int64Vector during an active operation")
        }
        if (count == limit) {
            throw IllegalStateException("Int64Vector has reached maxSize (${limit})")
        }
        if (count == items.size) {
            items = copyToCapacity(nextOrderCapacity(items.size, limit))
        }
        items[count] = value
        count++
        if (activeToken.isSome()) {
            invalidateIterators()
        }
    }

    /// Insert all elements yielded by `source` at `at` atomically. Self-insertion reads a snapshot.
    public func insertAll(at: Int64, source: Iterable<Int64>): Int64 {
        checkIdle("Cannot mutate Int64Vector during an active operation")
        if (at < 0 || at > count) {
            throw IndexOutOfBoundsException("Index ${at} out of bounds for insert at size ${count}")
        }
        match (source) {
            case arr: Array<Int64> => insertArray(at, arr)
            case _ =>
                match (stageSource(source, limit - count)) {
                    case Some(buf) => insertArray(at, buf.toArray())
                    case None => 0
                }
        }
    }

    /// Remove and return the element at `at` in O(n).
    public func remove(at: Int64): Int64 {
        checkIdle("Cannot mutate Int64Vector during an active operation")
        if (at < 0 || at >= count) {
            throw IndexOutOfBoundsException("Index ${at} out of bounds for size ${count}")
        }
        let removed = items[at]
        let newCount = count - 1
        var i = at
        while (i < newCount) {
            items[i] = items[i + 1]
            i++
        }
        count = newCount
        invalidateIterators()
        removed
    }

    /// Remove elements matching `predicate` atomically; predicate failure leaves state and iterators intact.
    public func removeIf(predicate: (Int64) -> Bool): Int64 {
        checkIdle("Cannot mutate Int64Vector during an active operation")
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
        count = write
        invalidateIterators()
        removedCount
    }

    /// Remove all elements while retaining backing capacity. Empty clear does not invalidate iterators.
    public func clear(): Unit {
        checkIdle("Cannot clear Int64Vector during an active operation")
        if (count == 0) {
            return
        }
        count = 0
        if (activeToken.isSome()) {
            invalidateIterators()
        }
    }

    /// Return an independent O(n) array snapshot of stored elements.
    public func toArray(): Array<Int64> {
        checkReadable("Cannot snapshot Int64Vector during an active modification")
        if (count == 0) {
            return Array<Int64>()
        }
        let out = Array<Int64>(count, repeat: 0)
        items.copyTo(out, 0, 0, count)
        out
    }

    /// Borrow a fast-fail iterator sharing a lazy modification token.
    public func iterator(): Iterator<Int64> {
        checkReadable("Cannot iterate Int64Vector during an active modification")
        let existing: Option<Int64VectorModToken> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = Int64VectorModToken(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                created
        }
        Int64VectorIterator(token)
    }

    internal func checkReadable(message: String): Unit {
        if (accessState < 0) {
            throw IllegalStateException(message)
        }
    }

    internal func readUnchecked(index: Int64): Int64 {
        items[index]
    }

    private func insertArray(at: Int64, src: Array<Int64>): Int64 {
        let added = src.size
        if (added == 0) {
            return 0
        }
        if (added > limit - count) {
            throw IllegalStateException("Int64Vector insertAll exceeds maxSize (${limit})")
        }
        let needed = count + added
        if (needed > items.size) {
            let next = Array<Int64>(growTarget(needed), repeat: 0)
            if (at > 0) {
                items.copyTo(next, 0, 0, at)
            }
            src.copyTo(next, 0, at, added)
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
            src.copyTo(items, 0, at, added)
        }
        count = needed
        invalidateIterators()
        added
    }

    private func checkIdle(message: String): Unit {
        if (accessState != 0) {
            throw IllegalStateException(message)
        }
    }

    private func growTarget(needed: Int64): Int64 {
        let grown = nextOrderCapacity(items.size, limit)
        if (needed > grown) { needed } else { grown }
    }

    private func copyToCapacity(target: Int64): Array<Int64> {
        let next = Array<Int64>(target, repeat: 0)
        if (count > 0) {
            items.copyTo(next, 0, 0, count)
        }
        next
    }

    private func stageSource(source: Iterable<Int64>, headroom: Int64): Option<ArrayList<Int64>> {
        var staged: ?ArrayList<Int64> = None
        accessState++
        try {
            let it = source.iterator()
            while (let Some(value) <- it.next()) {
                if (headroom == 0) {
                    throw IllegalStateException("Int64Vector insertAll exceeds maxSize (${limit})")
                }
                match (staged) {
                    case Some(buf) =>
                        if (buf.size == headroom) {
                            throw IllegalStateException("Int64Vector insertAll exceeds maxSize (${limit})")
                        }
                        buf.add(value)
                    case None =>
                        let buf = ArrayList<Int64>()
                        buf.add(value)
                        staged = Some(buf)
                }
            }
        } finally {
            accessState--
        }
        staged
    }

    private func markMatches(predicate: (Int64) -> Bool): (Option<Array<UInt64>>, Int64) {
        var marks: ?Array<UInt64> = None
        var removedCount: Int64 = 0
        accessState++
        try {
            for (i in 0..count) {
                if (predicate(items[i])) {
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
