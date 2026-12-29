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
    private let slots: Array<T>
    private let isPacked: Bool
    private var cursor: Int64 = 0
    private var done: Bool = false

    @Frozen
    init(token: VectorModToken<T>, slots: Array<T>, isPacked: Bool) {
        this.token = Some(token)
        this.intToken = None
        this.strToken = None
        this.slots = slots
        this.isPacked = isPacked
    }

    @Frozen
    init(intToken: Int64VectorModToken) {
        this.token = None
        this.intToken = Some(intToken)
        this.strToken = None
        this.slots = Array<T>()
        this.isPacked = false
    }

    @Frozen
    init(strToken: StringVectorModToken) {
        this.token = None
        this.intToken = None
        this.strToken = Some(strToken)
        this.slots = Array<T>()
        this.isPacked = false
    }

    @Frozen
    @OverflowWrapping
    public func next(): Option<T> {
        if (done) { return None }
        // Invariant T selects the same token branch as the constructor across package boundaries.
        if (!(Array<T>() is Array<Int64>) && !(Array<T>() is Array<String>) && let Some(active) <- token) {
            if (isPacked) {
                if (active.owner.isNone()) {
                    token = None
                    throw ConcurrentModificationException("Vector was modified during iteration")
                }
                let idx = cursor
                if (UInt64(idx) < UInt64(slots.size)) {
                    cursor = idx + 1
                    return Some(slots[idx])
                }
            } else {
                let owner = match (active.owner) {
                    case Some(vec) => vec
                    case None =>
                        token = None
                        throw ConcurrentModificationException("Vector was modified during iteration")
                }
                let idx = cursor
                let buf = owner.elements
                if (idx < buf.size) {
                    cursor = idx + 1
                    return Some(buf[idx])
                }
            }
            done = true
            token = None
            return None
        }
        if (Array<T>() is Array<Int64> && let Some(active) <- intToken) {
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
        if (Array<T>() is Array<String> && let Some(active) <- strToken) {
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
 * Bounded dynamic array. 32- and 64-bit integers and String use packed storage;
 * other elements use an ArrayList. Not thread-safe; does not implement
 * `std.collection.List<T>` or define content equality/hashCode.
 */
public class Vector<T> <: Iterable<T> {
    private let integers: ?Int64Vector
    private let strings: ?StringVector
    private let limit: Int64
    internal var elements = ArrayList<T>(0)
    // Only plain integer slots can keep stale bits past used without retaining a reference.
    internal var packed = Array<T>()
    internal var used: Int64 = 0

    @Frozen
    private prop isPackedInteger: Bool {
        get() { Array<T>() is Array<Int32> || Array<T>() is Array<UInt32> || Array<T>() is Array<UInt64> }
    }

    // 0 = idle, > 0 = active read-only source/predicate depth.
    internal var accessState: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<VectorModToken<T>> = None
    // Tracks live weak token without exposing VectorModToken/WeakRef inside @Frozen mutator bodies (D-063).
    private var hasIter: Bool = false

    /// Create an empty vector bounded to `maxSize` elements without preallocation.
    /// Negative `maxSize` throws `IllegalArgumentException`.
    @Frozen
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
            if (Array<T>() is Array<Int64>) { integerStorage().size }
            else if (Array<T>() is Array<String>) { stringStorage().count }
            else if (isPackedInteger) { used }
            else { elements.size }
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
            if (Array<T>() is Array<Int64>) { integerStorage().capacity }
            else if (Array<T>() is Array<String>) { stringStorage().items.size }
            else if (isPackedInteger) { packed.size }
            else { elements.capacity }
        }
    }

    /// Whether the vector holds zero elements in O(1); safe to read during callbacks.
    public prop isEmpty: Bool {
        get() {
            if (Array<T>() is Array<Int64>) { integerStorage().isEmpty }
            else if (Array<T>() is Array<String>) { stringStorage().count == 0 }
            else if (isPackedInteger) { used == 0 }
            else { elements.size == 0 }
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
        if (isPackedInteger) { return vectorRead(packed, used, index) }
        elements[index]
    }

    /// Replace element at zero-based `index` in O(1), invalidating live iterators even if equal.
    // Unsigned comparison rejects negative indices before any packed write.
    @Frozen
    @OverflowWrapping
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
        if (isPackedInteger) {
            if (accessState != 0) { throwVectorMutating() }
            if (UInt64(index) >= UInt64(used)) { throwVectorIndex(index, used) }
            packed[index] = value
            if (hasIter) { invalidateIterators() }
            return
        }
        if (accessState != 0) { throwVectorMutating() }
        elements[index] = value
        if (hasIter) { invalidateIterators() }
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
        let count = if (isPackedInteger) { used } else { elements.size }
        if (additional > limit - count) {
            throw IllegalStateException("Vector reserve exceeds maxSize (${limit})")
        }
        if (isPackedInteger) {
            if (packed.size - count < additional) { growPacked(count + additional) }
            return
        }
        if (elements.capacity - count >= additional) {
            return
        }
        elements = copyToCapacity(growTarget(count + additional))
    }

    /// Append `value` in amortized O(1), throwing `IllegalStateException` when full.
    @Frozen
    @OverflowWrapping
    public func add(value: T): Unit {
        if (Array<T>() is Array<Int64>) {
            let vec = integerStorage()
            return vec.add(storageValue<T, Int64>(value))
        }
        if (Array<T>() is Array<String>) {
            let vec = stringStorage()
            return stringVectorAppend<Unit>(vec, storageValue<T, String>(value), ())
        }
        if (isPackedInteger) {
            let index = used
            let slots = packed
            if (UInt64(index) >= UInt64(slots.size) || accessState != 0 || hasIter) { return appendChecked(value) }
            slots[index] = value
            used = index + 1
            return
        }
        let list = elements
        if (accessState != 0 || list.size == list.capacity || hasIter) { return appendChecked(value) }
        list.add(value)
    }

    @Frozen
    private func appendChecked(value: T): Unit {
        let count = if (isPackedInteger) { used } else { elements.size }
        if (accessState != 0 || count == limit) { rejectAdd() }
        if (isPackedInteger) {
            if (used == packed.size) { growPacked(used + 1) }
            packed[used] = value
            used++
        } else {
            // Never let ArrayList grow implicitly: it could overshoot maxSize.
            if (count == elements.capacity) { elements = copyToCapacity(growTarget(count + 1)) }
            elements.add(value)
        }
        if (hasIter) { invalidateIterators() }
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
        checkIdle("Cannot mutate Vector during an active operation")
        let count = if (isPackedInteger) { used } else { elements.size }
        if (at < 0 || at > count) {
            throw IndexOutOfBoundsException("Index ${at} out of bounds for insert at size ${count}")
        }
        let headroom = limit - count
        let incoming = match (source) {
            case arr: Array<T> => arr
            case _ => match (stageSource(source, headroom)) {
                case Some(staged) => staged.toArray()
                case None => return 0
            }
        }
        let added = incoming.size
        if (added == 0) { return 0 }
        if (added > headroom) { throw IllegalStateException("Vector insertAll exceeds maxSize (${limit})") }
        let needed = count + added
        if (isPackedInteger) {
            if (needed > packed.size) { growPacked(needed) }
            if (count > at) { packed.copyTo(packed, at, at + added, count - at) }
            incoming.copyTo(packed, 0, at, added)
            used = needed
        } else {
            let target = if (needed > elements.capacity) { copyToCapacity(growTarget(needed)) } else { elements }
            target.add(all: incoming, at: at)
            elements = target
        }
        if (hasIter) { invalidateIterators() }
        added
    }

    /// Remove and return the element at `at` in O(n), releasing any vacated reference.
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
        let removed = if (isPackedInteger) {
            let old = vectorRead(packed, used, at)
            let remaining = used - 1
            if (remaining > at) { packed.copyTo(packed, at + 1, at, remaining - at) }
            used = remaining
            old
        } else { elements.remove(at: at) }
        if (hasIter) { invalidateIterators() }
        removed
    }

    /// Remove elements matching `predicate` in a single pass. If `predicate` throws,
    /// already-matched elements may have been removed while untouched elements remain valid.
    @Frozen
    @OverflowWrapping
    public func removeIf(predicate: (T) -> Bool): Int64 {
        if (Array<T>() is Array<Int64>) {
            return removeIfInt64(predicate)
        }
        if (Array<T>() is Array<String>) {
            return removeIfString(predicate)
        }
        if (accessState != 0) {
            throw IllegalStateException("Cannot mutate Vector during an active operation")
        }
        if (isPackedInteger) {
            return removeIfPacked(predicate)
        }
        let buf = elements
        let before = buf.size
        if (before == 0) { return 0 }
        accessState++
        try {
            buf.removeIf(predicate)
        } finally {
            accessState--
            if (buf.size != before && hasIter) { invalidateIterators() }
        }
        before - buf.size
    }

    @Frozen
    @OverflowWrapping
    private func removeIfPacked(predicate: (T) -> Bool): Int64 {
        let total = used
        let slots = packed
        if (total <= 0 || total > slots.size) { return 0 }
        var write: Int64 = 0
        var read: Int64 = 0
        accessState++
        try {
            while (read < total) {
                let item = slots[read]
                if (!predicate(item)) {
                    if (write != read) { slots[write] = item }
                    write++
                }
                read++
            }
        } finally {
            accessState--
            if (read < total) {
                recoverPackedRemoveIf(slots, total, write, read)
            }
        }
        if (write == total) { return 0 }
        used = write
        if (hasIter) { invalidateIterators() }
        total - write
    }

    @Frozen
    private func removeIfInt64(predicate: (T) -> Bool): Int64 {
        let vec = integerStorage()
        vectorFilter<Int64>(vec, { v => predicate(storageValue<Int64, T>(v)) }, 0)
    }

    private func removeIfString(predicate: (T) -> Bool): Int64 {
        let vec = stringStorage()
        let callbacks = storageValue<Array<(T) -> Bool>, Array<(String) -> Bool>>([predicate])
        vec.filter(callbacks[0])
    }

    private func recoverPackedRemoveIf(slots: Array<T>, total: Int64, write: Int64, read: Int64): Unit {
        if (read > write) {
            let tail = total - read
            if (tail > 0) { slots.copyTo(slots, read, write, tail) }
            used = write + tail
            if (hasIter) { invalidateIterators() }
        }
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
        if (accessState != 0) { throw IllegalStateException("Cannot clear Vector during an active operation") }
        if (isPackedInteger) {
            if (used == 0) { return }
            used = 0
        } else {
            if (elements.size == 0) { return }
            elements.clear()
        }
        if (hasIter) { invalidateIterators() }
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
        if (accessState < 0) { throwVectorUnreadable() }
        if (isPackedInteger) { return packed[0..used].clone() }
        elements.toArray()
    }

    /// Borrow a fast-fail iterator sharing a lazy modification token.
    @Frozen
    public func iterator(): Iterator<T> {
        newIterator()
    }

    @Frozen
    private func newIterator(): VectorIterator<T> {
        if (Array<T>() is Array<String>) {
            let token = stringStorage().iterationToken()
            token.container = Some(this)
            return VectorIterator<T>(token)
        }
        if (Array<T>() is Array<Int64>) {
            let token = integerStorage().iterationToken()
            token.container = Some(this)
            return VectorIterator<T>(token)
        }
        if (isPackedInteger) {
            return VectorIterator<T>(borrowToken(), packed[0..used], true)
        }
        VectorIterator<T>(borrowToken(), Array<T>(), false)
    }

    private static func throwVectorMutating(): Nothing {
        throw IllegalStateException("Cannot mutate Vector during an active operation")
    }

    private func checkIdle(message: String): Unit {
        if (accessState != 0) {
            throw IllegalStateException(message)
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

    private func rejectAdd(): Nothing {
        checkIdle("Cannot mutate Vector during an active operation")
        throw IllegalStateException("Vector has reached maxSize")
    }

    private func growPacked(needed: Int64): Unit {
        let cap = packedVectorCapacity(packed.size, needed, limit)
        let next = if (Array<T>() is Array<Int32>) {
            storageValue<Array<Int32>, Array<T>>(Array<Int32>(cap, repeat: 0))
        } else if (Array<T>() is Array<UInt32>) {
            storageValue<Array<UInt32>, Array<T>>(Array<UInt32>(cap, repeat: 0))
        } else {
            storageValue<Array<UInt64>, Array<T>>(Array<UInt64>(cap, repeat: 0))
        }
        if (used > 0) { packed.copyTo(next, 0, 0, used) }
        packed = next
    }

    private func growTarget(needed: Int64): Int64 {
        packedVectorCapacity(elements.capacity, needed, limit)
    }

    private func copyToCapacity(target: Int64): ArrayList<T> {
        let next = ArrayList<T>(target)
        if (elements.size > 0) {
            next.add(all: elements)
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
