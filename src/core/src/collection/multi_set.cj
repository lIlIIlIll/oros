package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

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
    private let specialized: ?Iterator<(T, Int64)>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(source: (Option<MsModToken<T>>, Option<Iterator<(T, Int64)>>)) {
        token = source[0]
        specialized = source[1]
    }

    @Frozen
    public func next(): Option<(T, Int64)> {
        if (let Some(it) <- specialized) { return it.next() }
        if (done) { return None }
        if (let Some(active) <- token && let Some(owner) <- active.owner) {
            if (owner.accessState < 0) {
                throw IllegalStateException("Cannot advance iterator during an active modification")
            }
            if (let GenericKeys(rows) <- owner.storage && cursor < rows.size) {
                let i = cursor
                if (let Some(key) <- rows.keys[i]) {
                    cursor++
                    return Some((key, owner.frequencies[i]))
                }
                throw IllegalStateException("Missing MultiSet row")
            }
            finish(exhausted: true)
        } else {
            finish(exhausted: false)
        }
        None
    }

    private func finish(exhausted!: Bool): Unit {
        token = None
        done = exhausted
        if (!done) { throw ConcurrentModificationException("MultiSet was modified during iteration") }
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
    internal var storage: KeyStorage<Int64MultiSet, StringCounts, KeyRows<T>>

    @Frozen
    private prop counts: KeyRows<T> {
        get() { storage.general }
    }

    internal var frequencies = Array<Int64>()
    private var expectedRow: Int64 = 0
    private var total: Int64 = 0
    // 0 = idle, > 0 = active read-only lookup depth, -1 = active mutation callback window.
    internal var accessState: Int64 = 0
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
            GenericKeys(KeyRows<T>(limit))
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
        if (Array<T>() is Array<String>) {
            let table = storage.strings
            return table.index.find(storageValue<T, String>(item)) >= 0
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read MultiSet during an active modification") }
        if (counts.size == 0) {
            return false
        }
        accessState++
        try {
            return counts.find(item, item.hashCode()) >= 0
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
        if (Array<T>() is Array<String>) {
            let table = storage.strings
            return table.count(storageValue<T, String>(item))
        }
        if (accessState < 0) { throw IllegalStateException("Cannot read MultiSet during an active modification") }
        if (counts.size == 0) {
            return 0
        }
        accessState++
        try {
            let table = counts
            let candidate = expectedRow
            let row = if (table.matches(candidate, item)) { candidate } else { table.find(item, item.hashCode()) }
            if (row < 0) { return 0 }
            expectedRow = if (row + 1 == table.size) { 0 } else { row + 1 }
            return frequencies[row]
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
        if (Array<T>() is Array<String>) {
            let table = storage.strings
            let text = storageValue<T, String>(item)
            if (delta == 0) { return table.count(text) }
            let result = table.add(text, delta, limit)
            total += delta
            invalidateIterators()
            return result
        }
        let table = counts
        if (delta == 0 && table.size == 0) { return 0 }
        if (limit == 0) { throw IllegalStateException("MultiSet has maxDistinct 0") }
        accessState = -1
        try {
            let hint = expectedRow
            if (table.matches(hint, item)) {
                if (delta == 0) { return frequencies[hint] }
                frequencies[hint] += delta
                expectedRow = if (hint + 1 == table.size) { 0 } else { hint + 1 }
                total += delta
                invalidateIterators()
                return frequencies[hint]
            }
            let hash = item.hashCode()
            let row = table.find(item, hash)
            if (delta == 0) { return if (row < 0) { 0 } else { frequencies[row] } }
            var result = delta
            if (row >= 0) {
                expectedRow = if (row + 1 == table.size) { 0 } else { row + 1 }
                result += frequencies[row]
                frequencies[row] = result
            } else {
                if (table.size == limit) { throw IllegalStateException("MultiSet has reached maxDistinct") }
                let slot = table.insertionSlot(hash, row)
                if (table.size == frequencies.size) { growCounts(table) }
                frequencies[table.size] = delta
                table.append(item, hash, slot)
            }
            total += delta
            invalidateIterators()
            return result
        } finally {
            accessState = 0
        }
    }

    private func growCounts(table: KeyRows<T>): Unit {
        let next = Array<Int64>(table.keys.size, repeat: 0)
        if (table.size != 0) { frequencies.copyTo(next, 0, 0, table.size) }
        frequencies = next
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
        if (Array<T>() is Array<String>) {
            let table = storage.strings
            if (delta == 0) { return 0 }
            let removed = table.remove(storageValue<T, String>(item), delta)
            if (removed != 0) {
                total -= removed
                invalidateIterators()
            }
            return removed
        }
        let table = counts
        if (delta == 0 || table.size == 0) { return 0 }
        accessState = -1
        let row = try { table.find(item, item.hashCode()) } finally { accessState = 0 }
        if (row < 0) { return 0 }
        let current = frequencies[row]
        let removed = if (current <= delta) { current } else { delta }
        if (removed == current) {
            table.remove(row)
            frequencies[row] = frequencies[table.size]
        } else {
            frequencies[row] -= removed
        }
        total -= removed
        invalidateIterators()
        removed
    }

    /// Remove all occurrences of an item and return its old count.
    public func removeAll(item: T): Int64 {
        remove(item, delta: Int64.Max)
    }

    /// Remove all items by replacing the backing table atomically. Empty clear does not invalidate.
    @Frozen
    public func clear(): Unit {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.clear()
        }
        if (Array<T>() is Array<String>) {
            if (total != 0) {
                storage = StringKeys(StringCounts(limit))
                total = 0
                invalidateIterators()
            }
            return
        }
        if (accessState != 0) { throw IllegalStateException("Cannot clear MultiSet during an active operation") }
        if (counts.size == 0) {
            return
        }
        let fresh = KeyRows<T>(limit)
        let replacement = KeyStorage<Int64MultiSet, StringCounts, KeyRows<T>>.GenericKeys(fresh)
        frequencies = Array<Int64>()
        storage = replacement
        expectedRow = 0
        total = 0
        invalidateIterators()
    }

    /// Return an independent snapshot of `(item, count)` pairs in unspecified order.
    public func toArray(): Array<(T, Int64)> {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<(Int64, Int64)>, Array<(T, Int64)>>(table.toArray())
        }
        if (Array<T>() is Array<String>) {
            let table = storage.strings
            let pairs = Array<(String, Int64)>(table.index.size, { i => (table.index.keys[i], table.values[i]) })
            return storageValue<Array<(String, Int64)>, Array<(T, Int64)>>(pairs)
        }
        if (accessState < 0) { throw IllegalStateException("Cannot snapshot MultiSet during an active modification") }
        if (counts.size == 0) {
            return Array<(T, Int64)>()
        }
        let table = counts
        Array<(T, Int64)>(table.size, { i => (table.at(i), frequencies[i]) })
    }

    /// Borrow a fast-fail iterator over `(item, count)` pairs in unspecified order.
    @Frozen
    public func iterator(): Iterator<(T, Int64)> {
        MultiSetIterator<T>(iterationSource())
    }

    private func iterationSource(): (Option<MsModToken<T>>, Option<Iterator<(T, Int64)>>) {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return (None, Some(storageValue<Iterator<(Int64, Int64)>, Iterator<(T, Int64)>>(table.iteratorFor(Some(this)))))
        }
        if (accessState < 0) { throw IllegalStateException("Cannot iterate MultiSet during an active modification") }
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
        if (Array<T>() is Array<String>) {
            let rows = CountRows<T>(token)
            return (None, Some(storageValue<Iterator<(String, Int64)>, Iterator<(T, Int64)>>(rows)))
        }
        (Some(token), None)
    }

    internal func stringTable(): StringCounts {
        match (storage) {
            case StringKeys(table) => table
            case _ => throw IllegalStateException("Expected string counts")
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
