package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

private class Int64MultiSetIterator <: Iterator<(Int64, Int64)> {
    private var token: ?PackedIteratorToken<Int64MultiSet>
    private var slot: Int64 = 0
    private var done: Bool = false

    init(token: PackedIteratorToken<Int64MultiSet>) {
        this.token = Some(token)
    }

    public func next(): Option<(Int64, Int64)> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(ms) => ms
                case None =>
                    token = None
                    throw ConcurrentModificationException("Int64MultiSet was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64MultiSet was modified during iteration")
        }
        let counts = owner.counts
        let size = counts.size
        var i = slot
        while (i < size) {
            let freq = counts[i]
            if (freq != 0) {
                slot = i + 1
                return Some((owner.keys[i], freq))
            }
            i++
        }
        done = true
        token = None
        None
    }
}

/**
 * 按不同元素记录出现次数的有界多重集合。总次数最多为 `Int64.Max`，计数归零即删除该元素。遍历顺序未指定。整数零与其他元素一样可独立计数。
 *
 * 不按内容定义相等性或散列。并发共享时需由调用方同步。
 */
public class Int64MultiSet <: Iterable<(Int64, Int64)> {
    private let limit: Int64
    internal var keys = Array<Int64>()
    internal var counts = Array<Int64>()
    private var threshold: Int64 = 0
    private var distinct: Int64 = 0
    private var total: Int64 = 0
    private var activeToken: ?WeakRef<PackedIteratorToken<Int64MultiSet>> = None
    private var hasIter: Bool = false

    /**
     * 创建空多重集合，不按上限预分配存储。
     *
     * @param maxDistinct 不同元素数上限，允许为零。
     * @throws IllegalArgumentException `maxDistinct` 为负数。
     */
    public init(maxDistinct: Int64) {
        if (maxDistinct < 0) {
            throw IllegalArgumentException("Int64MultiSet maxDistinct must not be negative")
        }
        this.limit = maxDistinct
    }

    /**
     * 以常数时间统计当前不同元素的数量。
     *
     * @return 计数大于零的元素种数。
     */
    public prop distinctSize: Int64 {
        get() { distinct }
    }

    /**
     * 以常数时间读取所有元素累计出现的次数。
     *
     * @return 各元素计数之和，重复出现分别计数。
     */
    public prop totalCount: Int64 {
        get() { total }
    }

    /**
     * 以常数时间读取构造时设定的种数上限。
     *
     * @return 允许同时存在的不同元素数，不限制同一元素的重复次数，仍受总次数上限约束。
     */
    public prop maxDistinct: Int64 {
        get() { limit }
    }

    /**
     * 以常数时间判断多重集合是否为空。
     *
     * @return `totalCount == 0`时为 `true`，否则为 `false`。
     */
    public prop isEmpty: Bool {
        get() { total == 0 }
    }

    /**
     * 判断指定元素是否至少出现一次。
     *
     * @param item 要匹配的元素。
     * @return 当前计数大于零时为 `true`。
     */
    public func contains(item: Int64): Bool {
        findSlot(item) >= 0
    }

    /**
     * 读取指定元素的出现次数。
     *
     * @param item 要匹配的元素。
     * @return 该元素的当前计数；不存在时为零。
     */
    public func count(item: Int64): Int64 {
        let slot = findSlot(item)
        if (slot < 0) { 0 } else { counts[slot] }
    }

    /**
     * 增加出现次数。已达种数上限时仍可增加现有元素的计数。增量为零只返回当前计数，不新增元素或使迭代器失效。
     *
     * @param item 要增加计数的元素。
     * @param delta 非负增量，默认为 1。
     * @return 增加后该元素的计数。
     * @throws IllegalArgumentException 增量为负数。
     * @throws OverflowException 总次数将超过 `Int64.Max`，先于种数检查报错。
     * @throws IllegalStateException 新增元素将超过 `maxDistinct`。
     */
    public func add(item: Int64, delta!: Int64 = 1): Int64 {
        if (delta < 0) {
            throw IllegalArgumentException("Int64MultiSet add delta must not be negative")
        }
        if (delta == 0) {
            return count(item)
        }
        if (delta > 0x7fff_ffff_ffff_ffff - total) {
            throw OverflowException("Int64MultiSet totalCount overflow")
        }
        let hash = mixInt64(item)
        if (distinct < threshold) {
            let counts = this.counts
            let keys = this.keys
            let mask = counts.size - 1
            var idx = hash & mask
            while (true) {
                let freq = counts[idx]
                if (freq == 0) {
                    if (distinct == limit) {
                        throw IllegalStateException("Int64MultiSet has reached maxDistinct (${limit})")
                    }
                    keys[idx] = item
                    counts[idx] = delta
                    distinct++
                    total += delta
                    if (hasIter) {
                        invalidateIterators()
                    }
                    return delta
                }
                if (keys[idx] == item) {
                    let updated = freq + delta
                    counts[idx] = updated
                    total += delta
                    if (hasIter) {
                        invalidateIterators()
                    }
                    return updated
                }
                idx = (idx + 1) & mask
            }
        }
        if (distinct > 0) {
            let slot = findSlotHashed(item, hash)
            if (slot >= 0) {
                let updated = counts[slot] + delta
                counts[slot] = updated
                total += delta
                if (hasIter) {
                    invalidateIterators()
                }
                return updated
            }
        }
        if (distinct == limit) {
            throw IllegalStateException("Int64MultiSet has reached maxDistinct (${limit})")
        }
        ensureCapacityForInsert()
        let mask = counts.size - 1
        var idx = hash & mask
        while (counts[idx] != 0) {
            idx = (idx + 1) & mask
        }
        keys[idx] = item
        counts[idx] = delta
        distinct++
        total += delta
        if (hasIter) {
            invalidateIterators()
        }
        delta
    }

    /**
     * 扣减该元素的计数，最多扣至零并移除计数为零的元素。
     *
     * @param item 要匹配的元素。
     * @param delta 本次最多扣减的次数，默认为 1。
     * @return 实际扣减次数，不是剩余计数；元素缺失或指定零次时返回零且不修改集合。
     * @throws IllegalArgumentException 扣减次数为负数。
     */
    public func remove(item: Int64, delta!: Int64 = 1): Int64 {
        if (delta < 0) {
            throw IllegalArgumentException("Int64MultiSet remove delta must not be negative")
        }
        if (delta == 0 || distinct == 0) {
            return 0
        }
        let slot = findSlot(item)
        if (slot < 0) {
            return 0
        }
        let prev = counts[slot]
        if (prev <= delta) {
            deleteSlot(slot)
            distinct--
            total -= prev
            if (hasIter) {
                invalidateIterators()
            }
            return prev
        }
        counts[slot] = prev - delta
        total -= delta
        if (hasIter) {
            invalidateIterators()
        }
        delta
    }

    /**
     * 移除指定元素的全部出现次数。
     *
     * @param item 要匹配的元素。
     * @return 删除前该元素的计数；缺失时返回零且不修改集合。
     */
    public func removeAll(item: Int64): Int64 {
        let slot = findSlot(item)
        if (slot < 0) {
            return 0
        }
        let removed = counts[slot]
        deleteSlot(slot)
        distinct--
        total -= removed
        if (hasIter) {
            invalidateIterators()
        }
        removed
    }

    /**
     * 清除所有计数，同时将种数与总次数归零。保留已分配容量。为空时不影响已有迭代器。
     */
    public func clear(): Unit {
        if (distinct == 0) {
            return
        }
        for (i in 0..counts.size) {
            counts[i] = 0
        }
        distinct = 0
        total = 0
        if (hasIter) {
            invalidateIterators()
        }
    }

    /**
     * 复制元素与计数对，每种元素仅列一次，顺序未指定。
     *
     * @return 独立数组快照，改写数组槽位不影响容器。
     */
    public func toArray(): Array<(Int64, Int64)> {
        if (distinct == 0) {
            return Array<(Int64, Int64)>()
        }
        let out = Array<(Int64, Int64)>(distinct, repeat: (0, 0))
        var write: Int64 = 0
        for (i in 0..counts.size) {
            if (counts[i] != 0) {
                out[write] = (keys[i], counts[i])
                write++
            }
        }
        out
    }

    /**
     * 借用当前容器遍历元素与计数对，每种元素仅列一次，顺序未指定。
     *
     * 实际改变任何元素的计数会使尚未返回 `None` 的迭代器失效；此后每次 `next()` 都抛出 `ConcurrentModificationException`。已经返回 `None` 的迭代器保持结束。
     *
     * @return 直接读取容器的迭代器，不复制元素；结束或失效后不再持有容器。
     */
    public func iterator(): Iterator<(Int64, Int64)> {
        iteratorFor(None)
    }

    internal func iteratorFor(container: ?Object): Iterator<(Int64, Int64)> {
        let existing: Option<PackedIteratorToken<Int64MultiSet>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = PackedIteratorToken<Int64MultiSet>(this, container)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
        Int64MultiSetIterator(token)
    }


    private func findSlot(item: Int64): Int64 {
        if (distinct == 0) {
            return -1
        }
        findSlotHashed(item, mixInt64(item))
    }

    private func findSlotHashed(item: Int64, hash: Int64): Int64 {
        let mask = counts.size - 1
        var idx = hash & mask
        while (true) {
            let freq = counts[idx]
            if (freq == 0) {
                return -1
            }
            if (keys[idx] == item) {
                return idx
            }
            idx = (idx + 1) & mask
        }
        -1
    }

    private func deleteSlot(startHole: Int64): Unit {
        let mask = counts.size - 1
        var hole = startHole
        counts[hole] = 0
        var scan = (hole + 1) & mask
        while (counts[scan] != 0) {
            let ideal = mixInt64(keys[scan]) & mask
            if (((scan - ideal) & mask) >= ((scan - hole) & mask)) {
                keys[hole] = keys[scan]
                counts[hole] = counts[scan]
                counts[scan] = 0
                hole = scan
            }
            scan = (scan + 1) & mask
        }
    }

    private func ensureCapacityForInsert(): Unit {
        if (counts.size == 0) {
            let initCap = int64InitialHashCap(limit)
            keys = Array<Int64>(initCap, repeat: 0)
            counts = Array<Int64>(initCap, repeat: 0)
            threshold = int64GrowThreshold(initCap)
            return
        }
        if (distinct < threshold) {
            return
        }
        let newCap = int64NextSlotsCap(counts.size)
        let newMask = newCap - 1
        let nextKeys = Array<Int64>(newCap, repeat: 0)
        let nextCounts = Array<Int64>(newCap, repeat: 0)
        for (i in 0..counts.size) {
            let freq = counts[i]
            if (freq != 0) {
                let k = keys[i]
                var idx = mixInt64(k) & newMask
                while (nextCounts[idx] != 0) {
                    idx = (idx + 1) & newMask
                }
                nextKeys[idx] = k
                nextCounts[idx] = freq
            }
        }
        keys = nextKeys
        counts = nextCounts
        threshold = int64GrowThreshold(newCap)
    }

    private func invalidateIterators(): Unit {
        if (let Some(wr) <- activeToken) {
            if (let Some(token) <- wr.value) {
                token.invalidate()
            }
            activeToken = None
        }
        hasIter = false
    }
}
