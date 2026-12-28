package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}

internal func packedVectorCapacity(current: Int64, needed: Int64, limit: Int64): Int64 {
    if (current == 0) { return max(needed, min(4, limit)) }
    // Bound the number of early copies, then double without exceeding the limit.
    let grown = if (current < 512) { min(current * 8, limit) } else { int64ArrayGrowCap(current, limit) }
    max(needed, grown)
}

internal class Int64VectorModToken {
    var owner: ?Int64Vector
    var container: ?Object = None

    init(owner: Int64Vector) {
        this.owner = Some(owner)
    }
}

// A concrete instantiation keeps next() visible to an optimized cross-package for loop.
internal class Int64VectorIterator<T> <: Iterator<Int64> {
    private var token: ?Int64VectorModToken
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: Int64VectorModToken) {
        this.token = Some(token)
    }

    @Frozen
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
        if (cursor >= owner.count) {
            done = true
            token = None
            return None
        }
        let value = owner.items[cursor]
        cursor++
        Some(value)
    }
}

// As with BitSet, use generic bodies for cross-package array access on cjc 1.3.
@Frozen
internal func vectorFilter<T>(vec: Int64Vector, predicate: (Int64) -> Bool, _: T): Int64 {
    if (vec.accessState != 0) {
        throw IllegalStateException("Cannot mutate Int64Vector during an active operation")
    }
    vec.accessState++
    try {
        vectorMark<T>(vec, vec.items, vec.count, predicate)
    } finally {
        vec.accessState--
    }
}

@Frozen
internal func vectorMark<T>(vec: Int64Vector, buf: Array<Int64>, total: Int64, predicate: (Int64) -> Bool): Int64 {
    var i: Int64 = 0
    while (i < total && !predicate(buf[i])) { i++ }
    if (i == total) { return 0 }
    // Do not touch live storage until every predicate has returned successfully.
    let marks = Array<UInt64>(((total - 1) >> 6) + 1, repeat: 0u64)
    marks[i >> 6] = 1u64 << UInt64(i & 63)
    i++
    while (i < total) {
        if (predicate(buf[i])) {
            marks[i >> 6] |= 1u64 << UInt64(i & 63)
        }
        i++
    }
    vec.compact(marks)
}

@Frozen
@OverflowWrapping
internal func vectorRead<T>(items: Array<T>, count: Int64, index: Int64): T {
    if (UInt64(index) >= UInt64(count)) {
        throwVectorIndex(index, count)
    }
    items[index]
}

internal func throwVectorIndex(index: Int64, count: Int64): Nothing {
    throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
}

@Frozen
@OverflowWrapping
internal func vectorWrite<T>(vec: Int64Vector, index: Int64, value: Int64, _: T): Unit {
    if (vec.accessState != 0 || UInt64(index) >= UInt64(vec.count) || vec.hasIter) {
        vec.replaceChecked(index, value)
        return
    }
    vec.items[index] = value
}

@Frozen
internal func vectorAppend<T>(vec: Int64Vector, value: Int64, _: T): Unit {
    let index = vec.count
    let items = vec.items
    if (vec.accessState != 0 || index == items.size || vec.hasIter) {
        vec.appendChecked(value)
        return
    }
    items[index] = value
    vec.count = index + 1
}

/**
 * Bounded contiguous `Int64` dynamic array backed directly by `Array<Int64>` with no
 * `Option<Int64>` boxing (D-063). Not thread-safe. Indexed access, append, filtering and iteration
 * are frozen (D-065). Small buffers grow eightfold, then double, bounded by `maxSize`.
 */
public class Int64Vector <: Iterable<Int64> {
    private let limit: Int64
    internal var items = Array<Int64>()
    internal var count: Int64 = 0
    internal var accessState: Int64 = 0
    private var activeToken: ?WeakRef<Int64VectorModToken> = None
    internal var hasIter: Bool = false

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
    @Frozen
    public operator func [](index: Int64): Int64 {
        vectorRead(items, count, index)
    }

    /// Replace element at zero-based `index` in O(1), invalidating live iterators even if equal.
    @Frozen
    public operator func [](index: Int64, value!: Int64): Unit {
        vectorWrite<Unit>(this, index, value, ())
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
    @Frozen
    public func add(value: Int64): Unit {
        vectorAppend<Unit>(this, value, ())
    }

    internal func appendChecked(value: Int64): Unit {
        checkIdle("Cannot mutate Int64Vector during an active operation")
        if (count == limit) {
            throw IllegalStateException("Int64Vector has reached maxSize (${limit})")
        }
        if (count == items.size) {
            items = copyToCapacity(growTarget(count + 1))
        }
        items[count] = value
        count++
        if (hasIter) { invalidateIterators() }
    }

    internal func replaceChecked(index: Int64, value: Int64): Unit {
        checkIdle("Cannot mutate Int64Vector during an active operation")
        if (index < 0 || index >= count) { throwVectorIndex(index, count) }
        items[index] = value
        if (hasIter) { invalidateIterators() }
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
        if (newCount > at) {
            items.copyTo(items, at + 1, at, newCount - at)
        }
        count = newCount
        if (hasIter) {
            invalidateIterators()
        }
        removed
    }

    /// Remove elements matching `predicate` atomically; predicate failure leaves state and iterators intact.
    @Frozen
    public func removeIf(predicate: (Int64) -> Bool): Int64 {
        vectorFilter<Unit>(this, predicate, ())
    }

    internal func compact(marks: Array<UInt64>): Int64 {
        let buf = items
        let total = count
        let wordCount = marks.size
        var write: Int64 = 0
        for (wi in 0..wordCount) {
            var mask = marks[wi]
            let base = wi << 6
            let end = if (base + 64 < total) { base + 64 } else { total }
            if (mask == 0u64) {
                let len = end - base
                if (write != base) {
                    buf.copyTo(buf, base, write, len)
                }
                write += len
                continue
            }
            for (i in base..end) {
                if ((mask & 1u64) == 0u64) {
                    if (write != i) { buf[write] = buf[i] }
                    write++
                }
                mask >>= 1
            }
        }
        count = write
        if (hasIter) {
            invalidateIterators()
        }
        total - write
    }

    /// Remove all elements while retaining backing capacity. Empty clear does not invalidate iterators.
    public func clear(): Unit {
        checkIdle("Cannot clear Int64Vector during an active operation")
        if (count == 0) {
            return
        }
        count = 0
        if (hasIter) {
            invalidateIterators()
        }
    }

    /// Return an independent O(n) array snapshot of stored elements.
    public func toArray(): Array<Int64> {
        if (count == 0) {
            return Array<Int64>()
        }
        let out = Array<Int64>(count, repeat: 0)
        items.copyTo(out, 0, 0, count)
        out
    }

    /// Borrow a fast-fail iterator sharing a lazy modification token.
    @Frozen
    public func iterator(): Iterator<Int64> {
        Int64VectorIterator<Unit>(iterationToken())
    }

    internal func iterationToken(): Int64VectorModToken {
        let existing: Option<Int64VectorModToken> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        match (existing) {
            case Some(live) => live
            case None =>
                let created = Int64VectorModToken(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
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
            if (count > at) {
                items.copyTo(items, at, at + added, count - at)
            }
            src.copyTo(items, 0, at, added)
        }
        count = needed
        if (hasIter) {
            invalidateIterators()
        }
        added
    }

    private func checkIdle(message: String): Unit {
        if (accessState != 0) {
            throw IllegalStateException(message)
        }
    }

    private func growTarget(needed: Int64): Int64 {
        packedVectorCapacity(items.size, needed, limit)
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

    private func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.owner = None
                token.container = None
            }
            activeToken = None
        }
        hasIter = false
    }
}
