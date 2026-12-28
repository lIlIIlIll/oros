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
    private var intToken: ?Int64VectorModToken
    private var strToken: ?StringVectorModToken
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: VectorModToken<T>) {
        this.token = Some(token)
        this.intToken = None
        this.strToken = None
    }

    init(intToken: Int64VectorModToken) {
        this.token = None
        this.intToken = Some(intToken)
        this.strToken = None
    }

    init(strToken: StringVectorModToken) {
        this.token = None
        this.intToken = None
        this.strToken = Some(strToken)
    }

    @Frozen
    public func next(): Option<T> {
        if (done) {
            return None
        }
        if (let Some(active) <- token) {
            let owner = match (active.owner) {
                case Some(vec) => vec
                case None =>
                    token = None
                    throw ConcurrentModificationException("Vector was modified during iteration")
            }
            if (owner.accessState < 0) {
                throw IllegalStateException("Cannot advance iterator during an active modification")
            }
            let idx = cursor
            if (idx >= owner.count) {
                done = true
                token = None
                return None
            }
            let value = match (owner.items[idx]) {
                case Some(v) => v
                case None => throw IllegalStateException("Vector backing slot unexpectedly empty")
            }
            cursor = idx + 1
            return Some(value)
        }
        if (let Some(active) <- intToken) {
            let owner = match (active.owner) {
                case Some(vec) => vec
                case None =>
                    intToken = None
                    throw ConcurrentModificationException("Int64Vector was modified during iteration")
            }
            let idx = cursor
            if (idx >= owner.count) {
                done = true
                intToken = None
                return None
            }
            cursor = idx + 1
            return Some(storageValue<Int64, T>(owner.items[idx]))
        }
        if (let Some(active) <- strToken) {
            let owner = match (active.owner) {
                case Some(vec) => vec
                case None =>
                    strToken = None
                    throw ConcurrentModificationException("Vector was modified during iteration")
            }
            if (owner.accessState < 0) {
                throwVectorUnreadable()
            }
            let idx = cursor
            if (idx >= owner.count) {
                done = true
                strToken = None
                return None
            }
            cursor = idx + 1
            return Some(storageValue<String, T>(owner.items[idx]))
        }
        throw ConcurrentModificationException("Vector was modified during iteration")
    }
}

/**
 * Bounded dynamic array. Int64 and String use packed storage with the growth policy of Int64Vector;
 * other elements use Option slots so nested Option values remain distinguishable. Not thread-safe; does not implement
 * `std.collection.List<T>` or define content equality/hashCode.
 */
public class Vector<T> <: Iterable<T> {
    private let integers: ?Int64Vector
    private let strings: ?StringVector
    private let limit: Int64
    internal var items = Array<Option<T>>()
    internal var count: Int64 = 0
    // 0 = idle, > 0 = active read-only source/predicate depth.
    internal var accessState: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<VectorModToken<T>> = None
    // Tracks live weak token without exposing VectorModToken/WeakRef inside @Frozen mutator bodies (D-063).
    private var hasIter: Bool = false

    /// Create an empty vector bounded to `maxSize` elements without preallocation.
    /// Negative `maxSize` throws `IllegalArgumentException`.
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("Vector maxSize must not be negative")
        }
        this.limit = maxSize
        let isInt64 = Array<T>() is Array<Int64>
        integers = if (isInt64) {
            Some(Int64Vector(maxSize))
        } else {
            None
        }
        strings = if (!isInt64 && Array<T>() is Array<String>) {
            Some(StringVector(maxSize))
        } else {
            None
        }
    }

    /// Number of stored elements in O(1); safe to read during callbacks.
    @Frozen
    public prop size: Int64 {
        get() {
            if (let Some(vec) <- integers) { vec.size }
            else if (let Some(vec) <- strings) { vec.count }
            else { count }
        }
    }

    /// Configured element limit in O(1); safe to read during callbacks.
    public prop maxSize: Int64 {
        get() { limit }
    }

    /// Allocated backing-slot count in O(1); always `size <= capacity <= maxSize`.
    @Frozen
    public prop capacity: Int64 {
        get() {
            if (let Some(vec) <- integers) { vec.capacity }
            else if (let Some(vec) <- strings) { vec.items.size }
            else { items.size }
        }
    }

    /// Whether the vector holds zero elements in O(1); safe to read during callbacks.
    public prop isEmpty: Bool {
        get() {
            if (let Some(vec) <- integers) { vec.isEmpty }
            else if (let Some(vec) <- strings) { vec.count == 0 }
            else { count == 0 }
        }
    }

    @When[test]
    internal prop accessStateForTest: Int64 {
        get() {
            if (let Some(vec) <- integers) { vec.accessState }
            else if (let Some(vec) <- strings) { vec.accessState }
            else { accessState }
        }
    }

    /// Return element at zero-based `index` in O(1).
    @Frozen
    public operator func [](index: Int64): T {
        if (Array<T>() is Array<Int64>) {
            let vec = integerStorage()
            return storageValue<Int64, T>(vec[index])
        }
        if (Array<T>() is Array<String>) {
            let vec = stringStorage()
            return storageValue<String, T>(stringVectorRead<Unit>(vec, index, ()))
        }
        checkReadable("Cannot read Vector during an active modification")
        checkElementIndex(index)
        itemAt(index)
    }

    /// Replace element at zero-based `index` in O(1), invalidating live iterators even if equal.
    @Frozen
    public operator func [](index: Int64, value!: T): Unit {
        if (Array<T>() is Array<Int64>) {
            let vec = integerStorage()
            vec[index] = storageValue<T, Int64>(value)
            return
        }
        if (Array<T>() is Array<String>) {
            let vec = stringStorage()
            stringVectorWrite<Unit>(vec, index, storageValue<T, String>(value), ())
            return
        }
        if (accessState == 0 && index >= 0 && index < count) {
            items[index] = Some(value)
            if (hasIter) {
                invalidateIterators()
            }
            return
        }
        genericSet(index, value)
    }

    /// Ensure capacity for `additional` more elements without changing `size` or invalidating iterators.
    public func reserve(additional: Int64): Unit {
        if (Array<T>() is Array<Int64>) {
            let vec = integerStorage()
            return vec.reserve(additional)
        }
        if (Array<T>() is Array<String>) {
            let vec = stringStorage()
            return vec.reserve(additional)
        }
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
    @Frozen
    public func add(value: T): Unit {
        if (Array<T>() is Array<Int64>) {
            let vec = integerStorage()
            return vec.add(storageValue<T, Int64>(value))
        }
        if (Array<T>() is Array<String>) {
            let vec = stringStorage()
            return stringVectorAppend<Unit>(vec, storageValue<T, String>(value), ())
        }
        if (accessState == 0) {
            let idx = count
            let cap = items.size
            if (idx < cap) {
                items[idx] = Some(value)
                count = idx + 1
                if (hasIter) {
                    invalidateIterators()
                }
                return
            }
            if (idx < limit) {
                let target = if (cap == 0) {
                    if (limit < 4) { limit } else { 4 }
                } else if (cap < 512) {
                    let g = cap * 8
                    if (g > limit) { limit } else { g }
                } else {
                    let headroom = limit - cap
                    if (cap > headroom) { limit } else { cap << 1 }
                }
                let next = Array<Option<T>>(target, repeat: None)
                if (idx > 0) {
                    items.copyTo(next, 0, 0, idx)
                }
                next[idx] = Some(value)
                items = next
                count = idx + 1
                if (hasIter) {
                    invalidateIterators()
                }
                return
            }
        }
        genericAdd(value)
    }

    /// Insert all elements yielded by `source` at `at` atomically. Self-insertion reads a snapshot
    /// of the pre-mutation contents because the pull phase runs under read-only reentry protection.
    @Frozen
    public func insertAll(at: Int64, source: Iterable<T>): Int64 {
        if (Array<T>() is Array<Int64>) {
            let vec = integerStorage()
            return vec.insertAll(at, storageValue<Iterable<T>, Iterable<Int64>>(source))
        }
        if (Array<T>() is Array<String>) {
            let vec = stringStorage()
            return vec.insertAll(at, storageValue<Iterable<T>, Iterable<String>>(source))
        }
        if (accessState == 0 && at >= 0 && at <= count) {
            if (let Some(arr) <- (source as Array<T>)) {
                let added = arr.size
                if (added == 0) {
                    return 0
                }
                if (added > limit - count) {
                    throw IllegalStateException("Vector insertAll exceeds maxSize (${limit})")
                }
                let needed = count + added
                if (needed > items.size) {
                    let next = Array<Option<T>>(growTarget(needed), repeat: None)
                    if (at > 0) {
                        items.copyTo(next, 0, 0, at)
                    }
                    var j: Int64 = 0
                    while (j < added) {
                        next[at + j] = Some(arr[j])
                        j++
                    }
                    if (count > at) {
                        items.copyTo(next, at, at + added, count - at)
                    }
                    items = next
                } else {
                    if (count > at) {
                        items.copyTo(items, at, at + added, count - at)
                    }
                    var j: Int64 = 0
                    while (j < added) {
                        items[at + j] = Some(arr[j])
                        j++
                    }
                }
                count = needed
                if (hasIter) {
                    invalidateIterators()
                }
                return added
            }
        }
        genericInsertAll(at, source)
    }

    /// Remove and return the element at `at` in O(n), clearing the vacated tail slot.
    public func remove(at: Int64): T {
        if (Array<T>() is Array<Int64>) {
            let vec = integerStorage()
            return storageValue<Int64, T>(vec.remove(at))
        }
        if (Array<T>() is Array<String>) {
            let vec = stringStorage()
            return storageValue<String, T>(vec.remove(at))
        }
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
    @Frozen
    public func removeIf(predicate: (T) -> Bool): Int64 {
        if (Array<T>() is Array<Int64>) {
            let vec = integerStorage()
            // Specialize the predicate bridge independently of the concrete vector entry point.
            return vectorFilter<Int64>(vec, { v => predicate(storageValue<Int64, T>(v)) }, 0)
        }
        if (Array<T>() is Array<String>) {
            let vec = stringStorage()
            // A typed slot avoids a generic boxing bridge on every predicate invocation.
            let callbacks = storageValue<Array<(T) -> Bool>, Array<(String) -> Bool>>([predicate])
            return vec.filter(callbacks[0])
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot mutate Vector during an active operation")
        }
        if (count == 0) {
            return 0
        }
        let buf = items
        let total = count
        var bitsOpt: ?Array<UInt64> = None
        var removedCount: Int64 = 0
        var firstRemoved: Int64 = total
        accessState++
        try {
            var i: Int64 = 0
            while (i < total) {
                let value = match (buf[i]) {
                    case Some(v) => v
                    case None => throw IllegalStateException("Vector backing slot unexpectedly empty")
                }
                if (predicate(value)) {
                    firstRemoved = i
                    let bits = Array<UInt64>(((total - 1) >> 6) + 1, repeat: 0u64)
                    bits[i >> 6] = 1u64 << UInt64(i & 63)
                    removedCount = 1
                    i++
                    while (i < total) {
                        let nextVal = match (buf[i]) {
                            case Some(v) => v
                            case None => throw IllegalStateException("Vector backing slot unexpectedly empty")
                        }
                        if (predicate(nextVal)) {
                            bits[i >> 6] |= 1u64 << UInt64(i & 63)
                            removedCount++
                        }
                        i++
                    }
                    bitsOpt = Some(bits)
                    break
                }
                i++
            }
        } finally {
            accessState--
        }
        let bits = match (bitsOpt) {
            case Some(existing) => existing
            case None => return 0
        }
        var write = firstRemoved
        var i = firstRemoved + 1
        while (i < total) {
            if ((bits[i >> 6] & (1u64 << UInt64(i & 63))) == 0u64) {
                buf[write] = buf[i]
                write++
            }
            i++
        }
        var tail = write
        while (tail < total) {
            buf[tail] = None
            tail++
        }
        count = write
        if (hasIter) {
            invalidateIterators()
        }
        removedCount
    }

    /// Remove all elements while retaining backing capacity. Empty clear does not invalidate iterators.
    @Frozen
    public func clear(): Unit {
        if (Array<T>() is Array<Int64>) {
            let vec = integerStorage()
            return vec.clear()
        }
        if (Array<T>() is Array<String>) {
            let vec = stringStorage()
            return stringVectorClear(vec)
        }
        if (accessState == 0) {
            if (count == 0) {
                return
            }
            let buf = items
            let total = count
            var i: Int64 = 0
            while (i < total) {
                buf[i] = None
                i++
            }
            count = 0
            if (hasIter) {
                invalidateIterators()
            }
            return
        }
        genericClear()
    }

    /// Return an independent O(n) array snapshot of stored elements.
    public func toArray(): Array<T> {
        if (Array<T>() is Array<Int64>) {
            let vec = integerStorage()
            return storageValue<Array<Int64>, Array<T>>(vec.toArray())
        }
        if (Array<T>() is Array<String>) {
            let vec = stringStorage()
            return storageValue<Array<String>, Array<T>>(vec.toArray())
        }
        checkReadable("Cannot snapshot Vector during an active modification")
        Array<T>(count, { i => itemAt(i) })
    }

    /// Borrow a fast-fail iterator sharing a lazy modification token.
    @Frozen
    public func iterator(): Iterator<T> {
        newIterator()
    }

    private func newIterator(): VectorIterator<T> {
        if (let Some(vec) <- strings) {
            let token = vec.iterationToken()
            token.container = Some(this)
            return VectorIterator<T>(token)
        }
        if (let Some(vec) <- integers) {
            let token = vec.iterationToken()
            token.container = Some(this)
            return VectorIterator<T>(token)
        }
        checkReadable("Cannot iterate Vector during an active modification")
        VectorIterator<T>(borrowToken())
    }

    @Frozen
    internal func checkReadable(message: String): Unit {
        if (accessState < 0) {
            throw IllegalStateException(message)
        }
    }

    @Frozen
    internal func readUnchecked(index: Int64): T {
        itemAt(index)
    }

    private func checkIdle(message: String): Unit {
        if (accessState != 0) {
            throw IllegalStateException(message)
        }
    }

    @Frozen
    private func checkElementIndex(index: Int64): Unit {
        if (index < 0 || index >= count) {
            throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
        }
    }

    @Frozen
    private func itemAt(index: Int64): T {
        match (items[index]) {
            case Some(value) => value
            case None => throw IllegalStateException("Vector backing slot unexpectedly empty")
        }
    }

    @Frozen
    private func integerStorage(): Int64Vector {
        match (integers) {
            case Some(vec) => vec
            case None => throw IllegalStateException("Missing integer vector storage")
        }
    }

    @Frozen
    private func stringStorage(): StringVector {
        match (strings) {
            case Some(vec) => vec
            case None => throw IllegalStateException("Missing string vector storage")
        }
    }

    private func genericSet(index: Int64, value: T): Unit {
        checkIdle("Cannot mutate Vector during an active operation")
        checkElementIndex(index)
        items[index] = Some(value)
        invalidateIterators()
    }

    private func genericAdd(value: T): Unit {
        checkIdle("Cannot mutate Vector during an active operation")
        if (count == limit) {
            throw IllegalStateException("Vector has reached maxSize (${limit})")
        }
        if (count == items.size) {
            items = copyToCapacity(packedVectorCapacity(items.size, count + 1, limit))
        }
        items[count] = Some(value)
        count++
        invalidateIterators()
    }

    private func genericInsertAll(at: Int64, source: Iterable<T>): Int64 {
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

    private func genericClear(): Unit {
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

    private func growTarget(needed: Int64): Int64 {
        packedVectorCapacity(items.size, needed, limit)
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

    private func borrowToken(): VectorModToken<T> {
        let existing: Option<VectorModToken<T>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        match (existing) {
            case Some(live) => live
            case None =>
                let created = VectorModToken<T>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
    }

    private func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.owner = None
            }
            activeToken = None
        }
        hasIter = false
    }
}
