package oros.collection

import std.collection.{ConcurrentModificationException, HashMap}
import std.ref.{CleanupPolicy, WeakRef}

private class CountEntry {
    var count: Int64

    init(count: Int64) {
        this.count = count
    }
}

internal class StringCounts {
    let index: StringIndex
    var values = Array<Int64>()

    init(limit: Int64) { index = StringIndex(limit) }

    func count(item: String): Int64 {
        let row = index.find(item)
        if (row < 0) { 0 } else { values[row] }
    }

    func add(item: String, delta: Int64, limit: Int64): Int64 {
        let hash = stringFingerprint(item)
        let row = index.find(item, hash)
        if (row >= 0) {
            values[row] += delta
            return values[row]
        }
        if (index.size == limit) { throw IllegalStateException("MultiSet has reached maxDistinct (${limit})") }
        index.reserveRow()
        if (values.size == index.size) {
            let next = Array<Int64>(index.keys.size, repeat: 0)
            if (index.size > 0) { values.copyTo(next, 0, 0, index.size) }
            values = next
        }
        values[index.size] = delta
        index.append(item, hash)
        delta
    }

    func remove(item: String, delta: Int64): Int64 {
        let row = index.find(item)
        if (row < 0) { return 0 }
        let current = values[row]
        if (current > delta) {
            values[row] -= delta
            return delta
        }
        index.remove(row)
        values[row] = values[index.size]
        current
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

    @Frozen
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

private class CountRows<T> <: Iterator<(String, Int64)>
    where T <: Hashable & Equatable<T> {
    private var token: ?MsModToken<T>
    private var row: Int64 = 0

    init(token: MsModToken<T>) { this.token = Some(token) }

    public func next(): Option<(String, Int64)> {
        if (let Some(active) <- token) {
            if (let Some(owner) <- active.owner) {
                let table = owner.stringTable()
                if (row == table.index.size) {
                    token = None
                    return None
                }
                let pair = (table.index.keys[row], table.values[row])
                row++
                return Some(pair)
            }
            throw ConcurrentModificationException("MultiSet was modified during iteration")
        }
        None
    }
}

/**
 * Bounded multiset (bag) tracking exact `Int64` frequencies up to `maxDistinct` unique elements
 * and `Int64.Max` total count. Counts dropping to zero remove their key automatically.
 * Iteration order is unspecified.
 */
public class MultiSet<T> <: Iterable<(T, Int64)> where T <: Hashable & Equatable<T> {
    private let limit: Int64
    private var storage: KeyStorage<Int64MultiSet, StringCounts, HashMap<T, CountEntry>>

    @Frozen
    private prop counts: HashMap<T, CountEntry> {
        get() { storage.general }
    }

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
        storage = if (Array<T>() is Array<Int64>) {
            IntegerKeys(Int64MultiSet(maxDistinct))
        } else if (Array<T>() is Array<String>) {
            StringKeys(StringCounts(limit))
        } else {
            GenericKeys(HashMap<T, CountEntry>(0))
        }
    }

    /// Number of unique items currently stored in O(1).
    @Frozen
    public prop distinctSize: Int64 {
        get() {
            match (storage) {
                case IntegerKeys(table) => table.distinctSize
                case StringKeys(table) => table.index.size
                case GenericKeys(table) => table.size
            }
        }
    }

    /// Sum of counts across all stored items in O(1).
    @Frozen
    public prop totalCount: Int64 {
        get() { if (let IntegerKeys(table) <- storage) { table.totalCount } else { total } }
    }

    /// Configured distinct-item upper bound in O(1).
    public prop maxDistinct: Int64 {
        get() { limit }
    }

    /// Whether the multiset holds zero items in O(1).
    public prop isEmpty: Bool {
        get() { totalCount == 0 }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /// Return whether `item` has a positive count.
    public func contains(item: T): Bool {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.contains(storageValue<T, Int64>(item))
        }
        if (let StringKeys(table) <- storage) { return table.index.find(storageValue<T, String>(item)) >= 0 }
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
    @Frozen
    public func count(item: T): Int64 {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.count(storageValue<T, Int64>(item))
        }
        if (let StringKeys(table) <- storage) { return table.count(storageValue<T, String>(item)) }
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
    @Frozen
    public func add(item: T, delta!: Int64 = 1): Int64 {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.add(storageValue<T, Int64>(item), delta: delta)
        }
        if (accessState != 0) { throw IllegalStateException("Cannot mutate MultiSet during an active operation") }
        if (delta < 0) {
            throw IllegalArgumentException("MultiSet add delta must not be negative")
        }
        if (delta > Int64.Max - total) {
            throw OverflowException("MultiSet totalCount overflow")
        }
        if (let StringKeys(table) <- storage) {
            let text = storageValue<T, String>(item)
            if (delta == 0) { return table.count(text) }
            let result = table.add(text, delta, limit)
            total += delta
            invalidateIterators()
            return result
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
    @Frozen
    public func remove(item: T, delta!: Int64 = 1): Int64 {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.remove(storageValue<T, Int64>(item), delta: delta)
        }
        if (accessState != 0) { throw IllegalStateException("Cannot mutate MultiSet during an active operation") }
        if (delta < 0) {
            throw IllegalArgumentException("MultiSet remove delta must not be negative")
        }
        if (let StringKeys(table) <- storage) {
            if (delta == 0) { return 0 }
            let removed = table.remove(storageValue<T, String>(item), delta)
            if (removed != 0) {
                total -= removed
                invalidateIterators()
            }
            return removed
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
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.removeAll(storageValue<T, Int64>(item))
        }
        if (let StringKeys(_) <- storage) { return remove(item, delta: Int64.Max) }
        if (accessState != 0) { throw IllegalStateException("Cannot mutate MultiSet during an active operation") }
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
    @Frozen
    public func clear(): Unit {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.clear()
        }
        if (let StringKeys(_) <- storage) {
            if (total != 0) {
                storage = StringKeys(StringCounts(limit))
                total = 0
                invalidateIterators()
            }
            return
        }
        checkIdle("Cannot clear MultiSet during an active operation")
        if (counts.size == 0) {
            return
        }
        let fresh = HashMap<T, CountEntry>(0)
        storage = GenericKeys(fresh)
        total = 0
        invalidateIterators()
    }

    /// Return an independent snapshot of `(item, count)` pairs in unspecified order.
    public func toArray(): Array<(T, Int64)> {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<(Int64, Int64)>, Array<(T, Int64)>>(table.toArray())
        }
        if (let StringKeys(table) <- storage) {
            let pairs = Array<(String, Int64)>(table.index.size, { i => (table.index.keys[i], table.values[i]) })
            return storageValue<Array<(String, Int64)>, Array<(T, Int64)>>(pairs)
        }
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
    @Frozen
    public func iterator(): Iterator<(T, Int64)> {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Iterator<(Int64, Int64)>, Iterator<(T, Int64)>>(table.iteratorFor(Some(this)))
        }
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
        if (let StringKeys(_) <- storage) {
            let rows = CountRows<T>(token)
            return storageValue<Iterator<(String, Int64)>, Iterator<(T, Int64)>>(rows)
        }
        MultiSetIterator<T>(token, counts.iterator())
    }

    internal func stringTable(): StringCounts {
        match (storage) {
            case StringKeys(table) => table
            case _ => throw IllegalStateException("Expected string counts")
        }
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

    @Frozen
    private func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.owner = None
            }
            activeToken = None
        }
    }
}
