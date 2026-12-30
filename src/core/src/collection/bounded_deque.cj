package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class DequeModToken<T> {
    var owner: ?BoundedDeque<T>

    init(owner: BoundedDeque<T>) {
        this.owner = Some(owner)
    }
}

private class BoundedDequeIterator<T> <: Iterator<T> {
    private var token: ?DequeModToken<T>
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: DequeModToken<T>) {
        this.token = Some(token)
    }

    @Frozen
    public func next(): Option<T> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(dq) => dq
                case None =>
                    token = None
                    throw ConcurrentModificationException("BoundedDeque was modified during iteration")
            }
            case None => throw ConcurrentModificationException("BoundedDeque was modified during iteration")
        }
        let idx = cursor
        if (idx >= owner.count) {
            done = true
            token = None
            return None
        }
        let ring = owner.ring
        let head = owner.head
        let right = ring.size - head
        let slot = if (idx < right) { head + idx } else { idx - right }
        let value = match (ring[slot]) {
            case Some(v) => v
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
        cursor = idx + 1
        Some(value)
    }
}

/**
 * 使用环形数组的有界双端队列。两端插入摊销为常数时间，查看和移除为常数时间。满时拒绝插入，不覆盖另一端。
 *
 * 容器不克隆或关闭所存对象。不按内容定义相等性或散列。并发共享时需由调用方同步。
 */
public class BoundedDeque<T> <: Iterable<T> {
    private let limit: Int64
    internal var ring = Array<Option<T>>()
    internal var head: Int64 = 0
    internal var count: Int64 = 0
    // Weakly reference the shared token so exhausted/dropped iterators leave no owner<->token cycle under cjnative GC.
    private var activeToken: ?WeakRef<DequeModToken<T>> = None
    // Tracks live weak token without exposing DequeModToken/WeakRef inside @Frozen mutator bodies (D-063).
    private var hasIter: Bool = false

    /**
     * 创建空双端队列，不按上限预分配存储。
     *
     * @param maxSize 元素数上限，允许为零。
     * @throws IllegalArgumentException `maxSize` 为负数。
     */
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("BoundedDeque maxSize must not be negative")
        }
        this.limit = maxSize
    }

    /**
     * 以常数时间统计当前元素数。
     *
     * @return 已存元素数，不超过 `maxSize`。
     */
    @Frozen
    public prop size: Int64 {
        get() { count }
    }

    /**
     * 以常数时间读取构造时设定的元素数上限。
     *
     * @return 允许同时保存的最大元素数，不随扩容而变化。
     */
    @Frozen
    public prop maxSize: Int64 {
        get() { limit }
    }

    /**
     * 以常数时间读取环形数组已分配的槽位数。
     *
     * @return 无需扩容可容纳的元素总数，满足 `size <= capacity <= maxSize`。
     */
    @Frozen
    public prop capacity: Int64 {
        get() { ring.size }
    }

    /**
     * 以常数时间判断队列是否为空。
     *
     * @return `size == 0`时为 `true`，否则为 `false`。
     */
    @Frozen
    public prop isEmpty: Bool {
        get() { count == 0 }
    }

    /**
     * 以常数时间判断是否已达元素数上限，而非仅用尽当前容量。
     *
     * @return `size == maxSize` 时为 `true`；上限为零时队列既空又满。
     */
    @Frozen
    public prop isFull: Bool {
        get() { count == limit }
    }

    /**
     * 向队首插入一个元素，必要时扩充环形数组。
     *
     * @param value 插入后成为新队首的元素。
     * @throws IllegalStateException 队列已满，原内容保持不变。
     */
    @Frozen
    public func pushFront(value: T): Unit {
        if (count == limit) {
            throw IllegalStateException("BoundedDeque has reached maxSize (${limit})")
        }
        if (count == ring.size) {
            growPushFront(value)
            return
        }
        head = if (head == 0) { ring.size - 1 } else { head - 1 }
        ring[head] = Some(value)
        count++
        if (hasIter) {
            invalidateIterators()
        }
    }

    /**
     * 向队尾插入一个元素，必要时扩充环形数组。
     *
     * @param value 插入后成为新队尾的元素。
     * @throws IllegalStateException 队列已满，原内容保持不变。
     */
    @Frozen
    public func pushBack(value: T): Unit {
        if (count == limit) {
            throw IllegalStateException("BoundedDeque has reached maxSize (${limit})")
        }
        if (count == ring.size) {
            growPushBack(value)
            return
        }
        let right = ring.size - head
        let slot = if (count < right) { head + count } else { count - right }
        ring[slot] = Some(value)
        count++
        if (hasIter) {
            invalidateIterators()
        }
    }

    /**
     * 从队首取出并移除一个元素。
     *
     * @return 原队首元素；空队列返回 `None` 且不使迭代器失效。
     */
    @Frozen
    public func popFront(): Option<T> {
        if (count == 0) {
            return None
        }
        let value = match (ring[head]) {
            case Some(v) => v
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
        ring[head] = None
        count--
        head = if (count == 0 || head + 1 == ring.size) { 0 } else { head + 1 }
        if (hasIter) {
            invalidateIterators()
        }
        Some(value)
    }

    /**
     * 从队尾取出并移除一个元素。
     *
     * @return 原队尾元素；空队列返回 `None` 且不使迭代器失效。
     */
    @Frozen
    public func popBack(): Option<T> {
        if (count == 0) {
            return None
        }
        let offset = count - 1
        let right = ring.size - head
        let tail = if (offset < right) { head + offset } else { offset - right }
        let value = match (ring[tail]) {
            case Some(v) => v
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
        ring[tail] = None
        count--
        if (count == 0) {
            head = 0
        }
        if (hasIter) {
            invalidateIterators()
        }
        Some(value)
    }

    /**
     * 查看队首，不改变队列和迭代资格。
     *
     * @return 当前队首元素；空队列返回 `None`。
     */
    @Frozen
    public func peekFront(): Option<T> {
        if (count == 0) {
            return None
        }
        ring[head]
    }

    /**
     * 查看队尾，不改变队列和迭代资格。
     *
     * @return 当前队尾元素；空队列返回 `None`。
     */
    @Frozen
    public func peekBack(): Option<T> {
        if (count == 0) {
            return None
        }
        let offset = count - 1
        let right = ring.size - head
        let tail = if (offset < right) { head + offset } else { offset - right }
        ring[tail]
    }

    /**
     * 移除所有元素并释放槽位中的引用，保留环形数组容量。为空时不影响已有迭代器。
     */
    @Frozen
    public func clear(): Unit {
        if (count == 0) {
            return
        }
        let right = ring.size - head
        for (i in 0..count) {
            let slot = if (i < right) { head + i } else { i - right }
            ring[slot] = None
        }
        head = 0
        count = 0
        if (hasIter) {
            invalidateIterators()
        }
    }

    /**
     * 复制队列元素，从队首到队尾排列。
     *
     * @return 独立数组快照，改写数组槽位不影响容器。引用元素仍与容器共享对象。
     */
    public func toArray(): Array<T> {
        if (count < 4) { return Array<T>(count, { i => readLogical(i) }) }
        // Match the declared slot type, never the dynamic type of an element.
        let result = match (ring) {
            case slots: Array<Option<Int64>> => snapshotInt64(slots, head, count) as Array<T>
            case slots: Array<Option<UInt64>> => snapshotUInt64(slots, head, count) as Array<T>
            case slots: Array<Option<Int32>> => snapshotInt32(slots, head, count) as Array<T>
            case slots: Array<Option<Float64>> => snapshotFloat64(slots, head, count) as Array<T>
            case slots: Array<Option<String>> => snapshotString(slots, head, count) as Array<T>
            case _ => return Array<T>(count, { i => readLogical(i) })
        }
        match (result) {
            case Some(items) => items
            case None => throw IllegalStateException("Inconsistent snapshot type")
        }
    }

    /**
     * 借用当前容器遍历队列元素，从队首到队尾排列。
     *
     * 成功插入、移除或清空非空队列会使尚未返回 `None` 的迭代器失效；此后每次 `next()` 都抛出 `ConcurrentModificationException`。已经返回 `None` 的迭代器保持结束。
     *
     * @return 直接读取容器的迭代器，不复制元素；结束或失效后不再持有容器。
     */
    @Frozen
    public func iterator(): Iterator<T> {
        BoundedDequeIterator<T>(borrowToken())
    }

    private func borrowToken(): DequeModToken<T> {
        let existing: Option<DequeModToken<T>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        match (existing) {
            case Some(live) => live
            case None =>
                let created = DequeModToken<T>(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
    }

    internal func growPushFront(value: T): Unit {
        grow(value, 1)
    }

    internal func growPushBack(value: T): Unit {
        grow(value, 0)
    }

    // Called only on a full ring. offset is the number of new slots before the old sequence.
    private func grow(value: T, offset: Int64): Unit {
        if (count > 0 && count <= 8 && let Some(q) <- (this as BoundedDeque<String>) &&
            let Some(item) <- (value as String)) {
            growStrings(q, item, offset)
            return
        }
        let target = nextOrderCapacity(count, limit)
        if (count == 0) {
            let next = Array<Option<T>>(target, repeat: None)
            next[0] = Some(value)
            ring = next
        } else {
            // Growth adds at most count slots. Overlap the slices so only [head, head + gap)
            // needs replacing, leaving the old ring untouched until the new one is complete.
            let gap = target - count
            let split = min(head, count - gap)
            let next = ring.slice(0, split + gap).concat(ring.slice(split, count - split))
            clearGap(next, head + 1 - offset, gap - 1)
            next[if (offset == 1) { head + gap - 1 } else { head }] = Some(value)
            ring = next
            head = head + gap - offset
        }
        count++
        invalidateIterators()
    }

    // Discard all duplicated references before publication, doubling the cleared prefix.
    private func clearGap(next: Array<Option<T>>, start: Int64, length: Int64): Unit {
        if (length == 0) { return }
        next[start] = None
        var cleared = 1
        while (cleared < length) {
            let chunk = min(cleared, length - cleared)
            next.copyTo(next, start, start + cleared, chunk)
            cleared += chunk
        }
    }

    private func growStrings(q: BoundedDeque<String>, value: String, offset: Int64): Unit {
        let next = Array<Option<String>>(nextOrderCapacity(q.count, q.limit), repeat: None)
        let right = q.count - q.head
        q.ring.copyTo(next, q.head, offset, right)
        if (q.head > 0) { q.ring.copyTo(next, 0, offset + right, q.head) }
        next[if (offset == 1) { 0 } else { q.count }] = Some(value)
        q.ring = next
        q.head = 0
        q.count++
        q.invalidateIterators()
    }

    internal func readLogical(offset: Int64): T {
        match (ring[slotAt(offset)]) {
            case Some(value) => value
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
    }

    private func slotAt(offset: Int64): Int64 {
        let right = ring.size - head
        if (offset < right) { head + offset } else { offset - right }
    }

    internal func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.owner = None
            }
            activeToken = None
        }
        hasIter = false
    }
}

// Concrete loops keep slot access and Option unwrapping out of the shared generic loop.
private func snapshotInt64(slots: Array<Option<Int64>>, head: Int64, count: Int64): Array<Int64> {
    let right = slots.size - head
    Array<Int64>(count, { i =>
        let index = if (i < right) { head + i } else { i - right }
        match (slots[index]) {
            case Some(item) => item
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
    })
}

private func snapshotUInt64(slots: Array<Option<UInt64>>, head: Int64, count: Int64): Array<UInt64> {
    let right = slots.size - head
    Array<UInt64>(count, { i =>
        let index = if (i < right) { head + i } else { i - right }
        match (slots[index]) {
            case Some(item) => item
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
    })
}

private func snapshotInt32(slots: Array<Option<Int32>>, head: Int64, count: Int64): Array<Int32> {
    let right = slots.size - head
    Array<Int32>(count, { i =>
        let index = if (i < right) { head + i } else { i - right }
        match (slots[index]) {
            case Some(item) => item
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
    })
}

private func snapshotFloat64(slots: Array<Option<Float64>>, head: Int64, count: Int64): Array<Float64> {
    let right = slots.size - head
    Array<Float64>(count, { i =>
        let index = if (i < right) { head + i } else { i - right }
        match (slots[index]) {
            case Some(item) => item
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
    })
}

private func snapshotString(slots: Array<Option<String>>, head: Int64, count: Int64): Array<String> {
    let right = slots.size - head
    Array<String>(count, { i =>
        let index = if (i < right) { head + i } else { i - right }
        match (slots[index]) {
            case Some(item) => item
            case None => throw IllegalStateException("BoundedDeque ring slot unexpectedly empty")
        }
    })
}
