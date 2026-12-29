package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class LinkedSetModToken<T> where T <: Hashable & Equatable<T> {
    var owner: ?LinkedHashSet<T>

    init(owner: LinkedHashSet<T>) {
        this.owner = Some(owner)
    }
}

private class LinkedHashSetIterator<T> <: Iterator<T> where T <: Hashable & Equatable<T> {
    private var token: ?LinkedSetModToken<T>
    private var cursor: Int64 = 0
    private var done: Bool = false
    private let specialized: ?Iterator<T>

    init(source: (Option<LinkedSetModToken<T>>, Option<Iterator<T>>)) {
        token = source[0]
        specialized = source[1]
    }

    @Frozen
    public func next(): Option<T> {
        if (let Some(it) <- specialized) { return it.next() }
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(set) => set
                case None =>
                    token = None
                    throw ConcurrentModificationException("LinkedHashSet was modified during iteration")
            }
            case None => throw ConcurrentModificationException("LinkedHashSet was modified during iteration")
        }
        if (owner.accessState < 0) {
            throw IllegalStateException("Cannot advance iterator during an active modification")
        }
        if (let General(table) <- owner.storage && cursor < table.size) {
            let row = owner.order[cursor]
            let key = match (table.keys[row]) {
                case Some(found) => found
                case None => throw IllegalStateException("Missing ordered key")
            }
            cursor++
            return Some(key)
        }
        done = true
        token = None
        None
    }
}

/**
 * Insertion-ordered bounded hash set with expected O(1) lookup, amortized O(1) insert,
 * O(1) positional access, and O(n) removal. Not thread-safe; does not implement
 * `std.collection.Set<T>` or define content equality/hashCode.
 */
public class LinkedHashSet<T> <: Iterable<T> where T <: Hashable & Equatable<T> {
    private let limit: Int64
    internal var storage: ContainerStorage<Int64LinkedHashSet, KeyRows<T>>

    @Frozen
    private prop index: KeyRows<T> {
        get() { storage.general }
    }

    internal var order = Array<Int64>()
    @Frozen
    private prop count: Int64 { get() { index.size } }
    // 0 = idle, > 0 = active read-only lookup depth, -1 = active mutation callback window.
    internal var accessState: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<LinkedSetModToken<T>> = None

    /// Create an empty set bounded to at most `maxSize` distinct elements without preallocation.
    /// Negative `maxSize` throws `IllegalArgumentException`.
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("LinkedHashSet maxSize must not be negative")
        }
        this.limit = maxSize
        storage = if (Array<T>() is Array<Int64>) {
            Packed(Int64LinkedHashSet(maxSize))
        } else {
            General(KeyRows<T>(limit))
        }
    }

    /// Number of stored elements in O(1); safe to read during key callbacks.
    @Frozen
    public prop size: Int64 {
        get() { if (let Packed(table) <- storage) { table.size } else { count } }
    }

    /// Configured element limit in O(1); safe to read during key callbacks.
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Whether the set holds zero elements in O(1); safe to read during key callbacks.
    public prop isEmpty: Bool {
        get() { if (let Packed(table) <- storage) { table.isEmpty } else { count == 0 } }
    }

    @When[test]
    internal prop orderCapacityForTest: Int64 {
        get() { if (let Packed(table) <- storage) { table.orderCapacityForTest } else { order.size } }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /// Return whether `value` is present in expected O(1) without reordering or invalidating iterators.
    @Frozen
    public func contains(value: T): Bool {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.contains(storageValue<T, Int64>(value))
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashSet during an active modification")
        }
        if (count == 0) {
            return false
        }
        accessState++
        try {
            return index.find(value, value.hashCode()) >= 0
        } finally {
            accessState--
        }
    }

    /// Insert `value` at the tail if absent, preserving original identity on duplicate adds.
    /// Returns `true` only when a new element was inserted.
    @Frozen
    public func add(value: T): Bool {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.add(storageValue<T, Int64>(value))
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot mutate LinkedHashSet during an active operation")
        }
        if (limit == 0) {
            throw IllegalStateException("LinkedHashSet has maxSize 0")
        }
        accessState = -1
        try {
            let table = index
            let hash = value.hashCode()
            let row = table.find(value, hash)
            if (row >= 0) {
                return false
            }
            if (count == limit) { throw IllegalStateException("LinkedHashSet has reached maxSize") }
            if (count == order.size && count != 0 && hash != value.hashCode()) {
                throw IllegalStateException("Unstable key hash")
            }
            let slot = table.insertionSlot(hash, row)
            let used = table.size
            if (order.size == used) { order = growRowOrder(order, limit) }
            let _ = table.appendOrdered(order, value, hash, slot)
            invalidateIterators()
            return true
        } finally {
            accessState = 0
        }
    }

    /// Remove `value` if present in O(n), compacting order without rehashing suffix elements.
    /// Does not invalidate iterators when `value` is absent.
    @Frozen
    public func remove(value: T): Bool {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.remove(storageValue<T, Int64>(value))
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot mutate LinkedHashSet during an active operation")
        }
        if (count == 0) {
            return false
        }
        accessState = -1
        let row = try {
            index.find(value, value.hashCode())
        } finally {
            accessState = 0
        }
        if (row < 0) { return false }
        index.removeOrdered(order, row)
        invalidateIterators()
        true
    }

    /// Remove all elements in O(n) while retaining order array capacity.
    /// The retained order array contains only row IDs, not key or value references.
    @Frozen
    public func clear(): Unit {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return table.clear()
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot clear LinkedHashSet during an active operation")
        }
        if (count == 0) {
            return
        }
        let freshIndex = KeyRows<T>(limit)
        commitClear(General(freshIndex))
        invalidateIterators()
    }

    private func commitClear(fresh: ContainerStorage<Int64LinkedHashSet, KeyRows<T>>): Unit {
        storage = fresh
    }

    /// Return element at zero-based insertion `index` in O(1).
    public func elementAt(index: Int64): T {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Int64, T>(table.elementAt(index))
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashSet during an active modification")
        }
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        indexKeyAt(index)
    }

    /// Return an independent O(n) array snapshot in insertion order.
    @Frozen
    public func toArray(): Array<T> {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return storageValue<Array<Int64>, Array<T>>(table.toArray())
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashSet during an active modification")
        }
        Array<T>(count, { i => indexKeyAt(i) })
    }

    /// Borrow a fast-fail insertion-order iterator sharing a lazy modification token.
    @Frozen
    public func iterator(): Iterator<T> {
        LinkedHashSetIterator<T>(iterationSource())
    }

    private func iterationSource(): (Option<LinkedSetModToken<T>>, Option<Iterator<T>>) {
        if (Array<T>() is Array<Int64>) {
            let table = storage.integers
            return (None, Some(storageValue<Iterator<Int64>, Iterator<T>>(table.iteratorFor(Some(this)))))
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot iterate LinkedHashSet during an active modification")
        }
        let existing: Option<LinkedSetModToken<T>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = LinkedSetModToken<T>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                created
        }
        (Some(token), None)
    }

    @Frozen
    private func indexKeyAt(i: Int64): T { index.at(order[i]) }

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
