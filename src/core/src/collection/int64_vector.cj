package oros.collection

import std.collection.{ArrayList, ConcurrentModificationException}
import std.ref.{CleanupPolicy, WeakRef}

internal func packedVectorCapacity(current: Int64, needed: Int64, limit: Int64): Int64 {
    if (current == 0) { return max(needed, min(4, limit)) }
    // Bound the number of early copies, then double without exceeding the limit.
    let grown = if (current < 512) { min(current * 8, limit) } else { int64ArrayGrowCap(current, limit) }
    max(needed, grown)
}

internal class Int64VectorModToken {
    var owner: ?Int64Vector
    var container: ?Object = None

    init(owner: Int64Vector) {
        this.owner = Some(owner)
    }
}

// A concrete instantiation keeps next() visible to an optimized cross-package for loop.
internal class Int64VectorIterator<T> <: Iterator<Int64> {
    private var token: ?Int64VectorModToken
    private var cursor: Int64 = 0
    private var done: Bool = false

    init(token: Int64VectorModToken) {
        this.token = Some(token)
    }

    @Frozen
    public func next(): Option<Int64> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(vec) => vec
                case None =>
                    token = None
                    throw ConcurrentModificationException("Int64Vector was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64Vector was modified during iteration")
        }
        if (cursor >= owner.count) {
            done = true
            token = None
            return None
        }
        let value = owner.items[cursor]
        cursor++
        Some(value)
    }
}

// As with BitSet, use generic bodies for cross-package array access on cjc 1.3.
@Frozen
internal func vectorFilter<T>(vec: Int64Vector, predicate: (Int64) -> Bool, _: T): Int64 {
    if (vec.accessState != 0) {
        throw IllegalStateException("Cannot mutate Int64Vector during an active operation")
    }
    vec.accessState++
    try {
        vectorMark<T>(vec, vec.items, vec.count, predicate)
    } finally {
        vec.accessState--
    }
}

@Frozen
internal func vectorMark<T>(vec: Int64Vector, buf: Array<Int64>, total: Int64, predicate: (Int64) -> Bool): Int64 {
    var i: Int64 = 0
    while (i < total && !predicate(buf[i])) { i++ }
    if (i == total) { return 0 }
    // Do not touch live storage until every predicate has returned successfully.
    let marks = Array<UInt64>(((total - 1) >> 6) + 1, repeat: 0u64)
    marks[i >> 6] = 1u64 << UInt64(i & 63)
    i++
    while (i < total) {
        if (predicate(buf[i])) {
            marks[i >> 6] |= 1u64 << UInt64(i & 63)
        }
        i++
    }
    vec.compact(marks)
}

@Frozen
@OverflowWrapping
internal func vectorRead<T>(items: Array<T>, count: Int64, index: Int64): T {
    if (UInt64(index) >= UInt64(count)) {
        throwVectorIndex(index, count)
    }
    items[index]
}

internal func throwVectorIndex(index: Int64, count: Int64): Nothing {
    throw IndexOutOfBoundsException("Index ${index} out of bounds for size ${count}")
}

@Frozen
@OverflowWrapping
internal func vectorWrite<T>(vec: Int64Vector, index: Int64, value: Int64, _: T): Unit {
    if (vec.accessState != 0 || UInt64(index) >= UInt64(vec.count) || vec.hasIter) {
        vec.replaceChecked(index, value)
        return
    }
    vec.items[index] = value
}

@Frozen
internal func vectorAppend<T>(vec: Int64Vector, value: Int64, _: T): Unit {
    let index = vec.count
    let items = vec.items
    if (vec.accessState != 0 || index == items.size || vec.hasIter) {
        vec.appendChecked(value)
        return
    }
    items[index] = value
    vec.count = index + 1
}

/**
 * 直接使用连续整数槽位的有界动态数组，按零基下标读写。
 * 从零容量开始，单项 `add` 最多分配 4 槽；批量插入或预留可一次分配更多。
 * 此后扩容时原容量小于 512 则按 8 倍增长，否则翻倍。新容量至少满足本次需求且不超过上限。
 *
 * 拉取插入源或执行筛选谓词时允许嵌套读取，但禁止修改本向量，重入检查先于参数检查。
 *
 * 不按内容定义相等性或散列。并发共享时需由调用方同步。
 */
public class Int64Vector <: Iterable<Int64> {
    private let limit: Int64
    internal var items = Array<Int64>()
    internal var count: Int64 = 0
    internal var accessState: Int64 = 0
    private var activeToken: ?WeakRef<Int64VectorModToken> = None
    internal var hasIter: Bool = false

    /**
     * 创建空向量，不按上限预分配存储。
     *
     * @param maxSize 元素数上限，允许为零。
     * @throws IllegalArgumentException `maxSize` 为负数。
     */
    public init(maxSize: Int64) {
        if (maxSize < 0) {
            throw IllegalArgumentException("Int64Vector maxSize must not be negative")
        }
        this.limit = maxSize
    }

    /**
     * 以常数时间统计当前元素数。
     *
     * @return 已存元素数，不超过 `maxSize`。
     */
    public prop size: Int64 {
        get() { count }
    }

    /**
     * 以常数时间读取构造时设定的元素数上限。
     *
     * @return 允许同时保存的最大元素数，不随扩容而变化。
     */
    public prop maxSize: Int64 {
        get() { limit }
    }

    /**
     * 以常数时间读取向量已分配的槽位数。
     *
     * @return 无需扩容可容纳的元素总数，满足 `size <= capacity <= maxSize`。
     */
    public prop capacity: Int64 {
        get() { items.size }
    }

    /**
     * 以常数时间判断向量是否为空。
     *
     * @return `size == 0`时为 `true`，否则为 `false`。
     */
    public prop isEmpty: Bool {
        get() { count == 0 }
    }

    /**
     * 在常数时间内读取指定位置的元素。
     *
     * @param index 零基位置，须满足 `0 <= index < size`。
     * @return 当前位置的元素。
     * @throws IndexOutOfBoundsException 位置为负或不小于当前元素数。
     */
    @Frozen
    public operator func [](index: Int64): Int64 {
        vectorRead(items, count, index)
    }

    /**
     * 在常数时间内原位替换元素，即使新旧值相等也使迭代器失效。
     *
     * @param index 零基位置，须满足 `0 <= index < size`。
     * @param value 写入该位置的新元素。
     * @throws IndexOutOfBoundsException 位置为负或不小于当前元素数。
     * @throws IllegalStateException 在拉取插入源或执行筛选谓词时重入修改。
     */
    @Frozen
    public operator func [](index: Int64, value!: Int64): Unit {
        vectorWrite<Unit>(this, index, value, ())
    }

    /**
     * 为当前元素之外的追加预留空间。容量足够时不扩容，不改变元素数或迭代资格。
     *
     * @param additional 还需容纳的元素数，按 `size` 而不是 `capacity` 计算。
     * @throws IllegalArgumentException 追加数量为负数。
     * @throws IllegalStateException 在拉取插入源或执行筛选谓词时重入修改。追加数量超过 `maxSize - size`，包括求和会溢出的情况。
     */
    public func reserve(additional: Int64): Unit {
        checkIdle("Cannot reserve Int64Vector during an active operation")
        if (additional < 0) {
            throw IllegalArgumentException("Int64Vector reserve additional must not be negative")
        }
        if (additional > limit - count) {
            throw IllegalStateException("Int64Vector reserve exceeds maxSize (${limit})")
        }
        if (items.size - count >= additional) {
            return
        }
        items = copyToCapacity(growTarget(count + additional))
    }

    /**
     * 将一个元素追加到末尾，摊销耗时 `O(1)`。
     *
     * @param value 要追加的元素。
     * @throws IllegalStateException 在拉取插入源或执行筛选谓词时重入修改。元素数已达 `maxSize`。
     */
    @Frozen
    public func add(value: Int64): Unit {
        vectorAppend<Unit>(this, value, ())
    }

    internal func appendChecked(value: Int64): Unit {
        checkIdle("Cannot mutate Int64Vector during an active operation")
        if (count == limit) {
            throw IllegalStateException("Int64Vector has reached maxSize (${limit})")
        }
        if (count == items.size) {
            items = copyToCapacity(growTarget(count + 1))
        }
        items[count] = value
        count++
        if (hasIter) { invalidateIterators() }
    }

    internal func replaceChecked(index: Int64, value: Int64): Unit {
        checkIdle("Cannot mutate Int64Vector during an active operation")
        if (index < 0 || index >= count) { throwVectorIndex(index, count) }
        items[index] = value
        if (hasIter) { invalidateIterators() }
    }

    /**
     * 按源顺序在指定位置前批量插入，原后缀整体后移。源只遍历一次；自插入读取操作前的内容。源抛错或超限时不提交已读前缀，原向量和迭代资格保持不变。
     *
     * @param at 零基插入位置，允许等于 `size`，此时追加到末尾。
     * @param source 提供待插入元素的可迭代对象，可以是本向量。
     * @return 实际插入的元素数；空源返回零且不使迭代器失效。
     * @throws IndexOutOfBoundsException 位置为负或大于 `size`。
     * @throws IllegalStateException 在拉取插入源或执行筛选谓词时重入修改。插入后将超过 `maxSize`。
     */
    public func insertAll(at: Int64, source: Iterable<Int64>): Int64 {
        checkIdle("Cannot mutate Int64Vector during an active operation")
        if (at < 0 || at > count) {
            throw IndexOutOfBoundsException("Index ${at} out of bounds for insert at size ${count}")
        }
        match (source) {
            case arr: Array<Int64> => insertArray(at, arr)
            case _ =>
                match (stageSource(source, limit - count)) {
                    case Some(buf) => insertArray(at, buf.toArray())
                    case None => 0
                }
        }
    }

    /**
     * 移除指定位置的一个元素，后缀依次前移，最坏耗时 `O(n)`。
     *
     * @param at 要删除的零基位置，须满足 `0 <= at < size`。
     * @return 删除前该位置保存的元素。
     * @throws IndexOutOfBoundsException 位置为负或不小于当前元素数。
     * @throws IllegalStateException 在拉取插入源或执行筛选谓词时重入修改。
     */
    public func remove(at: Int64): Int64 {
        checkIdle("Cannot mutate Int64Vector during an active operation")
        if (at < 0 || at >= count) {
            throw IndexOutOfBoundsException("Index ${at} out of bounds for size ${count}")
        }
        let removed = items[at]
        let newCount = count - 1
        if (newCount > at) {
            items.copyTo(items, at + 1, at, newCount - at)
        }
        count = newCount
        if (hasIter) {
            invalidateIterators()
        }
        removed
    }

    /**
     * 按原顺序筛除匹配元素，保留其余元素的相对顺序。全部判断成功后才提交删除。谓词抛错时原内容和迭代资格不变。
     *
     * @param predicate 对要删除的元素返回 `true`；空向量不调用。
     * @return 实际删除的元素数；没有命中时返回零且不使迭代器失效。
     * @throws IllegalStateException 在拉取插入源或执行筛选谓词时重入修改。
     */
    @Frozen
    public func removeIf(predicate: (Int64) -> Bool): Int64 {
        vectorFilter<Unit>(this, predicate, ())
    }

    internal func compact(marks: Array<UInt64>): Int64 {
        let buf = items
        let total = count
        let wordCount = marks.size
        var write: Int64 = 0
        for (wi in 0..wordCount) {
            var mask = marks[wi]
            let base = wi << 6
            let end = if (base + 64 < total) { base + 64 } else { total }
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
                    if (write != i) { buf[write] = buf[i] }
                    write++
                }
                mask >>= 1
            }
        }
        count = write
        if (hasIter) {
            invalidateIterators()
        }
        total - write
    }

    /**
     * 删除所有元素，保留已分配的槽位容量。为空时不影响已有迭代器。
     *
     * @throws IllegalStateException 在拉取插入源或执行筛选谓词时重入修改。
     */
    public func clear(): Unit {
        checkIdle("Cannot clear Int64Vector during an active operation")
        if (count == 0) {
            return
        }
        count = 0
        if (hasIter) {
            invalidateIterators()
        }
    }

    /**
     * 复制向量元素，按下标递增排列。预留容量不改变迭代资格。
     *
     * @return 独立数组快照，改写数组槽位不影响容器。
     */
    public func toArray(): Array<Int64> {
        if (count == 0) {
            return Array<Int64>()
        }
        let out = Array<Int64>(count, repeat: 0)
        items.copyTo(out, 0, 0, count)
        out
    }

    /**
     * 借用当前容器遍历向量元素，按下标递增排列。预留容量不改变迭代资格。
     *
     * 下标赋值、实际插入或删除元素会使尚未返回 `None` 的迭代器失效；此后每次 `next()` 都抛出 `ConcurrentModificationException`。已经返回 `None` 的迭代器保持结束。
     *
     * @return 直接读取容器的迭代器，不复制元素；结束或失效后不再持有容器。
     */
    @Frozen
    public func iterator(): Iterator<Int64> {
        Int64VectorIterator<Unit>(iterationToken())
    }

    internal func iterationToken(): Int64VectorModToken {
        let existing: Option<Int64VectorModToken> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        match (existing) {
            case Some(live) => live
            case None =>
                let created = Int64VectorModToken(this)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
    }

    private func insertArray(at: Int64, src: Array<Int64>): Int64 {
        let added = src.size
        if (added == 0) {
            return 0
        }
        if (added > limit - count) {
            throw IllegalStateException("Int64Vector insertAll exceeds maxSize (${limit})")
        }
        let needed = count + added
        if (needed > items.size) {
            let next = Array<Int64>(growTarget(needed), repeat: 0)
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

    private func copyToCapacity(target: Int64): Array<Int64> {
        let next = Array<Int64>(target, repeat: 0)
        if (count > 0) {
            items.copyTo(next, 0, 0, count)
        }
        next
    }

    private func stageSource(source: Iterable<Int64>, headroom: Int64): Option<ArrayList<Int64>> {
        var staged: ?ArrayList<Int64> = None
        accessState++
        try {
            let it = source.iterator()
            while (let Some(value) <- it.next()) {
                if (headroom == 0) {
                    throw IllegalStateException("Int64Vector insertAll exceeds maxSize (${limit})")
                }
                match (staged) {
                    case Some(buf) =>
                        if (buf.size == headroom) {
                            throw IllegalStateException("Int64Vector insertAll exceeds maxSize (${limit})")
                        }
                        buf.add(value)
                    case None =>
                        let buf = ArrayList<Int64>()
                        buf.add(value)
                        staged = Some(buf)
                }
            }
        } finally {
            accessState--
        }
        staged
    }

    private func invalidateIterators(): Unit {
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
