package oros.collection

import std.collection.ConcurrentModificationException
import std.ref.{CleanupPolicy, WeakRef}

// Row: key, length, inline values, previous and next IDs. A live zero length denotes a promoted ring.
internal const InlineValues: Int64 = 8
// cjc 1.3.0-alpha.15 --test-only cannot load a frozen constant derived from a private one.
internal const GroupStride: Int64 = InlineValues + 4
private const PreviousKey: Int64 = GroupStride - 2
private const NextKey: Int64 = GroupStride - 1

private class Int64RingBucket {
    var data: Array<Int64>
    var head: Int64 = 0
    var count: Int64 = InlineValues + 1

    init(rows: Array<Int64>, offset: Int64, value: Int64) {
        data = Array<Int64>(2 * InlineValues, repeat: 0)
        rows.copyTo(data, offset + 1, 0, InlineValues)
        data[InlineValues] = value
    }

    func add(value: Int64): Unit {
        if (count == data.size) {
            let next = Array<Int64>(data.size * 2, repeat: 0)
            copyRing(next)
            data = next
            head = 0
        }
        let right = data.size - head
        let slot = if (count < right) { head + count } else { count - right }
        data[slot] = value
        count++
    }

    func removeFirst(): Int64 {
        let value = data[head]
        count--
        head = if (count == 0 || head + 1 == data.size) { 0 } else { head + 1 }
        value
    }

    func valueAt(offset: Int64): Int64 {
        let right = data.size - head
        let slot = if (offset < right) { head + offset } else { offset - right }
        data[slot]
    }

    func toArray(): Array<Int64> {
        let out = Array<Int64>(count, repeat: 0)
        copyRing(out)
        out
    }

    private func copyRing(out: Array<Int64>): Unit {
        let right = data.size - head
        if (count <= right) {
            data.copyTo(out, head, 0, count)
        } else {
            data.copyTo(out, head, 0, right)
            data.copyTo(out, 0, right, count - right)
        }
    }
}

// Keep the common append to an existing, non-full bucket inline. All growth,
// collisions and iterator invalidation stay in the checked path.
@Frozen
@OverflowWrapping
internal func appendBucket<T>(map: Int64MultiMap, key: Int64, value: Int64, _: T): Unit {
    let slots = map.slots
    if (slots.size != 0 && map.totalEntries < map.limit && !map.hasIter) {
        let id = slots[mixInt64(key) & (slots.size - 1)] - 1
        let rows = map.rows
        let offset = id * GroupStride
        if (id >= 0 && rows[offset] == key) {
            let n = rows[offset + 1]
            if (n > 0 && n < InlineValues) {
                rows[offset + 2 + n] = value
                rows[offset + 1] = n + 1
                map.totalEntries++
                return
            }
        }
    }
    map.appendChecked(key, value)
}

private class Int64MultiMapIterator <: Iterator<(Int64, Int64)> {
    private var token: ?PackedIteratorToken<Int64MultiMap>
    private var keyIndex: Int64
    private var valueIndex: Int64 = 0
    private var done: Bool = false

    init(token: PackedIteratorToken<Int64MultiMap>, first: Int64) {
        this.token = Some(token)
        keyIndex = first
    }

    public func next(): Option<(Int64, Int64)> {
        if (done) {
            return None
        }
        let owner = match (token) {
            case Some(active) => match (active.owner) {
                case Some(map) => map
                case None =>
                    token = None
                    throw ConcurrentModificationException("Int64MultiMap was modified during iteration")
            }
            case None => throw ConcurrentModificationException("Int64MultiMap was modified during iteration")
        }
        if (keyIndex < 0) {
            done = true
            token = None
            return None
        }
        let (key, value, nextKey, nextValue) = owner.stepAt(keyIndex, valueIndex)
        keyIndex = nextKey
        valueIndex = nextValue
        Some((key, value))
    }
}

/**
 * 按键分组的有界多值映射。键组按首次插入顺序排列，组内按追加顺序保存值，允许重复。空组立即删除，再次插入该键时排在末尾。每组前八个整数值可行内存放，追加第九个值时转入环形缓冲区。
 *
 * 不按内容定义相等性或散列。并发共享时需由调用方同步。
 */
public class Int64MultiMap <: Iterable<(Int64, Int64)> {
    internal let limit: Int64
    internal var rows = Array<Int64>()
    private var buckets = Array<Option<Int64RingBucket>>()
    // Maps live entryId -> slot index; freed entryIds chain through slotOfPos via freeHead.
    private var slotOfPos = Array<Int64>()
    private var firstKey: Int64 = -1
    private var lastKey: Int64 = -1
    internal var slots = Array<Int64>()
    private var threshold: Int64 = 0
    private var entryHigh: Int64 = 0
    private var freeHead: Int64 = -1
    private var keyTotal: Int64 = 0
    internal var totalEntries: Int64 = 0
    private var activeToken: ?WeakRef<PackedIteratorToken<Int64MultiMap>> = None
    internal var hasIter: Bool = false

    /**
     * 创建空多值映射，不按上限预分配存储。
     *
     * @param maxEntries 全部键组的键值对总数上限，允许为零。
     * @throws IllegalArgumentException `maxEntries` 为负数。
     */
    public init(maxEntries: Int64) {
        if (maxEntries < 0) {
            throw IllegalArgumentException("Int64MultiMap maxEntries must not be negative")
        }
        this.limit = maxEntries
    }

    /**
     * 以常数时间统计所有组中的条目。
     *
     * @return 已存键值对总数，同一键下的重复值分别计数。
     */
    public prop size: Int64 {
        get() { totalEntries }
    }

    /**
     * 以常数时间统计非空键组。
     *
     * @return 至少关联一个值的不同键数。
     */
    public prop keyCount: Int64 {
        get() { keyTotal }
    }

    /**
     * 以常数时间读取跨组共享的条目上限。
     *
     * @return 允许同时保存的键值对总数上限，非单组上限。
     */
    public prop maxEntries: Int64 {
        get() { limit }
    }

    /**
     * 以常数时间判断多值映射是否为空。
     *
     * @return 没有任何键值对时为 `true`，否则为 `false`。
     */
    public prop isEmpty: Bool {
        get() { totalEntries == 0 }
    }

    /**
     * 检查指定键是否还有关联值。
     *
     * @param key 用于查找值组的键。
     * @return 该键至少关联一个值时为 `true`。
     */
    public func containsKey(key: Int64): Bool {
        findSlot(key) >= 0
    }

    /**
     * 统计指定键下的值，重复项分别计数。
     *
     * @param key 用于查找值组的键。
     * @return 该组的条目数；键不存在时为零。
     */
    public func valueCount(key: Int64): Int64 {
        let slot = findSlot(key)
        if (slot < 0) {
            return 0
        }
        groupSize(slots[slot] - 1)
    }

    /**
     * 按追加顺序复制指定组的所有值，保留重复项。
     *
     * @param key 用于查找值组的键。
     * @return 独立数组，键不存在时为空数组。
     */
    public func get(key: Int64): Array<Int64> {
        let slot = findSlot(key)
        if (slot < 0) { return Array<Int64>() }
        snapshot(slots[slot] - 1)
    }

    private func snapshot(id: Int64): Array<Int64> {
        let start = id * GroupStride + 2
        let n = rows[start - 1]
        if (n == 0) { return bucketAt(id).toArray() }
        let values = rows
        // A fixed extent lets cjc unroll the copy without borrowing the row.
        if (n == InlineValues) {
            return Array<Int64>(InlineValues, { i => values[start + i] })
        }
        Array<Int64>(n, { i => values[start + i] })
    }

    private func appendValue(id: Int64, value: Int64): Unit {
        let base = id * GroupStride + 1
        let n = rows[base]
        if (n == 0) {
            bucketAt(id).add(value)
        } else if (n == InlineValues) {
            let ring = Int64RingBucket(rows, base, value)
            if (id >= buckets.size) {
                let next = Array<Option<Int64RingBucket>>(slotOfPos.size, repeat: None)
                if (buckets.size > 0) { buckets.copyTo(next, 0, 0, buckets.size) }
                buckets = next
            }
            buckets[id] = Some(ring)
            rows[base] = 0
        } else {
            rows[base + n + 1] = value
            rows[base] = n + 1
        }
    }

    /**
     * 将一个值追加到键组末尾，新键在所有现有组之后建立新组。满表时即使键已存在也不再追加。
     *
     * @param key 接收新值的键。
     * @param value 要追加的值，可以与已有值相同。
     * @throws IllegalStateException 键值对总数已达 `maxEntries`。
     */
    @Frozen
    public func add(key: Int64, value: Int64): Unit {
        appendBucket<Unit>(this, key, value, ())
    }

    internal func appendChecked(key: Int64, value: Int64): Unit {
        if (totalEntries == limit) {
            throw IllegalStateException("Int64MultiMap has reached maxEntries (${limit})")
        }
        let slot = probe(key)
        if (slot >= 0 && slots[slot] != 0) {
            appendValue(slots[slot] - 1, value)
        } else {
            let rehashed = ensureSlotCapacity()
            let idx = if (rehashed) { int64FindEmptySlot(slots, key) } else { slot }
            insertGroup(key, value, idx)
        }
        totalEntries++
        if (hasIter) { invalidateIterators() }
    }

    private func insertGroup(key: Int64, value: Int64, idx: Int64): Unit {
        let id = allocKeyId()
        let offset = id * GroupStride
        let rows = this.rows
        rows[offset] = key
        rows[offset + 1] = 1
        rows[offset + 2] = value
        slotOfPos[id] = idx
        slots[idx] = id + 1
        rows[offset + PreviousKey] = lastKey
        rows[offset + NextKey] = -1
        if (lastKey >= 0) {
            rows[lastKey * GroupStride + NextKey] = id
        } else {
            firstKey = id
        }
        lastKey = id
        keyTotal++
    }

    /**
     * 删除指定键下最早追加的一个值。删除最后一个值时同时删除该键组。
     *
     * @param key 用于查找值组的键。
     * @return 被移除的值；键不存在时返回 `None` 且不修改映射。
     */
    public func removeFirst(key: Int64): Option<Int64> {
        let slot = findSlot(key)
        if (slot < 0) {
            return None
        }
        let id = slots[slot] - 1
        let base = id * GroupStride + 1
        let n = rows[base]
        let first = if (n == 0) {
            let bucket = bucketAt(id)
            let value = bucket.removeFirst()
            if (bucket.count == 0) { removeKeyAtSlot(slot, id) }
            value
        } else {
            let value = rows[base + 1]
            if (n == 1) {
                removeKeyAtSlot(slot, id)
            } else {
                let values = rows
                for (i in 1..n) { values[base + i] = values[base + i + 1] }
                rows[base] = n - 1
            }
            value
        }
        totalEntries--
        if (hasIter) {
            invalidateIterators()
        }
        Some(first)
    }

    /**
     * 移除整个键组，并按原追加顺序返回其值。
     *
     * @param key 用于查找值组的键。
     * @return 包含重复值的独立数组；缺失时返回空数组且不修改映射。
     */
    public func removeAll(key: Int64): Array<Int64> {
        let slot = findSlot(key)
        if (slot < 0) {
            return Array<Int64>()
        }
        let id = slots[slot] - 1
        let removed = snapshot(id)
        totalEntries -= removed.size
        removeKeyAtSlot(slot, id)
        if (hasIter) {
            invalidateIterators()
        }
        removed
    }

    /**
     * 删除全部键组和关联值，使 `size` 和 `keyCount` 都归零。释放值桶引用并保留键槽容量。为空时不影响已有迭代器。
     */
    public func clear(): Unit {
        if (totalEntries == 0) {
            return
        }
        let rows = this.rows
        let slots = this.slots
        let positions = slotOfPos
        var id = firstKey
        while (id >= 0) {
            slots[positions[id]] = 0
            if (rows[id * GroupStride + 1] == 0) { buckets[id] = None }
            id = rows[id * GroupStride + NextKey]
        }
        firstKey = -1
        lastKey = -1
        keyTotal = 0
        totalEntries = 0
        entryHigh = 0
        freeHead = -1
        if (hasIter) {
            invalidateIterators()
        }
    }

    /**
     * 按键组的首次插入顺序列出当前所有键。
     *
     * @return 每个键只出现一次的独立数组。
     */
    public func keys(): Array<Int64> {
        if (keyTotal == 0) {
            return Array<Int64>()
        }
        let out = Array<Int64>(keyTotal, repeat: 0)
        var id = firstKey
        for (i in 0..keyTotal) {
            out[i] = rows[id * GroupStride]
            id = rows[id * GroupStride + NextKey]
        }
        out
    }

    /**
     * 复制全部键值对，先按键组顺序，再按组内追加顺序排列，保留重复项。
     *
     * @return 独立数组快照，改写数组槽位不影响容器。
     */
    public func toArray(): Array<(Int64, Int64)> {
        if (totalEntries == 0) {
            return Array<(Int64, Int64)>()
        }
        let out = Array<(Int64, Int64)>(totalEntries, repeat: (0, 0))
        var write: Int64 = 0
        var id = firstKey
        while (id >= 0) {
            let key = rows[id * GroupStride]
            for (vIdx in 0..groupSize(id)) {
                out[write] = (key, groupValue(id, vIdx))
                write++
            }
            id = rows[id * GroupStride + NextKey]
        }
        out
    }

    /**
     * 借用当前容器遍历全部键值对，先按键组顺序，再按组内追加顺序排列，保留重复项。
     *
     * 追加值、实际删除值或清空非空映射会使尚未返回 `None` 的迭代器失效；此后每次 `next()` 都抛出 `ConcurrentModificationException`。已经返回 `None` 的迭代器保持结束。
     *
     * @return 直接读取容器的迭代器，不复制元素；结束或失效后不再持有容器。
     */
    public func iterator(): Iterator<(Int64, Int64)> {
        iteratorFor(None)
    }

    internal func iteratorFor(container: ?Object): Iterator<(Int64, Int64)> {
        let existing: Option<PackedIteratorToken<Int64MultiMap>> = match (activeToken) {
            case Some(wr) => wr.value
            case None => None
        }
        let token = match (existing) {
            case Some(live) => live
            case None =>
                let created = PackedIteratorToken<Int64MultiMap>(this, container)
                activeToken = Some(WeakRef(created, CleanupPolicy.EAGER))
                hasIter = true
                created
        }
        Int64MultiMapIterator(token, firstKey)
    }

    internal func stepAt(id: Int64, valueIndex: Int64): (Int64, Int64, Int64, Int64) {
        let key = rows[id * GroupStride]
        let value = groupValue(id, valueIndex)
        let nextVal = valueIndex + 1
        if (nextVal < groupSize(id)) {
            (key, value, id, nextVal)
        } else {
            (key, value, rows[id * GroupStride + NextKey], 0)
        }
    }

    private func groupSize(id: Int64): Int64 {
        let n = rows[id * GroupStride + 1]
        if (n > 0) { n } else { bucketAt(id).count }
    }

    private func groupValue(id: Int64, index: Int64): Int64 {
        let base = id * GroupStride + 1
        if (rows[base] > 0) { rows[base + 1 + index] } else { bucketAt(id).valueAt(index) }
    }

    private func bucketAt(pos: Int64): Int64RingBucket {
        match (buckets[pos]) {
            case Some(b) => b
            case None => throw IllegalStateException("Int64MultiMap bucket unexpectedly empty")
        }
    }

    private func findSlot(key: Int64): Int64 {
        let slot = probe(key)
        if (slot >= 0 && slots[slot] != 0) { slot } else { -1 }
    }

    // First matching or empty slot; -1 only before the initial table allocation.
    private func probe(key: Int64): Int64 {
        let table = slots
        if (table.size == 0) { return -1 }
        let mask = table.size - 1
        let groups = rows
        var idx = mixInt64(key) & mask
        while (table[idx] != 0 && groups[(table[idx] - 1) * GroupStride] != key) {
            idx = (idx + 1) & mask
        }
        idx
    }

    private func removeKeyAtSlot(slot: Int64, id: Int64): Unit {
        int64BackwardShiftDelete(slots, rows, slotOfPos, slot, keyStride: GroupStride)
        if (rows[id * GroupStride + 1] == 0) { buckets[id] = None }
        slotOfPos[id] = freeHead
        freeHead = id
        let prev = rows[id * GroupStride + PreviousKey]
        let next = rows[id * GroupStride + NextKey]
        if (prev < 0) { firstKey = next } else { rows[prev * GroupStride + NextKey] = next }
        if (next < 0) { lastKey = prev } else { rows[next * GroupStride + PreviousKey] = prev }
        keyTotal--
    }

    private func allocKeyId(): Int64 {
        if (freeHead >= 0) {
            let reuse = freeHead
            freeHead = slotOfPos[reuse]
            return reuse
        }
        if (entryHigh == slotOfPos.size) {
            let newCap = int64EntryCapacity(slotOfPos.size, limit)
            if (newCap > Int64.Max / GroupStride) {
                throw IllegalStateException("Int64MultiMap storage size overflow")
            }
            let nextRows = Array<Int64>(newCap * GroupStride, repeat: 0)
            let nextSlotOfPos = Array<Int64>(newCap, repeat: 0)
            if (entryHigh > 0) {
                rows.copyTo(nextRows, 0, 0, rows.size)
                slotOfPos.copyTo(nextSlotOfPos, 0, 0, entryHigh)
            }
            rows = nextRows
            slotOfPos = nextSlotOfPos
        }
        let fresh = entryHigh
        entryHigh++
        fresh
    }

    private func ensureSlotCapacity(): Bool {
        if (slots.size == 0) {
            let initCap = int64InitialHashCap(limit)
            slots = Array<Int64>(initCap, repeat: 0)
            threshold = int64GrowThreshold(initCap)
            return true
        }
        if (keyTotal >= threshold) {
            // Size the replacement for the rows already allocated, not just the next key.
            var newSlotsCap = int64NextSlotsCap(slots.size)
            while (int64GrowThreshold(newSlotsCap) < slotOfPos.size) {
                newSlotsCap = int64NextSlotsCap(newSlotsCap)
            }
            let next = Array<Int64>(newSlotsCap, repeat: 0)
            let rows = this.rows
            let positions = slotOfPos
            var id = firstKey
            while (id >= 0) {
                let slot = int64FindEmptySlot(next, rows[id * GroupStride])
                next[slot] = id + 1
                positions[id] = slot
                id = rows[id * GroupStride + NextKey]
            }
            slots = next
            threshold = int64GrowThreshold(newSlotsCap)
            return true
        }
        false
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
