package oros.collection

import std.collection.{ConcurrentModificationException, HashMap}
import std.ref.{CleanupPolicy, WeakRef}

private class LinkedSetEntry<T> {
    let value: T

    @Frozen
    init(value: T) {
        this.value = value
    }
}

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

    init(token: LinkedSetModToken<T>) {
        this.token = Some(token)
    }

    @Frozen
    public func next(): Option<T> {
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
        if (let Some(value) <- owner.stepIterator(cursor)) {
            cursor++
            return Some(value)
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
    private var storage: ContainerStorage<Int64LinkedHashSet, HashMap<T, LinkedSetEntry<T>>>

    @Frozen
    private prop index: HashMap<T, LinkedSetEntry<T>> {
        get() { storage.general }
    }

    private var order = Array<Option<LinkedSetEntry<T>>>()
    private var count: Int64 = 0
    // 0 = idle, > 0 = active read-only lookup depth, -1 = active mutation callback window.
    private var accessState: Int64 = 0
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
            General(HashMap<T, LinkedSetEntry<T>>(0))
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
        if (this is LinkedHashSet<Int64>) {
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
            return index.contains(value)
        } finally {
            accessState--
        }
    }

    /// Insert `value` at the tail if absent, preserving original identity on duplicate adds.
    /// Returns `true` only when a new element was inserted.
    @Frozen
    public func add(value: T): Bool {
        if (this is LinkedHashSet<Int64>) {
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
            if (count == 0) {
                return insertOnEmpty(value)
            }
            if (count < order.size) {
                let entry = LinkedSetEntry<T>(value)
                if (let Some(_) <- index.addIfAbsent(value, entry)) {
                    return false
                }
                order[count] = Some(entry)
                count++
                invalidateIterators()
                return true
            }
            if (index.contains(value)) {
                return false
            }
            if (count == limit) {
                throw IllegalStateException("LinkedHashSet has reached maxSize (${limit})")
            }
            return insertWithGrowth(value)
        } finally {
            accessState = 0
        }
    }

    /// Remove `value` if present in O(n), compacting order without rehashing suffix elements.
    /// Does not invalidate iterators when `value` is absent.
    @Frozen
    public func remove(value: T): Bool {
        if (this is LinkedHashSet<Int64>) {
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
        let removed = try {
            index.remove(value)
        } finally {
            accessState = 0
        }
        if (let Some(entry) <- removed) {
            let newCount = count - 1
            // Identity search avoids invoking key callbacks or updating every shifted entry.
            var pos: Int64 = 0
            while (!refEq(entryAt(pos), entry)) { pos++ }
            if (pos < newCount) { order.copyTo(order, pos + 1, pos, newCount - pos) }
            order[newCount] = None
            count = newCount
            invalidateIterators()
            return true
        }
        false
    }

    /// Remove all elements in O(n) while retaining order array capacity.
    /// Non-empty clear replaces the hash index atomically before clearing order slots.
    @Frozen
    public func clear(): Unit {
        if (this is LinkedHashSet<Int64>) {
            let table = storage.integers
            return table.clear()
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot clear LinkedHashSet during an active operation")
        }
        if (count == 0) {
            return
        }
        let freshIndex = HashMap<T, LinkedSetEntry<T>>(0)
        commitClear(General(freshIndex))
        invalidateIterators()
    }

    private func commitClear(fresh: ContainerStorage<Int64LinkedHashSet, HashMap<T, LinkedSetEntry<T>>>): Unit {
        storage = fresh
        let slots = order
        for (i in 0..count) {
            slots[i] = None
        }
        count = 0
    }

    /// Return element at zero-based insertion `index` in O(1).
    public func elementAt(index: Int64): T {
        if (this is LinkedHashSet<Int64>) {
            let table = storage.integers
            return storageValue<Int64, T>(table.elementAt(index))
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashSet during an active modification")
        }
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
        entryAt(index).value
    }

    /// Return an independent O(n) array snapshot in insertion order.
    @Frozen
    public func toArray(): Array<T> {
        if (this is LinkedHashSet<Int64>) {
            let table = storage.integers
            return storageValue<Array<Int64>, Array<T>>(table.toArray())
        }
        if (accessState < 0) {
            throw IllegalStateException("Cannot read LinkedHashSet during an active modification")
        }
        Array<T>(count, { i => entryAt(i).value })
    }

    /// Borrow a fast-fail insertion-order iterator sharing a lazy modification token.
    @Frozen
    public func iterator(): Iterator<T> {
        if (this is LinkedHashSet<Int64>) {
            let table = storage.integers
            return storageValue<Iterator<Int64>, Iterator<T>>(table.iteratorFor(Some(this)))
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
        LinkedHashSetIterator<T>(token)
    }

    @Frozen
    internal func stepIterator(cursor: Int64): Option<T> {
        if (accessState < 0) {
            throw IllegalStateException("Cannot advance iterator during an active modification")
        }
        if (cursor >= count) {
            return None
        }
        Some(entryAt(cursor).value)
    }

    private func insertOnEmpty(value: T): Bool {
        let preparedOrder = if (order.size == 0) {
            Array<Option<LinkedSetEntry<T>>>(nextOrderCapacity(0, limit), repeat: None)
        } else {
            order
        }
        let entry = LinkedSetEntry<T>(value)
        if (let Some(_) <- index.addIfAbsent(value, entry)) {
            throw IllegalStateException("LinkedHashSet index already contains value")
        }
        order = preparedOrder
        order[0] = Some(entry)
        count = 1
        invalidateIterators()
        true
    }

    @Frozen
    private func insertWithGrowth(value: T): Bool {
        let preparedOrder = Array<Option<LinkedSetEntry<T>>>(nextOrderCapacity(order.size, limit), repeat: None)
        order.copyTo(preparedOrder, 0, 0, count)
        let entry = LinkedSetEntry<T>(value)
        if (let Some(_) <- index.addIfAbsent(value, entry)) {
            throw IllegalStateException("LinkedHashSet index already contains value")
        }
        order = preparedOrder
        order[count] = Some(entry)
        count++
        invalidateIterators()
        true
    }

    @Frozen
    private func entryAt(position: Int64): LinkedSetEntry<T> {
        match (order[position]) {
            case Some(entry) => entry
            case None => throw IllegalStateException("LinkedHashSet order slot unexpectedly empty")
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
