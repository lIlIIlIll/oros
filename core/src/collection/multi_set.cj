package oros.collection

import std.collection.{ConcurrentModificationException, HashMap}
import std.ref.{CleanupPolicy, WeakRef}

private class CountEntry {
    var count: Int64

    init(count: Int64) {
        this.count = count
    }
}

private class MsModToken<T> where T <: Hashable & Equatable<T> {
    var owner: ?MultiSet<T>

    init(owner: MultiSet<T>) {
        this.owner = Some(owner)
    }
}

private class MultiSetIterator<T> <: Iterator<(T, Int64)> where T <: Hashable & Equatable<T> {
    private var token: ?MsModToken<T>
    private var inner: ?Iterator<(T, CountEntry)>
    private var done: Bool = false

    init(token: MsModToken<T>, inner: Iterator<(T, CountEntry)>) {
        this.token = Some(token)
        this.inner = Some(inner)
    }

    public func next(): Option<(T, Int64)> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(ms) => ms
                case None =>
                    token = None
                    inner = None
                    throw ConcurrentModificationException("MultiSet was modified during iteration")
            }
            case None =>
                inner = None
                throw ConcurrentModificationException("MultiSet was modified during iteration")
        }
        owner.checkReadable("Cannot advance iterator during an active modification")
        let it = match (inner) {
            case Some(existing) => existing
            case None =>
                done = true
                token = None
                return None
        }
        match (it.next()) {
            case Some((item, entry)) => Some((item, entry.count))
            case None =>
                done = true
                token = None
                inner = None
                None
        }
    }
}

/**
 * Bounded multiset (bag) tracking exact `Int64` frequencies up to `maxDistinct` unique elements
 * and `Int64.Max` total count. Counts dropping to zero remove their key automatically.
 * Iteration order is unspecified.
 */
public class MultiSet<T> <: Iterable<(T, Int64)> where T <: Hashable & Equatable<T> {
    private let limit: Int64
    private var counts = HashMap<T, CountEntry>(0)
    private var total: Int64 = 0
    // 0 = idle, > 0 = active read-only lookup depth, -1 = active mutation callback window.
    private var accessState: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<MsModToken<T>> = None

    /// Create an empty multiset bounded to `maxDistinct` unique items without preallocation.
    /// Negative `maxDistinct` throws `IllegalArgumentException`.
    public init(maxDistinct: Int64) {
        if (maxDistinct < 0) {
            throw IllegalArgumentException("MultiSet maxDistinct must not be negative")
        }
        this.limit = maxDistinct
    }

    /// Number of unique items currently stored in O(1).
    public prop distinctSize: Int64 {
        get() { counts.size }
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

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /// Return whether `item` has a positive count.
    public func contains(item: T): Bool {
        checkReadable("Cannot read MultiSet during an active modification")
        if (counts.size == 0) {
            return false
        }
        accessState++
        try {
            return counts.contains(item)
        } finally {
            accessState--
        }
    }

    /// Return the current count for `item` (0 if absent).
    public func count(item: T): Int64 {
        checkReadable("Cannot read MultiSet during an active modification")
        if (counts.size == 0) {
            return 0
        }
        accessState++
        try {
            return match (counts.get(item)) {
                case Some(entry) => entry.count
                case None => 0
            }
        } finally {
            accessState--
        }
    }

    /// Increment `item` by `delta` and return its new count.
    /// Throws `OverflowException` before capacity checks or key callbacks if total would exceed `Int64.Max`.
    public func add(item: T, delta!: Int64 = 1): Int64 {
        checkIdle("Cannot mutate MultiSet during an active operation")
        if (delta < 0) {
            throw IllegalArgumentException("MultiSet add delta must not be negative")
        }
        if (delta == 0) {
            if (counts.size == 0) {
                return 0
            }
            accessState = -1
            try {
                return match (counts.get(item)) {
                    case Some(entry) => entry.count
                    case None => 0
                }
            } finally {
                accessState = 0
            }
        }
        if (delta > Int64.Max - total) {
            throw OverflowException("MultiSet totalCount overflow")
        }
        accessState = -1
        try {
            if (counts.size > 0) {
                if (let Some(entry) <- counts.get(item)) {
                    entry.count += delta
                    total += delta
                    invalidateIterators()
                    return entry.count
                }
            }
            if (counts.size == limit) {
                throw IllegalStateException("MultiSet has reached maxDistinct (${limit})")
            }
            let entry = CountEntry(delta)
            if (let Some(_) <- counts.addIfAbsent(item, entry)) {
                throw IllegalStateException("MultiSet index already contains item")
            }
            total += delta
            invalidateIterators()
            return delta
        } finally {
            accessState = 0
        }
    }

    /// Decrement `item` by up to `delta`, pruning when it reaches zero, and return the amount removed.
    public func remove(item: T, delta!: Int64 = 1): Int64 {
        checkIdle("Cannot mutate MultiSet during an active operation")
        if (delta < 0) {
            throw IllegalArgumentException("MultiSet remove delta must not be negative")
        }
        if (delta == 0 || counts.size == 0) {
            return 0
        }
        accessState = -1
        try {
            match (counts.get(item)) {
                case None => return 0
                case Some(entry) =>
                    if (entry.count <= delta) {
                        if (counts.remove(item).isNone()) {
                            throw IllegalStateException("MultiSet item disappeared during remove")
                        }
                        let removed = entry.count
                        total -= removed
                        invalidateIterators()
                        return removed
                    }
                    entry.count -= delta
                    total -= delta
                    invalidateIterators()
                    return delta
            }
        } finally {
            accessState = 0
        }
    }

    /// Remove all occurrences of `item` and return the removed count (0 if absent).
    public func removeAll(item: T): Int64 {
        checkIdle("Cannot mutate MultiSet during an active operation")
        if (counts.size == 0) {
            return 0
        }
        accessState = -1
        try {
            match (counts.remove(item)) {
                case Some(entry) =>
                    total -= entry.count
                    invalidateIterators()
                    return entry.count
                case None => return 0
            }
        } finally {
            accessState = 0
        }
    }

    /// Remove all items by replacing the backing table atomically. Empty clear does not invalidate.
    public func clear(): Unit {
        checkIdle("Cannot clear MultiSet during an active operation")
        if (counts.size == 0) {
            return
        }
        let fresh = HashMap<T, CountEntry>(0)
        counts = fresh
        total = 0
        invalidateIterators()
    }

    /// Return an independent snapshot of `(item, count)` pairs in unspecified order.
    public func toArray(): Array<(T, Int64)> {
        checkReadable("Cannot snapshot MultiSet during an active modification")
        if (counts.size == 0) {
            return Array<(T, Int64)>()
        }
        let it = counts.iterator()
        Array<(T, Int64)>(counts.size, { _ =>
            match (it.next()) {
                case Some((item, entry)) => (item, entry.count)
                case None => throw IllegalStateException("MultiSet iterator ended early")
            }
        })
    }

    /// Borrow a fast-fail iterator over `(item, count)` pairs in unspecified order.
    public func iterator(): Iterator<(T, Int64)> {
        checkReadable("Cannot iterate MultiSet during an active modification")
        let existing: Option<MsModToken<T>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = MsModToken<T>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                created
        }
        MultiSetIterator<T>(token, counts.iterator())
    }

    internal func checkReadable(message: String): Unit {
        if (accessState < 0) {
            throw IllegalStateException(message)
        }
    }

    private func checkIdle(message: String): Unit {
        if (accessState != 0) {
            throw IllegalStateException(message)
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
