package oros.collection

import std.collection.{ConcurrentModificationException, HashMap}
import std.ref.{CleanupPolicy, WeakRef}

private class BiEntry<K, V> {
    let key: K
    // Updated only under accessState = -1 after reverse index switches to the new value.
    var value: V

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

    public func next(): Option<(K, V)> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(map) => map
                case None =>
                    token = None
                    inner = None
                    throw ConcurrentModificationException("BiMap was modified during iteration")
            }
            case None =>
                inner = None
                throw ConcurrentModificationException("BiMap was modified during iteration")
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
            case Some((_, entry)) => Some((entry.key, entry.value))
            case None =>
                done = true
                token = None
                inner = None
                None
        }
    }
}

/**
 * Bounded strict bijection between unique keys `K` and unique values `V`.
 * Rejects value conflicts instead of evicting existing bindings. Iteration order is unspecified.
 */
public class BiMap<K, V> <: Iterable<(K, V)>
    where K <: Hashable & Equatable<K>, V <: Hashable & Equatable<V> {
    private let limit: Int64
    private var forward = HashMap<K, BiEntry<K, V>>(0)
    private var reverse = HashMap<V, BiEntry<K, V>>(0)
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
    }

    /// Number of stored `(key, value)` pairs in O(1).
    public prop size: Int64 {
        get() { forward.size }
    }

    /// Configured pair upper bound in O(1).
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Whether the bijection holds zero pairs in O(1).
    public prop isEmpty: Bool {
        get() { forward.size == 0 }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() { accessState }
    }

    /// Return whether `key` is bound.
    public func containsKey(key: K): Bool {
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
    public func get(key: K): Option<V> {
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
    public func getKey(value: V): Option<K> {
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
    public func put(key: K, value: V): Option<V> {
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
    public func removeKey(key: K): Option<V> {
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
    public func removeValue(value: V): Option<K> {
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
    public func clear(): Unit {
        checkIdle("Cannot clear BiMap during an active operation")
        if (forward.size == 0) {
            return
        }
        let freshForward = HashMap<K, BiEntry<K, V>>(0)
        let freshReverse = HashMap<V, BiEntry<K, V>>(0)
        forward = freshForward
        reverse = freshReverse
        invalidateIterators()
    }

    /// Return an independent snapshot of `(key, value)` pairs in unspecified order.
    public func toArray(): Array<(K, V)> {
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
    public func iterator(): Iterator<(K, V)> {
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
        BiMapIterator<K, V>(token, forward.iterator())
    }

    internal func checkReadable(message: String): Unit {
        if (accessState < 0) {
            throw IllegalStateException(message)
        }
    }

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

    private func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.owner = None
            }
            activeToken = None
        }
    }
}
