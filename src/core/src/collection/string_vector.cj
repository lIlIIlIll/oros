package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}

internal class StringVectorModToken {
    var owner: ?StringVector
    var container: ?Object = None

    init(owner: StringVector) {
        this.owner = Some(owner)
    }
}

// Concrete instantiation keeps next() visible to an optimized cross-package for loop.
internal class StringVectorIterator<T> <: Iterator<String> {
    private var token: ?StringVectorModToken
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: StringVectorModToken) {
        this.token = Some(token)
    }

    @Frozen
    @OverflowWrapping
    public func next(): Option<String> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(vec) => vec
                case None =>
                    token = None
                    throw ConcurrentModificationException("Vector was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Vector was modified during iteration")
        }
        if (owner.accessState < 0) {
            throwVectorUnreadable()
        }
        let idx = cursor
        if (idx >= owner.count) {
            done = true
            token = None
            return None
        }
        cursor = idx + 1
        Some(owner.items[idx])
    }
}

internal func throwVectorUnreadable(): Nothing {
    throw IllegalStateException("Cannot read Vector during an active modification")
}

// As with Int64Vector, generic bodies keep cross-package array access inlineable on cjc 1.3.
@Frozen
@OverflowWrapping
internal func stringVectorRead<T>(vec: StringVector, index: Int64, _: T): String {
    if (vec.accessState < 0) {
        throwVectorUnreadable()
    }
    if (UInt64(index) >= UInt64(vec.count)) {
        throwVectorIndex(index, vec.count)
    }
    vec.items[index]
}

@Frozen
@OverflowWrapping
internal func stringVectorWrite<T>(vec: StringVector, index: Int64, value: String, _: T): Unit {
    if (vec.accessState != 0 || UInt64(index) >= UInt64(vec.count) || vec.hasIter) {
        vec.replaceChecked(index, value)
        return
    }
    vec.items[index] = value
}

@Frozen
internal func stringVectorAppend<T>(vec: StringVector, value: String, _: T): Unit {
    let index = vec.count
    let buf = vec.items
    if (vec.accessState != 0 || index == buf.size || vec.hasIter) {
        vec.appendChecked(value)
        return
    }
    buf[index] = value
    vec.count = index + 1
}

internal func stringVectorClear(vec: StringVector): Unit {
    if (vec.accessState != 0) {
        throw IllegalStateException("Cannot clear Vector during an active operation")
    }
    let total = vec.count
    if (total == 0) {
        return
    }
    let buf = vec.items
    for (i in 0..total) {
        buf[i] = ""
    }
    vec.count = 0
    if (vec.hasIter) {
        vec.invalidateIterators()
    }
}

internal class StringVector {
    private let limit: Int64
    internal var items = Array<String>()
    internal var count: Int64 = 0
    internal var accessState: Int64 = 0
    private var activeToken: ?WeakRef<StringVectorModToken> = None
    internal var hasIter: Bool = false

    init(maxSize: Int64) {
        this.limit = maxSize
    }

    func reserve(additional: Int64): Unit {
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
        items = copyToCapacity(growTarget(count + additional))
    }

    internal func appendChecked(value: String): Unit {
        checkIdle("Cannot mutate Vector during an active operation")
        if (count == limit) {
            throw IllegalStateException("Vector has reached maxSize (${limit})")
        }
        if (count == items.size) {
            items = copyToCapacity(growTarget(count + 1))
        }
        items[count] = value
        count++
        if (hasIter) {
            invalidateIterators()
        }
    }

    internal func replaceChecked(index: Int64, value: String): Unit {
        checkIdle("Cannot mutate Vector during an active operation")
        if (index < 0 || index >= count) {
            throwVectorIndex(index, count)
        }
        items[index] = value
        if (hasIter) {
            invalidateIterators()
        }
    }

    func insertAll(at: Int64, source: Iterable<String>): Int64 {
        checkIdle("Cannot mutate Vector during an active operation")
        if (at < 0 || at > count) {
            throw IndexOutOfBoundsException("Index ${at} out of bounds for insert at size ${count}")
        }
        match (source) {
            case arr: Array<String> => insertArray(at, arr)
            case _ =>
                match (stageSource(source, limit - count)) {
                    case Some(buf) => insertArray(at, buf.toArray())
                    case None => 0
                }
        }
    }

    func remove(at: Int64): String {
        checkIdle("Cannot mutate Vector during an active operation")
        if (at < 0 || at >= count) {
            throwVectorIndex(at, count)
        }
        let removed = items[at]
        let newCount = count - 1
        if (newCount > at) {
            items.copyTo(items, at + 1, at, newCount - at)
        }
        items[newCount] = ""
        count = newCount
        if (hasIter) {
            invalidateIterators()
        }
        removed
    }

    func filter(predicate: (String) -> Bool): Int64 {
        checkIdle("Cannot mutate Vector during an active operation")
        if (count == 0) { return 0 }
        accessState++
        try {
            return mark(items, count, predicate)
        } finally {
            accessState--
        }
    }

    private func mark(buf: Array<String>, total: Int64, predicate: (String) -> Bool): Int64 {
        var i: Int64 = 0
        while (i < total && !predicate(buf[i])) { i++ }
        if (i == total) { return 0 }
        let marks = Array<UInt64>(((total - 1) >> 6) + 1, repeat: 0u64)
        marks[i >> 6] = 1u64 << UInt64(i & 63)
        i++
        while (i < total) {
            if (predicate(buf[i])) { marks[i >> 6] |= 1u64 << UInt64(i & 63) }
            i++
        }
        return compact(marks)
    }

    private func compact(marks: Array<UInt64>): Int64 {
        let buf = items
        let total = count
        let wordCount = marks.size
        var write: Int64 = 0
        for (wi in 0..wordCount) {
            var mask = marks[wi]
            let base = wi << 6
            let end = if (total - base > 64) { base + 64 } else { total }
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
                    if (write != i) {
                        buf[write] = buf[i]
                    }
                    write++
                }
                mask >>= 1
            }
        }
        for (i in write..total) {
            buf[i] = ""
        }
        count = write
        if (hasIter) {
            invalidateIterators()
        }
        total - write
    }

    func toArray(): Array<String> {
        if (accessState < 0) {
            throw IllegalStateException("Cannot snapshot Vector during an active modification")
        }
        if (count == 0) {
            return Array<String>()
        }
        let out = Array<String>(count, repeat: "")
        items.copyTo(out, 0, 0, count)
        out
    }

    internal func iterationToken(): StringVectorModToken {
        let existing: Option<StringVectorModToken> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        match (existing) {
            case Some(live) => live
            case None =>
                let created = StringVectorModToken(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
    }

    private func insertArray(at: Int64, src: Array<String>): Int64 {
        let added = src.size
        if (added == 0) {
            return 0
        }
        if (added > limit - count) {
            throw IllegalStateException("Vector insertAll exceeds maxSize (${limit})")
        }
        let needed = count + added
        if (needed > items.size) {
            let next = Array<String>(growTarget(needed), repeat: "")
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

    private func copyToCapacity(target: Int64): Array<String> {
        let next = Array<String>(target, repeat: "")
        if (count > 0) {
            items.copyTo(next, 0, 0, count)
        }
        next
    }

    private func stageSource(source: Iterable<String>, headroom: Int64): Option<ArrayList<String>> {
        var staged: ?ArrayList<String> = None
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
                        let buf = ArrayList<String>()
                        buf.add(value)
                        staged = Some(buf)
                }
            }
        } finally {
            accessState--
        }
        staged
    }

    internal func invalidateIterators(): Unit {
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
