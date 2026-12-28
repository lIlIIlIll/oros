package oros.collection

import std.collection.{ConcurrentModificationException, HashMap}
import std.ref.{CleanupPolicy, WeakRef}

private class BiEntry<K, V> {
    let key: K
    // Updated only under accessState = -1 after reverse index switches to the new value.
    var value: V

    @Frozen
    init(key: K, value: V) {
        this.key = key
        this.value = value
    }
}

private class BmModToken<K, V> where K <: Hashable & Equatable<K>, V <: Hashable & Equatable<V> {
    var owner: ?BiMap<K, V>

    init(owner: BiMap<K, V>) {
        this.owner = Some(owner)
    }
}

private class BiMapIterator<K, V> <: Iterator<(K, V)>
    where K <: Hashable & Equatable<K>, V <: Hashable & Equatable<V> {
    private var token: ?BmModToken<K, V>
    private var inner: ?Iterator<(K, BiEntry<K, V>)>
    private var done: Bool = false

    init(token: BmModToken<K, V>, inner: Iterator<(K, BiEntry<K, V>)>) {
        this.token = Some(token)
        this.inner = Some(inner)
    }

    @Frozen
    public func next(): Option<(K, V)> {
        if (done) {
            return None
        }
        if (let Some(active) <- token && let Some(owner) <- active.owner) {
            owner.checkReadable("Cannot advance iterator during an active modification")
            if (let Some(it) <- inner && let Some((_, entry)) <- it.next()) {
                return Some((entry.key, entry.value))
            }
            finish(exhausted: true)
        } else {
            finish(exhausted: false)
        }
        None
    }

    private func finish(exhausted!: Bool): Unit {
        token = None
        inner = None
        done = exhausted
        if (!exhausted) {
            throw ConcurrentModificationException("BiMap was modified during iteration")
        }
    }
}

private class BindingRows<K, V> <: Iterator<(String, String)>
    where K <: Hashable & Equatable<K>, V <: Hashable & Equatable<V> {
    private var token: ?BmModToken<K, V>
    private var row: Int64 = 0

    init(token: BmModToken<K, V>) { this.token = Some(token) }

    public func next(): Option<(String, String)> {
        if (let Some(active) <- token) {
            if (let Some(owner) <- active.owner) {
                let table = owner.stringTable()
                if (row == table.forward.size) {
                    token = None
                    return None
                }
                let pair = (table.forward.keys[row], table.reverse.keys[row])
                row++
                return Some(pair)
            }
            throw ConcurrentModificationException("BiMap was modified during iteration")
        }
        None
    }
}

/**
 * Bounded strict bijection between unique keys `K` and unique values `V`.
 * Rejects value conflicts instead of evicting existing bindings. Iteration order is unspecified.
 */
public class BiMap<K, V> <: Iterable<(K, V)>
    where K <: Hashable & Equatable<K>, V <: Hashable & Equatable<V> {
    private let limit: Int64
    private var storage: KeyStorage<Int64BiMap, StringBindings, (HashMap<K, BiEntry<K, V>>, HashMap<V, BiEntry<K, V>>)>

    @Frozen
    private prop forward: HashMap<K, BiEntry<K, V>> {
        get() { storage.general[0] }
    }

    @Frozen
    private prop reverse: HashMap<V, BiEntry<K, V>> {
        get() { storage.general[1] }
    }

    // 0 = idle, > 0 = active read-only lookup depth, -1 = active mutation callback window.
    private var accessState: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<BmModToken<K, V>> = None

    /// Create an empty bijection bounded to `maxSize` pairs without preallocation.
    /// Negative `maxSize` throws `IllegalArgumentException`.
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("BiMap maxSize must not be negative")
        }
        this.limit = maxSize
        storage = if (Array<K>() is Array<Int64> && Array<V>() is Array<Int64>) {
            IntegerKeys(Int64BiMap(maxSize))
        } else if (Array<K>() is Array<String> && Array<V>() is Array<String>) {
            StringKeys(StringBindings(maxSize))
        } else {
            GenericKeys((HashMap<K, BiEntry<K, V>>(0), HashMap<V, BiEntry<K, V>>(0)))
        }
    }

    /// Number of stored `(key, value)` pairs in O(1).
    @Frozen
    public prop size: Int64 {
        get() {
            match (storage) {
                case IntegerKeys(table) => table.size
                case StringKeys(table) => table.forward.size
                case GenericKeys(pair) => pair[0].size
            }
        }
    }

    /// Configured pair upper bound in O(1).
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Whether the bijection holds zero pairs in O(1).
    public prop isEmpty: Bool {
        get() { size == 0 }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /// Return whether `key` is bound.
    public func containsKey(key: K): Bool {
        if (this is BiMap<Int64, Int64>) {
            let table = storage.integers
            return table.containsKey(storageValue<K, Int64>(key))
        }
        if (let StringKeys(table) <- storage) { return table.forward.find(storageValue<K, String>(key)) >= 0 }
        checkReadable("Cannot read BiMap during an active modification")
        if (forward.size == 0) {
            return false
        }
        accessState++
        try {
            return forward.contains(key)
        } finally {
            accessState--
        }
    }

    /// Return whether `value` is bound.
    public func containsValue(value: V): Bool {
        if (this is BiMap<Int64, Int64>) {
            let table = storage.integers
            return table.containsValue(storageValue<V, Int64>(value))
        }
        if (let StringKeys(table) <- storage) { return table.reverse.find(storageValue<V, String>(value)) >= 0 }
        checkReadable("Cannot read BiMap during an active modification")
        if (forward.size == 0) {
            return false
        }
        accessState++
        try {
            return reverse.contains(value)
        } finally {
            accessState--
        }
    }

    /// Return the value bound to `key`, or `None`.
    @Frozen
    public func get(key: K): Option<V> {
        if (this is BiMap<Int64, Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<V>>(table.get(storageValue<K, Int64>(key)))
        }
        if (let StringKeys(table) <- storage) {
            return storageValue<Option<String>, Option<V>>(table.get(storageValue<K, String>(key)))
        }
        checkReadable("Cannot read BiMap during an active modification")
        if (forward.size == 0) {
            return None
        }
        accessState++
        try {
            return match (forward.get(key)) {
                case Some(entry) => Some(entry.value)
                case None => None
            }
        } finally {
            accessState--
        }
    }

    /// Return the key bound to `value`, or `None`.
    @Frozen
    public func getKey(value: V): Option<K> {
        if (this is BiMap<Int64, Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<K>>(table.getKey(storageValue<V, Int64>(value)))
        }
        if (let StringKeys(table) <- storage) {
            return storageValue<Option<String>, Option<K>>(table.getKey(storageValue<V, String>(value)))
        }
        checkReadable("Cannot read BiMap during an active modification")
        if (forward.size == 0) {
            return None
        }
        accessState++
        try {
            return match (reverse.get(value)) {
                case Some(entry) => Some(entry.key)
                case None => None
            }
        } finally {
            accessState--
        }
    }

    /// Bind `key` to `value`, returning the previous value when `key` was already present.
    /// Throws `IllegalStateException` if `value` is bound to another key or if inserting at `maxSize`.
    @Frozen
    public func put(key: K, value: V): Option<V> {
        if (this is BiMap<Int64, Int64>) {
            let table = storage.integers
            let old = table.put(storageValue<K, Int64>(key), storageValue<V, Int64>(value))
            return storageValue<Option<Int64>, Option<V>>(old)
        }
        if (let StringKeys(table) <- storage) {
            let text = storageValue<V, String>(value)
            let old = table.put(storageValue<K, String>(key), text)
            if (activeToken.isSome() && old != Some(text)) { invalidateIterators() }
            return storageValue<Option<String>, Option<V>>(old)
        }
        checkIdle("Cannot mutate BiMap during an active operation")
        if (limit == 0) {
            throw IllegalStateException("BiMap has maxSize 0")
        }
        accessState = -1
        try {
            if (let Some(existing) <- forward.get(key)) {
                return replaceExisting(existing, value)
            }
            return insertNew(key, value)
        } finally {
            accessState = 0
        }
    }

    /// Remove the binding for `key`, returning its value if present.
    @Frozen
    public func removeKey(key: K): Option<V> {
        if (this is BiMap<Int64, Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<V>>(table.removeKey(storageValue<K, Int64>(key)))
        }
        if (let StringKeys(table) <- storage) {
            let row = table.forward.find(storageValue<K, String>(key))
            if (row < 0) { return None }
            let old = storageValue<String, V>(table.reverse.keys[row])
            table.remove(row)
            invalidateIterators()
            return Some(old)
        }
        checkIdle("Cannot mutate BiMap during an active operation")
        if (forward.size == 0) {
            return None
        }
        accessState = -1
        try {
            match (forward.remove(key)) {
                case Some(entry) =>
                    invalidateIterators()
                    if (reverse.remove(entry.value).isNone()) {
                        throw IllegalStateException("BiMap reverse index missing removed value")
                    }
                    return Some(entry.value)
                case None => return None
            }
        } finally {
            accessState = 0
        }
    }

    /// Remove the binding for `value`, returning its key if present.
    @Frozen
    public func removeValue(value: V): Option<K> {
        if (this is BiMap<Int64, Int64>) {
            let table = storage.integers
            return storageValue<Option<Int64>, Option<K>>(table.removeValue(storageValue<V, Int64>(value)))
        }
        if (let StringKeys(table) <- storage) {
            let row = table.reverse.find(storageValue<V, String>(value))
            if (row < 0) { return None }
            let old = storageValue<String, K>(table.forward.keys[row])
            table.remove(row)
            invalidateIterators()
            return Some(old)
        }
        checkIdle("Cannot mutate BiMap during an active operation")
        if (forward.size == 0) {
            return None
        }
        accessState = -1
        try {
            match (reverse.remove(value)) {
                case Some(entry) =>
                    invalidateIterators()
                    if (forward.remove(entry.key).isNone()) {
                        throw IllegalStateException("BiMap forward index missing removed key")
                    }
                    return Some(entry.key)
                case None => return None
            }
        } finally {
            accessState = 0
        }
    }

    /// Remove all bindings atomically by allocating both fresh empty maps before swapping.
    @Frozen
    public func clear(): Unit {
        if (this is BiMap<Int64, Int64>) {
            let table = storage.integers
            return table.clear()
        }
        if (let StringKeys(table) <- storage) {
            if (table.forward.size != 0) {
                storage = StringKeys(StringBindings(limit))
                invalidateIterators()
            }
            return
        }
        checkIdle("Cannot clear BiMap during an active operation")
        if (forward.size == 0) {
            return
        }
        let freshForward = HashMap<K, BiEntry<K, V>>(0)
        let freshReverse = HashMap<V, BiEntry<K, V>>(0)
        storage = GenericKeys((freshForward, freshReverse))
        invalidateIterators()
    }

    /// Return an independent snapshot of `(key, value)` pairs in unspecified order.
    public func toArray(): Array<(K, V)> {
        if (this is BiMap<Int64, Int64>) {
            let table = storage.integers
            return storageValue<Array<(Int64, Int64)>, Array<(K, V)>>(table.toArray())
        }
        if (let StringKeys(table) <- storage) {
            let pairs = Array<(String, String)>(table.forward.size, { i => (table.forward.keys[i], table.reverse.keys[i]) })
            return storageValue<Array<(String, String)>, Array<(K, V)>>(pairs)
        }
        checkReadable("Cannot snapshot BiMap during an active modification")
        if (forward.size == 0) {
            return Array<(K, V)>()
        }
        let it = forward.iterator()
        Array<(K, V)>(forward.size, { _ =>
            match (it.next()) {
                case Some((_, entry)) => (entry.key, entry.value)
                case None => throw IllegalStateException("BiMap iterator ended early")
            }
        })
    }

    /// Borrow a fast-fail iterator over `(key, value)` pairs in unspecified order.
    @Frozen
    public func iterator(): Iterator<(K, V)> {
        if (this is BiMap<Int64, Int64>) {
            let table = storage.integers
            return storageValue<Iterator<(Int64, Int64)>, Iterator<(K, V)>>(table.iteratorFor(Some(this)))
        }
        checkReadable("Cannot iterate BiMap during an active modification")
        let existing: Option<BmModToken<K, V>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = BmModToken<K, V>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                created
        }
        if (let StringKeys(_) <- storage) {
            let rows = BindingRows<K, V>(token)
            return storageValue<Iterator<(String, String)>, Iterator<(K, V)>>(rows)
        }
        BiMapIterator<K, V>(token, forward.iterator())
    }

    internal func stringTable(): StringBindings {
        match (storage) {
            case StringKeys(table) => table
            case _ => throw IllegalStateException("Expected string bindings")
        }
    }

    @Frozen
    internal func checkReadable(message: String): Unit {
        if (accessState < 0) {
            throw IllegalStateException(message)
        }
    }

    @Frozen
    private func replaceExisting(existing: BiEntry<K, V>, value: V): Option<V> {
        if (let Some(other) <- reverse.get(value)) {
            if (!refEq(other, existing)) {
                throw IllegalStateException("BiMap value is already bound to another key")
            }
            return Some(existing.value)
        }
        let oldV = existing.value
        if (let Some(_) <- reverse.addIfAbsent(value, existing)) {
            throw IllegalStateException("BiMap reverse index already contains value")
        }
        var missingOld = false
        try {
            if (reverse.remove(oldV).isNone()) {
                missingOld = true
            }
        } catch (e: Exception) {
            rollbackReverse(value)
            throw e
        } catch (e: Error) {
            rollbackReverse(value)
            throw e
        }
        if (missingOld) {
            rollbackReverse(value)
            throw IllegalStateException("BiMap reverse index missing previous value")
        }
        existing.value = value
        invalidateIterators()
        Some(oldV)
    }

    @Frozen
    private func insertNew(key: K, value: V): Option<V> {
        if (forward.size == limit) {
            throw IllegalStateException("BiMap has reached maxSize (${limit})")
        }
        if (reverse.contains(value)) {
            throw IllegalStateException("BiMap value is already bound to another key")
        }
        let entry = BiEntry<K, V>(key, value)
        if (let Some(_) <- forward.addIfAbsent(key, entry)) {
            throw IllegalStateException("BiMap forward index already contains key")
        }
        var unexpectedDup = false
        try {
            if (let Some(_) <- reverse.addIfAbsent(value, entry)) {
                unexpectedDup = true
            }
        } catch (e: Exception) {
            rollbackForward(key)
            throw e
        } catch (e: Error) {
            rollbackForward(key)
            throw e
        }
        if (unexpectedDup) {
            rollbackForward(key)
            throw IllegalStateException("BiMap reverse index already contains value")
        }
        invalidateIterators()
        None
    }

    private func rollbackReverse(value: V): Unit {
        try {
            let _ = reverse.remove(value)
        } catch (_: Exception) {} catch (_: Error) {}
    }

    private func rollbackForward(key: K): Unit {
        try {
            let _ = forward.remove(key)
        } catch (_: Exception) {} catch (_: Error) {}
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
